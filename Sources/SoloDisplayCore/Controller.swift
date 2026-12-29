/// Decides from the latest reading, never from a call returning or a deadline passing. Each event
/// updates what is known, then the controller compares what is wanted with what is observed and
/// requests only the next missing step. Nothing here is a phase that can time out.
public enum Controller {
  public static func reduce(_ previous: ControllerState, _ event: Event, at now: Instant)
    -> Transition {
    // Receipt time is monotonic. Delayed observations carry their own sampling time.
    guard now >= previous.lastReceipt else { return .init(state: previous, effects: []) }
    var state = previous
    var effects: [Effect] = []
    state.lastReceipt = now

    switch event {
    case let .setInputDetection(enabled):
      guard enabled != state.inputDetectionEnabled else { break }
      state.inputDetectionEnabled = enabled
      state.forgetInputSources()
      state.inputSourcesBusy = false
      state.monitors.removeAll()
      clearBackoff(&state)
      effects.append(.observe)
    case let .observed(sample):
      guard sample.sampledAt <= now,
            sample.sequence > (state.observation?.sequence ?? 0),
            sample.sampledAt >= (state.observation?.sampledAt ?? 0)
      else {
        return .init(state: state, effects: [])
      }
      if let old = state.observation?.environment,
         old.hasSamePrerequisites(as: sample.environment) {
        if sample.sampledAt - (state.lastCountedSample ?? sample.sampledAt)
          >= state.policy.sampleSeparation {
          state.matchingSamples += 1
          state.lastCountedSample = sample.sampledAt
        }
      } else {
        state.stableSince = sample.sampledAt
        state.lastCountedSample = sample.sampledAt
        state.matchingSamples = 1
      }
      if state.observation?.environment.panelState != sample.environment.panelState {
        state.panelStateSince = sample.sampledAt
      }
      state.observation = sample
      if sample.environment.power == .awake {
        state.wokeAt = nil
      }
      state.monitorLeft = state.monitorLeft && sample.environment.panelState != .enabled
      judgeFinishedWorker(&state, at: now)
      clearBackoffOnArrival(&state, at: now)
    case let .displayReconfigured(inProgress):
      state.lastDisplayChange = now
      state.displayConfiguring = inProgress
      // The new arrangement is asked again before anything is turned off. The answer itself is
      // kept: this fires for our own panel change too, and forgetting it there would restore the
      // screen, turn it off, restore it again, without end.
      state.remeasureInputSources()
    case let .selectMode(mode):
      state.mode = mode
      clearBackoff(&state)
      state.remeasureInputSources()
      effects.append(.savePreferences(mode))
    case let .preferencesSaved(succeeded):
      state.preferencesFailed = !succeeded
    case let .displaysRemoved(ids):
      noteRemoved(ids, in: &state, at: now)
    case .screensSlept:
      state.screensAsleep = true
    case .willSleep, .waking:
      noteSleepOrWake(event, in: &state, at: now)
      effects.append(.observe)
    case .retry:
      clearBackoff(&state)
      if state.recordBlocked, !state.recordBusy {
        state.recordBusy = true
        effects.append(.reconcileRecord)
      }
      effects.append(.observe)
    case .tick:
      break
    case let .recordWritten(target, succeeded):
      state.recordBusy = false
      state.recordFailed = !succeeded
      if succeeded {
        state.record = target
      } else {
        backOff(&state, at: now)
      }
    case let .recordCleared(succeeded):
      state.recordBusy = false
      state.recordFailed = !succeeded
      if succeeded {
        state.record = nil
      } else {
        backOff(&state, at: now)
      }
    case let .recordReconciled(target, blocked):
      state.recordBusy = false
      state.recordBlocked = blocked
      if !blocked {
        state.record = target
      }
    case .guardianReady:
      if state.guardian == .starting {
        state.guardian = .ready
      }
    case .guardianGone:
      // A released guardian is already forgotten. Any other exit leaves disabling unguarded.
      if state.guardian != .absent {
        state.guardian = .absent
        state.guardianTargets = []
        backOff(&state, at: now)
      }
    case let .workerFinished(outcome):
      guard var worker = state.worker, worker.finishedAt == nil else { break }
      worker.finishedAt = now
      worker.outcome = outcome
      state.worker = worker
      effects.append(.observe)
    case let .inputSourcesRead(answer, monitors, sampledAt):
      guard state.inputDetectionEnabled, sampledAt <= now,
            sampledAt >= (state.inputSourcesAskedAt ?? sampledAt) else { break }
      readInputSources(&state, answer: answer, sampledAt: sampledAt)
      readMonitors(&state, answers: monitors, sampledAt: sampledAt)
    case let .suppressionRecorded(targets, succeeded):
      state.suppressedBusy = false
      // Only what the record actually holds. A write that failed leaves the two apart, and the
      // next pass tries again rather than turning anything off unrecorded.
      if succeeded {
        state.recordedSuppression = targets
      }
    }

    act(&state, effects: &effects, at: now)
    refreshDisplays(&state, effects: &effects, at: now)
    actOnMonitors(&state, effects: &effects, at: now)
    askInputSources(&state, effects: &effects, at: now)
    schedule(state, effects: &effects, at: now)
    return .init(state: state, effects: effects)
  }

  /// Takes one answer from the monitors. A `.unknown` answer never changes the standing one: a
  /// monitor that has gone quiet, which is what some do once switched away, must not be able to
  /// cancel a refusal. An answer that would change it has to arrive twice.
  private static func readInputSources(_ state: inout ControllerState, answer: Fact,
                                       sampledAt: Instant) {
    // A late answer from an ask already given up on is still usable, but only if it is newer.
    guard sampledAt >= (state.inputSourcesAskedAt ?? sampledAt) else { return }
    state.inputSourcesBusy = false
    state.inputSourcesAskedAt = sampledAt
    guard answer != .unknown, answer != state.inputSources else {
      state.inputSourcesPending = .unknown
      state.inputSourcesAgreeing = 0
      state.inputSourcesDueAt = sampledAt + state.policy.inputSourceInterval
      return
    }
    if answer == state.inputSourcesPending {
      state.inputSourcesAgreeing += 1
    } else {
      state.inputSourcesPending = answer
      state.inputSourcesAgreeing = 1
    }
    guard state.inputSourcesAgreeing >= state.policy.inputSourceReadings else {
      state.inputSourcesDueAt = sampledAt + state.policy.inputSourceConfirm
      return
    }
    state.inputSources = answer
    state.inputSourcesPending = .unknown
    state.inputSourcesAgreeing = 0
    state.inputSourcesDueAt = sampledAt + state.policy.inputSourceInterval
  }

  /// Takes each monitor's own answer. Same rule as the arrangement's: nothing said changes
  /// nothing, and an answer that would change something has to arrive twice.
  private static func readMonitors(
    _ state: inout ControllerState, answers: [MonitorAnswer]?, sampledAt: Instant
  ) {
    // No sweep answered, so nothing was learned. Forgetting here would drop a monitor this app
    // has turned off, leaving it off with nobody left who knows it is owed.
    guard let answers else { return }
    for answer in answers {
      var verdict = state.monitors[answer.controller] ?? .init()
      // Switching a monitor back to this Mac is new evidence, so a restore waiting out an earlier
      // miss goes now rather than after the wait. Once per switch, not once per answer.
      if answer.shown == .thisMac, verdict.shown != .thisMac, verdict.pending != .thisMac {
        for owed in state.suppressed where owed.controller == answer.controller {
          state.monitorRetryAt[owed.displayUUID] = nil
        }
      }
      // A completed poll with no usable reply is still silence.
      if answer.shown != .unknown {
        verdict.lastAnswered = sampledAt
      }
      if answer.shown == .unknown || answer.shown == verdict.shown {
        verdict.pending = .unknown
        verdict.agreeing = 0
      } else if answer.shown == verdict.pending {
        verdict.agreeing += 1
        if verdict.agreeing >= state.policy.inputSourceReadings {
          verdict.shown = answer.shown
          verdict.pending = .unknown
          verdict.agreeing = 0
        }
      } else {
        verdict.pending = answer.shown
        verdict.agreeing = 1
      }
      state.monitors[answer.controller] = verdict
    }
    // An endpoint that was not answered for is a monitor that has gone, so what it said goes too.
    // What is owed to it stays. Seen on hardware on 2026-11-12: a monitor this app turned off
    // was unplugged and plugged in again, and it came back still off. Turning it on while it is
    // away fails, because its ID names nothing. Forgetting it would leave it off with nobody who
    // knows it is owed, so its endpoint answering again is what brings it back.
    let live = Set(answers.map(\.controller))
    state.monitors = state.monitors.filter { live.contains($0.key) }
  }

  /// Turns a monitor off once it has said twice that it is showing another machine, and turns it
  /// back on as soon as anything says it should be. Turning one back on is always safe, so it is
  /// tried first and on far weaker evidence than turning one off.
  /// Turns a monitor off once it has said twice that it is showing another machine, and turns it
  /// back on as soon as anything says it should be. The laptop screen comes first in everything:
  /// there is one worker at a time, and a monitor must never hold the slot the screen needs.
  private static func actOnMonitors(
    _ state: inout ControllerState, effects: inout [Effect], at now: Instant
  ) {
    guard state.worker == nil, !state.recordBusy, !state.suppressedBusy,
          let environment = state.observation?.environment,
          // Nothing here runs while the laptop screen is not where it should be. A monitor that
          // cannot be reached would otherwise keep the one worker slot, and the screen with it.
          panelSettled(state, environment: environment, at: now)
    else { return }
    // What is owed and what the record says are brought back together before anything moves, so
    // nothing is ever off that the record does not name.
    if state.suppressed != state.recordedSuppression {
      state.suppressedBusy = true
      effects.append(.recordSuppression(state.suppressed))
      return
    }
    if let target = monitorToRestore(state, environment: environment, at: now) {
      state.worker = .init(action: .enable, target: target, startedAt: now)
      effects.append(.runWorker(.enable, target))
      return
    }
    if let target = monitorToSuppress(state, environment: environment, at: now) {
      state.suppressed.append(target)
      return
    }
    guard !state.suppressed.isEmpty else { return }
    if state.guardian == .absent {
      state.guardian = .starting
      // Spawned holding them, so there is no moment where it is running and does not know.
      state.guardianTargets = state.ownedTargets
      effects.append(.spawnGuardian(state.ownedTargets))
      return
    }
    guard state.guardian == .ready else { return }
    if state.guardianTargets != state.ownedTargets {
      // Nothing is ever off that the guardian has not been told about.
      state.guardianTargets = state.ownedTargets
      effects.append(.updateGuardian(state.ownedTargets))
      return
    }
    // Whatever is owed but still in the inventory has not been turned off yet. It is turned off
    // only on the answer that made it owed. A monitor that came back on by itself, such as one
    // plugged in again, has no such answer, and an old one must not turn it off again.
    guard let target = state.suppressed.first(where: { owed in
      guard let controller = owed.controller,
            state.monitors[controller]?.shown == .otherMachine,
            !wantsBack(owed, state: state, environment: environment, at: now)
      else { return false }
      return environment.externals.contains {
        $0.target.displayUUID == owed.displayUUID && !$0.suppressed
      }
    }) else { return }
    state.worker = .init(action: .disable, target: target, startedAt: now)
    effects.append(.runWorker(.disable, target))
  }

  /// The laptop screen is where it should be, or nothing about it is being decided right now.
  static func panelSettled(
    _ state: ControllerState, environment: Environment, at now: Instant
  ) -> Bool {
    guard let wanted = desired(state, at: now) else { return true }
    return wanted == environment.panelState
  }

  /// A monitor is turned off only on its own word, twice, and only while another screen is left.
  static func monitorToSuppress(
    _ state: ControllerState, environment: Environment, at now: Instant
  ) -> PanelTarget? {
    guard state.inputDetectionEnabled, environment.visibilityExpected, !state.recordBlocked,
          environment.visibleDisplays >= 2, isSettled(state, at: now)
    else { return nil }
    return environment.externals.first { candidate in
      // Owed already. The inventory is a reading and lags by one, so this is asked of what is
      // owed rather than of what was last seen.
      guard !state.suppressed.contains(where: {
        $0.displayUUID == candidate.target.displayUUID
      })
      else { return false }
      // Silence recovery must not reuse an expired verdict to turn the monitor off again.
      guard candidate.suppressible, !candidate.suppressed,
            let controller = candidate.target.controller,
            let verdict = state.monitors[controller], verdict.shown == .otherMachine,
            now - verdict.lastAnswered < state.policy.monitorSilence
      else { return false }
      // Left alone for a while after it was last changed, so two rules disagreeing show up as
      // slowness rather than as a screen going on and off.
      guard let changed = verdict.lastChanged else { return true }
      return now - changed >= state.policy.monitorSettleFloor
    }?.target
  }

  /// Asks the monitors what they are showing: once before anything is turned off, and then every
  /// interval for as long as the answer could still change what happens.
  private static func askInputSources(_ state: inout ControllerState, effects: inout [Effect],
                                      at now: Instant) {
    // Asked in either arrangement: a monitor showing another machine is just as invisible when
    // the laptop screen is on, and a monitor this app turned off has to be asked to get it back.
    guard state.inputDetectionEnabled, !state.inputSourcesBusy,
          let environment = state.observation?.environment, environment.visibilityExpected,
          environment.nativeExternalAvailable == .yes || !state.suppressed.isEmpty,
          environment.panelState != .unknown
    else { return }
    // While the screen is off, or while a refusal stands, keep asking so it can be lifted again.
    // Otherwise ask once per settling window, which is what holds the first turn-off back.
    let due = environment.panelState == .disabled || state.inputRefusal
      || !state.suppressed.isEmpty || !state.wantsOff
      ? now >= (state.inputSourcesDueAt ?? now)
      : !inputAsked(state, at: now)
    guard due else { return }
    state.inputSourcesBusy = true
    effects.append(.readInputSources)
  }

  /// The monitors have been asked since this arrangement settled. What they said may be nothing;
  /// what matters is that the question was put after the change. An ask that never comes back
  /// stops holding the decision after `inputSourceDeadline`, which is how a Mac whose monitors
  /// cannot answer at all keeps behaving exactly as it did before.
  static func inputAsked(_ state: ControllerState, at now: Instant) -> Bool {
    guard state.inputDetectionEnabled else { return true }
    guard let since = state.stableSince else { return false }
    if let asked = state.inputSourcesAskedAt, asked >= since {
      return true
    }
    return state.inputSourcesBusy && now - since >= state.policy.inputSourceDeadline
  }

  /// What the laptop screen should be, or nil when nothing should be changed right now: the Mac
  /// is asleep or closed, the panel cannot be identified, or an arrangement is still settling.
  static func desired(_ state: ControllerState, at now: Instant) -> PanelState? {
    if wokeDark(state, at: now) {
      return .enabled
    }
    guard let environment = state.observation?.environment, environment.visibilityExpected
    else { return nil }
    // A panel that cannot be read, while the record says one of ours may be off, is an obligation
    // that cannot be verified. The safe direction is on: turning on a panel that is already on
    // changes nothing, and the worker checks the identity itself before it calls. Without a
    // record nothing is owed, and an unreadable panel is left alone, which is also every Mac
    // that has no built-in screen at all.
    if environment.panelState == .unknown {
      return state.record != nil ? .enabled : nil
    }
    guard environment.panel != nil else { return nil }
    // Restore the experimental feature's monitors before returning to normal panel automation.
    if !state.inputDetectionEnabled, !state.suppressed.isEmpty {
      return .enabled
    }
    // A monitor showing another machine is a reason to refuse, never a reason to act. While the
    // screen is on, one answer is enough to withhold, because withholding changes nothing. While
    // it is off, putting it back is a change, so that waits for the answer to repeat.
    let monitorRefuses = environment.panelState == .disabled
      ? state.inputDemand
      : state.inputRefusal
    guard state.wantsOff, !state.recordBlocked,
          environment.prerequisitesMet, !monitorRefuses else { return .enabled }
    if environment.panelState == .disabled {
      // Never stay off without a guardian that would bring the screen back.
      return state.guardian == .absent ? .enabled : .disabled
    }
    // Nothing is turned off before the monitors have been asked what they are showing.
    guard inputAsked(state, at: now) else { return nil }
    return isSettled(state, at: now) ? .disabled : nil
  }

  /// The Mac woke a while ago and nothing is lit: the laptop screen is off and the monitor it is
  /// off for has not come back. Some monitors stay dark after a wake until they are plugged in
  /// again, and waiting for one to look awake would then leave the person with no screen at all.
  public static func wokeDark(_ state: ControllerState, at now: Instant) -> Bool {
    guard let woke = state.wokeAt, now - woke >= state.policy.wakeGrace,
          let environment = state.observation?.environment, environment.power == .waking,
          environment.panelState == .disabled, environment.lid == .open,
          environment.foregroundSession == .yes
    else { return false }
    return environment.visibleDisplays == 0
  }

  /// Requests the one next step toward the wanted state. Turning off needs the record, then the
  /// guardian, then the worker, each only once the step before it has landed.
  private static func act(_ state: inout ControllerState, effects: inout [Effect],
                          at now: Instant) {
    guard state.worker == nil, !state.recordBusy, now >= (state.retryAt ?? now),
          let environment = state.observation?.environment,
          let desired = desired(state, at: now)
    else { return }
    // An unreadable panel has no live entry, so only the record names what to address. Turning
    // one off is never done from a record: that still needs a panel this reading can see.
    if environment.panelState == .unknown {
      guard desired == .enabled, let target = state.record else { return }
      state.worker = .init(action: .enable, target: target, startedAt: now)
      effects.append(.runWorker(.enable, target))
      return
    }
    guard let panel = environment.panel else { return }
    switch (desired, environment.panelState) {
    case (.disabled, .enabled):
      if state.record != panel {
        state.recordBusy = true
        effects.append(.writeRecord(panel))
      } else if state.guardian == .absent {
        state.guardian = .starting
        state.guardianTargets = state.ownedTargets
        effects.append(.spawnGuardian(state.ownedTargets))
      } else if state.guardian == .ready, state.guardianTargets != state.ownedTargets {
        // A guardian started for a monitor knows nothing about this panel yet, and one that does
        // not know cannot give it back. It is told before the screen goes off, never after.
        state.guardianTargets = state.ownedTargets
        effects.append(.updateGuardian(state.ownedTargets))
      } else if state.guardian == .ready {
        state.worker = .init(action: .disable, target: panel, startedAt: now)
        effects.append(.runWorker(.disable, panel))
      }
    case (.enabled, .disabled):
      state.worker = .init(action: .enable, target: panel, startedAt: now)
      effects.append(.runWorker(.enable, panel))
    case (.enabled, .enabled):
      // The screen is on and staying on, so nothing is owed any more. A monitor that is off is
      // still owed, though, and the guardian is the only thing that would give it back.
      // One reading is not enough to give up the only means of putting the screen back: the same
      // agreement that starts a change ends one. A panel that drops out again after a single
      // reading said it was on would otherwise be left with no record to be recognised by and no
      // guardian to restore it.
      guard isSettled(state, at: now), let onSince = state.panelStateSince,
            now - onSince >= state.policy.stableFor
      else { break }
      if state.guardian != .absent, state.suppressed.isEmpty {
        state.guardian = .absent
        state.guardianTargets = []
        effects.append(.releaseGuardian)
      }
      if state.record != nil {
        state.recordBusy = true
        effects.append(.clearRecord)
      }
    default:
      break
    }
  }

  /// A finished worker is judged only by a reading sampled after it finished. Its exit status
  /// says nothing about the display: a hung call can have worked, and a returned one can have not.
  /// Neither does a reading taken while macOS is still carrying the change out, so a reading that
  /// does not show it yet only counts against the worker once the display has gone quiet.
  private static func judgeFinishedWorker(_ state: inout ControllerState, at now: Instant) {
    guard let worker = state.worker, let finished = worker.finishedAt,
          let sample = state.observation, sample.sampledAt >= finished
    else { return }
    let landed = workerLanded(worker, sample: sample)
    // Only the laptop screen waits for its change to appear. A monitor is judged on the reading
    // that follows and given up on quickly, because the screen must never queue behind one that
    // cannot be reached: an unplugged monitor's ID names nothing and no waiting will change that.
    guard landed || worker.target.kind == .external
      || effectSettled(state, since: finished, at: now)
    else { return }
    state.worker = nil
    if worker.target.kind == .external {
      judgeFinishedMonitorWorker(&state, worker: worker, landed: landed, at: now)
      return
    }
    if landed {
      clearBackoff(&state)
    } else {
      backOff(&state, at: now)
    }
  }

  /// Whether a reading shows what a worker was asked for. A laptop panel that was turned off has
  /// no live entry to read an identity from; a monitor that was turned off leaves the inventory.
  static func workerLanded(_ worker: RunningWorker, sample: Observation) -> Bool {
    guard worker.target.kind == .external else {
      let wanted: PanelState = worker.action == .disable ? .disabled : .enabled
      return sample.environment.panelState == wanted
    }
    let live = sample.environment.externals.contains {
      $0.target.displayUUID == worker.target.displayUUID && !$0.suppressed
    }
    return worker.action == .disable ? !live : live
  }

  /// The display has stopped reporting the reconfiguration a worker caused. Anchored to the
  /// worker rather than to `stableSince`, because our own panel change deliberately does not
  /// restart settling and would leave that anchor stale. A change nothing has reported at all
  /// waits out `effectCap`, which is the conservative direction: a panel that has not come back
  /// yet has not failed, and asking again while it is on its way is how two writers start.
  static func effectSettled(_ state: ControllerState, since finished: Instant,
                            at now: Instant) -> Bool {
    if now - finished >= state.policy.effectCap {
      return true
    }
    guard !state.displayConfiguring, let change = state.lastDisplayChange, change >= finished
    else { return false }
    return now - change >= state.policy.quietFor
  }

  /// A monitor that was turned off leaves the inventory; one that came back is in it again.
  /// The call returning says nothing, the same as everywhere else.
  private static func judgeFinishedMonitorWorker(
    _ state: inout ControllerState, worker: RunningWorker, landed: Bool, at now: Instant
  ) {
    guard !landed else {
      state.monitorAttempts[worker.target.displayUUID] = nil
      state.monitorRetryAt[worker.target.displayUUID] = nil
      if let controller = worker.target.controller {
        var verdict = state.monitors[controller] ?? .init()
        verdict.lastChanged = now
        state.monitors[controller] = verdict
      }
      if worker.action == .enable {
        state.suppressed.removeAll { $0.displayUUID == worker.target.displayUUID }
      }
      return
    }
    // Its own backoff is never the laptop screen's: the screen must not wait behind a monitor.
    let attempts = (state.monitorAttempts[worker.target.displayUUID] ?? 0) + 1
    state.monitorAttempts[worker.target.displayUUID] = attempts
    // Turning one back on is never given up on. A monitor this app turned off stays off for the
    // rest of the login session, unplugged or not, and nothing else will turn it on. Seen on
    // hardware on 2026-11-11: the restore was refused twice because every screen was asleep,
    // the monitor was given up on, and it stayed off the next morning after it was switched back.
    // It waits instead, longer each time, so one that cannot land yet is not asked without pause.
    if worker.action == .enable {
      let delays = state.policy.retryDelays
      let delay = delays.isEmpty ? 0 : delays[min(attempts, delays.count) - 1]
      state.monitorRetryAt[worker.target.displayUUID] = now + delay
      return
    }
    // Turning one off is given up on rather than tried for ever. A monitor left on is where
    // everything starts.
    guard attempts >= state.policy.monitorAttempts else { return }
    state.monitorAttempts[worker.target.displayUUID] = nil
    state.suppressed.removeAll { $0.displayUUID == worker.target.displayUUID }
  }

  private static func backOff(_ state: inout ControllerState, at now: Instant) {
    state.failures += 1
    let delays = state.policy.retryDelays
    let delay = delays.isEmpty ? 0 : delays[min(state.failures, delays.count) - 1]
    state.retryAt = now + delay
  }

  private static func clearBackoff(_ state: inout ControllerState) {
    state.failures = 0
    state.retryAt = nil
  }

  /// A screen can reach what is wanted without a worker landing, such as a hung call that worked
  /// after it was counted as a miss. Nothing is left to try then, so nothing would ever clear the
  /// misses, and the menu would report trouble for as long as the screen stays right.
  private static func clearBackoffOnArrival(_ state: inout ControllerState, at now: Instant) {
    guard state.failures > 0, state.worker == nil,
          let actual = state.observation?.environment.panelState, actual != .unknown,
          desired(state, at: now) == actual
    else { return }
    // A screen that is on still owes its record a clear, and a clear that fails keeps its own
    // backoff rather than being asked again on every reading.
    guard actual == .disabled || state.record == nil else { return }
    clearBackoff(&state)
  }

  private static func schedule(_ state: ControllerState, effects: inout [Effect], at now: Instant) {
    // Read at the moment settling could complete, rather than when a periodic refresh happens to.
    if state.wantsOff, state.worker == nil, let sample = state.observation,
       sample.environment.panelState == .enabled, let check = nextSettleCheck(state),
       check > sample.sampledAt {
      effects.append(.observeAt(check))
    }
    // A worker whose change has not appeared yet is judged on a reading, so one is asked for at
    // the first instant a verdict could be reached rather than at the next periodic refresh.
    if let worker = state.worker, let finished = worker.finishedAt,
       worker.target.kind != .external {
      var check = finished + state.policy.effectCap
      if let change = state.lastDisplayChange, change >= finished {
        check = min(check, change + state.policy.quietFor)
      }
      if check > now {
        effects.append(.observeAt(check))
      }
    }
    // Waking has no reading of its own to wait for, so the end of the grace needs a timer.
    if let woke = state.wokeAt, woke + state.policy.wakeGrace > now {
      effects.append(.wakeAt(woke + state.policy.wakeGrace))
    }
    if let retryAt = state.retryAt, retryAt > now {
      effects.append(.wakeAt(retryAt))
    }
    // A monitor waiting out a missed restore is asked again at the end of the wait.
    if let next = state.suppressed.compactMap({ state.monitorRetryAt[$0.displayUUID] })
      .filter({ $0 > now }).min() {
      effects.append(.wakeAt(next))
    }
    // Asking again is on its own clock, so it needs its own wake rather than the periodic one.
    if !state.inputSourcesBusy, let due = state.inputSourcesDueAt, due > now {
      effects.append(.wakeAt(due))
    }
  }

  /// Two separated readings agree, and the arrangement has stopped changing. When macOS reported
  /// a reconfiguration that explains this arrangement, stopping means a reading taken after
  /// `quietFor` without another report, or `settleCap` if the reports never go quiet. Anything
  /// else, such as a lid or session change, still needs the full `stableFor`.
  static func isSettled(_ state: ControllerState, at now: Instant) -> Bool {
    guard state.matchingSamples >= 2, let since = state.stableSince,
          let sample = state.observation
    else { return false }
    let policy = state.policy
    guard let change = state.lastDisplayChange, change >= since - policy.quietFor else {
      return now - since >= policy.stableFor
    }
    if !state.displayConfiguring, sample.sampledAt >= change + policy.quietFor {
      return true
    }
    return now - since >= policy.settleCap
  }

  /// The first instant a new reading could show the arrangement as settled.
  static func nextSettleCheck(_ state: ControllerState) -> Instant? {
    guard let since = state.stableSince, state.observation != nil else { return nil }
    let policy = state.policy
    let ready: Instant = if let change = state.lastDisplayChange,
                            change >= since - policy.quietFor {
      state.displayConfiguring
        ? since + policy.settleCap
        : min(change + policy.quietFor, since + policy.settleCap)
    } else {
      since + policy.stableFor
    }
    guard state.matchingSamples < 2 else { return ready }
    return max(ready, (state.lastCountedSample ?? since) + policy.sampleSeparation)
  }
}

private extension Controller {
  static func noteSleepOrWake(_ event: Event, in state: inout ControllerState, at now: Instant) {
    // The screens going dark and lighting up again is all a redraw does, so this was one. The
    // stand-in macOS used meanwhile leaves just after, and is not a monitor leaving.
    state.refreshedAt = event == .waking && state.screensAsleep ? now : state.refreshedAt
    // A full sleep is handled once awake, like any other, so it does not count as screens off.
    state.screensAsleep = false
    // No change starts until a fresh reading shows the Mac awake again.
    state.stableSince = nil
    state.matchingSamples = 0
    // A monitor can be switched while the Mac sleeps, so what it said before says nothing now.
    state.forgetInputSources()
    state.monitors.removeAll()
    // Timed from the first signal: a second one must not push the deadline back.
    state.wokeAt = event == .waking ? state.wokeAt ?? now : nil
    // Attempts made while the screens were asleep could not land. Their wait must not keep someone
    // who has just woken the Mac in front of a black screen.
    if event == .waking {
      clearBackoff(&state)
    }
    if var sample = state.observation {
      sample.environment.power = event == .willSleep ? .sleeping : .waking
      state.observation = sample
    }
  }

  /// Remembers a monitor leaving while the laptop screen is off. The screen itself and the
  /// monitors this app turns off leave on purpose.
  static func noteRemoved(_ ids: [UInt32], in state: inout ControllerState, at now: Instant) {
    let ours = Set(state.ownedTargets.map(\.displayID))
      .union([state.worker?.target.displayID].compactMap(\.self))
    // Removals a reading has already seen are in its list, or missing from it.
    let seenAt = state.observation?.sampledAt ?? .min
    state.removedAt = state.removedAt.filter { $0.value > seenAt }
    for id in ids {
      state.removedAt[id] = now
    }
    // Monitors drop out as the screens go dark. Redrawing then would only wake them again.
    if state.screensAsleep {
      return
    }
    // Some monitors drop out when put to sleep. That one is ours too.
    if let refreshed = state.refreshedAt,
       state.lastReceipt - refreshed < state.policy.refreshQuiet {
      return
    }
    guard let environment = state.observation?.environment, environment.panelState == .disabled,
          ids.contains(where: { !ours.contains($0) })
    else { return }
    // A monitor still showing the desktop means macOS never ran out of displays, so there is no
    // stand-in to hand back from. An unreadable list counts as none left.
    let remaining = environment.visibleDisplayIDs.filter {
      state.removedAt[$0] == nil && !ours.contains($0)
    }
    if remaining.isEmpty {
      state.monitorLeft = true
    }
  }

  /// With the screen off, a monitor leaving leaves macOS with no display, so it lays the desktop
  /// on a stand-in until one returns. Handing it back can leave the monitor showing only the
  /// cursor. Putting the displays to sleep and waking them makes it draw the desktop again;
  /// turning the laptop screen on and off does not. Done once the monitor is back and settled,
  /// going by a reading taken since it left: an older one still has it connected, and sleeping the
  /// displays for a monitor that was unplugged locks the Mac.
  static func refreshDisplays(_ state: inout ControllerState, effects: inout [Effect],
                              at now: Instant) {
    guard state.monitorLeft, !state.screensAsleep, state.worker == nil,
          let sample = state.observation,
          // Strictly: a reading from the same millisecond may have started before the removal.
          state.removedAt.values.allSatisfy({ $0 < sample.sampledAt }),
          case let environment = sample.environment, environment.visibilityExpected,
          environment.panelState == .disabled, environment.nativeExternalAvailable == .yes,
          isSettled(state, at: now)
    else { return }
    state.monitorLeft = false
    state.refreshedAt = now
    effects.append(.refreshDisplays)
  }
}

/// Monitors this app turned off, and when each one is owed back.
extension Controller {
  /// The first owed monitor that should come back and is not waiting out a missed attempt.
  static func monitorToRestore(
    _ state: ControllerState, environment: Environment, at now: Instant
  ) -> PanelTarget? {
    state.suppressed.first { target in
      now >= (state.monitorRetryAt[target.displayUUID] ?? now)
        && wantsBack(target, state: state, environment: environment, at: now)
    }
  }

  /// Every reason a monitor should come back. Any one of them is enough: a monitor that is on is
  /// the state everything starts in, and the worst it costs is a desktop nobody is looking at.
  static func wantsBack(
    _ target: PanelTarget, state: ControllerState, environment: Environment, at now: Instant
  ) -> Bool {
    if !state.inputDetectionEnabled {
      return true
    }
    guard let controller = target.controller else { return true }
    let verdict = state.monitors[controller]
    // One answer is enough here. Turning a monitor back on is always safe, and the worst a
    // wrong one costs is a desktop nobody is looking at, which is where everything started.
    if verdict?.shown == .thisMac || verdict?.pending == .thisMac {
      return true
    }
    if environment.power != .awake || environment.foregroundSession != .yes {
      return true
    }
    // Nothing left to look at. One screen left is the point of turning a monitor off, so the
    // net is at zero rather than at one: treating one as danger would undo every suppression
    // the instant it landed, which is what it did on hardware on 2026-09-20.
    if environment.visibleDisplays == 0 {
      return true
    }
    if state.recordBlocked {
      return true
    }
    // A monitor that has answered nothing for a long time cannot be confirmed invisible.
    return now - (verdict?.lastAnswered ?? now) >= state.policy.monitorSilence
  }
}

public extension Controller {
  /// The first reason the laptop screen cannot be off, in the order the controller checks them.
  static func unavailability(_ state: ControllerState, at now: Instant) -> Unavailability? {
    guard let environment = state.observation?.environment else { return .noObservation }
    // A panel that cannot be read while the record says one may be off is not a Mac without a
    // built-in screen. It is one whose screen SoloDisplay is still answering for.
    if environment.panelState == .unknown, state.record != nil {
      return .panelUnreadable
    }
    if environment.panel == nil {
      return .noConfirmedPanel
    }
    if environment.lid != .open {
      return .lidClosed
    }
    if environment.power != .awake {
      return .notAwake
    }
    if environment.foregroundSession != .yes {
      return .sessionNotForeground
    }
    if environment.supportedTopology != .yes {
      return .unsupportedTopology
    }
    if environment.nativeExternalAvailable != .yes {
      return .noNativeExternal
    }
    if environment.panelState == .disabled ? state.inputDemand : state.inputRefusal {
      return .monitorShowsAnotherMachine
    }
    if environment.panelState == .disabled {
      return nil
    }
    // Waiting for the monitors to answer is a moment, like settling, and reads as one.
    return isSettled(state, at: now) && inputAsked(state, at: now) ? nil : .settling
  }

  static func trouble(_ state: ControllerState) -> Trouble? {
    if state.recordBlocked {
      return .recordUnresolved
    }
    if state.recordFailed {
      return .recordNotSaved
    }
    if state.failures >= state.policy.troubleAfter {
      return .stillTrying
    }
    return state.preferencesFailed ? .preferencesNotSaved : nil
  }

  static func presentation(_ state: ControllerState, at now: Instant) -> Presentation {
    let actual = state.observation?.environment.panelState
    let heading = desired(state, at: now)
    // An unreadable panel is one of the states a change is still heading away from, so comparing
    // against what is wanted covers it without naming it.
    let working = state.worker != nil || state.guardian == .starting
      || (heading != nil && heading != actual)
    var shown = Presentation(
      wantsInternalOff: state.wantsOff, panelOff: actual == .disabled, working: working,
      trouble: trouble(state), unavailability: unavailability(state, at: now)
    )
    shown.suppressedMonitors = state.suppressed.count
    return shown
  }
}

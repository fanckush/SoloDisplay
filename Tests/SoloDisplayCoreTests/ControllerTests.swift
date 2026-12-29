import Testing
@testable import SoloDisplayCore

let panel = PanelTarget(displayID: 1, displayUUID: "panel-1", bootID: "boot-1", loginID: 42)

func environment(
  panelState: PanelState = .enabled, external: Fact = .yes,
  power: Power = .awake, lid: Lid = .open
) -> Environment {
  .init(
    panel: panel, panelState: panelState, power: power, lid: lid,
    foregroundSession: .yes, nativeExternalAvailable: external, supportedTopology: .yes
  )
}

struct Rig {
  var state: ControllerState
  var sequence: UInt64 = 0
  /// What the monitors say when asked. The executor always answers, even with nothing, so the rig
  /// answers too: `.unknown` is what every monitor that cannot do DDC gives, and it is the answer
  /// under which the controller must behave exactly as it did before it ever asked.
  var monitorAnswer: Fact = .unknown
  var answersMonitors = true

  init(mode: Mode = .automatic, record: PanelTarget? = nil, inputDetectionEnabled: Bool = true) {
    state = .init(mode: mode, record: record, inputDetectionEnabled: inputDetectionEnabled)
  }

  @discardableResult mutating func send(_ event: Event, at time: Instant) -> [Effect] {
    let transition = Controller.reduce(state, event, at: time)
    state = transition.state
    var effects = transition.effects
    if answersMonitors, effects.contains(.readInputSources) {
      effects += send(.inputSourcesRead(monitorAnswer, sampledAt: time), at: time)
    }
    return effects
  }

  @discardableResult mutating func observe(_ value: Environment = environment(), at time: Instant)
    -> [Effect] {
    sequence += 1
    return send(.observed(.init(sequence: sequence, sampledAt: time, environment: value)), at: time)
  }

  /// Settles on the full interval, then lands the record and the guardian. Returns the effects of
  /// the guardian becoming ready, which is when the disable worker is requested.
  @discardableResult mutating func reachDisable() -> [Effect] {
    observe(at: 0)
    observe(at: 2000)
    send(.recordWritten(panel, succeeded: true), at: 2001)
    return send(.guardianReady, at: 2002)
  }

  /// The laptop screen is off and guarded.
  mutating func off() {
    reachDisable()
    send(.workerFinished(.done), at: 2010)
    observe(environment(panelState: .disabled), at: 2020)
  }

  /// macOS takes monitors out. Both reports arrive before any reading of the new arrangement.
  @discardableResult mutating func lose(_ ids: [UInt32], at time: Instant) -> [Effect] {
    send(.displaysRemoved(ids), at: time)
      + send(.displayReconfigured(inProgress: false), at: time)
  }
}

func workers(_ effects: [Effect], _ action: WriteAction) -> Int {
  effects.count(where: {
    if case .runWorker(action, _) = $0 {
      true
    } else {
      false
    }
  })
}

func startsTurningOff(_ effects: [Effect]) -> Bool {
  effects.contains(.writeRecord(panel))
}

@Test func turningOffWritesTheRecordThenStartsTheGuardianThenRunsAWorker() {
  var rig = Rig()
  #expect(!startsTurningOff(rig.observe(at: 0)))
  let settled = rig.observe(at: 2000)
  #expect(startsTurningOff(settled))
  #expect(workers(settled, .disable) == 0)
  let recorded = rig.send(.recordWritten(panel, succeeded: true), at: 2001)
  #expect(recorded.contains(.spawnGuardian([panel])))
  #expect(workers(recorded, .disable) == 0)
  #expect(workers(rig.send(.guardianReady, at: 2002), .disable) == 1)
}

@Test func nothingIsTurnedOffWithoutTwoSeparatedReadingsAndTheFullInterval() {
  var rig = Rig()
  rig.observe(at: 0)
  #expect(!startsTurningOff(rig.send(.tick, at: 2000)))
  #expect(startsTurningOff(rig.observe(at: 2001)))
}

@Test(arguments: [Fact.no, .unknown, .conflicting])
func anUncertainMonitorNeverStartsATurnOff(_ fact: Fact) {
  var rig = Rig()
  rig.observe(environment(external: fact), at: 0)
  #expect(!startsTurningOff(rig.observe(environment(external: fact), at: 3000)))
  #expect(rig.state.worker == nil)
}

@Test func aFinishedWorkerIsJudgedOnlyByALaterReading() {
  var rig = Rig()
  rig.reachDisable()
  rig.send(.workerFinished(.done), at: 2010)
  // Sampled before the worker finished, so it says nothing about what the worker did.
  rig.sequence += 1
  rig.send(
    .observed(.init(sequence: rig.sequence, sampledAt: 2005, environment: environment())),
    at: 2011
  )
  #expect(rig.state.worker != nil)
  rig.observe(environment(panelState: .disabled), at: 2020)
  #expect(rig.state.worker == nil)
  #expect(rig.state.failures == 0)
}

@Test func aWorkerThatReturnedButChangedNothingIsRetriedAfterABackoff() {
  var rig = Rig()
  rig.reachDisable()
  rig.send(.workerFinished(.done), at: 2010)
  // A change nothing has reported is given the whole cap before it is read as a failure, and a
  // reading is asked for at the moment that verdict could first be reached.
  let early = rig.observe(at: 2020)
  #expect(rig.state.failures == 0)
  #expect(rig.state.worker != nil)
  #expect(early.contains(.observeAt(7010)))
  let unchanged = rig.observe(at: 7010)
  #expect(rig.state.failures == 1)
  #expect(unchanged.contains(.wakeAt(7510)))
  #expect(workers(unchanged, .disable) == 0)
  #expect(workers(rig.observe(at: 7300), .disable) == 0)
  #expect(workers(rig.observe(at: 7510), .disable) == 1)
}

/// The report behind GitHub issue #9: switching back to All Monitors said "Having trouble
/// changing your laptop screen" within seconds, while the restore was on its way. The panel
/// reappears long after the call that asked for it returns, and until it does there is nothing
/// to hold against the worker, least of all another worker.
@Test func aRestoreThatTakesSecondsIsNeitherAFailureNorAskedForTwice() {
  var rig = Rig()
  rig.off()
  #expect(workers(rig.send(.selectMode(.manual), at: 3000), .enable) == 1)
  rig.send(.workerFinished(.done), at: 3100)
  // macOS is still carrying the change out, and the panel is not in the inventory yet.
  for time in stride(from: Instant(3200), to: 7000, by: 400) {
    rig.send(.displayReconfigured(inProgress: true), at: time)
    let waiting = rig.observe(environment(panelState: .disabled), at: time + 10)
    #expect(workers(waiting, .enable) == 0)
  }
  #expect(rig.state.failures == 0)
  let shown = Controller.presentation(rig.state, at: 7000)
  #expect(shown.trouble == nil)
  #expect(shown.working)
  // It arrives, late. The reading that shows it is what settles the matter.
  rig.observe(at: 7010)
  #expect(rig.state.worker == nil)
  #expect(rig.state.failures == 0)
}

/// A panel that cannot be read used to stop the controller dead: nothing was decided and nothing
/// was ever attempted again, so the screen stayed off until the Mac was restarted.
@Test func anUnreadablePanelIsTurnedBackOnWhileTheRecordSaysOneMayBeOff() {
  var rig = Rig(mode: .manual, record: panel)
  let effects = rig.observe(environment(panelState: .unknown), at: 0)
  #expect(workers(effects, .enable) == 1)
  #expect(Controller.presentation(rig.state, at: 0).unavailability == .panelUnreadable)
  #expect(Controller.presentation(rig.state, at: 0).working)
}

@Test func anUnreadablePanelWithNothingOwedIsLeftAlone() {
  var rig = Rig(mode: .manual)
  #expect(workers(rig.observe(environment(panelState: .unknown), at: 0), .enable) == 0)
  #expect(rig.state.worker == nil)
  #expect(Controller.presentation(rig.state, at: 0).unavailability != .panelUnreadable)
}

/// The record and the guardian are the only way back. Dropping them on one reading left a panel
/// that fell out of the inventory again with nothing to recognise it by and nobody to restore it.
@Test func theRecordAndTheGuardianOutliveASingleReadingSayingTheScreenIsOn() {
  var rig = Rig()
  rig.off()
  rig.send(.selectMode(.manual), at: 3000)
  rig.send(.workerFinished(.done), at: 3010)
  let first = rig.observe(at: 3020)
  #expect(!first.contains(.clearRecord))
  #expect(!first.contains(.releaseGuardian))
  #expect(rig.state.record == panel)
  #expect(rig.state.guardian == .ready)
  let held = rig.observe(at: 4000)
  #expect(!held.contains(.clearRecord))
  // Once the screen has stayed on rather than merely been seen on, nothing is owed.
  let settled = rig.observe(at: 5100)
  #expect(settled.contains(.releaseGuardian))
  #expect(settled.contains(.clearRecord))
}

@Test func aHungWorkerThatWorkedIsNotAFailure() {
  var rig = Rig()
  rig.reachDisable()
  rig.send(.workerFinished(.killed), at: 12010)
  rig.observe(environment(panelState: .disabled), at: 12020)
  #expect(rig.state.failures == 0)
  let shown = Controller.presentation(rig.state, at: 12020)
  #expect(shown.panelOff)
  #expect(shown.trouble == nil)
}

@Test func unpluggingWhileOffTurnsTheScreenOnWithoutSettling() {
  var rig = Rig()
  rig.off()
  let effects = rig.observe(environment(panelState: .disabled, external: .no), at: 2100)
  #expect(workers(effects, .enable) == 1)
}

@Test func onceTheScreenIsBackOnNothingIsOwed() {
  var rig = Rig()
  rig.off()
  rig.observe(environment(panelState: .disabled, external: .no), at: 2100)
  rig.send(.workerFinished(.done), at: 2110)
  // Seen on is not the same as kept on, and the record is the only thing an absent panel would
  // be recognised by, so it is not given up on the reading that first shows the screen back.
  #expect(!rig.observe(environment(external: .no), at: 2120).contains(.releaseGuardian))
  #expect(rig.state.record == panel)
  let effects = rig.observe(environment(external: .no), at: 4200)
  #expect(effects.contains(.releaseGuardian))
  #expect(effects.contains(.clearRecord))
  #expect(rig.state.guardian == .absent)
  rig.send(.recordCleared(succeeded: true), at: 4201)
  #expect(rig.state.record == nil)
}

@Test func noChangeStartsAroundSleep() {
  var rig = Rig()
  rig.off()
  rig.send(.willSleep, at: 2100)
  let asleep = rig.observe(
    environment(panelState: .disabled, external: .no, power: .sleeping), at: 2110
  )
  #expect(workers(asleep, .enable) == 0)
  rig.send(.waking, at: 2200)
  let awake = rig.observe(environment(panelState: .disabled, external: .no), at: 2210)
  #expect(workers(awake, .enable) == 1)
}

/// Background wakes let attempts through that cannot land, so the wait they built up says nothing
/// about the screens someone has just woken.
@Test func aWakeForgetsTheMissesFromBeforeIt() {
  var rig = Rig()
  rig.off()
  let alone = environment(panelState: .disabled, external: .no)
  var now: Instant = 2100
  rig.observe(alone, at: now)
  for _ in rig.state.policy.retryDelays {
    rig.send(.workerFinished(.refused), at: now)
    now += rig.state.policy.effectCap
    rig.observe(alone, at: now)
    #expect(rig.state.worker == nil)
    if rig.state.failures < rig.state.policy.retryDelays.count {
      now = rig.state.retryAt ?? now
      rig.observe(alone, at: now)
    }
  }
  #expect(workers(rig.observe(alone, at: now + 1000), .enable) == 0)
  rig.send(.waking, at: now + 2000)
  #expect(workers(rig.observe(alone, at: now + 2010), .enable) == 1)
}

/// A monitor that stays dark after a wake still reads as asleep and present, so nothing would
/// ever put the screen back. The grace gives a slow monitor its chance first.
@Test func aWakeThatLeavesNothingLitPutsTheScreenBack() {
  var rig = Rig()
  rig.off()
  rig.send(.willSleep, at: 2100)
  rig.send(.waking, at: 3000)
  rig.send(.waking, at: 4000)
  let back = 3000 + rig.state.policy.wakeGrace
  let dark = environment(panelState: .disabled, power: .waking)
  #expect(workers(rig.observe(dark, at: back - 1), .enable) == 0)
  #expect(workers(rig.observe(dark, at: back), .enable) == 1)
}

@Test func aMonitorThatComesBackAfterAWakeKeepsTheScreenOff() {
  var rig = Rig()
  rig.off()
  rig.send(.waking, at: 3000)
  rig.observe(environment(panelState: .disabled), at: 3100)
  #expect(rig.state.wokeAt == nil)
  let later = rig.observe(
    environment(panelState: .disabled), at: 3000 + rig.state.policy.wakeGrace
  )
  #expect(workers(later, .enable) == 0)
}

func refreshes(_ effects: [Effect]) -> Int {
  effects.count { $0 == .refreshDisplays }
}

/// With the screen off, macOS lays the desktop on a stand-in while no monitor is there, and
/// handing it back can leave the monitor showing only the cursor. Putting the displays to sleep
/// and waking them makes it draw the desktop again. The laptop screen stays off throughout.
@Test func aMonitorThatLeavesForAMomentGetsItsDisplaysWoken() {
  var rig = Rig()
  rig.off()
  let off = environment(panelState: .disabled)
  // Gone and back before any reading saw it.
  var effects = rig.lose([2], at: 2100) + rig.observe(off, at: 2110)
  #expect(refreshes(effects) == 0)
  let settled = 2100 + rig.state.policy.quietFor
  effects += rig.observe(off, at: settled)
  #expect(refreshes(effects) == 1)
  #expect(workers(effects, .enable) == 0)
  // Once is enough.
  #expect(refreshes(rig.observe(off, at: settled + 500)) == 0)
}

@Test func aMonitorDroppingAsItsDisplaySleepsAsksForNothingMore() {
  var rig = Rig()
  rig.off()
  let off = environment(panelState: .disabled)
  let quiet = rig.state.policy.quietFor
  rig.lose([2], at: 2100)
  #expect(refreshes(rig.observe(off, at: 2100 + quiet)) == 1)
  #expect(refreshes(rig.lose([2], at: 4000) + rig.observe(off, at: 4000 + quiet)) == 0)
  // A monitor leaving later is a new departure.
  let later = 2100 + quiet + rig.state.policy.refreshQuiet
  #expect(refreshes(rig.lose([2], at: later) + rig.observe(off, at: later + quiet)) == 1)
}

@Test func theLastOfTwoMonitorsLeavingIsAMonitorLeaving() {
  var rig = Rig()
  rig.off()
  var both = environment(panelState: .disabled)
  both.visibleDisplayIDs = [2, 3]
  rig.observe(both, at: 2030)
  // Separate reports, with no reading between them.
  #expect(refreshes(rig.lose([2], at: 2100) + rig.lose([3], at: 2200)) == 0)
  #expect(refreshes(rig.observe(both, at: 2200 + rig.state.policy.quietFor)) == 1)
}

@Test func aReadingTakenBeforeARemovalDoesNotForgetIt() {
  var rig = Rig()
  rig.off()
  var both = environment(panelState: .disabled)
  both.visibleDisplayIDs = [2, 3]
  rig.observe(both, at: 2030)
  rig.lose([2], at: 2100)
  // Sampled before the removal, delivered after it.
  rig.sequence += 1
  rig.send(.observed(.init(sequence: rig.sequence, sampledAt: 2050, environment: both)), at: 2150)
  rig.lose([3], at: 2200)
  #expect(refreshes(rig.observe(both, at: 2200 + rig.state.policy.quietFor)) == 1)
}

/// Locking the Mac, or leaving it idle, turns the screens off and the monitors drop out. Redrawing
/// then woke them again two seconds later, and the next screen sleep did the same.
@Test func monitorsDroppingAsTheScreensSleepAskForNoRedraw() {
  var rig = Rig()
  rig.off()
  rig.send(.screensSlept, at: 2100)
  let effects = rig.send(.displaysRemoved([2]), at: 2200)
    + rig.observe(environment(panelState: .disabled), at: 2300)
    + rig.observe(environment(panelState: .disabled), at: 2300 + rig.state.policy.stableFor)
  #expect(refreshes(effects) == 0)
}

/// Seen on hardware on 2026-12-24: macOS put the desktop on a stand-in while the screens slept and
/// took it out on the wake, and the screens went dark again two seconds after someone came back.
@Test func theStandInLeavingAsTheScreensWakeAsksForNoRedraw() {
  var rig = Rig()
  rig.off()
  let off = environment(panelState: .disabled)
  rig.send(.screensSlept, at: 2100)
  rig.lose([2], at: 2110)
  rig.send(.waking, at: 26000)
  let effects = rig.lose([61], at: 26100) + rig.observe(off, at: 26110)
    + rig.observe(off, at: 26100 + rig.state.policy.stableFor)
    + rig.observe(off, at: 26100 + rig.state.policy.settleCap)
  #expect(refreshes(effects) == 0)
  // A monitor leaving later is a departure like any other.
  let later = 26000 + rig.state.policy.refreshQuiet + rig.state.policy.settleCap
  let departed = rig.lose([2], at: later)
    + rig.observe(off, at: later + rig.state.policy.quietFor)
  #expect(refreshes(departed) == 1)
}

@Test func noRedrawWhileTheScreensAreAsleep() {
  var rig = Rig()
  rig.off()
  // The removal is reported before the screens are, while macOS is still rearranging.
  rig.send(.displayReconfigured(inProgress: true), at: 2100)
  #expect(refreshes(rig.send(.displaysRemoved([2]), at: 2100)) == 0)
  rig.send(.screensSlept, at: 2150)
  rig.send(.displayReconfigured(inProgress: false), at: 2200)
  let off = environment(panelState: .disabled)
  #expect(refreshes(rig.observe(off, at: 2200) + rig.observe(off, at: 9000)) == 0)
  rig.send(.waking, at: 10000)
  let woken = rig.observe(off, at: 10010) + rig.observe(off, at: 10010 + rig.state.policy.stableFor)
  #expect(refreshes(woken) == 1)
}

@Test func theScreenItselfLeavingIsNotAMonitorLeaving() {
  var rig = Rig()
  rig.off()
  let effects = rig.lose([panel.displayID], at: 2100)
    + rig.observe(environment(panelState: .disabled), at: 2100 + rig.state.policy.quietFor)
  #expect(refreshes(effects) == 0)
}

@Test func aMonitorLeavingDuringSleepIsHandledOnceAwakeAndSettled() {
  var rig = Rig()
  rig.off()
  rig.send(.willSleep, at: 2100)
  #expect(refreshes(rig.send(.displaysRemoved([2]), at: 2200)) == 0)
  rig.send(.waking, at: 3000)
  let off = environment(panelState: .disabled)
  var effects = rig.observe(off, at: 3010) + rig.observe(off, at: 3600)
  #expect(refreshes(effects) == 0)
  effects += rig.observe(off, at: 3010 + rig.state.policy.stableFor)
  #expect(refreshes(effects) == 1)
  #expect(workers(effects, .enable) == 0)
}

@Test func aClosedLidHoldsEverything() {
  var rig = Rig()
  rig.off()
  let effects = rig.observe(
    environment(panelState: .disabled, external: .no, lid: .closed), at: 2100
  )
  #expect(workers(effects, .enable) == 0)
  #expect(workers(effects, .disable) == 0)
}

@Test func aGuardianThatGoesAwayNeverLeavesTheScreenOffUnguarded() {
  var rig = Rig()
  rig.off()
  let gone = rig.send(.guardianGone, at: 2100)
  #expect(rig.state.guardian == .absent)
  #expect(workers(gone, .enable) == 0)
  #expect(workers(rig.observe(environment(panelState: .disabled), at: 2600), .enable) == 1)
}

@Test func repeatedMissesAreShownButAttemptsContinue() {
  var rig = Rig()
  rig.reachDisable()
  var now: Instant = 2010
  for _ in 0 ..< 3 {
    rig.send(.workerFinished(.failed), at: now)
    // Nothing counts against a worker until its change has had the whole window to appear.
    rig.observe(at: now + rig.state.policy.effectCap)
    now = rig.state.retryAt ?? now
    rig.observe(at: now)
  }
  #expect(rig.state.worker != nil)
  #expect(Controller.presentation(rig.state, at: now).trouble == .stillTrying)
  rig.send(.retry, at: now + 1)
  #expect(Controller.presentation(rig.state, at: now + 1).trouble == nil)
}

@Test func aScreenThatTurnsOffAfterItsMissesWereCountedClearsTheTrouble() {
  var rig = Rig()
  rig.reachDisable()
  var now: Instant = 2010
  for attempt in 1 ... 3 {
    rig.send(.workerFinished(.killed), at: now)
    rig.observe(at: now + rig.state.policy.effectCap)
    now = rig.state.retryAt ?? now
    if attempt < 3 {
      rig.observe(at: now)
    }
  }
  #expect(rig.state.worker == nil)
  #expect(Controller.presentation(rig.state, at: now).trouble == .stillTrying)
  // The last hung call worked after all, so there is nothing left to try.
  let effects = rig.observe(environment(panelState: .disabled), at: now)
  #expect(workers(effects, .disable) == 0)
  #expect(rig.state.failures == 0)
  #expect(Controller.presentation(rig.state, at: now).trouble == nil)
}

@Test func aRecordThatCannotBeClearedKeepsItsBackoff() {
  var rig = Rig()
  rig.off()
  rig.send(.selectMode(.automaticPaused), at: 2100)
  rig.send(.workerFinished(.done), at: 2110)
  rig.observe(at: 2120)
  let cleared = rig.observe(at: 2120 + rig.state.policy.stableFor)
  #expect(cleared.contains(.clearRecord))
  rig.send(.recordCleared(succeeded: false), at: 4200)
  #expect(rig.state.failures == 1)
  #expect(!rig.observe(at: 4201).contains(.clearRecord))
  #expect(rig.state.failures == 1)
}

@Test func aRecordThatCannotBeSavedIsReportedAndRetried() {
  var rig = Rig()
  rig.observe(at: 0)
  rig.observe(at: 2000)
  let failed = rig.send(.recordWritten(panel, succeeded: false), at: 2001)
  #expect(Controller.presentation(rig.state, at: 2001).trouble == .recordNotSaved)
  #expect(failed.contains(.wakeAt(2501)))
  #expect(startsTurningOff(rig.observe(at: 2501)))
  rig.send(.recordWritten(panel, succeeded: true), at: 2502)
  #expect(Controller.presentation(rig.state, at: 2502).trouble == nil)
}

@Test func choosingAllMonitorsTurnsTheScreenBackOn() {
  var rig = Rig()
  rig.off()
  let effects = rig.send(.selectMode(.automaticPaused), at: 2100)
  #expect(effects.contains(.savePreferences(.automaticPaused)))
  #expect(workers(effects, .enable) == 1)
}

@Test func aRecordLeftByAnEarlierRunRestoresRatherThanStaysOff() {
  var rig = Rig(record: panel)
  #expect(workers(rig.observe(environment(panelState: .disabled), at: 0), .enable) == 1)
}

@Test func anUnresolvedRecordKeepsTheScreenOnUntilItIsResolved() {
  var rig = Rig()
  rig.state.recordBlocked = true
  rig.observe(at: 0)
  #expect(!startsTurningOff(rig.observe(at: 3000)))
  #expect(Controller.presentation(rig.state, at: 3000).trouble == .recordUnresolved)
  #expect(rig.send(.retry, at: 3001).contains(.reconcileRecord))
  // Resolving it is itself the moment the settled arrangement can be acted on.
  #expect(startsTurningOff(rig.send(.recordReconciled(nil, blocked: false), at: 3002)))
}

@Test func theGuardianWaitsWhileTheAppIsThereWithAMonitor() {
  var streaks = GuardianPolicy.Streaks()
  #expect(
    GuardianPolicy.decide(environment(panelState: .disabled), appAlive: true, streaks: &streaks)
      == .wait
  )
  #expect(GuardianPolicy.decide(environment(), appAlive: true, streaks: &streaks) == .wait)
  // A panel that cannot be read is the app's to sort out first, for a few readings at least.
  #expect(
    GuardianPolicy.decide(environment(panelState: .unknown), appAlive: true, streaks: &streaks)
      == .wait
  )
}

/// A panel that cannot be read is the state both halves of the safety net used to sit in for
/// ever: the app decided nothing and the guardian waited, so the screen stayed off until the Mac
/// was restarted. Nothing is owed by a guardian that was never given a panel, so this only ever
/// runs where one was.
@Test func theGuardianRestoresAPanelItCanNoLongerRead() {
  var streaks = GuardianPolicy.Streaks()
  let unreadable = environment(panelState: .unknown)
  for _ in 1 ..< GuardianPolicy.unreadableReadings {
    #expect(GuardianPolicy.decide(unreadable, appAlive: true, streaks: &streaks) == .wait)
  }
  #expect(GuardianPolicy.decide(unreadable, appAlive: true, streaks: &streaks) == .restore)
  // A reading it can read again starts the count over.
  #expect(GuardianPolicy.decide(environment(), appAlive: true, streaks: &streaks) == .wait)
  #expect(GuardianPolicy.decide(unreadable, appAlive: true, streaks: &streaks) == .wait)
  // With the app gone there is nobody else who could, so it does not wait at all.
  var alone = GuardianPolicy.Streaks()
  #expect(GuardianPolicy.decide(unreadable, appAlive: false, streaks: &alone) == .restore)
}

/// Issue #9: with its session gone, a guardian asked for a refused restore every second, 457
/// times in a row. It still asks for as long as one is owed, just less and less often.
@Test func theGuardianAsksLessOftenWhileRestoresKeepMissing() {
  let delays = (1 ... 8).map { GuardianPolicy.restoreDelay(afterMisses: $0) }
  #expect(delays == [1, 2, 5, 10, 30, 30, 30, 30])
  #expect(delays == delays.sorted())
  #expect(GuardianPolicy.restoreDelay(afterMisses: 0) == 1)
}

@Test func restoresWaitLongerWhileTheyKeepMissing() {
  var watch = GuardianWatch()
  let started = [100, 100.9, 101, 102.9].map { watch.startRestore(at: $0) }
  #expect(started == [true, false, true, false])
  watch.restored()
  let again = watch.startRestore(at: 102.9)
  #expect(again)
}

/// A notification woke the Mac and it went back to sleep without saying so. The guardian went on
/// trying in the dark, and the wake someone was there for looked like nothing new.
@Test func aWakeLetsTheGuardianRestoreAtOnceEvenIfTheSleepWasNeverAnnounced() {
  var watch = GuardianWatch()
  let alone = environment(panelState: .disabled, external: .no)
  var news = [watch.sleepChanged(asleep: true)]
  #expect(watch.asleep)
  news.append(watch.sleepChanged(asleep: false))
  #expect(!watch.asleep)
  var now = 100.0
  for misses in 1 ... GuardianPolicy.restoreDelays.count {
    let started = watch.startRestore(at: now)
    #expect(started)
    now += GuardianPolicy.restoreDelay(afterMisses: misses)
  }
  _ = GuardianPolicy.decide(alone, appAlive: true, streaks: &watch.streaks)
  let beforeWake = watch.startRestore(at: now - 20)
  #expect(!beforeWake)
  news.append(watch.sleepChanged(asleep: false))
  #expect(news == [true, true, false])
  // Readings from before the wake do not count towards acting after it.
  #expect(GuardianPolicy.decide(alone, appAlive: true, streaks: &watch.streaks) == .wait)
  let afterWake = watch.startRestore(at: now - 20)
  #expect(afterWake)
}

@Test func theGuardianRestoresOnlyOnceDangerHolds() {
  var streaks = GuardianPolicy.Streaks()
  let danger = environment(panelState: .disabled, external: .no)
  #expect(GuardianPolicy.decide(danger, appAlive: true, streaks: &streaks) == .wait)
  // A reading with a monitor in between starts the count again.
  #expect(
    GuardianPolicy.decide(environment(panelState: .disabled), appAlive: true, streaks: &streaks)
      == .wait
  )
  #expect(GuardianPolicy.decide(danger, appAlive: true, streaks: &streaks) == .wait)
  #expect(GuardianPolicy.decide(danger, appAlive: true, streaks: &streaks) == .restore)
}

@Test func theGuardianActsAtOnceWhenTheAppIsGone() {
  var streaks = GuardianPolicy.Streaks()
  #expect(
    GuardianPolicy.decide(
      environment(panelState: .disabled), appAlive: false, streaks: &streaks
    ) == .restore
  )
  #expect(GuardianPolicy.decide(environment(), appAlive: false, streaks: &streaks) == .finish)
}

/// A monitor SoloDisplay turned off is never danger: it is only ever turned off while another
/// screen is left, so nobody is blind. Only the app being gone makes it owed.
@Test func monitorsAreRestoredOnlyOnceTheAppIsGone() {
  let monitor = PanelTarget(
    displayID: 4, displayUUID: "dell", bootID: "boot-1", loginID: 42,
    kind: .external, controller: "dispext0"
  )
  #expect(
    GuardianPolicy.monitorsToRestore([monitor], appAlive: true, discharged: []).isEmpty
  )
  #expect(
    GuardianPolicy.monitorsToRestore([monitor], appAlive: false, discharged: []) == [monitor]
  )
  // Asked for once each: a monitor that is off is not in the display list at all, so there is
  // no evidence left to wait for and nothing to ask twice about.
  #expect(
    GuardianPolicy.monitorsToRestore([monitor], appAlive: false, discharged: [4]).isEmpty
  )
}

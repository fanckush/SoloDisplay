import Foundation
import SoloDisplayCore
import Synchronization

public protocol CoordinatorClock: Sendable {
  /// Monotonic milliseconds. A wall clock must never reach the reducer.
  func now() -> Instant
}

public protocol PlatformObserving: Sendable {
  func read() -> PlatformReading
}

/// Asks each monitor what it is showing, over DDC. These calls block for tens of milliseconds
/// each and can stall, so they never share a lane with display readings and never run in the
/// guardian. It always answers, even with nothing, and never throws.
public protocol InputSourceObserving: Sendable {
  func read() -> [InputSourceEvidence]
  /// Told about every reading, so it knows which endpoint carries which monitor before one of
  /// them stops being visible. It never takes a reading itself.
  func learn(_ reading: PlatformReading)
}

public extension InputSourceObserving {
  func learn(_: PlatformReading) {}
}

public protocol DisplayWriting: Sendable {
  /// Makes one change with session scope and reports how the attempt ended. The outcome never
  /// says what the display did; only a later reading does.
  /// `wokeDark` lets a restore through while every screen is asleep, which is only right when
  /// the Mac woke a while ago and nothing lit up.
  func setEnabled(_ enabled: Bool, target: PanelTarget, wokeDark: Bool) -> WorkerOutcome
}

/// Puts every display to sleep and wakes it again. Blocks until both have been asked for.
public protocol DisplayRefreshing: Sendable {
  func refresh()
}

public protocol OwnershipPersisting: Sendable {
  func prepare(_ record: ProductionRecord) throws
  func clear() throws
  func reconcile(bootID: String?, loginID: UInt32?, displays: [DisplayReading])
    -> JournalReconciliation
}

/// Keeps the set of monitors this run has turned off. Separate from the panel's record, which
/// governs whether anything may be turned off at all.
public protocol SuppressionPersisting: Sendable {
  func save(_ targets: [PanelTarget], session: String) throws
  func clear() throws
  /// What a previous run of this app left turned off, as far as the record knows.
  func suppressedTargets() -> [PanelTarget]
}

public protocol PreferencePersisting: Sendable {
  func save(mode: Mode) throws
}

/// Starts the guardian child and reports on it. Callbacks arrive on the main actor.
@MainActor public protocol GuardianControlling: AnyObject {
  func spawn(
    targets: [PanelTarget], ready: @escaping @MainActor () -> Void,
    gone: @escaping @MainActor () -> Void
  )
  /// Everything owed now, as a whole set, for a guardian that is already running.
  func update(targets: [PanelTarget])
  /// Tells the guardian nothing is owed, so it exits without touching the display.
  func release()
}

/// What the monitors last answered, as it was logged.
private enum LoggedInputs: Equatable {
  case answered([OperationalInputAnswer])
  case timedOut
}

/// Carries one sweep's raw answers from the input lane to the main actor, beside its event.
private final class InputAnswers: Sendable {
  let value = Mutex<[OperationalInputAnswer]?>(nil)
}

/// A serial execution lane for synchronous work. Results always come back, even late.
public protocol SerialLane: Sendable {
  func run(
    _ work: @escaping @Sendable () -> Event,
    completion: @escaping @Sendable @MainActor (Event) -> Void
  )
  func observe(
    _ work: @escaping @Sendable () -> PlatformReading,
    completion: @escaping @Sendable @MainActor (PlatformReading) -> Void
  )
}

@MainActor public protocol CoordinatorScheduler: AnyObject {
  func after(_ seconds: Double, _ fire: @escaping @MainActor () -> Void)
  func startRepeating(_ seconds: Double, _ fire: @escaping @MainActor () -> Void)
  func stopRepeating()
}

/// One background queue per lane, results delivered on the main actor.
public struct DispatchLane: SerialLane {
  private let queue: DispatchQueue
  public init(label: String = "dev.solodisplay.lane") {
    queue = DispatchQueue(label: label, qos: .userInitiated)
  }

  public func run(
    _ work: @escaping @Sendable () -> Event,
    completion: @escaping @Sendable @MainActor (Event) -> Void
  ) {
    queue.async {
      let event = work()
      Task { @MainActor in completion(event) }
    }
  }

  public func observe(
    _ work: @escaping @Sendable () -> PlatformReading,
    completion: @escaping @Sendable @MainActor (PlatformReading) -> Void
  ) {
    queue.async {
      let reading = work()
      Task { @MainActor in completion(reading) }
    }
  }
}

@MainActor
public final class TimerScheduler: CoordinatorScheduler {
  private var repeating: Timer?
  public init() {}
  /// Common mode, so a modal loop such as menu tracking cannot silently stop the controller.
  public func after(_ seconds: Double, _ fire: @escaping @MainActor () -> Void) {
    let timer = Timer(timeInterval: max(seconds, 0), repeats: false) { _ in
      MainActor.assumeIsolated { fire() }
    }
    RunLoop.main.add(timer, forMode: .common)
  }

  public func startRepeating(_ seconds: Double, _ fire: @escaping @MainActor () -> Void) {
    repeating?.invalidate()
    let timer = Timer(timeInterval: seconds, repeats: true) { _ in
      MainActor.assumeIsolated { fire() }
    }
    RunLoop.main.add(timer, forMode: .common)
    repeating = timer
  }

  public func stopRepeating() {
    repeating?.invalidate()
    repeating = nil
  }
}

@MainActor public protocol CoordinatorDelegate: AnyObject {
  func coordinator(_ coordinator: ProductionCoordinator, didUpdate presentation: Presentation)
}

/// Runs the pure controller against the real platform. Decisions happen here, on the main actor,
/// one event at a time. Readings, storage and display workers each run on their own lane, so a
/// slow one of them delays only itself and never blocks a decision.
@MainActor
public final class ProductionCoordinator {
  public private(set) var state: ControllerState
  public var presentation: Presentation {
    Controller.presentation(state, at: clock.now())
  }

  private let clock: any CoordinatorClock
  private let diagnostics: OperationalLogger
  private let observer: any PlatformObserving
  private let writer: any DisplayWriting
  private let ownership: any OwnershipPersisting
  private let preferences: any PreferencePersisting
  private let guardian: (any GuardianControlling)?
  private weak var delegate: (any CoordinatorDelegate)?
  private let lane: any SerialLane
  private let storageLane: any SerialLane
  private let workerLane: any SerialLane
  private let scheduler: any CoordinatorScheduler
  private let session: String

  private var observationSequence: UInt64 = 0
  private var observationInFlight = false
  /// Something asked for a reading while one was under way. That reading was sampled too early
  /// to answer it, so another follows.
  private var observeAgain = false
  private var scheduledObservations: Set<Instant> = []
  /// Instants that already have a wake timer. The controller names its deadlines again on every
  /// event, so without this each tick would add another timer for the same instant.
  private var scheduledWakes: Set<Instant> = []
  private var lifecycle: Power = .unknown
  private var lastDiagnosticEnvironment: OperationalEnvironment?
  private var lastDiagnosticInputs: LoggedInputs?
  /// The newest raw reading, so a record can carry the arrangement it was written against.
  private var lastReading: PlatformReading?
  /// Bumped on every spawn and release, so a late callback from an earlier guardian is ignored.
  private var guardianGeneration: UInt64 = 0
  private let inputSources: (any InputSourceObserving)?
  private let suppression: (any SuppressionPersisting)?
  private let refresher: (any DisplayRefreshing)?
  private let inputLane: any SerialLane
  /// One sweep at a time: a monitor that never answers must not queue more behind it.
  private var inputSweepInFlight = false
  /// A reply from before an opt-in change must never apply to the new choice.
  private var inputConfigurationGeneration: UInt64 = 0
  private var inputDeadlineGeneration: UInt64 = 0

  public init(
    state: ControllerState, clock: any CoordinatorClock, observer: any PlatformObserving,
    writer: any DisplayWriting, ownership: any OwnershipPersisting,
    preferences: any PreferencePersisting, guardian: (any GuardianControlling)?,
    delegate: (any CoordinatorDelegate)?, inputSources: (any InputSourceObserving)? = nil,
    suppression: (any SuppressionPersisting)? = nil,
    refresher: (any DisplayRefreshing)? = nil,
    lane: any SerialLane = DispatchLane(),
    storageLane: any SerialLane = DispatchLane(label: "dev.solodisplay.storage"),
    workerLane: any SerialLane = DispatchLane(label: "dev.solodisplay.worker"),
    inputLane: any SerialLane = DispatchLane(label: "dev.solodisplay.input"),
    scheduler: (any CoordinatorScheduler)? = nil, session: String = UUID().uuidString,
    diagnostics: OperationalLogger = .init(role: .app)
  ) {
    self.state = state
    self.clock = clock
    self.observer = observer
    self.writer = writer
    self.ownership = ownership
    self.preferences = preferences
    self.guardian = guardian
    self.delegate = delegate
    self.inputSources = inputSources
    self.suppression = suppression
    self.refresher = refresher
    self.lane = lane
    self.inputLane = inputLane
    self.storageLane = storageLane
    self.workerLane = workerLane
    self.scheduler = scheduler ?? TimerScheduler()
    self.session = session
    self.diagnostics = diagnostics
  }

  public func start() {
    lifecycle = .awake
    observe()
    // Refresh at least every two seconds, and give retries and settling a regular look.
    scheduler.startRepeating(0.5) { [weak self] in self?.tick() }
  }

  public func stop() {
    scheduler.stopRepeating()
  }

  /// A display callback or workspace notification only ever schedules a reading.
  public func platformDidChange() {
    observe()
  }

  /// What macOS reported about the displays, which always arrives before a reading of the result.
  public func displaysDidChange(_ events: [DisplayChangeEvent], dropped: Int) {
    // A lost report could have been the one that finished a reconfiguration, so assume it did not.
    let inProgress = dropped > 0 || events.last?.beginsConfiguration == true
    let removed = events.filter(\.removesDisplay).map(\.displayID)
    if !removed.isEmpty {
      send(.displaysRemoved(removed))
    }
    send(.displayReconfigured(inProgress: inProgress))
    platformDidChange()
  }

  /// Monitors a previous run left turned off. Only this boot and login can name them: a restart
  /// or a new login has already given them back, and an ID from another one names nothing here.
  public nonisolated static func resolveSuppression(
    _ store: (any SuppressionPersisting)?, reading: PlatformReading?
  ) -> [PanelTarget] {
    guard let store else { return [] }
    let targets = store.suppressedTargets()
    guard let reading, let bootID = reading.bootID, let loginID = reading.loginID else {
      return []
    }
    let mine = targets.filter { $0.bootID == bootID && $0.loginID == loginID }
    if mine.isEmpty, !targets.isEmpty {
      try? store.clear()
    }
    return mine
  }

  /// What a leftover record means at launch. A record that names nothing in this session is
  /// harmless once the built-in panel is visibly on, so it is cleared; otherwise disabling
  /// waits until the person can make the panel identifiable again.
  public nonisolated static func resolveRecord(
    _ store: any OwnershipPersisting, reading: PlatformReading?
  ) -> (target: PanelTarget?, blocked: Bool) {
    guard let reading else { return (nil, true) }
    switch store.reconcile(
      bootID: reading.bootID, loginID: reading.loginID, displays: reading.displays
    ) {
    case .clean:
      return (nil, false)
    case let .unresolved(record):
      return (record.target, false)
    case .priorSession, .retained:
      let panelOn = reading.displays.contains {
        $0.builtIn && $0.online && ($0.active || $0.mirrorSourceID != nil)
      }
      guard panelOn, (try? store.clear()) != nil else { return (nil, true) }
      return (nil, false)
    }
  }

  // MARK: - Events

  public func send(_ event: Event) {
    let now = clock.now()
    recordDiagnostics(for: event)
    switch event {
    case let .setInputDetection(enabled) where enabled != state.inputDetectionEnabled:
      inputConfigurationGeneration &+= 1
      inputDeadlineGeneration &+= 1
    case .willSleep:
      lifecycle = .sleeping
    case .waking:
      lifecycle = .waking
    case let .observed(sample) where sample.environment.power != lifecycle:
      diagnostics.emit(.lifecycleReconciled, session: session, reason: .observationFallback)
      lifecycle = sample.environment.power
    default:
      break
    }
    let transition = Controller.reduce(state, event, at: now)
    state = transition.state
    for effect in transition.effects {
      execute(effect, at: now)
    }
    delegate?.coordinator(self, didUpdate: Controller.presentation(state, at: now))
  }

  private func tick() {
    if let sample = state.observation, clock.now() - sample.sampledAt >= staleness(sample) {
      observe()
    }
    send(.tick)
  }

  /// How old a reading may be before another is taken. A monitor that has just come back is
  /// there before it can be told apart, and becoming identifiable raises no display callback, so
  /// an inconclusive reading is looked at again sooner. It only changes when the answer is
  /// noticed: how long a decision waits is settling and the monitors' own clock, neither of
  /// which counts readings.
  private func staleness(_ sample: Observation) -> Instant {
    sample.environment.nativeExternalAvailable == .unknown ? 500 : 2000
  }

  /// Only a change is logged: the monitors are asked every couple of seconds.
  private func recordDiagnostics(inputs: LoggedInputs) {
    guard inputs != lastDiagnosticInputs else { return }
    lastDiagnosticInputs = inputs
    switch inputs {
    case let .answered(answers):
      diagnostics.emit(.inputSourcesChanged, session: session) { $0.inputs = answers }
    case .timedOut:
      diagnostics.emit(.inputSourcesChanged, session: session, reason: .timedOut)
    }
  }

  private func recordDiagnostics(for event: Event) {
    switch event {
    case let .observed(observation):
      let summary = OperationalEnvironment(observation.environment)
      if summary != lastDiagnosticEnvironment {
        lastDiagnosticEnvironment = summary
        diagnostics.emit(.environmentChanged, session: session) { $0.environment = summary }
      }
    case let .recordWritten(_, succeeded):
      diagnostics.emit(.journalPrepared, session: session, succeeded: succeeded)
    case let .recordCleared(succeeded):
      diagnostics.emit(.journalCleared, session: session, succeeded: succeeded)
    case let .preferencesSaved(succeeded):
      diagnostics.emit(.preferencesSaved, session: session, succeeded: succeeded)
    case .guardianReady:
      diagnostics.emit(.guardianReady, session: session)
    case .guardianGone:
      diagnostics.emit(.guardianGone, session: session)
    case let .workerFinished(outcome):
      let worker = state.worker
      diagnostics.emit(.workerFinished, session: session, succeeded: outcome == .done) {
        $0.workerAction = worker?.action
        $0.workerOutcome = outcome
        $0.elapsedMS = worker.map { max(0, self.clock.now() - $0.startedAt) }
      }
    default:
      break
    }
  }

  // MARK: - Effects

  private func execute(_ effect: Effect, at now: Instant) {
    switch effect {
    case .observe:
      observe()
    case let .observeAt(instant):
      scheduleObservation(at: instant, from: now)
    case .readInputSources:
      readInputSources(at: now)
    case let .recordSuppression(targets):
      diagnostics.emit(.monitorSuppressing, session: session) {
        $0.failures = targets.count
      }
      recordSuppression(targets)
    case let .updateGuardian(targets):
      guardian?.update(targets: targets)
    case let .wakeAt(instant):
      scheduleWake(at: instant, from: now)
    case let .savePreferences(mode):
      let preferences = preferences
      storageLane.run {
        do {
          try preferences.save(mode: mode)
          return .preferencesSaved(succeeded: true)
        } catch { return .preferencesSaved(succeeded: false) }
      } completion: { [weak self] in self?.send($0) }
    case let .writeRecord(target):
      writeRecord(target)
    case .clearRecord:
      let ownership = ownership
      diagnostics.emit(.journalClearing, session: session)
      storageLane.run {
        do {
          try ownership.clear()
          return .recordCleared(succeeded: true)
        } catch { return .recordCleared(succeeded: false) }
      } completion: { [weak self] in self?.send($0) }
    case .reconcileRecord:
      let ownership = ownership
      let reading = lastReading
      storageLane.run {
        let resolved = Self.resolveRecord(ownership, reading: reading)
        return .recordReconciled(resolved.target, blocked: resolved.blocked)
      } completion: { [weak self] in self?.send($0) }
    case let .spawnGuardian(targets):
      spawnGuardian(targets)
    case .releaseGuardian:
      guardianGeneration &+= 1
      diagnostics.emit(.guardianReleased, session: session)
      guardian?.release()
    case let .runWorker(action, target):
      if target.kind == .external {
        diagnostics.emit(
          action == .enable ? .monitorRestoring : .monitorSuppressing, session: session
        ) { $0.workerAction = action }
      }
      let writer = writer
      let wokeDark = action == .enable && Controller.wokeDark(state, at: now)
      diagnostics.emit(.workerStarted, session: session) {
        $0.workerAction = action
        $0.reason = wokeDark ? .wokeDark : nil
      }
      workerLane.run {
        .workerFinished(writer.setEnabled(action == .enable, target: target, wokeDark: wokeDark))
      } completion: { [weak self] in self?.send($0) }
    case .refreshDisplays:
      diagnostics.emit(.displaysRefreshing, session: session, reason: .monitorLeft)
      // The worker lane, so no display change overlaps it.
      let refresher = refresher
      workerLane.run {
        refresher?.refresh()
        return .tick
      } completion: { [weak self] in self?.send($0) }
    }
  }

  private func writeRecord(_ target: PanelTarget) {
    let record = ProductionRecord(
      session: session, operationID: 1, target: target, scope: "session",
      controllerPID: ProcessInfo.processInfo.processIdentifier, helperPID: 0,
      topology: lastReading?.displays ?? []
    )
    let ownership = ownership
    diagnostics.emit(.journalPreparing, session: session)
    storageLane.run {
      do {
        try ownership.prepare(record)
        return .recordWritten(target, succeeded: true)
      } catch {
        return .recordWritten(target, succeeded: false)
      }
    } completion: { [weak self] in self?.send($0) }
  }

  private func spawnGuardian(_ targets: [PanelTarget]) {
    guardianGeneration &+= 1
    let generation = guardianGeneration
    diagnostics.emit(.guardianStarted, session: session)
    guard let guardian else {
      send(.guardianGone)
      return
    }
    guardian.spawn(
      targets: targets,
      ready: { [weak self] in
        guard let self, guardianGeneration == generation else { return }
        send(.guardianReady)
      },
      gone: { [weak self] in
        guard let self, guardianGeneration == generation else { return }
        send(.guardianGone)
      }
    )
  }

  // MARK: - Observation

  private func observe() {
    guard !observationInFlight else {
      observeAgain = true
      return
    }
    observationInFlight = true
    observationSequence += 1
    let sequence = observationSequence
    let observer = observer
    // Sampling time is taken before the read, so evidence is never treated as fresher than it is.
    let sampledAt = clock.now()
    lane.observe {
      observer.read()
    } completion: { [weak self] reading in
      guard let self else { return }
      observationInFlight = false
      lastReading = reading
      // Before anything is judged: a monitor can only be correlated while it is still visible.
      inputSources?.learn(reading)
      // The record, read now rather than at dispatch, is what makes an absent panel readable as
      // SoloDisplay's own suppression.
      let owned = state.record.map { OwnedPanelContext(target: $0, disableReturned: true) }
      let power = Self.reconciledLifecycle(reading, current: lifecycle)
      let environment = ControllerObservation.environment(
        reading, power: power, owned: owned, suppressedExternals: state.suppressed
      )
      send(.observed(.init(sequence: sequence, sampledAt: sampledAt, environment: environment)))
      if observeAgain {
        observeAgain = false
        observe()
      }
    }
  }

  /// Writes the set of monitors this run has turned off, before any of them is turned off. An
  /// empty set is the record going away rather than a record of nothing.
  private func recordSuppression(_ targets: [PanelTarget]) {
    guard let suppression else {
      send(.suppressionRecorded(targets, succeeded: false))
      return
    }
    let session = session
    storageLane.run {
      do {
        if targets.isEmpty {
          try suppression.clear()
        } else {
          try suppression.save(targets, session: session)
        }
        return .suppressionRecorded(targets, succeeded: true)
      } catch {
        return .suppressionRecorded(targets, succeeded: false)
      }
    } completion: { [weak self] in self?.send($0) }
  }

  /// Asks every monitor what it is showing. The answer is one verdict for the whole arrangement,
  /// and nothing at all is a usable answer: it leaves the standing one alone.
  private func readInputSources(at now: Instant) {
    guard state.inputDetectionEnabled else { return }
    guard let inputSources else {
      send(.inputSourcesRead(.unknown, sampledAt: now))
      return
    }
    let configuration = inputConfigurationGeneration
    inputDeadlineGeneration &+= 1
    let deadline = inputDeadlineGeneration
    // Sampling time is taken before the sweep, so an answer is never treated as fresher than it is.
    let sampledAt = clock.now()
    // A sweep that never comes back must not hold the decision open for ever. What it would have
    // said is nothing, which is how a Mac with no DDC at all already behaves.
    scheduler.after(Double(state.policy.inputSourceDeadline) / 1000) { [weak self] in
      guard let self, configuration == inputConfigurationGeneration,
            deadline == inputDeadlineGeneration, state.inputSourcesBusy else { return }
      recordDiagnostics(inputs: .timedOut)
      send(.inputSourcesRead(.unknown, sampledAt: clock.now()))
    }
    // A previous configuration may still have a blocked call. The new request gets its own
    // deadline, but must not start a second exchange on the wire.
    guard !inputSweepInFlight else { return }
    inputSweepInFlight = true
    let answers = InputAnswers()
    inputLane.run {
      let evidence = inputSources.read()
      answers.value.withLock { $0 = OperationalInputAnswer.summary(evidence) }
      return .inputSourcesRead(
        InputSourceClassifier.showingThisMac(evidence),
        monitors: InputSourceClassifier.perMonitor(evidence), sampledAt: sampledAt
      )
    } completion: { [weak self] event in
      guard let self else { return }
      inputSweepInFlight = false
      if let raw = answers.value.withLock({ $0 }) {
        recordDiagnostics(inputs: .answered(raw))
      }
      guard configuration == inputConfigurationGeneration else {
        if state.inputDetectionEnabled, state.inputSourcesBusy {
          readInputSources(at: clock.now())
        }
        return
      }
      send(event)
    }
  }

  /// A wake signal starts the transition and a usable observation completes it. Observation
  /// alone can never reinterpret `willSleep` as a completed wake.
  public nonisolated static func reconciledLifecycle(
    _ reading: PlatformReading, current: Power
  ) -> Power {
    let usable =
      reading.enumerationError == nil && !reading.displays.isEmpty
        && reading.foregroundSession == .yes && reading.displays
        .contains { $0.online && !$0.asleep }
    switch current {
    case .waking: return usable ? .awake : .waking
    case .sleeping: return .sleeping
    case .unknown: return usable ? .awake : .unknown
    case .awake: return .awake
    }
  }

  /// Repeated requests for the same instant share one timer.
  private func scheduleObservation(at instant: Instant, from now: Instant) {
    guard instant > now else {
      observe()
      return
    }
    guard scheduledObservations.insert(instant).inserted else { return }
    scheduler.after(Double(instant - now) / 1000) { [weak self] in
      self?.scheduledObservations.remove(instant)
      self?.observe()
    }
  }

  /// Repeated requests for the same instant share one timer.
  private func scheduleWake(at instant: Instant, from now: Instant) {
    guard scheduledWakes.insert(instant).inserted else { return }
    scheduler.after(Double(max(instant - now, 0)) / 1000) { [weak self] in
      self?.scheduledWakes.remove(instant)
      self?.send(.tick)
    }
  }
}

import CoreGraphics
import SoloDisplayCore
@testable import SoloDisplayPlatform

/// A laptop on a desk with monitors, simulated. The real coordinator and controller run against
/// it, on a clock the test moves. Tests do what a person does and look at what a person sees.
@MainActor
final class Desk {
  /// SoloDisplay putting every display to sleep and waking them, which locks the Mac for anyone
  /// who asks for a password straight away.
  struct Redraw: Equatable {
    var at: Instant
    var monitorsConnected: Int
  }

  /// Some monitors leave the arrangement while they are asleep, and macOS can say so before or
  /// after it says the screens are off.
  enum SleepingMonitors: CaseIterable {
    case stay, leaveBeforeScreensSleep, leaveAfterScreensSleep
  }

  private struct Job {
    var at: Instant
    var order: Int
    var run: @MainActor () -> Void
  }

  private(set) var laptopScreenOn = true
  private(set) var monitors: Set<UInt32> = []
  private(set) var screensAsleep = false
  private(set) var redraws: [Redraw] = []
  var sleepingMonitors = SleepingMonitors.stay

  private var time: Instant = 0
  private var agenda: [Job] = []
  private var scheduled = 0
  private var coordinator: ProductionCoordinator?

  /// Starts with the monitors connected and everything settled.
  init(monitors: Set<UInt32> = []) {
    self.monitors = monitors
    let coordinator = ProductionCoordinator(
      state: .init(mode: .automatic, inputDetectionEnabled: false),
      clock: self, observer: self, writer: self, ownership: self, preferences: self,
      guardian: self, delegate: nil, refresher: self,
      lane: Lane(desk: self), storageLane: Lane(desk: self), workerLane: Lane(desk: self),
      scheduler: self, diagnostics: .init(role: .app, sink: CapturedOperationalEvents())
    )
    self.coordinator = coordinator
    coordinator.start()
    wait(5000)
  }

  // MARK: - What a person does

  func wait(_ milliseconds: Instant) {
    let end = time + milliseconds
    while let next = agenda.indices.min(by: {
      (agenda[$0].at, agenda[$0].order) < (agenda[$1].at, agenda[$1].order)
    }), agenda[next].at <= end {
      let item = agenda.remove(at: next)
      time = max(time, item.at)
      item.run()
    }
    time = end
  }

  func plugIn(_ ids: UInt32...) {
    monitors.formUnion(ids)
    report(ids, .addFlag)
  }

  func unplug(_ ids: UInt32...) {
    monitors.subtract(ids)
    report(ids, .removeFlag)
  }

  /// Gone and back before anything could look.
  func blink(_ id: UInt32) {
    report([id], .removeFlag)
    report([id], .addFlag)
  }

  /// The screens turning off, as they do on a lock or after idling.
  func sleepScreens() {
    guard !screensAsleep else { return }
    screensAsleep = true
    if sleepingMonitors == .leaveBeforeScreensSleep {
      report(Array(monitors), .removeFlag)
    }
    coordinator?.send(.screensSlept)
    coordinator?.platformDidChange()
    if sleepingMonitors == .leaveAfterScreensSleep {
      report(Array(monitors), .removeFlag)
    }
  }

  func wakeScreens() {
    guard screensAsleep else { return }
    screensAsleep = false
    if sleepingMonitors != .stay {
      report(Array(monitors), .addFlag)
    }
    coordinator?.send(.waking)
  }

  // MARK: - What the Mac does

  private func report(_ ids: [UInt32], _ flag: CGDisplayChangeSummaryFlags) {
    for flags in [.beginConfigurationFlag, flag] {
      let events = ids.map {
        DisplayChangeEvent(
          at: time, displayID: $0, flags: flags.rawValue,
          beginsConfiguration: flags == .beginConfigurationFlag
        )
      }
      coordinator?.displaysDidChange(events, dropped: 0)
    }
  }

  private func later(_ delay: Instant, _ run: @escaping @MainActor () -> Void) {
    scheduled += 1
    agenda.append(.init(at: time + max(delay, 0), order: scheduled, run: run))
  }

  private var displays: [DisplayReading] {
    let present = screensAsleep && sleepingMonitors != .stay ? [] : monitors.sorted()
    let real = (laptopScreenOn ? [1] : []).map { display($0, builtIn: true) }
      + present.map { display($0, builtIn: false) }
    // macOS is never without a display: it lays the desktop on a stand-in that is no real output.
    return real.isEmpty ? [display(100, builtIn: false, transport: .unclassified)] : real
  }

  private func display(
    _ id: UInt32, builtIn: Bool, transport: DisplayTransport = .native
  ) -> DisplayReading {
    .init(
      id: id, uuid: "display-\(id)", uuidResolvedID: id, builtIn: builtIn, active: true,
      online: true, asleep: screensAsleep, mirrored: false, mirrorSourceID: nil, width: 1920,
      height: 1080, originX: 0, originY: 0, modeAvailable: true,
      transport: transport.rawValue
    )
  }

  /// Work starts now and its result arrives a little later, so a reading can be out of date by
  /// the time it is delivered.
  private struct Lane: SerialLane {
    static let latency: Instant = 20
    let desk: Desk

    func run(
      _ work: @escaping @Sendable () -> Event,
      completion: @escaping @Sendable @MainActor (Event) -> Void
    ) {
      MainActor.assumeIsolated {
        let event = work()
        desk.later(Self.latency) { completion(event) }
      }
    }

    func observe(
      _ work: @escaping @Sendable () -> PlatformReading,
      completion: @escaping @Sendable @MainActor (PlatformReading) -> Void
    ) {
      MainActor.assumeIsolated {
        let reading = work()
        desk.later(Self.latency) { completion(reading) }
      }
    }
  }
}

extension Desk: CoordinatorClock, PlatformObserving, DisplayWriting, DisplayRefreshing {
  nonisolated func now() -> Instant {
    MainActor.assumeIsolated { time }
  }

  nonisolated func read() -> PlatformReading {
    MainActor.assumeIsolated {
      .init(
        osVersion: "test", monotonicMilliseconds: time, displays: displays, lid: .open,
        bootID: "boot", loginID: 7, foregroundSession: .yes, privateSymbol: "available",
        limitations: []
      )
    }
  }

  nonisolated func setEnabled(_ enabled: Bool, target: PanelTarget, wokeDark: Bool)
    -> WorkerOutcome {
    MainActor.assumeIsolated {
      // The real worker turns nothing on while every screen is asleep.
      guard !enabled || !screensAsleep || wokeDark else { return .refused }
      guard enabled != laptopScreenOn else { return .done }
      laptopScreenOn = enabled
      later(1) { self.report([target.displayID], enabled ? .addFlag : .removeFlag) }
      return .done
    }
  }

  nonisolated func refresh() {
    MainActor.assumeIsolated {
      redraws.append(.init(at: time, monitorsConnected: monitors.count))
      later(200) { self.sleepScreens() }
      later(2000) { self.wakeScreens() }
    }
  }
}

extension Desk: OwnershipPersisting, PreferencePersisting {
  nonisolated func prepare(_: ProductionRecord) throws {}
  nonisolated func clear() throws {}
  nonisolated func save(mode _: Mode) throws {}
  nonisolated func reconcile(bootID _: String?, loginID _: UInt32?, displays _: [DisplayReading])
    -> JournalReconciliation {
    .clean
  }
}

extension Desk: GuardianControlling, CoordinatorScheduler {
  func spawn(
    targets _: [PanelTarget], ready: @escaping @MainActor () -> Void,
    gone _: @escaping @MainActor () -> Void
  ) {
    later(50, ready)
  }

  func update(targets _: [PanelTarget]) {}
  func release() {}

  func after(_ seconds: Double, _ fire: @escaping @MainActor () -> Void) {
    later(Instant((seconds * 1000).rounded()), fire)
  }

  func startRepeating(_ seconds: Double, _ fire: @escaping @MainActor () -> Void) {
    after(seconds) {
      fire()
      self.startRepeating(seconds, fire)
    }
  }

  func stopRepeating() {}
}

import SoloDisplayCore
import Testing

/// What happens on a desk, from the outside: which screens are on, and whether SoloDisplay put the
/// displays to sleep, which locks the Mac. Nothing here knows how the controller decides.
@MainActor
struct DeskTests {
  @Test func pluggingInAMonitorTurnsTheLaptopScreenOff() {
    let desk = Desk()
    #expect(desk.laptopScreenOn)
    desk.plugIn(5)
    desk.wait(5000)
    #expect(!desk.laptopScreenOn)
    #expect(desk.redraws.isEmpty)
  }

  /// The displays were put to sleep here, on a reading that still had the monitor, and the laptop
  /// screen came back locked.
  @Test func unpluggingTheOnlyMonitorBringsTheLaptopScreenBackWithoutLocking() {
    let desk = Desk(monitors: [5])
    #expect(!desk.laptopScreenOn)
    desk.unplug(5)
    desk.wait(500)
    #expect(desk.laptopScreenOn)
    desk.wait(30000)
    #expect(desk.laptopScreenOn)
    #expect(desk.redraws.isEmpty)
  }

  @Test func pluggingTheMonitorBackInLaterTurnsTheLaptopScreenOffWithoutLocking() {
    let desk = Desk(monitors: [5])
    desk.unplug(5)
    desk.wait(30000)
    desk.plugIn(5)
    desk.wait(30000)
    #expect(!desk.laptopScreenOn)
    #expect(desk.redraws.isEmpty)
  }

  @Test func unpluggingOneOfTwoMonitorsChangesNothing() {
    let desk = Desk(monitors: [5, 6])
    desk.unplug(5)
    desk.wait(30000)
    #expect(!desk.laptopScreenOn)
    #expect(desk.redraws.isEmpty)
  }

  @Test func unpluggingTwoMonitorsOneAfterTheOtherDoesNotLock() {
    let desk = Desk(monitors: [5, 6])
    desk.unplug(5)
    desk.unplug(6)
    desk.wait(30000)
    #expect(desk.laptopScreenOn)
    #expect(desk.redraws.isEmpty)
  }

  /// macOS can hand the desktop back to the monitor with only the cursor on it. Putting the
  /// displays to sleep and waking them is the only thing found to bring it back.
  @Test(arguments: Desk.SleepingMonitors.allCases)
  func aMonitorThatBlinksIsRedrawnOnce(asleep: Desk.SleepingMonitors) {
    let desk = Desk(monitors: [5])
    desk.sleepingMonitors = asleep
    desk.blink(5)
    desk.wait(60000)
    #expect(desk.redraws.count == 1)
    #expect(!desk.laptopScreenOn)
    // A later blink is a new one.
    desk.blink(5)
    desk.wait(60000)
    #expect(desk.redraws.count == 2)
  }

  /// Not the monitor that leaves before macOS says the screens are off: nothing tells that apart
  /// from one that blinked, so it is redrawn once after the wake.
  @Test(arguments: [Desk.SleepingMonitors.stay, .leaveAfterScreensSleep])
  func screensTurningOffAndOnAreLeftAlone(asleep: Desk.SleepingMonitors) {
    let desk = Desk(monitors: [5])
    desk.sleepingMonitors = asleep
    desk.sleepScreens()
    desk.wait(60000)
    #expect(desk.redraws.isEmpty)
    desk.wakeScreens()
    desk.wait(60000)
    #expect(!desk.laptopScreenOn)
    #expect(desk.redraws.isEmpty)
  }

  /// With the monitor gone, every attempt to turn the laptop screen on is refused while the
  /// screens are asleep, and each one made the next wait longer. Whoever woke the Mac then sat in
  /// front of a black screen until that wait ran out, and restarted it.
  @Test(arguments: Desk.SleepingMonitors.allCases, [300, 10000, 60000, 300_000] as [Instant])
  func wakingAfterUnpluggingAsleepBringsTheLaptopScreenBack(
    asleep: Desk.SleepingMonitors, goneFor: Instant
  ) {
    let desk = Desk(monitors: [5])
    desk.sleepingMonitors = asleep
    desk.sleepScreens()
    desk.wait(3000)
    desk.unplug(5)
    desk.wait(goneFor)
    #expect(!desk.laptopScreenOn)
    desk.wakeScreens()
    desk.wait(6000)
    #expect(desk.laptopScreenOn)
    #expect(desk.redraws.isEmpty)
  }

  // MARK: - Every order and timing

  enum Move: CaseIterable {
    case firstMonitor, secondMonitor, screens, blink
  }

  /// Three moves, every order, every mix of gaps, from one monitor or two. Whatever happened, the
  /// displays are never put to sleep with no monitor there, and it ends with the right screens on.
  @Test(arguments: [[5], [5, 6]] as [Set<UInt32>], Desk.SleepingMonitors.allCases)
  func noOrderOfEventsLocksAnUnpluggedMac(start: Set<UInt32>, asleep: Desk.SleepingMonitors) {
    let gaps: [Instant] = [0, 300, 3000]
    let steps = Move.allCases.flatMap { move in gaps.map { (move: move, gap: $0) } }
    for first in steps {
      for second in steps {
        for third in Move.allCases {
          let desk = Desk(monitors: start)
          desk.sleepingMonitors = asleep
          for step in [first, second] {
            play(step.move, on: desk)
            desk.wait(step.gap)
          }
          play(third, on: desk)
          desk.wait(1000)
          desk.wakeScreens()
          desk.wait(25000)
          let settled = desk.redraws.count
          desk.wait(15000)

          let story = Comment(rawValue: "\(first), \(second), \(third)")
          #expect(desk.redraws.allSatisfy { $0.monitorsConnected > 0 }, story)
          #expect(desk.redraws.count == settled, "still redrawing: \(story)")
          #expect(desk.laptopScreenOn == desk.monitors.isEmpty, story)
        }
      }
    }
  }

  private func play(_ move: Move, on desk: Desk) {
    switch move {
    case .firstMonitor: toggle(5, on: desk)
    case .secondMonitor: toggle(6, on: desk)
    case .screens:
      if desk.screensAsleep {
        desk.wakeScreens()
      } else {
        desk.sleepScreens()
      }
    case .blink:
      if let monitor = desk.monitors.min() {
        desk.blink(monitor)
      }
    }
  }

  private func toggle(_ monitor: UInt32, on desk: Desk) {
    if desk.monitors.contains(monitor) {
      desk.unplug(monitor)
    } else {
      desk.plugIn(monitor)
    }
  }
}

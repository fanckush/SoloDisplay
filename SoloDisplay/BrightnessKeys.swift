import AppKit
import ApplicationServices
import CoreGraphics
import os
import SoloDisplayPlatform

/// Sends the brightness keys to the external monitor under the pointer. While SoloDisplay has
/// the laptop screen off, a monitor elsewhere is used when the pointer is not over one. When the
/// pointer is over the laptop screen or an Apple display, or no monitor answers over DDC, the
/// keys pass through to macOS, including when the laptop screen mirrors the monitor.
///
/// The event tap needs Accessibility permission. It runs on a thread of its own and decides
/// from `BrightnessRouter` alone whether a key is ours, so a busy main thread never delays a
/// keystroke. Monitor calls run on each display's own queue, so a monitor that stops answering
/// never holds up the keyboard either.
@MainActor
final class BrightnessKeys {
  /// Called when `needsPermission` changes.
  var onChange: (() -> Void)?
  private(set) var needsPermission = false

  private var enabled = false
  private var active = false
  private let router = BrightnessRouter()
  private var tap: BrightnessTap?
  private var permissionTimer: Timer?
  private var screenObserver: NSObjectProtocol?

  private var lanes: [String: BrightnessLane] = [:]
  private var levels: [String: BrightnessLevel] = [:]
  private var lastPress: [String: Date] = [:]
  private var waiting: [String: [BrightnessKey]] = [:]

  /// A level older than this is read again, in case the monitor's own buttons changed it.
  private static let levelLifetime: TimeInterval = 5

  init() {
    screenObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.forgetDisplays() }
    }
  }

  /// Asking for permission is only done when the person turns the setting on.
  func setEnabled(_ value: Bool, askForPermission: Bool) {
    enabled = value
    if value, askForPermission {
      // The value of kAXTrustedCheckOptionPrompt, which Swift 6 will not read as a global.
      _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }
    reconcile()
  }

  /// True while SoloDisplay has the laptop screen off.
  func setActive(_ value: Bool) {
    guard value != active else { return }
    active = value
    router.setActive(value)
    // A new stretch with the screen off starts from what the monitor says.
    levels.removeAll()
  }

  func stop() {
    enabled = false
    reconcile()
    if let screenObserver {
      NotificationCenter.default.removeObserver(screenObserver)
    }
  }

  // MARK: - Tap and permission

  private func reconcile() {
    let trusted = AXIsProcessTrusted()
    setNeedsPermission(enabled && !trusted)
    if enabled, !trusted {
      startPermissionPolling()
    } else {
      stopPermissionPolling()
    }
    if enabled, trusted {
      installTap()
    } else {
      removeTap()
    }
  }

  private func setNeedsPermission(_ value: Bool) {
    guard value != needsPermission else { return }
    needsPermission = value
    onChange?()
  }

  /// macOS does not announce a permission change, so it is checked while it is missing.
  private func startPermissionPolling() {
    guard permissionTimer == nil else { return }
    let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.reconcile() }
    }
    RunLoop.main.add(timer, forMode: .common)
    permissionTimer = timer
  }

  private func stopPermissionPolling() {
    permissionTimer?.invalidate()
    permissionTimer = nil
  }

  private func installTap() {
    guard tap == nil else { return }
    // Keys arrive in order on the tap thread and are handed over in that order.
    tap = BrightnessTap.start(router: router) { [weak self] key, displayID, controller in
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          self?.press(key, controller: controller, displayID: displayID)
        }
      }
    }
  }

  private func removeTap() {
    tap?.stop()
    tap = nil
  }

  // MARK: - Brightness

  /// A connected or disconnected monitor can change display IDs and DDC services, so
  /// everything learned about the old ones is dropped, including their open connections.
  private func forgetDisplays() {
    router.forgetDisplays()
    levels.removeAll()
    lastPress.removeAll()
    waiting.removeAll()
    lanes.removeAll()
    // The lanes are shared, so the connections they hold go with the displays they named.
    DDCLanes.forget()
  }

  private func press(_ key: BrightnessKey, controller: String, displayID: CGDirectDisplayID) {
    let now = Date()
    let fresh = lastPress[controller].map { now.timeIntervalSince($0) < Self.levelLifetime }
    lastPress[controller] = now
    if let level = levels[controller], fresh == true {
      apply(key, to: level, controller: controller, displayID: displayID)
      return
    }
    let pending = waiting[controller] != nil
    waiting[controller, default: []].append(key)
    guard !pending else { return }
    lane(controller).read { [weak self] level in
      Task { @MainActor in
        self?.didRead(level, controller: controller, displayID: displayID)
      }
    }
  }

  private func didRead(_ level: BrightnessLevel?, controller: String,
                       displayID: CGDirectDisplayID) {
    let keys = waiting.removeValue(forKey: controller) ?? []
    guard var level else {
      // This monitor does not answer. Its keys go back to macOS for a while.
      router.markUnanswered(controller)
      return
    }
    levels[controller] = level
    for key in keys {
      level = apply(key, to: level, controller: controller, displayID: displayID)
    }
  }

  @discardableResult
  private func apply(_ key: BrightnessKey, to level: BrightnessLevel, controller: String,
                     displayID: CGDirectDisplayID) -> BrightnessLevel {
    let next = level.stepped(key)
    levels[controller] = next
    if next != level {
      lane(controller).write(next.value)
    }
    BrightnessIndicator.show(
      filled: next.filledSteps, of: BrightnessLevel.steps, on: displayID
    )
    return next
  }

  private func lane(_ controller: String) -> BrightnessLane {
    if let existing = lanes[controller] {
      return existing
    }
    let lane = BrightnessLane(controller: controller)
    lanes[controller] = lane
    return lane
  }
}

/// Decides, on the tap thread, which monitor a brightness key belongs to. Everything it reads
/// is either its own state behind a lock or asked of the window server, never the main thread.
final nonisolated class BrightnessRouter: Sendable {
  private struct State {
    var active = false
    /// Display ID to controller, for externals that can be told apart for certain.
    var controllers: [CGDirectDisplayID: String]?
    /// Bumped when the displays change, so a lookup that raced the change is not kept.
    var generation: UInt64 = 0
    /// Monitors that did not answer, and when. They are tried again after a while, since a
    /// monitor that was just connected may not answer yet.
    var unanswered: [String: Date] = [:]
  }

  private let state = OSAllocatedUnfairLock(initialState: State())
  private static let unansweredLifetime: TimeInterval = 10
  private static let appleVendor: UInt32 = 0x0610

  /// True while SoloDisplay has the laptop screen off.
  func setActive(_ value: Bool) {
    state.withLock { $0.active = value }
  }

  /// A connected or disconnected monitor can change display IDs and DDC services.
  func forgetDisplays() {
    state.withLock {
      $0.controllers = nil
      $0.unanswered.removeAll()
      $0.generation &+= 1
    }
  }

  func markUnanswered(_ controller: String) {
    state.withLock { $0.unanswered[controller] = Date() }
  }

  /// The monitor under the pointer. While the laptop screen is off, else the main display, else
  /// any monitor that answers. With it on, the keys belong to the screen under the pointer only,
  /// and a laptop screen there keeps them, even when it mirrors a monitor.
  func target() -> (CGDirectDisplayID, String)? {
    let now = Date()
    let (active, cached, generation, unanswered) = state.withLock { state in
      state.unanswered = state.unanswered.filter {
        now.timeIntervalSince($0.value) < Self.unansweredLifetime
      }
      return (state.active, state.controllers, state.generation, state.unanswered)
    }
    let controllers = cached ?? discover(generation: generation)
    let known = controllers.filter { unanswered[$0.value] == nil }
    guard !known.isEmpty else { return nil }
    let underPointer = Self.displaysUnderPointer()
    guard active || !underPointer.contains(where: { CGDisplayIsBuiltin($0) != 0 }) else {
      return nil
    }
    if let displayID = underPointer.first(where: { known[$0] != nil }),
       let controller = known[displayID] {
      return (displayID, controller)
    }
    guard active else { return nil }
    let main = CGMainDisplayID()
    if let controller = known[main] {
      return (main, controller)
    }
    return known.min { $0.key < $1.key }.map { ($0.key, $0.value) }
  }

  /// Looks the services up in the I/O registry, which sends nothing to the monitors. Apple
  /// displays take the brightness keys from macOS already.
  private func discover(generation: UInt64) -> [CGDirectDisplayID: String] {
    let found = IOAVServiceDDC.answerableControllers(excludingVendor: Self.appleVendor)
    state.withLock {
      if $0.generation == generation {
        $0.controllers = found
      }
    }
    return found
  }

  /// Every online display showing the pointer's position. A mirror set shares one position,
  /// and whether its followers are reported at a point is not documented, so the whole set
  /// of each display found there is included.
  private static func displaysUnderPointer() -> [CGDirectDisplayID] {
    let location = CGEvent(source: nil)?.location ?? .zero
    var found = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    guard CGGetDisplaysWithPoint(location, UInt32(found.count), &found, &count) == .success
    else { return [] }
    let sets = Set(found.prefix(Int(count)).map(CGDisplayPrimaryDisplay))
    var online = [CGDirectDisplayID](repeating: 0, count: 16)
    guard CGGetOnlineDisplayList(UInt32(online.count), &online, &count) == .success
    else { return [] }
    return online.prefix(Int(count)).filter { sets.contains(CGDisplayPrimaryDisplay($0)) }
  }
}

/// The event tap and the thread whose run loop delivers it. Every keystroke on the Mac passes
/// through the callback before any app sees it, so the callback answers from the router and
/// hands the actual work to the main thread without waiting for it.
final nonisolated class BrightnessTap: @unchecked Sendable {
  typealias Press = @Sendable (BrightnessKey, CGDirectDisplayID, String) -> Void

  private let router: BrightnessRouter
  private let onPress: Press
  private let log = Logger(subsystem: UnifiedOperationalSink.subsystem, category: "brightness")
  /// Set once in `start`, before the thread that reads it exists, and never changed.
  private var port: CFMachPort?

  private init(router: BrightnessRouter, onPress: @escaping Press) {
    self.router = router
    self.onPress = onPress
  }

  static func start(router: BrightnessRouter, onPress: @escaping Press) -> BrightnessTap? {
    let tap = BrightnessTap(router: router, onPress: onPress)
    let systemDefined = CGEventMask(1) << 14 // NX_SYSDEFINED
    let mask = systemDefined
      | CGEventMask(1) << CGEventType.keyDown.rawValue
      | CGEventMask(1) << CGEventType.keyUp.rawValue
    guard let port = CGEvent.tapCreate(
      tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
      eventsOfInterest: mask, callback: brightnessTapCallback,
      userInfo: Unmanaged.passUnretained(tap).toOpaque()
    ), let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
      tap.log.error("event tap could not be created")
      return nil
    }
    tap.port = port
    // The thread holds the tap for as long as its run loop runs. Invalidating the port removes
    // the source, which leaves the run loop empty, so it returns and the thread ends. A source
    // invalidated before the thread adds it is never added, which ends it the same way.
    let thread = Thread {
      CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
      withExtendedLifetime(tap) { CFRunLoopRun() }
    }
    thread.name = "dev.solodisplay.brightness-keys"
    thread.qualityOfService = .userInteractive
    thread.start()
    return tap
  }

  func stop() {
    guard let port else { return }
    CGEvent.tapEnable(tap: port, enable: false)
    CFMachPortInvalidate(port)
  }

  /// True when the event was used and must not reach macOS.
  fileprivate func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
    switch type {
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
      log.error("event tap disabled by the system, type \(type.rawValue, privacy: .public)")
      if let port {
        CGEvent.tapEnable(tap: port, enable: true)
      }
      return false
    case .keyDown, .keyUp:
      let code = event.getIntegerValueField(.keyboardEventKeycode)
      guard let key = BrightnessKey.from(keyCode: code) else { return false }
      return route(key, pressed: type == .keyDown)
    default:
      guard type.rawValue == 14, let decoded = NSEvent(cgEvent: event),
            let key = BrightnessKey.decode(
              subtype: decoded.subtype.rawValue, data1: decoded.data1
            )
      else { return false }
      return route(key.key, pressed: key.pressed)
    }
  }

  private func route(_ key: BrightnessKey, pressed: Bool) -> Bool {
    guard let (displayID, controller) = router.target() else { return false }
    if pressed {
      onPress(key, displayID, controller)
    }
    return true
  }
}

/// Called on the tap's own thread.
private nonisolated func brightnessTapCallback(
  _: CGEventTapProxy, type: CGEventType, event: CGEvent, info: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
  guard let info else { return Unmanaged.passUnretained(event) }
  let tap = Unmanaged<BrightnessTap>.fromOpaque(info).takeUnretainedValue()
  return tap.handle(type, event) ? nil : Unmanaged.passUnretained(event)
}

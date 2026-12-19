import CoreGraphics
import Darwin
import Foundation
import SoloDisplayCore
import SoloDisplayPlatform

/// One display change for the worker role. It names the whole panel identity, so the worker can
/// check that identity itself immediately before it calls into SkyLight.
nonisolated struct DisplayWorkerRequest: Codable, Equatable, Sendable {
  static let currentVersion = 1

  var version = currentVersion
  var parentPID: Int32
  var enabled: Bool
  var target: PanelTarget
  /// Present for a Sharp Text switch, which changes the target's mode rather than turning it
  /// on or off. `enabled` is then ignored.
  var mode: ModeRequest?
  /// The parent saw the Mac wake a while ago with nothing lit since. Only a restore uses it.
  var wokeDark = false

  /// A mode named by what it is rather than by number: numbers belong to one catalog reading,
  /// and the worker takes its own.
  struct ModeRequest: Codable, Equatable, Sendable {
    var width: Int
    var height: Int
    var refreshRate: Int
    /// 2 to sharpen, 1 to put the plain mode back.
    var scale: Int

    var size: ModeSize {
      .init(width: width, height: height)
    }
  }

  func validate(actualParentPID: Int32) throws {
    guard version == Self.currentVersion, parentPID > 1, parentPID == actualParentPID,
          target.displayID != 0, !target.displayUUID.isEmpty, !target.bootID.isEmpty
    else { throw DisplayWorkerError.invalidRequest }
  }
}

nonisolated enum DisplayWorkerError: Int, Error, CustomNSError, Sendable {
  case invalidRequest = 1
  case launchFailed = 3
  case timedOut = 4
  case terminationUnverified = 5
  case workerFailed = 6
  /// The worker's own check found the request no longer applies. Nothing was sent.
  case refused = 7
  /// This monitor has no 2x twin for its current mode. Nothing was sent.
  case unavailable = 8

  static var errorDomain: String {
    "dev.solodisplay.display-worker"
  }

  var errorCode: Int {
    rawValue
  }

  var errorUserInfo: [String: Any] {
    [:]
  }
}

/// What a Sharp Text switch came to.
nonisolated enum ModeOutcome: Equatable, Sendable {
  case done, unavailable, refused, failed
}

/// Runs every display change in its own short-lived worker process. The private call can block,
/// during sleep or a hotplug, so no long-lived SoloDisplay process ever makes it. A worker that
/// does not finish is killed. That says nothing about the display: the next reading decides.
final nonisolated class WorkerDisplayWriter: DisplayWriting, @unchecked Sendable {
  private let executable: URL
  private let timeout: Double

  init(executable: URL, timeout: Double = 10) {
    self.executable = executable
    self.timeout = timeout
  }

  func setEnabled(_ enabled: Bool, target: PanelTarget, wokeDark: Bool) -> WorkerOutcome {
    let request = DisplayWorkerRequest(
      parentPID: getpid(), enabled: enabled, target: target, wokeDark: wokeDark
    )
    switch launch(request) {
    case .status(0): return .done
    case .status(Int32(DisplayWorkerError.refused.rawValue)): return .refused
    case .killed: return .killed
    default: return .failed
    }
  }

  func setMode(_ mode: DisplayWorkerRequest.ModeRequest, target: PanelTarget) -> ModeOutcome {
    let request = DisplayWorkerRequest(
      parentPID: getpid(), enabled: true, target: target, mode: mode
    )
    switch launch(request) {
    case .status(0): return .done
    case .status(Int32(DisplayWorkerError.refused.rawValue)): return .refused
    case .status(Int32(DisplayWorkerError.unavailable.rawValue)): return .unavailable
    default: return .failed
    }
  }

  private enum Exit { case status(Int32), killed, failed }

  private func launch(_ request: DisplayWorkerRequest) -> Exit {
    guard let payload = try? JSONEncoder().encode(request), payload.count <= 16384 else {
      return .failed
    }

    let commands = Pipe()
    let replies = Pipe()
    let child = Process()
    child.executableURL = executable
    child.arguments = [ProductionLaunch.workerArgument]
    child.standardInput = commands
    child.standardOutput = replies
    do {
      try child.run()
    } catch {
      return .failed
    }
    try? commands.fileHandleForReading.close()
    try? replies.fileHandleForWriting.close()
    do {
      try commands.fileHandleForWriting.write(contentsOf: payload)
      try commands.fileHandleForWriting.close()
    } catch {
      terminate(child)
      return .failed
    }

    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    while child.isRunning, ProcessInfo.processInfo.systemUptime < deadline {
      usleep(20000)
    }
    if child.isRunning {
      terminate(child)
      return .killed
    }
    _ = replies.fileHandleForReading.readDataToEndOfFile()
    guard child.terminationReason == .exit else { return .failed }
    return .status(child.terminationStatus)
  }

  /// Kills the child. If the OS cannot reap it at once, it still makes no further decision:
  /// the next reading does.
  private func terminate(_ child: Process) {
    if child.isRunning {
      _ = kill(child.processIdentifier, SIGKILL)
    }
    let deadline = ProcessInfo.processInfo.systemUptime + 2
    while child.isRunning, ProcessInfo.processInfo.systemUptime < deadline {
      usleep(20000)
    }
  }
}

/// The worker role: read one request from the parent's pipe, check it against a fresh reading,
/// make the call with session scope so it outlives this process, and exit.
nonisolated enum DisplayWorker {
  static func run(
    input: FileHandle = .standardInput, output: FileHandle = .standardOutput
  ) -> Int32 {
    let data = input.readData(ofLength: 16385)
    guard !data.isEmpty, data.count <= 16384,
          let request = try? JSONDecoder().decode(DisplayWorkerRequest.self, from: data)
    else { return Int32(DisplayWorkerError.invalidRequest.rawValue) }
    do {
      try request.validate(actualParentPID: getppid())
      if let mode = request.mode {
        try switchMode(mode, target: request.target)
        try? output.write(contentsOf: Data("ok\n".utf8))
        return 0
      }
      try check(request, against: DisplayObserver.read())
      try PrivateDisplayAPI().setEnabled(
        request.enabled, displayID: request.target.displayID, scope: .forSession
      )
      try? output.write(contentsOf: Data("ok\n".utf8))
      return 0
    } catch let error as DisplayWorkerError {
      return Int32(error.rawValue)
    } catch {
      return Int32(DisplayWorkerError.workerFailed.rawValue)
    }
  }

  /// Checked here rather than trusted from the parent, because the parent's view is already
  /// history by the time this process runs.
  static func check(_ request: DisplayWorkerRequest, against reading: PlatformReading) throws {
    if request.enabled {
      // The parent is the live process that turned this panel off, so an absent panel is its
      // own suppression rather than a guess about a display it cannot see.
      guard (try? RecoveryIdentity.authorizeRestore(
        reading, target: request.target, ownedTarget: request.target, wokeDark: request.wokeDark
      )) != nil
      else { throw DisplayWorkerError.refused }
    } else if request.target.kind == .builtIn {
      guard reading.enumerationError == nil, reading.internalTarget == request.target,
            reading.lid == .open, reading.foregroundSession == .yes
      else { throw DisplayWorkerError.refused }
    } else {
      try checkMonitorDisable(request.target, against: reading)
    }
  }

  /// Sharp Text's switch. Everything is decided again from fresh readings, and the private mode
  /// list is only ever read here, in a process that is allowed to fail.
  private static func switchMode(
    _ request: DisplayWorkerRequest.ModeRequest, target: PanelTarget
  ) throws {
    try checkModeTarget(target, sharpening: request.scale == 2, against: DisplayObserver.read())
    let api = PrivateDisplayAPI()
    let id = target.displayID
    guard let current = DisplayModeCatalog.current(id),
          let catalog = api.modes(displayID: id)?.map(DisplayModeCatalog.summary)
    else { throw DisplayWorkerError.refused }
    let publicModes = DisplayModeCatalog.publicModes(id)
    let native = SharpText.native(
      flagged: DisplayModeCatalog.nativeSizes(publicModes), catalog: catalog
    )
    let mode = try resolve(
      request, current: current, native: native, catalog: catalog,
      listed: publicModes.map(DisplayModeCatalog.summary)
    )
    do {
      try api.setMode(mode.number, displayID: id, scope: .forSession)
    } catch {
      throw DisplayWorkerError.workerFailed
    }
    // The call reports nothing, so only a reading says whether it took.
    let deadline = ProcessInfo.processInfo.systemUptime + 3
    while ProcessInfo.processInfo.systemUptime < deadline {
      if let now = DisplayModeCatalog.current(id), now.size == mode.size,
         now.scale == mode.scale {
        return
      }
      usleep(100_000)
    }
    throw DisplayWorkerError.workerFailed
  }

  /// The mode to switch to, or why there is none. Sharpening goes through the same rule the app
  /// used, so a request that has gone stale is refused rather than carried out.
  /// `listed` is the public catalog: a 2x mode macOS lists itself is the person's to choose, so
  /// only hidden ones are ever switched to, and so turning Sharp Text off can find them again.
  static func resolve(
    _ request: DisplayWorkerRequest.ModeRequest, current: DisplayModeSummary,
    native: ModeSize?, catalog: [DisplayModeSummary], listed: [DisplayModeSummary] = []
  ) throws -> DisplayModeSummary {
    guard current.size == request.size, current.refreshRate == request.refreshRate else {
      throw DisplayWorkerError.refused
    }
    if request.scale == 2 {
      guard SharpText.twin(of: request.size, refreshRate: request.refreshRate, in: listed) == nil
      else { throw DisplayWorkerError.refused }
      switch SharpText.verdict(current: current, native: native, catalog: catalog) {
      case let .wouldSwitch(to: twin): return twin
      case .noTwin: throw DisplayWorkerError.unavailable
      default: throw DisplayWorkerError.refused
      }
    }
    // Putting the plain mode back, only from the 2x mode at the same size.
    guard request.scale == 1, current.scale == 2,
          let plain = catalog.first(where: {
            $0.usable && $0.scale == 1 && $0.size == request.size
              && $0.refreshRate == request.refreshRate
          })
    else { throw DisplayWorkerError.refused }
    return plain
  }

  /// Only a monitor that is on, is the one named, and is not part of a mirror. A mode change
  /// keeps every screen lit, so unlike turning one off it needs no other screen to be left.
  /// Hidden modes are only ever tried on the Mac's own outputs. Going back to plain always may.
  static func checkModeTarget(
    _ target: PanelTarget, sharpening: Bool, against reading: PlatformReading
  ) throws {
    guard reading.enumerationError == nil, reading.foregroundSession == .yes,
          let current = reading.displays.first(where: { $0.id == target.displayID }),
          !current.builtIn, current.uuid == target.displayUUID, current.active, current.online,
          !current.asleep, !current.mirrored,
          !sharpening || current.transport == DisplayTransport.native.rawValue,
          !reading.displays.contains(where: { $0.mirrorSourceID == target.displayID })
    else { throw DisplayWorkerError.refused }
  }

  /// A monitor is turned off only while someone can still see something. Both clauses are also
  /// enforced by the controller, and repeated here because this process is the last word before
  /// the call, and its view is the only one taken after the parent decided.
  private static func checkMonitorDisable(
    _ target: PanelTarget, against reading: PlatformReading
  ) throws {
    guard reading.enumerationError == nil, reading.foregroundSession == .yes,
          let current = reading.displays.first(where: { $0.id == target.displayID }),
          !current.builtIn, current.uuid == target.displayUUID,
          current.transport == DisplayTransport.native.rawValue,
          // Never the last screen: something else has to be left that a person could look at.
          // A screen mirroring this one counts, because it survives on its own when the source
          // goes: macOS collapses the mirror rather than blanking the follower.
          reading.displays.contains(where: {
            $0.id != target.displayID && $0.online && !$0.asleep
              && ($0.active || $0.mirrorSourceID != nil)
          }),
          // A monitor that is itself following another screen is left alone.
          current.mirrorSourceID == nil
    else { throw DisplayWorkerError.refused }
  }
}

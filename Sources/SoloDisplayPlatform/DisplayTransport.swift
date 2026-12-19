import CoreGraphics
import Foundation
import IOKit

/// How a display reaches this Mac. Only `native` and `displayLink` authorize turning the internal
/// panel off. `unclassified` is the default and is never treated as a quiet yes.
public enum DisplayTransport: String, Codable, Equatable, Sendable {
  case native, displayLink, virtual, unclassified

  /// A physical monitor on a cable, whoever draws it. Nothing more: DDC and mode changes work on
  /// `native` alone.
  public var isWiredMonitor: Bool {
    self == .native || self == .displayLink
  }
}

/// How confidently a CoreGraphics display was tied to an IOKit display service.
public enum TransportMatch: String, Codable, Equatable, Sendable {
  case none, vendor, vendorModel, vendorModelSerial
}

/// The runtime facts a classification is made from, kept verbatim so a decision can be argued
/// with rather than trusted. Display names and operator attestation are deliberately absent.
public struct TransportEvidence: Codable, Equatable, Sendable {
  public var displayID: UInt32
  public var builtIn: Bool
  public var vendor: UInt32
  public var model: UInt32
  public var serial: UInt32
  public var unit: UInt32
  public var match: TransportMatch
  /// Class names from the display service up through its providers, nearest first.
  public var providerChain: [String]
  /// Registry entry names for the same chain. The SoC display controllers are named `disp*`.
  public var providerNames: [String]
  /// Whether a DisplayLink dock or adapter is on USB right now. Only looked up for an external
  /// display with no display service, and nil otherwise.
  public var displayLinkHardware: Bool?

  public var transport: DisplayTransport {
    DisplayTransportClassifier.classify(self)
  }
}

public enum DisplayTransportClassifier {
  /// Vendor identifier meaning "unknown" in IOGraphics. Software displays commonly report it.
  static let unknownVendor: UInt32 = 0x756E_6B6E
  /// The USB vendor every DisplayLink chip reports, whichever brand is on the dock.
  static let displayLinkUSBVendor = 0x17E9
  /// The service classes that publish display identity. Which one a Mac uses follows its chip,
  /// not its macOS version: `AppleCLCD2` on earlier Apple Silicon, `IOMobileFramebufferShim` on
  /// later ones. Neither descends from the other, so both names have to be recognised.
  static let displayServiceClasses: Set<String> = ["IOMobileFramebufferShim", "AppleCLCD2"]
  /// The nearest shared ancestor of both classes above. Matching it reaches either one, and a
  /// later rename under the same ancestor keeps working.
  static let displayServiceSuperclass = "UnifiedPipeline2"
  /// The SoC display controller a real output hangs off, named `disp0`, `dispext0` and so on.
  static let displayControllerClass = "AppleARMIODevice"
  static let displayControllerPrefix = "disp"

  /// Native means: correlated to a display service that hangs off the SoC display pipeline.
  /// A DisplayLink, wireless, or virtual display is not published through that pipeline, so it
  /// cannot reach this verdict. Nothing here is inferred from a display's name.
  public static func classify(_ evidence: TransportEvidence) -> DisplayTransport {
    if isDisplayLink(evidence) {
      return .displayLink
    }
    guard evidence.match == .vendorModelSerial || evidence.match == .vendorModel
    else { return .unclassified }
    let controllerIndex = evidence.providerChain.firstIndex(of: displayControllerClass)
    if evidence.providerChain.contains(where: displayServiceClasses.contains), let controllerIndex,
       controllerIndex < evidence.providerNames.count,
       evidence.providerNames[controllerIndex].hasPrefix(displayControllerPrefix) {
      return .native
    }
    // A software display usually cannot supply a real vendor. That is a hint, not a verdict.
    if evidence.vendor == unknownVendor || evidence.vendor == 0 {
      return .virtual
    }
    return .unclassified
  }

  /// macOS does not say which software draws a display, so with the hardware there, any screen
  /// without a display service is taken for a DisplayLink monitor. That can let an iPad beside the
  /// dock through, which is still a screen to look at. The stand-in macOS lays the desktop on when
  /// it has no display is not, and the dock can outlive its monitors, so that one is kept out by
  /// the vendor it reports. A vendor of zero is only a monitor whose identity was not passed on.
  private static func isDisplayLink(_ evidence: TransportEvidence) -> Bool {
    evidence.displayLinkHardware == true && !evidence.builtIn && evidence.match == .none
      && evidence.vendor != unknownVendor && evidence.vendor != UInt32.max
  }

  /// Correlates CoreGraphics displays to IOKit display services and records what it found.
  public static func evidence(for displays: [(id: UInt32, builtIn: Bool)]) -> [TransportEvidence] {
    let services = displayServices()
    let identities = displays.map { display in
      Identity(vendor: CGDisplayVendorNumber(display.id), model: CGDisplayModelNumber(display.id),
               serial: CGDisplaySerialNumber(display.id))
    }
    let found = links(
      displays: zip(identities, displays).map { ($0, $1.builtIn) },
      services: services.map { .init(vendor: $0.vendor, model: $0.model, serial: $0.serial) }
    )
    let unlinked = displays.indices.filter { found[$0] == nil && !displays[$0].builtIn }
    let displayLinkHardware = unlinked
      .isEmpty ? nil : usbDevicePresent(vendor: displayLinkUSBVendor)
    return displays.indices.map { index in
      let display = displays[index]
      let identity = identities[index]
      let service = found[index].map { services[$0.service] }
      return .init(
        displayID: display.id, builtIn: display.builtIn, vendor: identity.vendor,
        model: identity.model, serial: identity.serial, unit: CGDisplayUnitNumber(display.id),
        match: found[index]?.match ?? .none,
        providerChain: service?.providerChain ?? [],
        providerNames: service?.providerNames ?? [],
        displayLinkHardware: unlinked.contains(index) ? displayLinkHardware : nil
      )
    }
  }

  /// Read from the I/O registry, which sends nothing to the device.
  static func usbDevicePresent(vendor: Int) -> Bool {
    let matching = [
      kIOProviderClassKey: "IOUSBHostDevice", kIOPropertyMatchKey: ["idVendor": vendor]
    ] as [String: Any]
    let service = IOServiceGetMatchingService(kIOMainPortDefault, matching as CFDictionary)
    guard service != 0 else { return false }
    IOObjectRelease(service)
    return true
  }

  struct Identity: Equatable {
    var vendor: UInt32
    var model: UInt32
    var serial: UInt32
  }

  /// Which service each display is on, by display index. An exact identity wins. Failing that, an
  /// external display and a service that agree on vendor and model, and are the only ones left
  /// that do, belong together: a monitor whose EDID has no serial, or that macOS could not read
  /// at all and reports as zeros on both sides. A virtual display has no service, so next to such
  /// a monitor it makes the pairing ambiguous and neither is linked.
  static func links(
    displays: [(identity: Identity, builtIn: Bool)], services: [Identity]
  ) -> [Int: (service: Int, match: TransportMatch)] {
    var found: [Int: (service: Int, match: TransportMatch)] = [:]
    for (index, display) in displays.enumerated() {
      if let service = uniqueService(
        for: display.identity, displays: displays.map(\.identity), services: services
      ) {
        found[index] = (service, .vendorModelSerial)
      }
    }
    let claimed = Set(found.values.map(\.service))
    let leftover = displays.indices.filter { found[$0] == nil && !displays[$0].builtIn }
    for index in leftover {
      let identity = displays[index].identity
      let sameKind = leftover.filter { sameProduct(displays[$0].identity, identity) }
      let candidates = services.indices.filter {
        !claimed.contains($0) && sameProduct(services[$0], identity)
      }
      guard sameKind.count == 1, candidates.count == 1,
            !contradicts(identity.serial, services[candidates[0]].serial)
      else { continue }
      found[index] = (candidates[0], .vendorModel)
    }
    return found
  }

  /// Ambiguous correlation is not evidence. Never let multiple CG displays borrow one
  /// physical service.
  static func uniqueService(for identity: Identity, displays: [Identity],
                            services: [Identity]) -> Int? {
    guard identity.vendor != 0, identity.vendor != unknownVendor, identity.serial != 0,
          displays.filter({ $0 == identity }).count == 1 else { return nil }
    let matches = services.indices.filter { services[$0] == identity }
    return matches.count == 1 ? matches[0] : nil
  }

  private static func sameProduct(_ lhs: Identity, _ rhs: Identity) -> Bool {
    lhs.vendor == rhs.vendor && lhs.model == rhs.model
  }

  /// Two serials that were both read and differ name two different monitors.
  private static func contradicts(_ lhs: UInt32, _ rhs: UInt32) -> Bool {
    lhs != 0 && rhs != 0 && lhs != rhs
  }

  private struct Service {
    var vendor: UInt32
    var model: UInt32
    var serial: UInt32
    var providerChain: [String]
    var providerNames: [String]
  }

  private static func displayServices() -> [Service] {
    var iterator: io_iterator_t = 0
    guard
      IOServiceGetMatchingServices(
        kIOMainPortDefault, IOServiceMatching(displayServiceSuperclass), &iterator
      ) == KERN_SUCCESS
    else { return [] }
    defer { IOObjectRelease(iterator) }
    var found: [Service] = []
    while case let service = IOIteratorNext(iterator), service != 0 {
      defer { IOObjectRelease(service) }
      guard
        let attributes = IORegistryEntryCreateCFProperty(
          service, "DisplayAttributes" as CFString, nil, 0
        )?.takeRetainedValue()
        as? [String: Any],
        let product = attributes["ProductAttributes"] as? [String: Any]
      else { continue }
      let chain = ancestry(service)
      found.append(
        .init(
          vendor: number(product, "LegacyManufacturerID"), model: number(product, "ProductID"),
          serial: number(product, "SerialNumber"), providerChain: chain.classes,
          providerNames: chain.names
        )
      )
    }
    return found
  }

  private static func number(_ info: [String: Any], _ key: String) -> UInt32 {
    guard let value = info[key] as? NSNumber else { return 0 }
    let wide = value.uint64Value
    // A panel identifier wider than the CoreGraphics field cannot correlate; do not truncate it.
    return wide <= UInt64(UInt32.max) ? UInt32(wide) : 0
  }

  private static func ancestry(_ service: io_service_t, depth: Int = 10)
    -> (classes: [String], names: [String]) {
    var classes: [String] = []
    var names: [String] = []
    var current = service
    IOObjectRetain(current)
    defer { IOObjectRelease(current) }
    for _ in 0 ..< depth {
      classes.append(entryText { IOObjectGetClass(current, $0) })
      names.append(entryText { IORegistryEntryGetName(current, $0) })
      var parent: io_registry_entry_t = 0
      guard IORegistryEntryGetParentEntry(current, "IOService", &parent) == KERN_SUCCESS,
            parent != 0
      else { return (classes, names) }
      IOObjectRelease(current)
      current = parent
    }
    return (classes, names)
  }

  private static func entryText(_ read: (UnsafeMutablePointer<CChar>) -> kern_return_t) -> String {
    var buffer = [CChar](repeating: 0, count: 128)
    guard read(&buffer) == KERN_SUCCESS else { return "" }
    return String(
      bytes: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
      encoding: .utf8
    ) ?? ""
  }
}

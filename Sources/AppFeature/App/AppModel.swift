import Foundation
import Observation
import PrinterKit

public enum AppSection: String, CaseIterable, Identifiable, Hashable, Sendable {
  case overview, scan, print, jobs, device
  public var id: String { rawValue }

  var title: String {
    switch self {
    case .overview: "Přehled"
    case .scan: "Skenování"
    case .print: "Tisk"
    case .jobs: "Fronta úloh"
    case .device: "Tiskárna"
    }
  }

  var systemImage: String {
    switch self {
    case .overview: "square.grid.2x2"
    case .scan: "doc.viewfinder"
    case .print: "printer"
    case .jobs: "list.bullet.rectangle"
    case .device: "gearshape"
    }
  }
}

/// Composition root for the UI: owns the device session and one model per feature.
@MainActor
@Observable
public final class AppModel {
  public var section: AppSection = .overview
  public var showLog = false

  public let session: DeviceSession
  public let scan: ScanModel
  public let print: PrintModel
  public let jobs: JobsModel
  public let discovery: Discovery
  public let log: LogStore
  private let preferences: Preferences

  public init(factory: ServiceFactory, preferences: Preferences, log: LogStore) {
    self.log = log
    self.preferences = preferences
    session = DeviceSession(factory: factory, preferences: preferences, log: log)
    scan = ScanModel(session: session, preferences: preferences)
    print = PrintModel(session: session, preferences: preferences)
    jobs = JobsModel(session: session)
    discovery = Discovery()
  }

  /// The real app.
  public static func live() -> AppModel {
    AppModel(factory: .live, preferences: Preferences(), log: LogStore())
  }

  /// Sample device and data for previews and screenshots.
  public static func preview() -> AppModel {
    let preferences = Preferences.ephemeral()
    preferences.device = SampleDevice.address
    let model = AppModel(factory: SampleDevice.factory, preferences: preferences, log: LogStore(writeToDisk: false))
    model.scan.loadSample()
    model.print.loadSample()
    return model
  }

  /// Starts discovery and keeps the device state fresh. Call from a `.task` on the root view.
  public func run() async {
    discovery.start()
    await session.monitor()
  }

  /// Uses the first discovered device when none is configured yet, and follows the connected one
  /// to its new address when the saved one stops answering (the router gave it a different IP).
  public func followDiscovery() {
    let devices = discovery.devices
    if session.address.isEmpty {
      if let first = devices.first { session.connect(to: first.address) }
    } else if let current = devices.first(where: { $0.address.host == session.address.host }) {
      if preferences.knownDevice != current { preferences.knownDevice = current }
    } else if session.connection != .online, let known = preferences.knownDevice,
      known.address.host == session.address.host,  // not when the user typed another address since
      let moved = devices.first(where: { $0.name == known.name })
    {
      log.append("\(known.name): \(known.address.host) → \(moved.address.host)")
      session.connect(to: moved.address)
    }
  }
}

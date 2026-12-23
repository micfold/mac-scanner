import Foundation
import PrinterKit

/// What the app needs from a printer. Live: IPP (+ CUPS fallback). Preview: canned data.
public protocol PrinterService: Sendable {
  func info() async throws -> PrinterInfo
  func jobs() async throws -> [PrintJob]
  /// Prints a PDF. Returns a human-readable job reference.
  func print(
    _ pdf: Data, jobName: String, ticket: PrintTicket, capabilities: PrintCapabilities?
  ) async throws
    -> String
  func cancel(job: Int) async throws
  func identify() async throws
}

/// What the app needs from a scanner. Live: eSCL. Preview: generated pages.
public protocol ScannerService: Sendable {
  func capabilities() async throws -> ScannerCapabilities
  func status() async throws -> ScannerStatus
  func scan(_ settings: ScanSettings, capabilities: ScannerCapabilities?) -> AsyncThrowingStream<Data, any Error>
}

public struct DeviceServices: Sendable {
  public var printer: any PrinterService
  public var scanner: any ScannerService

  public init(printer: any PrinterService, scanner: any ScannerService) {
    self.printer = printer
    self.scanner = scanner
  }
}

/// Builds the services for a device. Swapped for previews, snapshots and tests.
public struct ServiceFactory: Sendable {
  public var make: @Sendable (_ device: DeviceAddress, _ cupsQueue: String?, _ log: LogSink?) -> DeviceServices

  public init(make: @escaping @Sendable (DeviceAddress, String?, LogSink?) -> DeviceServices) {
    self.make = make
  }

  public static let live = ServiceFactory { device, queue, log in
    let base = URLSessionTransport()
    let transport: any HTTPTransport = log.map { LoggingTransport(base, log: $0) } ?? base
    return DeviceServices(
      printer: LivePrinter(
        client: IPPClient(printerURI: device.printerURI, transport: transport), cupsQueue: queue,
        macQueue: queue.flatMap { URL(string: "ipp://localhost:631/printers/\($0)") }
          .map { IPPClient(printerURI: $0, transport: transport, userName: NSUserName()) }),
      scanner: ESCLClient(endpoint: device.scannerEndpoint, transport: transport, log: log))
  }
}

extension ESCLClient: ScannerService {}

public enum PrintServiceError: Error, Equatable {
  /// The printer does not accept PDF over IPP and no macOS print queue was chosen.
  case needsSystemQueue
  case systemPrintFailed(String)
}

/// IPP printing; falls back to the macOS print queue (CUPS) when the printer cannot take PDF.
struct LivePrinter: PrinterService {
  let client: IPPClient
  let cupsQueue: String?
  /// The Mac's own queue for `cupsQueue` (CUPS speaks IPP too). Documents printed through it wait
  /// there and reach the printer one at a time, so the printer alone never shows the whole batch.
  var macQueue: IPPClient?

  func info() async throws -> PrinterInfo { try await client.printerInfo() }

  func jobs() async throws -> [PrintJob] {
    let onPrinter = try await client.jobs()
    guard let macQueue, let onMac = try? await macQueue.jobs() else { return onPrinter }
    return Self.merge(printerJobs: onPrinter, macJobs: onMac)
  }

  func cancel(job: Int) async throws {
    if job < 0, let macQueue { try await macQueue.cancelJob(-job) } else { try await client.cancelJob(job) }
  }

  /// The printer's jobs plus those still waiting on the Mac. The waiting ones get negative ids, so
  /// they cannot collide with the printer's own numbering and `cancel` knows where to send them.
  /// The document the Mac is handing over right now is left out once the printer lists it too.
  static func merge(printerJobs: [PrintJob], macJobs: [PrintJob]) -> [PrintJob] {
    let printing = Set(printerJobs.filter(\.state.isActive).map(\.name))
    let waiting = macJobs.filter { $0.state.isActive && !($0.state == .processing && printing.contains($0.name)) }
      .sorted { $0.id < $1.id }
      .map { job in
        var job = job
        job.id = -job.id
        return job
      }
    return printerJobs + waiting
  }
  func identify() async throws { try await client.identify() }

  func print(
    _ pdf: Data, jobName: String, ticket: PrintTicket, capabilities: PrintCapabilities?
  ) async throws
    -> String
  {
    if capabilities?.acceptsPDF ?? true {
      let id = try await client.print(
        pdf, format: "application/pdf", jobName: jobName, ticket: ticket, capabilities: capabilities)
      return "#\(id)"
    }
    guard let cupsQueue else { throw PrintServiceError.needsSystemQueue }
    // An orientation the user picked is passed on as it is; left on automatic, the pages are turned here.
    let upright = ticket.orientation == nil ? PrintComposer.portraitPages(pdf) : pdf
    return try await SystemPrintQueue.print(upright, jobName: jobName, queue: cupsQueue, ticket: ticket)
  }
}

/// The macOS print system (CUPS) via `lp` / `lpstat`.
public enum SystemPrintQueue {
  public static func destinations() async -> [String] {
    guard let output = try? await run("/usr/bin/lpstat", ["-e"]) else { return [] }
    return output.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
  }

  /// The macOS queue that drives the printer at `host` (or called `model`), if the Mac has one.
  public static func queue(host: String, model: String?) async -> String? {
    guard let output = try? await run("/usr/bin/lpstat", ["-v"]) else { return nil }
    return queue(in: output, host: host, model: model)
  }

  /// Parses `lpstat -v`: "device for Canon_MF750C: dnssd://Canon%20MF750C._ipps._tcp.local./?uuid=…".
  /// The wording before the name is localised, so only "<name>: <uri>" is relied on.
  static func queue(in lpstat: String, host: String, model: String?) -> String? {
    for line in lpstat.split(whereSeparator: \.isNewline) {
      guard let colon = line.range(of: ": "), let name = line[..<colon.lowerBound].split(separator: " ").last
      else { continue }
      let uri = String(line[colon.upperBound...])
      let readable = uri.removingPercentEncoding ?? uri
      if URL(string: uri)?.host == host { return String(name) }
      if let model, !model.isEmpty, readable.contains(model) { return String(name) }
    }
    return nil
  }

  static func print(_ pdf: Data, jobName: String, queue: String, ticket: PrintTicket) async throws -> String {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
    try pdf.write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let output = try await run("/usr/bin/lp", ["-d", queue, "-t", jobName] + ticket.lpOptions + [file.path])
    // "request id is Canon_MF750C-12 (1 file(s))"
    return output.split(separator: " ").dropFirst(3).first.map(String.init) ?? queue
  }

  private static func run(_ executable: String, _ arguments: [String]) async throws -> String {
    try await Task.detached {
      let process = Process()
      let pipe = Pipe()
      process.executableURL = URL(fileURLWithPath: executable)
      process.arguments = arguments
      process.standardOutput = pipe
      process.standardError = pipe
      try process.run()
      let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
      process.waitUntilExit()
      guard process.terminationStatus == 0 else { throw PrintServiceError.systemPrintFailed(output) }
      return output
    }.value
  }
}

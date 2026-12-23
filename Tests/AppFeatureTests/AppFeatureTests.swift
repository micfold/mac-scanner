import CoreGraphics
import Foundation
import PrinterKit
import Testing
import UniformTypeIdentifiers

@testable import AppFeature

@MainActor
@Suite("Features with the sample device")
struct AppFeatureTests {
  @Test func sessionLoadsPrinterAndScanner() async {
    let model = AppModel.preview()
    await model.session.refresh()
    #expect(model.session.connection == .online)
    #expect(model.session.printer?.supplies.count == 4)
    #expect(model.session.scannerCapabilities?.hasDuplex == true)
  }

  @Test func sessionFollowsPrinterToItsNewAddress() {
    let model = AppModel(factory: SampleDevice.factory, preferences: .ephemeral(), log: LogStore(writeToDisk: false))
    let name = "Canon MF750C II Series"
    model.session.connect(to: DeviceAddress(host: "10.0.0.5"))
    model.discovery.setAdvertised([name], type: "_ipp._tcp")
    model.discovery.record(name: name, host: "10.0.0.5", type: "_ipp._tcp", path: nil, port: 631)
    model.followDiscovery()

    // The printer comes back on another IP: the stale entry goes, the session follows.
    model.discovery.record(name: name, host: "10.0.0.9", type: "_ipp._tcp", path: nil, port: 631)
    #expect(model.discovery.devices.map(\.address.host) == ["10.0.0.9"])
    model.followDiscovery()
    #expect(model.session.address.host == "10.0.0.9")

    // An address the user typed since is theirs: discovery does not pull the session away from it.
    model.session.connect(to: DeviceAddress(host: "10.0.0.77"))
    model.followDiscovery()
    #expect(model.session.address.host == "10.0.0.77")

    // A printer that stops advertising leaves the list.
    model.discovery.setAdvertised([], type: "_ipp._tcp")
    #expect(model.discovery.devices.isEmpty)
  }

  @Test func findsTheMacQueueOfThePrinter() {
    let lpstat = """
      device for Office_Laser: ipp://10.0.0.20/ipp/print
      zařízení pro Canon_MF750C_II_Series: dnssd://Canon%20MF750C%20II%20Series._ipps._tcp.local./?uuid=6d4f
      """
    let model = "Canon MF750C II Series"
    #expect(SystemPrintQueue.queue(in: lpstat, host: "10.0.0.9", model: model) == "Canon_MF750C_II_Series")
    #expect(SystemPrintQueue.queue(in: lpstat, host: "10.0.0.20", model: nil) == "Office_Laser")
    #expect(SystemPrintQueue.queue(in: lpstat, host: "10.0.0.2", model: "Brother") == nil)
  }

  @Test func jobListIncludesDocumentsWaitingOnTheMac() {
    let merged = LivePrinter.merge(
      printerJobs: [
        PrintJob(id: 1, name: "a.pdf", state: .processing), PrintJob(id: 7, name: "old.pdf", state: .completed),
      ],
      macJobs: [
        PrintJob(id: 60, name: "a.pdf", state: .processing),  // being handed over: the printer already lists it
        PrintJob(id: 62, name: "c.pdf", state: .pending),
        PrintJob(id: 61, name: "b.pdf", state: .pending),
        PrintJob(id: 59, name: "done.pdf", state: .completed),
      ])
    #expect(merged.map(\.id) == [1, 7, -61, -62])
    #expect(merged.filter(\.state.isActive).map(\.name) == ["a.pdf", "b.pdf", "c.pdf"])
  }

  @Test func acceptsAPictureDroppedWithoutAFile() async throws {
    let model = AppModel(factory: SampleDevice.factory, preferences: .ephemeral(), log: LogStore(writeToDisk: false))
    let photo = NSItemProvider()  // what Photos hands over: image data, no file URL
    photo.suggestedName = "IMG_0001"
    photo.registerDataRepresentation(forTypeIdentifier: UTType.jpeg.identifier, visibility: .all) { completion in
      completion(SampleDevice.pageJPEG(seed: 1), nil)
      return nil
    }
    model.print.add([photo])
    for _ in 0..<200 where model.print.documents.isEmpty && model.print.banner == nil {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(model.print.banner == nil)
    #expect(model.print.documents.map(\.pageCount) == [1])
  }

  @Test func landscapePagesAreTurnedForTheMacQueue() throws {
    func sizes(_ pdf: Data) -> [CGSize] {
      let document = PrintComposer.pdfDocument(pdf)!
      return (1...document.numberOfPages).map { document.page(at: $0)!.getBoxRect(.mediaBox).size }
    }
    let portrait = PrintComposer.samplePDF(pages: 2)
    #expect(PrintComposer.portraitPages(portrait) == portrait)  // nothing to turn: left untouched

    // A4 on its side, with a block in the top-left corner and a bar along the bottom.
    let output = NSMutableData()
    var box = CGRect(x: 0, y: 0, width: 842, height: 595)
    let context = CGContext(consumer: CGDataConsumer(data: output as CFMutableData)!, mediaBox: &box, nil)!
    context.beginPage(mediaBox: &box)
    context.fill(CGRect(x: 30, y: 465, width: 200, height: 100))
    context.fill(CGRect(x: 30, y: 30, width: 782, height: 12))
    context.endPage()
    context.closePDF()
    let landscape = output as Data

    let turned = PrintComposer.portraitPages(landscape)
    #expect(sizes(turned) == [CGSize(width: 595, height: 842)])
  }

  @Test func scanSplitsBatchAndDropsBlankPage() async throws {
    let model = AppModel(factory: SampleDevice.factory, preferences: .ephemeral(), log: LogStore(writeToDisk: false))
    model.session.connect(to: SampleDevice.address)
    await model.session.refresh()
    model.scan.preset.split = SplitOptions(mode: .blankSeparator)
    model.scan.preset.scan = ScanSettings(source: .feeder, duplex: false)
    model.scan.scan()
    while model.scan.isBusy { try await Task.sleep(for: .milliseconds(20)) }
    // Sample scanner: 6 pages, the 4th blank → separator.
    #expect(model.scan.documents.map(\.pageIDs.count) == [3, 2])
    #expect(model.scan.removedPageIDs.count == 1)
  }

  @Test func printPresetSetsTicketAndEditsClearIt() throws {
    let model = AppModel.preview()
    let economy = try #require(model.print.presets.first { $0.name == "Úsporně" })
    model.print.apply(economy)
    #expect(model.print.ticket.colorMode == .monochrome)
    #expect(model.print.isActive(economy))
    model.print.ticket.copies = 3
    #expect(!model.print.isActive(economy))
  }

  @Test func pageRangesValidateAgainstDocument() {
    let model = AppModel.preview()
    model.print.pageRangeText = "2-"
    #expect(model.print.pageRangeIsValid)
    #expect(model.print.ticket.pageRanges == [2...3])
    model.print.pageRangeText = "x"
    #expect(!model.print.pageRangeIsValid)
  }

  @Test func letterheadOverlayKeepsPageCount() throws {
    let merged = try PrintComposer.overlay(PrintComposer.samplePDF(pages: 3), on: PrintComposer.sampleLetterhead())
    #expect(PrintComposer.pdfDocument(merged)?.numberOfPages == 3)
  }

  @Test func blankDetection() throws {
    let blank = try PageImaging.page(
      from: SampleDevice.pageJPEG(seed: 0, blank: true), requestedDPI: 150, sheet: 0, blankThreshold: 0.0015)
    let text = try PageImaging.page(
      from: SampleDevice.pageJPEG(seed: 0), requestedDPI: 150, sheet: 0, blankThreshold: 0.0015)
    #expect(blank.isBlank)
    #expect(!text.isBlank)
  }
}

import AppKit
import PDFKit
import SwiftUI

@main
struct LabelPrinterApp: App {
    var body: some Scene {
        WindowGroup("PDF Label Printer") {
            LabelPrinterView()
                .frame(minWidth: 560, minHeight: 570)
        }
        .defaultSize(width: 660, height: 660)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}

enum PrinterLink: String, CaseIterable, Identifiable {
    case bluetooth = "Bluetooth"
    case usb = "USB"

    var id: Self { self }
}

@MainActor
struct LabelPrinterView: View {
    @State private var document: PDFDocument?
    @State private var filename = ""
    @State private var first = "1"
    @State private var last = "1"
    @State private var link: PrinterLink = .bluetooth
    @State private var bluetooth = BluetoothConnection()
    @State private var bluetoothDevices: [BluetoothConnection.Device] = []
    @State private var bluetoothID: UUID?
    @State private var usbPorts: [String] = []
    @State private var usbPort: String?
    @State private var connection: (any PrinterConnection)?
    @State private var job: PrinterJob?
    @State private var work: Task<Void, Never>?
    @State private var isPrinting = false
    @State private var printed = 0
    @State private var total = 0
    @State private var status = "Open a label PDF to get started."
    @AppStorage("threshold") private var threshold = Double(LabelRaster.defaultThreshold)

    private var range: ClosedRange<Int>? {
        guard let document, let start = Int(first), let end = Int(last),
              1 <= start, start <= end, end <= min(document.pageCount, 65_535) else { return nil }
        return start...end
    }

    private var hasPrinter: Bool { link == .bluetooth ? bluetoothID != nil : usbPort != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(filename.isEmpty ? "Label PDF" : filename)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(document.map { "\($0.pageCount) pages · 50 × 30 mm label stock" } ??
                         "One label per PDF page")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Open PDF…", action: choosePDF).keyboardShortcut("o")
                    .disabled(work != nil)
            }

            if let document {
                LabelPreview(document: document, page: range?.lowerBound ?? 1)
            } else {
                RoundedRectangle(cornerRadius: 8)
                    .fill(.quaternary.opacity(0.45))
                    .overlay { Image(systemName: "doc.richtext").font(.system(size: 38)).foregroundStyle(.secondary) }
            }

            HStack {
                Text("Pages").fontWeight(.medium)
                TextField("First", text: $first)
                    .accessibilityLabel("First page")
                    .frame(width: 55)
                Text("to")
                TextField("Last", text: $last)
                    .accessibilityLabel("Last page")
                    .frame(width: 55)
                Button("All") {
                    first = "1"
                    last = String(document?.pageCount ?? 1)
                }
                Spacer()
                if let range { Text("\(range.count) labels").foregroundStyle(.secondary) }
                else if document != nil { Text("Enter a valid page range.").foregroundStyle(.red) }
            }
            .disabled(document == nil || work != nil)

            HStack {
                Text("Darkness").fontWeight(.medium)
                Slider(value: $threshold, in: 50...250, step: 5)
                    .accessibilityLabel("Darkness threshold")
                    .frame(maxWidth: 260)
                Text("\(Int(threshold))").monospacedDigit().frame(width: 32, alignment: .trailing)
                Button("Reset") { threshold = Double(LabelRaster.defaultThreshold) }
                    .disabled(Int(threshold) == LabelRaster.defaultThreshold)
                Spacer()
                Text("Higher prints darker").foregroundStyle(.secondary)
            }
            .disabled(work != nil)

            Divider()

            HStack {
                Picker("Connection", selection: $link) {
                    ForEach(PrinterLink.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 155)
                .disabled(connection != nil || work != nil)
                .onChange(of: link) { _ in
                    bluetooth.stopScan()
                    status = link == .usb ? "Connect the printer with a USB data cable." : "Scan for your NIIMBOT M2_H."
                }

                if link == .bluetooth {
                    Picker("Printer", selection: $bluetoothID) {
                        Text("Select printer").tag(UUID?.none)
                        ForEach(bluetoothDevices) { Text($0.name).tag(Optional($0.id)) }
                    }.labelsHidden().disabled(connection != nil || work != nil)
                } else {
                    Picker("USB port", selection: $usbPort) {
                        Text("Select USB port").tag(String?.none)
                        ForEach(usbPorts, id: \.self) { Text($0).tag(Optional($0)) }
                    }.labelsHidden().disabled(connection != nil || work != nil)
                }

                Button(link == .bluetooth ? "Scan" : "Refresh", action: findPrinters)
                    .disabled(connection != nil || work != nil)
                if connection != nil {
                    Button("Disconnect", action: disconnect).disabled(work != nil)
                } else {
                    Button("Connect", action: connect).disabled(!hasPrinter || work != nil)
                }
            }

            if isPrinting { ProgressView(value: Double(printed), total: Double(max(1, total))) }
            HStack(alignment: .center) {
                Text(status).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Status. \(status)")
                Spacer()
                if isPrinting {
                    Button("Stop") { work?.cancel() }
                } else {
                    Button("Print Range", action: printRange)
                        .buttonStyle(.borderedProminent)
                        .disabled(range == nil || job == nil || work != nil)
                }
            }
        }
        .padding(20)
        .onOpenURL { url in if work == nil { loadPDF(url) } }
    }

    private func choosePDF() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { loadPDF(url) }
    }

    private func loadPDF(_ url: URL) {
        guard let pdf = PDFDocument(url: url), !pdf.isLocked, pdf.pageCount > 0 else {
            status = "That file is not a readable, unlocked PDF."
            return
        }
        document = pdf
        filename = url.lastPathComponent
        first = "1"
        last = String(pdf.pageCount)
        status = job == nil ? "Select a page range and connect your printer." : "Ready to print."
    }

    private func findPrinters() {
        if link == .usb {
            usbPorts = USBConnection.ports()
            usbPort = usbPorts.count == 1 ? usbPorts.first : nil
            status = usbPorts.isEmpty ? "No USB serial port found. Check the printer and data cable." : "Select the printer’s USB port."
        } else {
            bluetoothID = nil
            bluetoothDevices.removeAll()
            bluetooth.onDevice = { device in
                bluetoothDevices.append(device)
                if bluetoothDevices.count == 1 { bluetoothID = device.id }
                status = "Select the printer and click Connect."
            }
            bluetooth.onStatus = { status = $0 }
            bluetooth.scan()
        }
    }

    private func connect() {
        let selectedLink = link
        let selectedBluetooth = bluetoothID
        let selectedUSB = usbPort
        status = "Connecting to the printer…"
        work = Task {
            defer { work = nil }
            var pending: (any PrinterConnection)?
            do {
                switch selectedLink {
                case .bluetooth:
                    guard let selectedBluetooth else { return }
                    pending = bluetooth
                    try await bluetooth.open(selectedBluetooth)
                case .usb:
                    guard let selectedUSB else { return }
                    pending = try USBConnection(path: selectedUSB)
                }
                guard let pending else { return }
                let printer = PrinterJob(pending)
                try await printer.identify()
                connection = pending
                job = printer
                status = "NIIMBOT M2_H connected over \(selectedLink.rawValue)."
            } catch {
                pending?.close()
                status = error.localizedDescription
            }
        }
    }

    private func disconnect() {
        connection?.close()
        connection = nil
        job = nil
        status = "Printer disconnected."
    }

    private func printRange() {
        guard let document, let range, let job else { return }
        let cutoff = Int(threshold)
        printed = 0
        total = range.count
        isPrinting = true
        work = Task {
            defer { work = nil; isPrinting = false }
            var beganSending = false
            do {
                var pages: [LabelRaster] = []
                for number in range {
                    try Task.checkCancellation()
                    status = "Preparing PDF page \(number)…"
                    guard let page = document.page(at: number - 1) else { throw LabelError("Missing PDF page \(number).") }
                    do {
                        pages.append(try LabelRaster(page: page, threshold: cutoff))
                    } catch {
                        throw LabelError("PDF page \(number). \(error.localizedDescription)")
                    }
                    await Task.yield()
                }
                beganSending = true
                status = "Printing PDF page \(range.lowerBound)…"
                try await job.printPages(pages) { count in
                    printed = count
                    if count < total { status = "Printing PDF page \(range.lowerBound + count)…" }
                }
                status = "Printed \(printed) labels."
            } catch {
                if beganSending {
                    connection?.close()
                    connection = nil
                    self.job = nil
                    let detail = error is CancellationError ? "Stopped." : error.localizedDescription
                    let next = range.lowerBound + printed
                    status = printed < total
                        ? "\(detail) \(printed) labels confirmed. Check PDF page \(next) before resuming."
                        : "\(detail) All \(printed) labels reported printed. Check the output."
                } else {
                    status = error is CancellationError ? "Stopped before sending labels." : error.localizedDescription
                }
            }
        }
    }
}

struct LabelPreview: NSViewRepresentable {
    let document: PDFDocument
    let page: Int

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePage
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        if view.document !== document { view.document = document }
        if let target = document.page(at: page - 1), view.currentPage !== target {
            view.go(to: target)
        }
    }
}

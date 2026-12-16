import AppKit
import PDFKit
import SwiftUI

@main
struct LabelPrinterApp: App {
    var body: some Scene {
        WindowGroup("Bulk PDF Printing App for Niimbot Thermal Printers") {
            LabelPrinterView()
                .frame(minWidth: 660, minHeight: 720)
        }
        .defaultSize(width: 740, height: 880)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}

enum PrinterLink: String, CaseIterable, Identifiable {
    case bluetooth = "Bluetooth"
    case usb = "USB"

    var id: Self { self }
}

struct Toast: Identifiable, Equatable {
    enum Kind { case info, success, error }

    let id = UUID()
    let kind: Kind
    let message: String
}

/// A request to scroll the preview to a page. Each request is distinct, so asking twice still scrolls.
struct PageJump: Equatable {
    let id = UUID()
    let page: Int
}

struct ResumePoint {
    let document: PDFDocument
    let pages: ClosedRange<Int>
}

@MainActor
struct LabelPrinterView: View {
    // Printer
    @State private var link: PrinterLink = .bluetooth
    @State private var bluetooth = BluetoothConnection()
    @State private var bluetoothDevices: [BluetoothConnection.Device] = []
    @State private var bluetoothID: UUID?
    @State private var usbPorts: [String] = []
    @State private var usbPort: String?
    @State private var connection: (any PrinterConnection)?
    @State private var job: PrinterJob?
    @State private var isConnecting = false
    @State private var printerNote = ""

    // Document and preview
    @State private var document: PDFDocument?
    @State private var filename = ""
    @State private var labelSize = ""
    @State private var currentPage = 1
    @State private var pageField = "1"
    @State private var jump: PageJump?

    // Printing
    @State private var first = "1"
    @State private var last = "1"
    @State private var work: Task<Void, Never>?
    @State private var isPrinting = false
    @State private var printed = 0
    @State private var total = 0
    @State private var progressText = ""
    @State private var resume: ResumePoint?
    @AppStorage("threshold") private var threshold = Double(LabelRaster.defaultThreshold)

    @State private var toast: Toast?

    private var range: ClosedRange<Int>? {
        guard let document, let start = Int(first), let end = Int(last),
              1 <= start, start <= end, end <= min(document.pageCount, 65_535) else { return nil }
        return start...end
    }

    private var hasPrinter: Bool { link == .bluetooth ? bluetoothID != nil : usbPort != nil }
    private var pageCount: Int { document?.pageCount ?? 0 }
    /// Printer selection can't change while connected or busy.
    private var locked: Bool { connection != nil || work != nil || isConnecting }

    /// The unfinished part of the last interrupted print, if it belongs to the open PDF.
    private var pendingResume: ClosedRange<Int>? {
        guard let resume, resume.document === document else { return nil }
        return resume.pages
    }

    var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 14) {
                printerStep
                documentStep
                printStep
            }
            .padding(20)

            if let toast {
                ToastView(toast: toast) { self.toast = nil }
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: toast)
        .onOpenURL { url in if work == nil { loadPDF(url) } }
    }

    // MARK: Step 1: printer

    private var printerStep: some View {
        Step(number: 1, title: "Connect printer", done: job != nil) {
            HStack(spacing: 8) {
                Picker("Connection", selection: $link) {
                    ForEach(PrinterLink.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 150)
                .disabled(locked)
                .onChange(of: link) { _ in
                    bluetooth.stopScan()
                    printerNote = ""
                }

                Group {
                    if link == .bluetooth {
                        Picker("Printer", selection: $bluetoothID) {
                            Text(bluetoothDevices.isEmpty ? "No printers found" : "Select printer").tag(UUID?.none)
                            ForEach(bluetoothDevices) { Text($0.name).tag(Optional($0.id)) }
                        }
                    } else {
                        Picker("USB port", selection: $usbPort) {
                            Text(usbPorts.isEmpty ? "No ports found" : "Select USB port").tag(String?.none)
                            ForEach(usbPorts, id: \.self) { Text($0).tag(Optional($0)) }
                        }
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)
                .disabled(locked)

                Button(action: findPrinters) {
                    Label(link == .bluetooth ? "Scan" : "Refresh",
                          systemImage: link == .bluetooth ? "antenna.radiowaves.left.and.right" : "arrow.clockwise")
                }
                .disabled(locked)

                if connection != nil {
                    Button("Disconnect", action: disconnect).disabled(work != nil)
                } else if hasPrinter {
                    Button("Connect", action: connect)
                        .buttonStyle(.borderedProminent)
                        .disabled(work != nil)
                } else {
                    Button("Connect", action: connect).disabled(true)
                }
            }

            if !printerNote.isEmpty {
                HStack(spacing: 6) {
                    Circle()
                        .fill(job != nil ? Color.green : isConnecting ? Color.orange : Color.secondary.opacity(0.5))
                        .frame(width: 8, height: 8)
                    Text(printerNote)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
    }

    // MARK: Step 2: document and preview

    private var documentStep: some View {
        Step(number: 2, title: "Open label PDF", done: document != nil) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(filename.isEmpty ? "No PDF selected" : filename)
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if document != nil {
                        Text("\(pageCount) page\(pageCount == 1 ? "" : "s") · \(labelSize)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(action: choosePDF) { Label("Open PDF…", systemImage: "doc") }
                    .keyboardShortcut("o")
                    .disabled(work != nil)
            }

            if let document {
                ZStack(alignment: .topTrailing) {
                    LabelPreview(document: document, jump: jump, currentPage: $currentPage)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.12)))
                    pageBadge.padding(10)
                }
                .frame(minHeight: 240, maxHeight: .infinity)

                HStack(spacing: 6) {
                    Button { go(to: currentPage - 1) } label: { Image(systemName: "chevron.left") }
                        .disabled(currentPage <= 1)
                        .help("Previous page")
                    Text("Page")
                    TextField("Page", text: $pageField)
                        .frame(width: 52)
                        .multilineTextAlignment(.center)
                        .onSubmit { if let number = Int(pageField) { go(to: number) } else { pageField = String(currentPage) } }
                        .accessibilityLabel("Go to page")
                    Text("of \(pageCount)").foregroundStyle(.secondary)
                    Button { go(to: currentPage + 1) } label: { Image(systemName: "chevron.right") }
                        .disabled(currentPage >= pageCount)
                        .help("Next page")
                    Spacer()
                    Button("Start range here") {
                        first = String(currentPage)
                        if (Int(last) ?? 0) < currentPage { last = String(currentPage) }
                    }
                    .disabled(work != nil)
                    Button("End range here") {
                        last = String(currentPage)
                        if (Int(first) ?? Int.max) > currentPage { first = String(currentPage) }
                    }
                    .disabled(work != nil)
                }
                .onChange(of: currentPage) { pageField = String($0) }
            } else {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.secondary.opacity(0.4), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                    .overlay {
                        VStack(spacing: 8) {
                            Image(systemName: "doc.richtext").font(.system(size: 36)).foregroundStyle(.secondary)
                            Text("Drop a PDF here").foregroundStyle(.secondary)
                        }
                    }
                    .frame(minHeight: 240, maxHeight: .infinity)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard work == nil, let url = urls.first, url.pathExtension.lowercased() == "pdf" else { return false }
            loadPDF(url)
            return true
        }
    }

    private var pageBadge: some View {
        let inRange = range?.contains(currentPage) ?? false
        let label = inRange
            ? "Page \(currentPage) of \(pageCount) · label \(currentPage - range!.lowerBound + 1) of \(range!.count)"
            : "Page \(currentPage) of \(pageCount) · not in print range"
        return Text(label)
            .font(.caption.weight(.semibold))
            .monospacedDigit()
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(inRange ? Color.green.opacity(0.7) : Color.secondary.opacity(0.3)))
            .accessibilityLabel(label)
    }

    // MARK: Step 3: print

    private var printStep: some View {
        Step(number: 3, title: "Print", done: false) {
            HStack {
                Text("Pages").fontWeight(.medium).frame(width: 70, alignment: .leading)
                TextField("First", text: $first)
                    .accessibilityLabel("First page")
                    .frame(width: 55)
                    .onChange(of: first) { value in
                        if let number = Int(value), (1...max(1, pageCount)).contains(number) { go(to: number) }
                    }
                Text("to")
                TextField("Last", text: $last)
                    .accessibilityLabel("Last page")
                    .frame(width: 55)
                Button("All") {
                    first = "1"
                    last = String(max(1, pageCount))
                }
                Spacer()
                if range == nil && document != nil {
                    Text("Enter a valid page range.").foregroundStyle(.red)
                }
            }
            .disabled(document == nil || work != nil)

            HStack {
                Text("Darkness").fontWeight(.medium).frame(width: 70, alignment: .leading)
                Slider(value: $threshold, in: 50...250, step: 5)
                    .accessibilityLabel("Darkness threshold")
                    .help("Gray levels darker than this print black. Higher prints darker.")
                    .frame(maxWidth: 240)
                Text("\(Int(threshold))").monospacedDigit().frame(width: 32, alignment: .trailing)
                Button("Reset") { threshold = Double(LabelRaster.defaultThreshold) }
                    .disabled(Int(threshold) == LabelRaster.defaultThreshold)
            }
            .disabled(work != nil)

            if isPrinting {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: Double(printed), total: Double(max(1, total)))
                    HStack {
                        Text(progressText)
                        Spacer()
                        Text("\(printed) of \(total)").monospacedDigit()
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
            }

            HStack {
                Text(printHint).font(.callout).foregroundStyle(.secondary)
                Spacer()
                if isPrinting {
                    Button(role: .cancel) { work?.cancel() } label: { Label("Stop", systemImage: "stop.fill") }
                } else if let pendingResume {
                    Button("Print Range", action: printRange)
                        .disabled(range == nil || (job == nil && !hasPrinter) || work != nil)
                    Button(action: resumePrinting) {
                        Label("Resume from Page \(pendingResume.lowerBound)", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(work != nil || (job == nil && !hasPrinter))
                } else {
                    Button(action: printRange) {
                        Label(range.map { "Print \($0.count) Label\($0.count == 1 ? "" : "s")" } ?? "Print",
                              systemImage: "printer.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("p")
                    .disabled(range == nil || job == nil || work != nil)
                }
            }
        }
    }

    private var printHint: String {
        if isPrinting { return "" }
        if let pendingResume { return "\(pendingResume.count) labels left from the stopped print." }
        return ""
    }

    // MARK: Actions

    private func show(_ message: String, _ kind: Toast.Kind = .info) {
        let next = Toast(kind: kind, message: message)
        toast = next
        guard kind != .error else { return }  // Errors stay until dismissed.
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if toast?.id == next.id { toast = nil }
        }
    }

    private func go(to page: Int) {
        guard pageCount > 0 else { return }
        let target = min(max(1, page), pageCount)
        currentPage = target
        pageField = String(target)
        jump = PageJump(page: target)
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
            show("That file is not a readable, unlocked PDF.", .error)
            return
        }
        // Check every page's size up front so a bad page is reported now, not partway through a print.
        var sizes = Set<String>()
        var turned = false
        var problem: String?
        for index in 0..<pdf.pageCount {
            guard let page = pdf.page(at: index) else { continue }
            do {
                let layout = try LabelLayout(page: page)
                sizes.insert(layout.sizeText)
                turned = turned || layout.turned
            } catch {
                problem = problem ?? "PDF page \(index + 1): \(error.localizedDescription)"
            }
        }
        document = pdf
        resume = nil
        filename = url.lastPathComponent
        labelSize = (sizes.count == 1 ? sizes.first! : "mixed label sizes") + (turned ? " · turned to fit" : "")
        first = "1"
        last = String(pdf.pageCount)
        go(to: 1)
        if let problem {
            show(problem, .error)
        } else {
            show("Opened \(url.lastPathComponent).")
        }
    }

    private func findPrinters() {
        if link == .usb {
            usbPorts = USBConnection.ports()
            usbPort = usbPorts.count == 1 ? usbPorts.first : nil
            printerNote = usbPorts.isEmpty
                ? "No USB serial port found. Check the printer and data cable."
                : "Select the printer’s USB port, then click Connect."
        } else {
            bluetoothID = nil
            bluetoothDevices.removeAll()
            bluetooth.onDevice = { device in
                bluetoothDevices.append(device)
                if bluetoothDevices.count == 1 { bluetoothID = device.id }
                printerNote = bluetoothDevices.count == 1
                    ? "Found \(device.name). Click Connect."
                    : "Found \(bluetoothDevices.count) printers. Select one and click Connect."
            }
            bluetooth.onStatus = { printerNote = $0 }
            bluetooth.scan()
        }
    }

    private func connect() {
        work = Task {
            defer { work = nil }
            do {
                try await openPrinter()
                show("Printer connected.", .success)
            } catch {
                show(error.localizedDescription, .error)
            }
        }
    }

    /// Connects to the selected printer and confirms it is an M2_H.
    @discardableResult
    private func openPrinter() async throws -> PrinterJob {
        isConnecting = true
        printerNote = "Connecting…"
        defer { isConnecting = false }
        var pending: (any PrinterConnection)?
        do {
            switch link {
            case .bluetooth:
                guard let bluetoothID else { throw LabelError("Select the printer and connect again.") }
                pending = bluetooth
                try await bluetooth.open(bluetoothID)
            case .usb:
                guard let usbPort else { throw LabelError("Select the USB port and connect again.") }
                pending = try USBConnection(path: usbPort)
            }
            guard let pending else { throw LabelError("Select a printer.") }
            let printer = PrinterJob(pending)
            try await printer.identify()
            connection = pending
            job = printer
            printerNote = "Connected to NIIMBOT M2_H over \(link.rawValue)."
            return printer
        } catch {
            pending?.close()
            printerNote = "Not connected."
            throw error
        }
    }

    private func disconnect() {
        connection?.close()
        connection = nil
        job = nil
        printerNote = "Disconnected."
        show("Printer disconnected.")
    }

    private func printRange() {
        guard let range else { return }
        startPrinting(range)
    }

    private func resumePrinting() {
        guard let pages = pendingResume else { return }
        first = String(pages.lowerBound)
        last = String(pages.upperBound)
        startPrinting(pages)
    }

    private func startPrinting(_ range: ClosedRange<Int>) {
        guard let document else { return }
        let cutoff = Int(threshold)
        resume = nil
        toast = nil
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
                    progressText = "Preparing PDF page \(number)…"
                    guard let page = document.page(at: number - 1) else { throw LabelError("Missing PDF page \(number).") }
                    do {
                        pages.append(try LabelRaster(page: page, threshold: cutoff))
                    } catch {
                        throw LabelError("PDF page \(number). \(error.localizedDescription)")
                    }
                    await Task.yield()
                }
                let printer: PrinterJob
                if let job {
                    printer = job
                } else {
                    progressText = "Reconnecting to the printer…"
                    printer = try await openPrinter()
                }
                beganSending = true
                progressText = "Printing PDF page \(range.lowerBound)…"
                try await printer.printPages(pages) { count in
                    printed = count
                    if count < total { progressText = "Printing PDF page \(range.lowerBound + count)…" }
                }
                show("Printed \(printed) label\(printed == 1 ? "" : "s").", .success)
            } catch {
                if beganSending {
                    connection?.close()
                    connection = nil
                    self.job = nil
                    printerNote = "Disconnected after the print stopped. Resume reconnects automatically."
                    let detail = error is CancellationError ? "Stopped." : error.localizedDescription
                    let next = range.lowerBound + printed
                    if printed < total {
                        resume = ResumePoint(document: document, pages: next...range.upperBound)
                        go(to: next)
                        show("\(detail) \(printed) of \(total) labels confirmed. Fix the printer, tear off any "
                             + "partly printed label, then click Resume to continue from PDF page \(next).", .error)
                    } else {
                        show("\(detail) All \(printed) labels reported printed. Check the output.", .error)
                    }
                } else {
                    show(error is CancellationError ? "Stopped before sending labels." : error.localizedDescription,
                         .error)
                }
            }
        }
    }
}

// MARK: Components

/// A numbered card for one step of the print workflow.
struct Step<Content: View>: View {
    let number: Int
    let title: String
    let done: Bool
    let content: Content

    init(number: Int, title: String, done: Bool, @ViewBuilder content: () -> Content) {
        self.number = number
        self.title = title
        self.done = done
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ZStack {
                    Circle().fill(done ? Color.green : Color.accentColor)
                    if done {
                        Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                    } else {
                        Text("\(number)").font(.caption.weight(.bold))
                    }
                }
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                Text(title).font(.headline)
            }
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
    }
}

struct ToastView: View {
    let toast: Toast
    let dismiss: () -> Void

    private var color: Color {
        switch toast.kind {
        case .info: return .accentColor
        case .success: return .green
        case .error: return .red
        }
    }

    private var icon: String {
        switch toast.kind {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(color).font(.title3)
            Text(toast.message)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 480, alignment: .leading)
            Button(action: dismiss) { Image(systemName: "xmark").font(.caption.weight(.bold)) }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(color.opacity(0.5)))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        .padding(.horizontal, 20)
        .accessibilityElement(children: .combine)
    }
}

/// A PDF view sized so a few labels show at once, with a scroll bar for the rest.
/// The page at the top of the view counts as the current page.
final class LabelPDFView: PDFView {
    var onTopPage: ((Int) -> Void)?
    private var fittedSize = CGSize.zero
    private weak var observedClip: NSClipView?

    private var scrollView: NSScrollView? {
        func find(_ view: NSView) -> NSScrollView? {
            for child in view.subviews {
                if let scroll = child as? NSScrollView { return scroll }
                if let scroll = find(child) { return scroll }
            }
            return nil
        }
        return find(self)
    }

    override func layout() {
        super.layout()
        observeScrolling()
        fitPages()
    }

    /// Scales pages so about two and a half fit vertically, never wider than the view, and pads
    /// the end so the last page can scroll to the top.
    func fitPages(force: Bool = false) {
        guard let page = document?.page(at: 0), bounds.width > 0, bounds.height > 0,
              force || bounds.size != fittedSize else { return }
        fittedSize = bounds.size
        let anchor = topPage
        let box = page.bounds(for: .mediaBox)
        let scale = max(0.1, min((bounds.width - 40) / box.width, (bounds.height / 2.5) / box.height))
        scaleFactor = scale
        if let scrollView {
            scrollView.automaticallyAdjustsContentInsets = false
            let pageHeight = (box.height + pageBreakMargins.top + pageBreakMargins.bottom) * scale
            scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: max(0, bounds.height - pageHeight),
                                                    right: 0)
        }
        if let anchor { go(to: anchor) }
        reportTopPage()
    }

    /// The page whose lower half is still visible at the top of the view.
    var topPage: PDFPage? {
        guard let first = document?.page(at: 0) else { return nil }
        let offset = min(first.bounds(for: .mediaBox).height * scaleFactor * 0.5, bounds.height / 2)
        let point = CGPoint(x: bounds.midX, y: isFlipped ? bounds.minY + offset : bounds.maxY - offset)
        return page(for: point, nearest: true)
    }

    func reportTopPage() {
        guard let document, let page = topPage else { return }
        onTopPage?(document.index(for: page) + 1)
    }

    private func observeScrolling() {
        guard let clip = scrollView?.contentView, clip !== observedClip else { return }
        if let observedClip {
            NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: observedClip)
        }
        observedClip = clip
        clip.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                                               name: NSView.boundsDidChangeNotification, object: clip)
    }

    @objc private func scrolled() { reportTopPage() }
}

/// Scrollable preview of every page, reporting the page at the top.
struct LabelPreview: NSViewRepresentable {
    let document: PDFDocument
    let jump: PageJump?
    @Binding var currentPage: Int

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> LabelPDFView {
        let view = LabelPDFView()
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displaysPageBreaks = true
        view.pageBreakMargins = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        view.autoScales = false
        view.backgroundColor = .underPageBackgroundColor
        let coordinator = context.coordinator
        view.onTopPage = { number in
            // Defer so a scroll triggered during a SwiftUI update does not modify state mid-update.
            DispatchQueue.main.async {
                if coordinator.parent.currentPage != number { coordinator.parent.currentPage = number }
            }
        }
        return view
    }

    func updateNSView(_ view: LabelPDFView, context: Context) {
        context.coordinator.parent = self
        if view.document !== document {
            view.document = document
            view.fitPages(force: true)
        }
        if let jump, jump != context.coordinator.lastJump, let page = document.page(at: jump.page - 1) {
            context.coordinator.lastJump = jump
            view.go(to: page)
        }
    }

    @MainActor
    final class Coordinator {
        var parent: LabelPreview
        var lastJump: PageJump?

        init(_ parent: LabelPreview) {
            self.parent = parent
        }
    }
}

import CoreGraphics
import Foundation
import PDFKit

@main
struct PrinterSmokeTest {
    @MainActor
    static func main() async throws {
        let fixture = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 141.84, height: 84.96)
        let context = CGContext(consumer: CGDataConsumer(data: fixture)!, mediaBox: &mediaBox, nil)!
        for column in [10, 45, 80] {
            context.beginPDFPage(nil)
            context.fill(CGRect(x: column, y: 75, width: 3, height: 5))
            context.endPDFPage()
        }
        context.closePDF()
        let document = PDFDocument(data: fixture as Data)!
        let pages = try (1...2).map { try LabelRaster(page: document.page(at: $0)!) }
        let unwanted = try LabelRaster(page: document.page(at: 0)!)
        precondition(pages[0].bitmap != pages[1].bitmap && pages[0].bitmap != unwanted.bitmap)
        precondition(pages[0].bitmap.prefix(75 * LabelRaster.stride).contains(where: { $0 != 0 }))
        precondition(pages[0].bitmap.suffix(75 * LabelRaster.stride).allSatisfy { $0 == 0 })

        let grayData = NSMutableData()
        let grayContext = CGContext(consumer: CGDataConsumer(data: grayData)!, mediaBox: &mediaBox, nil)!
        grayContext.beginPDFPage(nil)
        grayContext.setFillColor(gray: 0.55, alpha: 1)
        grayContext.fill(CGRect(x: 20, y: 20, width: 40, height: 40))
        grayContext.endPDFPage()
        grayContext.closePDF()
        let grayPage = PDFDocument(data: grayData as Data)!.page(at: 0)!
        precondition((try? LabelRaster(page: grayPage, threshold: 128)) == nil)
        let darker = try LabelRaster(page: grayPage)
        precondition(darker.bitmap.contains(where: { $0 != 0 }))

        // Other label sizes: true 300 dpi size, centered; sideways pages turn; too-wide pages fail.
        func solidPage(_ widthMM: Double, _ heightMM: Double) -> PDFPage {
            let data = NSMutableData()
            var box = CGRect(x: 0, y: 0, width: widthMM / 25.4 * 72, height: heightMM / 25.4 * 72)
            let pdf = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil)!
            pdf.beginPDFPage(nil)
            pdf.fill(box)
            pdf.endPDFPage()
            pdf.closePDF()
            return PDFDocument(data: data as Data)!.page(at: 0)!
        }
        func inkColumns(_ raster: LabelRaster) -> ClosedRange<Int> {
            let row = raster.rows / 2 * LabelRaster.stride
            let columns = (0..<LabelRaster.width).filter {
                raster.bitmap[row + $0 / 8] & (0x80 >> ($0 % 8)) != 0
            }
            return columns.first!...columns.last!
        }
        let narrow = try LabelRaster(page: solidPage(40, 30))
        let narrowInk = inkColumns(narrow)
        precondition(narrow.rows == 354 && abs(narrowInk.count - 472) <= 2)
        precondition(abs(narrowInk.lowerBound - (LabelRaster.width - narrowInk.upperBound - 1)) <= 2)
        let long = try LabelRaster(page: solidPage(50, 80))
        precondition(long.rows == 945)
        let portrait = try LabelRaster(page: solidPage(30, 50))
        precondition(portrait.rows == 591 && abs(inkColumns(portrait).count - 354) <= 2)
        let wide = solidPage(80, 40)
        precondition((try? LabelLayout(page: wide))?.turned == true)
        let turned = try LabelRaster(page: wide)
        precondition(turned.rows == 945 && abs(inkColumns(turned).count - 472) <= 2)
        precondition((try? LabelLayout(page: solidPage(70, 60))) == nil)
        precondition((try? LabelLayout(page: solidPage(25, 15)))?.sizeText == "25 × 15 mm")

        let connection = TestPrinter()
        let printer = PrinterJob(connection)
        try await printer.identify()
        var progress: [Int] = []
        try await printer.printPages(pages) { progress.append($0) }
        precondition(connection.starts == [[0, 2, 0, 0, 0, 0, 0]] && connection.sizes == [[1, 98, 2, 64, 0, 1], [1, 98, 2, 64, 0, 1]])
        precondition(connection.ends == 1 && progress == [1, 2])
        precondition(connection.bitmaps == pages.map(\.bitmap))

        let mixed = TestPrinter()
        let mixedJob = PrinterJob(mixed)
        try await mixedJob.identify()
        try await mixedJob.printPages([narrow, long, turned]) { _ in }
        precondition(mixed.bitmaps == [narrow.bitmap, long.bitmap, turned.bitmap])

        let failingConnection = TestPrinter()
        failingConnection.failPage = 2
        let failingJob = PrinterJob(failingConnection)
        try await failingJob.identify()
        progress = []
        do {
            try await failingJob.printPages(pages) { progress.append($0) }
            preconditionFailure("A rejected page was reported as printed.")
        } catch {
            precondition(failingConnection.ends == 1 && progress == [1])
        }

        // Resume: a fresh connection prints only the unconfirmed pages.
        let resumed = TestPrinter()
        let resumedJob = PrinterJob(resumed)
        try await resumedJob.identify()
        try await resumedJob.printPages(Array(pages.dropFirst(progress.count))) { _ in }
        precondition(resumed.bitmaps == [pages[1].bitmap] && resumed.ends == 1)
        precondition(PrinterJob.describe(printerError: 8).contains("did not feed"))
        print("Label sizes and rotation, mixed-size jobs, darkness threshold, PDF raster orientation, distinct range pages, batch protocol, partial failure, and resume passed.")
    }
}

@MainActor
private final class TestPrinter: PrinterConnection {
    let writeSize = 240
    var starts: [[UInt8]] = []
    var sizes: [[UInt8]] = []
    var ends = 0
    var bitmaps: [[UInt8]] = []
    var failPage: Int?
    private var reader = PacketReader()
    private var replies = Data()
    private var rows: [UInt8] = []
    private var pageRows = 0

    func send(_ bytes: Data) async throws {
        reader.append(bytes)
        while let packet = reader.next() {
            switch packet.command {
            case 0xc1: reply(0xc2)
            case 0xa5: reply(0xb5)
            case 0x40:
                let key = packet.payload[0]
                reply(0x40 + key, key == 8 ? [0x12, 0x00] : [1])
            case 0xdc: reply(0xd9)
            case 0x21: reply(0x31)
            case 0x23: reply(0x33)
            case 0x01:
                starts.append(packet.payload)
                reply(0x02)
            case 0x03:
                rows = []
                reply(0x04)
            case 0x13:
                precondition(packet.payload.suffix(4) == [2, 64, 0, 1])
                sizes.append(packet.payload)
                pageRows = Int(packet.payload[0]) * 256 + Int(packet.payload[1])
                reply(0x14)
            case 0x84, 0x85:
                let content = packet.payload
                precondition(Int(content[0]) * 256 + Int(content[1]) == rows.count / LabelRaster.stride)
                let count = content[packet.command == 0x84 ? 2 : 5]
                precondition((1...200).contains(count))
                let bitmap = packet.command == 0x84 ? [UInt8](repeating: 0, count: LabelRaster.stride) : Array(content.dropFirst(6))
                for _ in 0..<count { rows.append(contentsOf: bitmap) }
            case 0xe3:
                precondition(rows.count == LabelRaster.stride * pageRows)
                if failPage == bitmaps.count + 1 {
                    reply(0xdb, [6])
                } else {
                    bitmaps.append(rows)
                    reply(0xe4)
                }
            case 0xa3: reply(0xb3, [0, UInt8(bitmaps.count), 100, 100])
            case 0xf3:
                ends += 1
                reply(0xf4)
            default: preconditionFailure("Unexpected printer command.")
            }
        }
    }

    private func reply(_ code: UInt8, _ payload: [UInt8] = [1]) {
        replies.append(Packet(code, payload).encoded)
    }

    func receive() throws -> Data {
        // Split responses across reads like a short serial or Bluetooth read.
        let bytes = Data(replies.prefix(5))
        replies.removeFirst(bytes.count)
        return bytes
    }

    func close() {}
}

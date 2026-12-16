import CoreGraphics
import Foundation
import PDFKit

struct LabelError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) {
        errorDescription = message
    }
}

struct LabelRaster {
    static let width = 576
    static let height = 354
    static let stride = width / 8
    /// Gray levels below this print black; higher values print darker labels.
    static let defaultThreshold = 150

    let bitmap: [UInt8]

    init(page: PDFPage, threshold: Int = defaultThreshold) throws {
        let cutoff = UInt8(clamping: threshold)
        let box = page.bounds(for: .mediaBox)
        let mm = CGSize(width: box.width * 25.4 / 72, height: box.height * 25.4 / 72)
        guard (48...52).contains(mm.width), (28...32).contains(mm.height) else {
            throw LabelError("Use a landscape PDF with 50 × 30 mm pages.")
        }
        guard let pdfPage = page.pageRef,
              let context = CGContext(data: nil, width: Self.width, height: Self.height,
                                      bitsPerComponent: 8, bytesPerRow: Self.width,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else {
            throw LabelError("The PDF page could not be rendered.")
        }

        let area = CGRect(x: 0, y: 0, width: Self.width, height: Self.height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(area)
        let scale = min((area.width - 10) / box.width, area.height / box.height)
        context.translateBy(x: (area.width - box.width * scale) / 2,
                            y: (area.height - box.height * scale) / 2)
        context.scaleBy(x: scale, y: scale)
        context.concatenate(pdfPage.getDrawingTransform(.mediaBox,
                                                        rect: CGRect(origin: .zero, size: box.size),
                                                        rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(pdfPage)

        var bits = [UInt8](repeating: 0, count: Self.stride * Self.height)
        for row in 0..<Self.height {
            let source = row * Self.width
            for column in 0..<Self.width where pixels[source + column] < cutoff {
                bits[row * Self.stride + column / 8] |= 0x80 >> (column % 8)
            }
        }
        guard bits.contains(where: { $0 != 0 }) else { throw LabelError("The PDF page is blank.") }
        bitmap = bits
    }

    func rowFrames() -> [Data] {
        var frames: [Data] = []
        var row = 0
        while row < Self.height {
            let start = row * Self.stride
            let bytes = bitmap[start..<start + Self.stride]
            var count = 1
            while row + count < Self.height && count < 200 {
                let next = (row + count) * Self.stride
                guard bytes.elementsEqual(bitmap[next..<next + Self.stride]) else { break }
                count += 1
            }
            let dots = bytes.reduce(0) { $0 + $1.nonzeroBitCount }
            if dots == 0 {
                frames.append(Packet(0x84, be16(row) + [UInt8(count)]).encoded)
            } else {
                let header = be16(row) + [0, UInt8(truncatingIfNeeded: dots), UInt8(dots >> 8), UInt8(count)]
                frames.append(Packet(0x85, header + bytes).encoded)
            }
            row += count
        }
        return frames
    }
}

private func be16(_ number: Int) -> [UInt8] {
    [UInt8(number >> 8), UInt8(truncatingIfNeeded: number)]
}

struct Packet {
    let command: UInt8
    let payload: [UInt8]

    init(_ command: UInt8, _ payload: [UInt8]) {
        self.command = command
        self.payload = payload
    }

    var encoded: Data {
        let length = UInt8(payload.count)
        let check = payload.reduce(command ^ length, ^)
        return Data([0x55, 0x55, command, length] + payload + [check, 0xaa, 0xaa])
    }
}

struct PacketReader {
    private var buffer: [UInt8] = []

    mutating func append(_ data: Data) { buffer.append(contentsOf: data) }

    mutating func next() -> Packet? {
        while buffer.count >= 7 {
            guard buffer[0] == 0x55, buffer[1] == 0x55 else {
                buffer.removeFirst()
                continue
            }
            let length = Int(buffer[3])
            guard buffer.count >= length + 7 else { return nil }
            let packet = Packet(buffer[2], Array(buffer[4..<4 + length]))
            guard packet.encoded.elementsEqual(buffer.prefix(length + 7)) else {
                buffer.removeFirst()
                continue
            }
            buffer.removeFirst(length + 7)
            return packet
        }
        return nil
    }
}

@MainActor
protocol PrinterConnection {
    var writeSize: Int { get }
    func send(_ bytes: Data) async throws
    func receive() throws -> Data
    func close()
}

@MainActor
final class PrinterJob {
    private let connection: any PrinterConnection
    private var packets = PacketReader()

    init(_ connection: any PrinterConnection) {
        self.connection = connection
    }

    func identify() async throws {
        _ = try await exchange(0xc1, [1], expected: 0xc2, prefix: Data([3]))
        _ = try await exchange(0xa5, [1], expected: 0xb5)
        let model = try await exchange(0x40, [0x08], expected: 0x48)
        guard model == [0x12, 0x00] || model == [0x12] else {
            throw LabelError("This printer did not identify itself as a NIIMBOT M2_H.")
        }
        for property: UInt8 in [0x0b, 0x0d, 0x0a, 0x07, 0x03, 0x0c, 0x09] {
            do {
                _ = try await exchange(0x40, [property], expected: 0x40 + property, seconds: 0.55)
            } catch is PrinterTimeout {
                // Optional information varies across firmware revisions.
            } catch PrinterCommandError.unsupported {
                // Optional information varies across firmware revisions.
            }
        }
        _ = try await exchange(0xdc, [4], expected: 0xd9)
    }

    func printPages(_ pages: [LabelRaster], progress: (Int) -> Void) async throws {
        _ = try await exchange(0x21, [3], expected: 0x31)
        _ = try await exchange(0x23, [1], expected: 0x33)
        do {
            _ = try await exchange(0x01, be16(pages.count) + [0, 0, 0, 0, 0], expected: 0x02)
            for (index, page) in pages.enumerated() {
                try Task.checkCancellation()
                _ = try await exchange(0x03, [1], expected: 0x04)
                let size = be16(LabelRaster.height) + be16(LabelRaster.width) + [0, 1]
                _ = try await exchange(0x13, size, expected: 0x14)
                try await sendRows(page.rowFrames())
                _ = try await exchange(0xe3, [1], expected: 0xe4, seconds: 12)
                try await waitForPage(index + 1)
                progress(index + 1)
            }
        } catch {
            // End the printer job even when the operator stops or its state is uncertain.
            await Task { _ = try? await self.exchange(0xf3, [1], expected: 0xf4) }.value
            throw error
        }
        let end = try await exchange(0xf3, [1], expected: 0xf4)
        guard end == [1] else { throw LabelError("The printer did not confirm the end of the job.") }
    }

    /// Plain-language text for the M2_H's print-status error codes.
    static func describe(printerError code: UInt8) -> String {
        let detail: String
        switch code {
        case 0x01: detail = "The lid is open. Close it"
        case 0x02: detail = "The printer is out of labels. Load a new roll"
        case 0x03: detail = "The battery is low. Charge the printer"
        case 0x07: detail = "The printhead overheated. Let it cool for a few minutes"
        case 0x08: detail = "A label did not feed correctly. Open the lid, check for a jam or the end of "
                + "the roll, reseat the roll, and close the lid"
        case 0x0b: detail = "The printer is too cold. Let it warm up"
        case 0x0d: detail = "No ribbon was detected. Install the ribbon"
        case 0x0e, 0x35: detail = "The ribbon does not match. Use a ribbon made for this label stock"
        case 0x0f: detail = "The ribbon is used up. Install a new ribbon"
        case 0x10: detail = "The label stock does not match. Use 50 × 30 mm gap labels"
        default: detail = "Check the labels, ribbon, and lid"
        }
        return "The printer stopped (error \(code)). \(detail)."
    }

    private func sendRows(_ frames: [Data]) async throws {
        var bundle = Data()
        for frame in frames {
            if !bundle.isEmpty && bundle.count + frame.count > connection.writeSize {
                try await connection.send(bundle)
                bundle.removeAll(keepingCapacity: true)
            }
            bundle.append(frame)
        }
        if !bundle.isEmpty { try await connection.send(bundle) }
    }

    private func waitForPage(_ target: Int) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        while ProcessInfo.processInfo.systemUptime < deadline {
            do {
                let status = try await exchange(0xa3, [1], expected: 0xb3, seconds: 1)
                if status.count == 10, status[6] != 0 {
                    throw LabelError(Self.describe(printerError: status[6]))
                }
                if status.count >= 4, status.starts(with: be16(target)) { return }
            } catch is PrinterTimeout {
                // A busy printer can miss a poll while feeding.
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        throw LabelError("The printer did not confirm page \(target) of this selection.")
    }

    private func exchange(_ command: UInt8, _ payload: [UInt8], expected: UInt8,
                          seconds: Double = 3, prefix: Data = Data()) async throws -> [UInt8] {
        try await connection.send(prefix + Packet(command, payload).encoded)
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while ProcessInfo.processInfo.systemUptime < deadline {
            try Task.checkCancellation()
            packets.append(try connection.receive())
            while let packet = packets.next() {
                if packet.command == expected { return packet.payload }
                if packet.command == 0x00 { throw PrinterCommandError.unsupported }
                if packet.command == 0xdb {
                    throw LabelError("The printer rejected a command. Check the label roll and close the lid.")
                }
            }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        throw PrinterTimeout(command: command)
    }
}

private enum PrinterCommandError: LocalizedError {
    case unsupported

    var errorDescription: String? { "The printer does not support the requested command." }
}

private struct PrinterTimeout: LocalizedError {
    let command: UInt8
    var errorDescription: String? {
        "Printer response timed out (command \(String(command, radix: 16, uppercase: true)))."
    }
}

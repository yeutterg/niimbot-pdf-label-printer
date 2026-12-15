import CoreBluetooth
import Darwin
import Foundation

@MainActor
final class BluetoothConnection: NSObject, PrinterConnection,
                                 @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    struct Device: Identifiable {
        let id: UUID
        let name: String
    }

    private let serviceID = CBUUID(string: "E7810A71-73AE-499D-8C15-FAA9AEF0C3F2")
    private let characteristicID = CBUUID(string: "BEF8D6C9-9C21-4C9E-B632-BD58C1009F9F")
    private lazy var manager = CBCentralManager(delegate: self, queue: nil)
    private var devices: [UUID: CBPeripheral] = [:]
    private var peripheral: CBPeripheral?
    private var characteristic: CBCharacteristic?
    private var inbox = Data()
    private var failure: LabelError?
    private var scanning = false
    var onDevice: ((Device) -> Void)?
    var onStatus: ((String) -> Void)?

    var writeSize: Int {
        min(240, peripheral?.maximumWriteValueLength(for: .withoutResponse) ?? 20)
    }

    func scan() {
        devices.removeAll()
        scanning = true
        scanIfReady()
    }

    private func scanIfReady() {
        guard scanning else { return }
        switch manager.state {
        case .poweredOn:
            manager.scanForPeripherals(withServices: nil)
            onStatus?("Looking for NIIMBOT M2_H printers…")
        case .unauthorized: onStatus?("Allow Bluetooth access in System Settings.")
        case .poweredOff: onStatus?("Turn on Bluetooth to find the printer.")
        case .unsupported: onStatus?("Bluetooth Low Energy is unavailable on this Mac.")
        default: break
        }
    }

    func stopScan() {
        if scanning && manager.state == .poweredOn { manager.stopScan() }
        scanning = false
    }

    func open(_ id: UUID) async throws {
        stopScan()
        guard let selected = devices[id] else { throw LabelError("Scan again to find the printer.") }
        peripheral = selected
        selected.delegate = self
        manager.connect(selected)
        let deadline = ProcessInfo.processInfo.systemUptime + 12
        while characteristic?.isNotifying != true {
            if let failure { throw failure }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw LabelError("Bluetooth connection timed out. Quit other NIIMBOT apps and try again.")
            }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    func send(_ bytes: Data) async throws {
        guard let peripheral, let characteristic else { throw LabelError("Bluetooth disconnected.") }
        let chunkSize = max(1, writeSize)
        for offset in stride(from: 0, to: bytes.count, by: chunkSize) {
            let deadline = ProcessInfo.processInfo.systemUptime + 3
            while !peripheral.canSendWriteWithoutResponse {
                if let failure { throw failure }
                guard ProcessInfo.processInfo.systemUptime < deadline else {
                    throw LabelError("Bluetooth stopped accepting data.")
                }
                try await Task.sleep(nanoseconds: 8_000_000)
            }
            try Task.checkCancellation()
            if let failure { throw failure }
            let chunk = bytes.dropFirst(offset).prefix(chunkSize)
            peripheral.writeValue(Data(chunk), for: characteristic, type: .withoutResponse)
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func receive() throws -> Data {
        if let failure { throw failure }
        let bytes = inbox
        inbox.removeAll(keepingCapacity: true)
        return bytes
    }

    func close() {
        stopScan()
        if let peripheral { manager.cancelPeripheralConnection(peripheral) }
        peripheral = nil
        characteristic = nil
        inbox.removeAll()
        failure = nil
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if peripheral != nil && central.state != .poweredOn {
            failure = LabelError("Bluetooth became unavailable.")
        }
        scanIfReady()
    }

    func centralManager(_ central: CBCentralManager, didDiscover device: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? device.name ?? ""
        guard name.uppercased().hasPrefix("M2"), devices[device.identifier] == nil else { return }
        devices[device.identifier] = device
        onDevice?(Device(id: device.identifier, name: name))
    }

    func centralManager(_ central: CBCentralManager, didConnect device: CBPeripheral) {
        guard device === peripheral else { return }
        device.discoverServices([serviceID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect device: CBPeripheral, error: Error?) {
        guard device === peripheral else { return }
        failure = LabelError(error?.localizedDescription ?? "Bluetooth connection failed.")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral device: CBPeripheral, error: Error?) {
        guard device === peripheral else { return }
        failure = LabelError(error?.localizedDescription ?? "Bluetooth disconnected.")
    }

    func peripheral(_ device: CBPeripheral, didDiscoverServices error: Error?) {
        guard device === peripheral else { return }
        guard error == nil, let service = device.services?.first(where: { $0.uuid == serviceID }) else {
            failure = LabelError("The NIIMBOT Bluetooth service is unavailable.")
            return
        }
        device.discoverCharacteristics([characteristicID], for: service)
    }

    func peripheral(_ device: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard device === peripheral else { return }
        guard error == nil,
              let channel = service.characteristics?.first(where: { $0.uuid == characteristicID }),
              channel.properties.contains(.writeWithoutResponse), channel.properties.contains(.notify) else {
            failure = LabelError("The NIIMBOT Bluetooth data channel is unavailable.")
            return
        }
        characteristic = channel
        device.setNotifyValue(true, for: channel)
    }

    func peripheral(_ device: CBPeripheral, didUpdateNotificationStateFor channel: CBCharacteristic, error: Error?) {
        if device === peripheral, let error { failure = LabelError(error.localizedDescription) }
    }

    func peripheral(_ device: CBPeripheral, didUpdateValueFor channel: CBCharacteristic, error: Error?) {
        guard device === peripheral, channel === characteristic else { return }
        if let error { failure = LabelError(error.localizedDescription) }
        if let bytes = channel.value { inbox.append(bytes) }
    }
}

@MainActor
final class USBConnection: PrinterConnection {
    private var port: Int32
    let writeSize = 960

    static func ports() -> [String] {
        let devices = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
        return devices.filter {
            let name = $0.lowercased()
            return name.hasPrefix("cu.") && ["usb", "niimbot", "m2_h"].contains(where: name.contains)
        }.sorted().map { "/dev/" + $0 }
    }

    init(path: String) throws {
        guard Self.ports().contains(path) else { throw LabelError("That USB serial port is unavailable.") }
        port = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard port >= 0 else { throw LabelError("Could not open the USB port. Quit other printer apps and retry.") }
        do {
            var settings = termios()
            guard ioctl(port, TIOCEXCL) == 0, tcgetattr(port, &settings) == 0 else {
                throw LabelError("The USB port is busy or unavailable.")
            }
            cfmakeraw(&settings)
            settings.c_cflag |= tcflag_t(CLOCAL | CREAD)
            guard cfsetspeed(&settings, speed_t(B115200)) == 0,
                  tcsetattr(port, TCSANOW, &settings) == 0,
                  tcflush(port, TCIOFLUSH) == 0 else {
                throw LabelError("The USB serial port could not be configured.")
            }
        } catch {
            close()
            throw error
        }
    }

    func send(_ bytes: Data) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        var offset = 0
        while offset < bytes.count {
            try Task.checkCancellation()
            let count = bytes.withUnsafeBytes { raw in
                Darwin.write(port, raw.baseAddress?.advanced(by: offset), raw.count - offset)
            }
            if count > 0 { offset += count; continue }
            guard count == 0 || [EAGAIN, EINTR].contains(errno) else {
                throw LabelError("The USB printer disconnected while sending.")
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw LabelError("The USB printer stopped accepting data.")
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // Give the serial port time to put this batch of bytes on the wire (8N1).
        try await Task.sleep(nanoseconds: 10_000_000 + UInt64(bytes.count) * 87_000)
    }

    func receive() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = bytes.withUnsafeMutableBytes { Darwin.read(port, $0.baseAddress, $0.count) }
        if count > 0 { return Data(bytes.prefix(count)) }
        if count == 0 || [EAGAIN, EINTR].contains(errno) { return Data() }
        throw LabelError("The USB printer disconnected.")
    }

    func close() {
        if port >= 0 { _ = Darwin.close(port); port = -1 }
    }
}

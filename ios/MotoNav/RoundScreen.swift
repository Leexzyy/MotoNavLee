import Combine
import CoreBluetooth
import Foundation

final class RoundScreen: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published private(set) var status = "未连接"
    @Published private(set) var devices: [CBPeripheral] = []
    @Published private(set) var connected = false
    @Published private(set) var battery: Int?
    @Published private(set) var linkReady = false

    private let service = CBUUID(string: "6e400001-b5a3-f393-e0a9-e50e24dcca9e")
    private let rxID = CBUUID(string: "6e400002-b5a3-f393-e0a9-e50e24dcca9e")
    private let txID = CBUUID(string: "6e400003-b5a3-f393-e0a9-e50e24dcca9e")
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var receiver: CBCharacteristic?
    private var pending: [(String, Data)] = []
    private var sending = false
    private var wantsScan = false
    private var target: UUID?
    private var heartbeat: Timer?
    private var desiredBrightness: Int?
    private struct Transfer {
        let data: Data
        var id = UInt8.random(in: 0...255)
        var attempts = 0
        var acknowledged = false
    }
    private var transfers: [ScreenProtocol.Layer: Transfer] = [:]

    func scan() {
        wantsScan = true
        devices = []
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main,
                                       options: [CBCentralManagerOptionRestoreIdentifierKey: "MotoNavRoundScreen"])
        } else if let central {
            centralManagerDidUpdateState(central)
        }
    }

    func connect(_ device: CBPeripheral) {
        central?.stopScan()
        wantsScan = false
        target = device.identifier
        peripheral = device
        status = "正在连接圆屏"
        central?.connect(device)
    }

    func disconnect() {
        target = nil
        wantsScan = false
        central?.stopScan()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        resetLink()
        status = "未连接"
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if wantsScan {
                central.scanForPeripherals(withServices: [service])
                status = "正在搜索 MotoNav 圆屏"
            }
        case .poweredOff:
            resetLink()
            status = "请打开蓝牙"
        case .unauthorized: status = "请在系统设置中允许蓝牙"
        case .unsupported: status = "此设备不支持蓝牙低功耗"
        default: break
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let device = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first else { return }
        peripheral = device
        target = device.identifier
        if device.state == .connected { centralManager(central, didConnect: device) }
    }

    func centralManager(_ central: CBCentralManager, didDiscover device: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        if !devices.contains(where: { $0.identifier == device.identifier }) { devices.append(device) }
    }

    func centralManager(_ central: CBCentralManager, didConnect device: CBPeripheral) {
        guard target == device.identifier else { central.cancelPeripheralConnection(device); return }
        device.delegate = self
        connected = true
        status = "正在发现圆屏服务"
        device.discoverServices([service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect device: CBPeripheral, error: Error?) {
        resetLink()
        target = nil
        status = "连接失败，请重新搜索"
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral device: CBPeripheral, error: Error?) {
        resetLink()
        if target == device.identifier {
            status = "圆屏已断开，正在重连"
            central.connect(device)
        } else {
            status = "未连接"
        }
    }

    private func resetLink() {
        connected = false
        linkReady = false
        receiver = nil
        battery = nil
        sending = false
        pending.removeAll()
        heartbeat?.invalidate()
        heartbeat = nil
    }

    func peripheral(_ device: CBPeripheral, didDiscoverServices error: Error?) {
        guard let uart = device.services?.first(where: { $0.uuid == service }), error == nil else {
            status = "未找到 MotoNav 蓝牙服务"
            return
        }
        device.discoverCharacteristics([rxID, txID], for: uart)
    }

    func peripheral(_ device: CBPeripheral, didDiscoverCharacteristicsFor uart: CBService, error: Error?) {
        guard error == nil, let items = uart.characteristics,
              let rx = items.first(where: { $0.uuid == rxID }),
              let tx = items.first(where: { $0.uuid == txID }) else {
            status = "圆屏缺少数据通道"
            return
        }
        receiver = rx
        status = "等待配对，请查看圆屏上的配对码"
        device.setNotifyValue(true, for: tx)
    }

    func peripheral(_ device: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, characteristic.isNotifying, let receiver else { return }
        device.writeValue(Data("P".utf8), for: receiver, type: .withResponse)
    }

    func peripheral(_ device: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value,
              let message = String(data: data, encoding: .utf8) else { return }
        let fields = message.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",")
        if fields == ["U", "1"], !linkReady {
            linkReady = true
            status = "圆屏已配对"
            if let desiredBrightness { brightness(desiredBrightness) }
            restartTransfers()
            heartbeat = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
                self?.send("P", key: "heartbeat")
                self?.enqueueTransfers()
            }
        } else if fields.count >= 2, fields[0] == "V" {
            battery = Int(fields[1]).flatMap { (0...100).contains($0) ? $0 : nil }
        } else if fields.count == 3, fields[0] == "K",
                  let type = UInt8(fields[1]), let layer = ScreenProtocol.Layer(rawValue: type),
                  let id = UInt8(fields[2]), transfers[layer]?.id == id {
            transfers[layer]?.acknowledged = true
            pending.removeAll { $0.0 == layer.queueKey }
            enqueueTransfers()
        } else if fields.count >= 3, fields[0] == "T", fields[1] == "M" {
            send("#ZACK,5", key: "music-ack")
        }
    }

    func peripheral(_ device: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if error != nil, linkReady {
            status = "圆屏写入失败"
        }
        sending = false
        pump()
    }

    func brightness(_ value: Int) {
        desiredBrightness = value
        send("#b,\(value)", key: "brightness")
    }

    func send(_ message: String, key: String) {
        guard linkReady else { return }
        pending.removeAll { $0.0 == key }
        pending.insert((key, Data(message.utf8)), at: pending.firstIndex { $0.0 == "route" || $0.0 == "basemap" } ?? pending.endIndex)
        pump()
    }

    func setRoute(_ data: Data?) { setLayer(.route, data: data) }
    func setBasemap(_ data: Data?) { setLayer(.map, data: data) }

    private func setLayer(_ layer: ScreenProtocol.Layer, data: Data?) {
        pending.removeAll { $0.0 == layer.queueKey }
        let previous = transfers[layer]
        transfers[layer] = data.map { bytes in
            var transfer = Transfer(data: bytes)
            if let previous { transfer.id = previous.id &+ 1 }
            return transfer
        }
        enqueueTransfers()
    }

    private func restartTransfers() {
        for layer in ScreenProtocol.Layer.allCases {
            guard var transfer = transfers[layer] else { continue }
            transfer.id &+= 1
            transfer.attempts = 0
            transfer.acknowledged = false
            transfers[layer] = transfer
        }
        enqueueTransfers()
    }

    private func enqueueTransfers() {
        guard linkReady, let peripheral else { return }
        let mtu = min(peripheral.maximumWriteValueLength(for: .withResponse),
                      peripheral.maximumWriteValueLength(for: .withoutResponse))
        for layer in ScreenProtocol.Layer.allCases {
            guard var transfer = transfers[layer], !transfer.acknowledged, transfer.attempts < 3,
                  !pending.contains(where: { $0.0 == layer.queueKey }) else { continue }
            let packets = ScreenProtocol.packets(transfer.data, layer: layer, id: transfer.id, mtu: mtu)
            transfer.attempts += 1
            transfers[layer] = transfer
            pending.append(contentsOf: packets.map { (layer.queueKey, $0) })
        }
        pump()
    }

    private func pump() {
        guard !sending, linkReady, !pending.isEmpty, let peripheral, let receiver else { return }
        let next = pending.removeFirst().1
        guard next.count <= peripheral.maximumWriteValueLength(for: .withResponse) else { return }
        sending = true
        peripheral.writeValue(next, for: receiver, type: .withResponse)
    }
}

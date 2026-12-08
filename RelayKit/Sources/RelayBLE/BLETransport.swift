@preconcurrency import CoreBluetooth
import Foundation
import RelayCore

/// Carries RelayCore's chunks between two phones over Bluetooth LE.
///
/// Every phone plays both roles at once:
/// - peripheral: advertises the service, so other phones can find it;
/// - central: scans for the service and connects to phones it finds.
/// Whichever side connects first, chunks then flow both ways on that link. If both sides connect,
/// there are two links; the protocol is safe against that (see `RelayNode`).
///
/// All CoreBluetooth state is touched only on `queue`.
public final class BLETransport: NSObject, @unchecked Sendable {
    public static let serviceUUID = CBUUID(string: "3321461F-0505-404A-BAF7-B73F3F665D3A")
    /// The central writes chunks here (write with response, so the stack applies back-pressure).
    static let inboxUUID = CBUUID(string: "5382911B-052E-4F1F-80FD-63A73CE0CE14")
    /// The peripheral sends chunks here (notify).
    static let outboxUUID = CBUUID(string: "0308096A-3CD0-47DF-9D1E-488AB5D4EC75")
    /// An attribute value cannot be longer than this, whatever the negotiated packet size.
    static let maxAttributeLength = 512

    private enum Event: Sendable {
        case opened(id: String, maxChunkSize: Int, send: @Sendable (Data) -> Void)
        case received(id: String, chunk: Data)
        case closed(id: String)
    }

    private let queue = DispatchQueue(label: "relay.ble")
    private let node: RelayNode
    private let log: @Sendable (String) -> Void
    private let events: AsyncStream<Event>.Continuation
    private var pump: Task<Void, Never>?

    private var central: CBCentralManager?
    private var peripheralManager: CBPeripheralManager?

    // Central role
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var inboxes: [UUID: CBCharacteristic] = [:]
    private var writeQueues: [UUID: [Data]] = [:]
    private var writing: Set<UUID> = []
    private var openAsCentral: Set<UUID> = []

    // Peripheral role
    private var outbox: CBMutableCharacteristic?
    private var subscribers: [UUID: CBCentral] = [:]
    private var notifyQueue: [(chunk: Data, central: UUID)] = []

    public init(node: RelayNode, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.node = node
        self.log = log
        let (stream, continuation) = AsyncStream<Event>.makeStream()
        self.events = continuation
        super.init()
        // One consumer, so the node sees link events in the order Bluetooth produced them.
        pump = Task {
            for await event in stream {
                switch event {
                case let .opened(id, maxChunkSize, send):
                    await node.linkOpened(id: id, maxChunkSize: maxChunkSize, send: send)
                case let .received(id, chunk):
                    await node.linkReceived(id: id, chunk: chunk)
                case let .closed(id):
                    await node.linkClosed(id: id)
                }
            }
        }
    }

    /// Start advertising and scanning. Call once; the system shows the Bluetooth permission prompt here.
    public func start() {
        queue.async { [self] in
            guard central == nil else { return }
            var centralOptions: [String: Any] = [:]
            var peripheralOptions: [String: Any] = [:]
            #if os(iOS)
            // Lets iOS relaunch the app in the background when a known phone comes back in range.
            centralOptions[CBCentralManagerOptionRestoreIdentifierKey] = "relay.central"
            peripheralOptions[CBPeripheralManagerOptionRestoreIdentifierKey] = "relay.peripheral"
            #endif
            central = CBCentralManager(delegate: self, queue: queue, options: centralOptions)
            peripheralManager = CBPeripheralManager(delegate: self, queue: queue, options: peripheralOptions)
        }
    }

    private static func centralLinkID(_ id: UUID) -> String { "c:\(id.uuidString)" }
    private static func peripheralLinkID(_ id: UUID) -> String { "p:\(id.uuidString)" }

    private static func describe(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOn: "on"
        case .poweredOff: "off"
        case .unauthorized: "not allowed (check Settings > Privacy > Bluetooth)"
        case .unsupported: "not supported on this device"
        case .resetting: "resetting"
        default: "unknown"
        }
    }
}

// MARK: - Central role: find other phones and connect to them

extension BLETransport: CBCentralManagerDelegate, CBPeripheralDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        log("Bluetooth (scanning side): \(Self.describe(central.state))")
        guard central.state == .poweredOn else {
            for id in openAsCentral { events.yield(.closed(id: Self.centralLinkID(id))) }
            openAsCentral.removeAll()
            return
        }
        central.scanForPeripherals(withServices: [Self.serviceUUID])
        // Phones handed back by state restoration, or known from before Bluetooth was toggled.
        for peripheral in peripherals.values {
            if peripheral.state == .connected {
                peripheral.discoverServices([Self.serviceUUID])
            } else {
                central.connect(peripheral)
            }
        }
    }

    public func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        for peripheral in restored {
            peripheral.delegate = self
            peripherals[peripheral.identifier] = peripheral
        }
        log("Restored by iOS with \(restored.count) known phone(s)")
    }

    public func centralManager(
        _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any], rssi RSSI: NSNumber
    ) {
        guard peripherals[peripheral.identifier] == nil else { return }
        peripherals[peripheral.identifier] = peripheral
        peripheral.delegate = self
        log("Found a phone (signal \(RSSI) dBm), connecting")
        // A connection request does not time out: if the phone walks away and comes back, it completes then.
        central.connect(peripheral)
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([Self.serviceUUID])
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        log("Could not connect: \(error?.localizedDescription ?? "no reason given")")
        central.connect(peripheral)
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let id = peripheral.identifier
        inboxes[id] = nil
        writeQueues[id] = nil
        writing.remove(id)
        if openAsCentral.remove(id) != nil {
            events.yield(.closed(id: Self.centralLinkID(id)))
            log("Phone went out of range")
        }
        if central.state == .poweredOn { central.connect(peripheral) }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else { return }
        peripheral.discoverCharacteristics([Self.inboxUUID, Self.outboxUUID], for: service)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for characteristic in service.characteristics ?? [] {
            if characteristic.uuid == Self.inboxUUID { inboxes[peripheral.identifier] = characteristic }
            if characteristic.uuid == Self.outboxUUID { peripheral.setNotifyValue(true, for: characteristic) }
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?
    ) {
        let id = peripheral.identifier
        guard characteristic.uuid == Self.outboxUUID, characteristic.isNotifying, inboxes[id] != nil,
              !openAsCentral.contains(id)
        else { return }
        openAsCentral.insert(id)
        let maxChunkSize = min(peripheral.maximumWriteValueLength(for: .withResponse), Self.maxAttributeLength)
        log("Link open (we connected), \(maxChunkSize) bytes per packet")
        events.yield(.opened(id: Self.centralLinkID(id), maxChunkSize: maxChunkSize) { [weak self] chunk in
            guard let self else { return }
            self.queue.async { self.enqueueWrite(chunk, to: id) }
        })
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == Self.outboxUUID, let chunk = characteristic.value else { return }
        events.yield(.received(id: Self.centralLinkID(peripheral.identifier), chunk: chunk))
    }

    private func enqueueWrite(_ chunk: Data, to id: UUID) {
        writeQueues[id, default: []].append(chunk)
        writeNext(to: id)
    }

    /// One write at a time: the next goes out when the phone confirms the last.
    private func writeNext(to id: UUID) {
        guard !writing.contains(id), let peripheral = peripherals[id], let inbox = inboxes[id],
              peripheral.state == .connected, var pending = writeQueues[id], !pending.isEmpty
        else { return }
        let chunk = pending.removeFirst()
        writeQueues[id] = pending
        writing.insert(id)
        peripheral.writeValue(chunk, for: inbox, type: .withResponse)
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        writing.remove(peripheral.identifier)
        if let error { log("Write failed: \(error.localizedDescription)") }
        writeNext(to: peripheral.identifier)
    }
}

// MARK: - Peripheral role: be found by other phones

extension BLETransport: CBPeripheralManagerDelegate {
    public func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        log("Bluetooth (advertising side): \(Self.describe(peripheral.state))")
        guard peripheral.state == .poweredOn else {
            for id in subscribers.keys { events.yield(.closed(id: Self.peripheralLinkID(id))) }
            subscribers.removeAll()
            notifyQueue.removeAll()
            return
        }
        if outbox == nil {
            let inbox = CBMutableCharacteristic(
                type: Self.inboxUUID, properties: [.write], value: nil, permissions: [.writeable])
            let outbox = CBMutableCharacteristic(
                type: Self.outboxUUID, properties: [.notify], value: nil, permissions: [.readable])
            let service = CBMutableService(type: Self.serviceUUID, primary: true)
            service.characteristics = [inbox, outbox]
            self.outbox = outbox
            peripheral.add(service)
        } else {
            startAdvertising(peripheral)
        }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, willRestoreState dict: [String: Any]) {
        let services = dict[CBPeripheralManagerRestoredStateServicesKey] as? [CBMutableService] ?? []
        let characteristics = services.flatMap { $0.characteristics ?? [] }
        outbox = characteristics.first { $0.uuid == Self.outboxUUID } as? CBMutableCharacteristic
        for central in outbox?.subscribedCentrals ?? [] { subscribers[central.identifier] = central }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error {
            log("Could not publish the service: \(error.localizedDescription)")
            return
        }
        startAdvertising(peripheral)
    }

    private func startAdvertising(_ peripheral: CBPeripheralManager) {
        guard !peripheral.isAdvertising else { return }
        peripheral.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID],
            CBAdvertisementDataLocalNameKey: "Relay",
        ])
    }

    public func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        log(error.map { "Could not advertise: \($0.localizedDescription)" } ?? "Advertising")
    }

    public func peripheralManager(
        _ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic
    ) {
        guard characteristic.uuid == Self.outboxUUID else { return }
        let id = central.identifier
        subscribers[id] = central
        let maxChunkSize = min(central.maximumUpdateValueLength, Self.maxAttributeLength)
        log("Link open (they connected), \(maxChunkSize) bytes per packet")
        events.yield(.opened(id: Self.peripheralLinkID(id), maxChunkSize: maxChunkSize) { [weak self] chunk in
            guard let self else { return }
            self.queue.async {
                self.notifyQueue.append((chunk, id))
                self.drainNotifications()
            }
        })
    }

    public func peripheralManager(
        _ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic
    ) {
        let id = central.identifier
        guard subscribers.removeValue(forKey: id) != nil else { return }
        notifyQueue.removeAll { $0.central == id }
        events.yield(.closed(id: Self.peripheralLinkID(id)))
        log("Phone disconnected")
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for request in requests where request.characteristic.uuid == Self.inboxUUID {
            if let chunk = request.value {
                events.yield(.received(id: Self.peripheralLinkID(request.central.identifier), chunk: chunk))
            }
        }
        if let first = requests.first { peripheral.respond(to: first, withResult: .success) }
    }

    /// `updateValue` returns false when the system's send queue is full; it calls back when there is room.
    private func drainNotifications() {
        guard let peripheralManager, let outbox else { return }
        while let next = notifyQueue.first {
            guard let central = subscribers[next.central] else {
                notifyQueue.removeFirst()
                continue
            }
            guard peripheralManager.updateValue(next.chunk, for: outbox, onSubscribedCentrals: [central]) else { return }
            notifyQueue.removeFirst()
        }
    }

    public func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        drainNotifications()
    }
}

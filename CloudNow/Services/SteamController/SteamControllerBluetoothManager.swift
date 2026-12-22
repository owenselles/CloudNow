@preconcurrency import CoreBluetooth
import Foundation
@preconcurrency import GameController
import os.log

private nonisolated let steamControllerLog = Logger(
    subsystem: "com.owenselles.CloudNow2",
    category: "SteamController"
)

/// Discovery and connection lifecycle for Steam Controllers. `SteamControllerSupport` owns it.
nonisolated protocol SteamControllerConnecting: AnyObject, Sendable {
    func start()
    func stop()
    /// Looks for controllers in Bluetooth pairing mode for a limited time.
    func scanForControllers()
    /// Reconnects controllers tvOS already holds and, when none is connected, scans again.
    func refresh()
}

/// Connects to 2026 Steam Controllers over Bluetooth LE and bridges each one into
/// `BridgedControllerRegistry` as a GameController extended gamepad.
///
/// A controller that tvOS already connected is found through
/// `retrieveConnectedPeripherals(withServices:)`; a controller in pairing mode is found by a
/// time-limited scan. Subscribing to the input characteristic triggers the system pairing
/// prompt when needed. The first input report marks the controller ready; CloudNow then turns
/// off the controller's keyboard-and-mouse mode and keeps it off while connected.
final nonisolated class SteamControllerBluetoothManager: NSObject, SteamControllerConnecting, @unchecked Sendable {
    static let scanDuration: TimeInterval = 20
    static let connectedPeripheralPollInterval: TimeInterval = 2
    /// Stops re-subscribing after about a minute so a declined pairing request is not repeated.
    static let maximumSubscribeAttempts = 30
    /// The controller restores keyboard-and-mouse mode after a few seconds without a refresh.
    static let lizardModeRefreshInterval: TimeInterval = 3
    /// The controller stops rumbling about 50 ms after the last rumble report.
    static let rumbleRefreshInterval: TimeInterval = 0.04

    private static let serviceUUID = CBUUID(string: SteamControllerBluetooth.serviceUUID)
    private static let deviceInformationServiceUUID = CBUUID(
        string: SteamControllerBluetooth.deviceInformationServiceUUID
    )
    private static let stateCharacteristicUUID = CBUUID(string: SteamControllerBluetooth.stateCharacteristicUUID)
    private static let timestampedStateCharacteristicUUID = CBUUID(
        string: SteamControllerBluetooth.timestampedStateCharacteristicUUID
    )
    private static let reportCharacteristicUUID = CBUUID(string: SteamControllerBluetooth.reportCharacteristicUUID)
    private static let rumbleCharacteristicUUID = CBUUID(string: SteamControllerBluetooth.rumbleCharacteristicUUID)
    private static let firstGenerationInputCharacteristicUUID = CBUUID(
        string: SteamControllerBluetooth.firstGenerationInputCharacteristicUUID
    )

    private let queue = DispatchQueue(label: "com.cloudnow.steam-controller", qos: .userInteractive)
    private let registry: BridgedControllerRegistry

    // State below is confined to `queue`.
    private var central: CBCentralManager?
    private var connections: [UUID: SteamControllerConnection] = [:]
    /// Devices positively identified as unsupported (the 2015 model, or no 2026 input
    /// characteristic). Cleared on `stop()` so a later start retries them.
    private var unsupportedPeripherals: Set<UUID> = []
    /// Controllers whose pairing was not completed, so CloudNow does not prompt again until the
    /// user turns the setting on again or a new scan starts.
    private var abandonedPairings: Set<UUID> = []
    private var pollTimer: DispatchSourceTimer?
    private var scanTimeout: DispatchWorkItem?
    private var scanRequested = false

    init(registry: BridgedControllerRegistry = .shared) {
        self.registry = registry
        super.init()
    }

    func start() {
        queue.async { [self] in
            guard central == nil else { return }
            central = CBCentralManager(
                delegate: self,
                queue: queue,
                options: [CBCentralManagerOptionShowPowerAlertKey: false]
            )
            startPollTimer()
        }
    }

    func stop() {
        queue.async { [self] in
            pollTimer?.cancel()
            pollTimer = nil
            stopScan()
            scanRequested = false
            unsupportedPeripherals.removeAll()
            abandonedPairings.removeAll()
            for identifier in Array(connections.keys) {
                disconnect(identifier, cancelPeripheral: true)
            }
            central?.delegate = nil
            central = nil
        }
    }

    func scanForControllers() {
        queue.async { [self] in
            abandonedPairings.removeAll()
            scanRequested = true
            startScanIfPossible()
        }
    }

    func refresh() {
        queue.async { [self] in
            guard central != nil else { return }
            connectSystemConnectedControllers()
            if !connections.values.contains(where: \.isReady) {
                scanRequested = true
                startScanIfPossible()
            }
        }
    }

    // MARK: Discovery

    private func startPollTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + Self.connectedPeripheralPollInterval,
            repeating: Self.connectedPeripheralPollInterval
        )
        timer.setEventHandler { [weak self] in
            self?.connectSystemConnectedControllers()
            self?.retryPendingSubscriptions()
        }
        pollTimer = timer
        timer.resume()
    }

    /// Connects to Steam Controllers that tvOS already holds a Bluetooth connection to.
    private func connectSystemConnectedControllers() {
        guard let central, central.state == .poweredOn else { return }
        let peripherals = central.retrieveConnectedPeripherals(
            withServices: [Self.deviceInformationServiceUUID, Self.serviceUUID]
        )
        for peripheral in peripherals where SteamControllerBluetooth.isSteamControllerName(peripheral.name) {
            connect(peripheral)
        }
    }

    /// Subscribing fails until the user accepts a pending pairing request. Retries run only from
    /// the poll timer, and stop after about a minute so a declined request is not repeated.
    private func retryPendingSubscriptions() {
        for connection in Array(connections.values) where !connection.isReady && !connection.isSubscribed {
            guard let input = connection.inputCharacteristic else { continue }
            guard connection.subscribeAttempts < Self.maximumSubscribeAttempts else {
                steamControllerLog.info("[SteamController] pairing not completed; giving up")
                abandonedPairings.insert(connection.peripheral.identifier)
                disconnect(connection.peripheral.identifier, cancelPeripheral: true)
                continue
            }
            connection.subscribeAttempts += 1
            connection.peripheral.setNotifyValue(true, for: input)
        }
    }

    private func startScanIfPossible() {
        guard scanRequested, let central, central.state == .poweredOn else { return }
        scanRequested = false
        scanTimeout?.cancel()
        if !central.isScanning {
            // The Valve service UUID does not fit in the advertising packet, so filter by name.
            central.scanForPeripherals(withServices: nil, options: nil)
            steamControllerLog.info("[SteamController] scanning for controllers")
        }
        let timeout = DispatchWorkItem { [weak self] in
            self?.stopScan()
        }
        scanTimeout = timeout
        queue.asyncAfter(deadline: .now() + Self.scanDuration, execute: timeout)
    }

    private func stopScan() {
        scanTimeout?.cancel()
        scanTimeout = nil
        if let central, central.state == .poweredOn, central.isScanning {
            central.stopScan()
        }
    }

    private func connect(_ peripheral: CBPeripheral) {
        guard let central,
              central.state == .poweredOn,
              connections[peripheral.identifier] == nil,
              !unsupportedPeripherals.contains(peripheral.identifier),
              !abandonedPairings.contains(peripheral.identifier)
        else {
            return
        }
        let connection = SteamControllerConnection(peripheral: peripheral, queue: queue)
        connections[peripheral.identifier] = connection
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
        steamControllerLog.info("[SteamController] connecting")
    }

    private func disconnect(_ identifier: UUID, cancelPeripheral: Bool) {
        guard let connection = connections.removeValue(forKey: identifier) else { return }
        connection.invalidate()
        if connection.isReady {
            registry.unregister(connection.bridge.controller)
        }
        if cancelPeripheral {
            connection.peripheral.delegate = nil
            central?.cancelPeripheralConnection(connection.peripheral)
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension SteamControllerBluetoothManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            connectSystemConnectedControllers()
            if connections.isEmpty {
                scanRequested = true
            }
            startScanIfPossible()
        case .poweredOff, .resetting, .unauthorized, .unsupported:
            steamControllerLog.info("[SteamController] Bluetooth unavailable state=\(central.state.rawValue, privacy: .public)")
            for identifier in Array(connections.keys) {
                disconnect(identifier, cancelPeripheral: false)
            }
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    func centralManager(
        _: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi _: NSNumber
    ) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
        guard SteamControllerBluetooth.isSteamControllerName(name) else { return }
        connect(peripheral)
    }

    func centralManager(_: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) {
        steamControllerLog.warning("[SteamController] connection failed: \(String(describing: error), privacy: .private)")
        disconnect(peripheral.identifier, cancelPeripheral: false)
    }

    func centralManager(
        _: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error _: (any Error)?
    ) {
        steamControllerLog.info("[SteamController] disconnected")
        let wasPaired = connections[peripheral.identifier].map { $0.isReady || $0.isSubscribed } ?? false
        disconnect(peripheral.identifier, cancelPeripheral: false)
        if wasPaired {
            // A connection request does not time out, so the controller reconnects when it
            // turns back on. `stop()` cancels the pending request.
            connect(peripheral)
        }
    }
}

// MARK: - CBPeripheralDelegate

extension SteamControllerBluetoothManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            steamControllerLog.warning("[SteamController] Valve service not found")
            if error == nil {
                unsupportedPeripherals.insert(peripheral.identifier)
            }
            disconnect(peripheral.identifier, cancelPeripheral: true)
            return
        }
        peripheral.discoverCharacteristics(nil, for: service)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: (any Error)?
    ) {
        guard let connection = connections[peripheral.identifier] else { return }
        let characteristics = service.characteristics ?? []
        func characteristic(_ uuid: CBUUID) -> CBCharacteristic? {
            characteristics.first { $0.uuid == uuid }
        }

        // Both reports carry the fields CloudNow reads. SDL uses whichever it finds last; prefer
        // the newer 0x47 report when both are present.
        connection.inputCharacteristic = characteristic(Self.timestampedStateCharacteristicUUID)
            ?? characteristic(Self.stateCharacteristicUUID)
        connection.reportCharacteristic = characteristic(Self.reportCharacteristicUUID)
        connection.rumbleCharacteristic = characteristic(Self.rumbleCharacteristicUUID)

        guard let input = connection.inputCharacteristic else {
            if error == nil {
                // A complete characteristic list without a 2026 input report, such as the 2015
                // Steam Controller, which uses a different report format.
                let isFirstGeneration = characteristic(Self.firstGenerationInputCharacteristicUUID) != nil
                steamControllerLog.warning("[SteamController] unsupported controller model (2015: \(isFirstGeneration, privacy: .public))")
                unsupportedPeripherals.insert(peripheral.identifier)
            } else {
                steamControllerLog.warning("[SteamController] characteristic discovery failed")
            }
            disconnect(peripheral.identifier, cancelPeripheral: true)
            return
        }
        peripheral.setNotifyValue(true, for: input)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
        if let error {
            steamControllerLog.info("[SteamController] input subscription pending: \(String(describing: error), privacy: .private)")
            return
        }
        guard let connection = connections[peripheral.identifier],
              characteristic.uuid == connection.inputCharacteristic?.uuid
        else {
            return
        }
        // Input reports flow once the controller is used; the first one marks it ready.
        connection.isSubscribed = characteristic.isNotifying
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
        guard error == nil,
              let connection = connections[peripheral.identifier],
              characteristic.uuid == connection.inputCharacteristic?.uuid,
              let report = characteristic.value,
              let state = SteamControllerReportParser.state(from: report)
        else {
            return
        }

        if !connection.isReady {
            // The first report confirms that pairing finished and input is flowing.
            connection.activate()
            registry.register(connection.bridge.controller, rumbleOutput: connection)
            steamControllerLog.info("[SteamController] ready")
        }
        connection.bridge.apply(state)
    }
}

// MARK: - Connection

/// One connected controller. Mutable state is confined to the manager's queue; `setRumble`
/// is the only entry point called from other threads.
private final nonisolated class SteamControllerConnection: ControllerRumbleOutput, @unchecked Sendable {
    let peripheral: CBPeripheral
    let bridge = SteamControllerGamepadBridge()
    var inputCharacteristic: CBCharacteristic?
    var reportCharacteristic: CBCharacteristic?
    var rumbleCharacteristic: CBCharacteristic?
    var subscribeAttempts = 0
    var isSubscribed = false
    private(set) var isReady = false

    private let queue: DispatchQueue
    private var isInvalidated = false
    private var lizardModeTimer: DispatchSourceTimer?
    private var rumbleTimer: DispatchSourceTimer?
    private var rumbleLowFrequency: UInt16 = 0
    private var rumbleHighFrequency: UInt16 = 0

    init(peripheral: CBPeripheral, queue: DispatchQueue) {
        self.peripheral = peripheral
        self.queue = queue
    }

    func activate() {
        guard !isReady, !isInvalidated else { return }
        isReady = true
        writeLizardModeOff()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + SteamControllerBluetoothManager.lizardModeRefreshInterval,
            repeating: SteamControllerBluetoothManager.lizardModeRefreshInterval
        )
        timer.setEventHandler { [weak self] in
            self?.writeLizardModeOff()
        }
        lizardModeTimer = timer
        timer.resume()
    }

    func invalidate() {
        isInvalidated = true
        lizardModeTimer?.cancel()
        lizardModeTimer = nil
        rumbleTimer?.cancel()
        rumbleTimer = nil
        bridge.apply(.neutral)
    }

    func setRumble(lowFrequency: UInt16, highFrequency: UInt16) {
        queue.async { [weak self] in
            self?.updateRumble(lowFrequency: lowFrequency, highFrequency: highFrequency)
        }
    }

    private func updateRumble(lowFrequency: UInt16, highFrequency: UInt16) {
        guard isReady, !isInvalidated else { return }
        let changed = lowFrequency != rumbleLowFrequency || highFrequency != rumbleHighFrequency
        rumbleLowFrequency = lowFrequency
        rumbleHighFrequency = highFrequency
        if changed {
            writeRumble()
        }

        if lowFrequency == 0, highFrequency == 0 {
            rumbleTimer?.cancel()
            rumbleTimer = nil
        } else if rumbleTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(
                deadline: .now() + SteamControllerBluetoothManager.rumbleRefreshInterval,
                repeating: SteamControllerBluetoothManager.rumbleRefreshInterval
            )
            timer.setEventHandler { [weak self] in
                self?.writeRumble()
            }
            rumbleTimer = timer
            timer.resume()
        }
    }

    private func writeLizardModeOff() {
        guard let reportCharacteristic, peripheral.state == .connected else { return }
        peripheral.writeValue(
            SteamControllerCommand.disableLizardMode(),
            for: reportCharacteristic,
            type: .withResponse
        )
    }

    private func writeRumble() {
        guard let rumbleCharacteristic, peripheral.state == .connected else { return }
        peripheral.writeValue(
            SteamControllerCommand.rumble(
                lowFrequency: rumbleLowFrequency,
                highFrequency: rumbleHighFrequency
            ),
            for: rumbleCharacteristic,
            type: .withResponse
        )
    }
}

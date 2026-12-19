import Foundation
import CoreBluetooth
import Combine

protocol BLEPeripheralManagerDelegate: AnyObject {
    func peripheralManager(_ manager: BLEPeripheralManager, didSetupCharacteristics peripheral: CBPeripheral)
}

/// Pure, synchronous state machine for BLE OBD service and characteristic discovery.
/// Guarded by `BLEPeripheralManager`'s lock in production and exercised directly in unit tests.
struct BLEDiscoveryTracker {
    enum Action {
        case ignore
        case discoverCharacteristics
        case waitForNotification
        case continueWaiting
        case succeed
        case fail(Error)
    }

    private(set) var activePeripheralID: UUID?
    private(set) var pendingOBDServices: Set<ObjectIdentifier> = []
    private(set) var lastOBDServiceError: Error?
    private(set) var waitingForNotification: Bool = false
    private(set) var completed: Bool = false

    mutating func activate(peripheralID: UUID) {
        activePeripheralID = peripheralID
        pendingOBDServices.removeAll()
        lastOBDServiceError = nil
        waitingForNotification = false
        completed = false
    }

    mutating func reset() {
        activePeripheralID = nil
        pendingOBDServices.removeAll()
        lastOBDServiceError = nil
        waitingForNotification = false
        completed = false
    }

    mutating func didDiscoverServices(
        peripheralID: UUID,
        obdServiceIDs: [ObjectIdentifier],
        error: Error?
    ) -> Action {
        guard activePeripheralID == peripheralID, !completed else { return .ignore }
        if let error {
            completed = true
            return .fail(error)
        }
        guard !obdServiceIDs.isEmpty else {
            completed = true
            return .fail(BLEManagerError.noOBDService)
        }
        pendingOBDServices = Set(obdServiceIDs)
        lastOBDServiceError = nil
        return .discoverCharacteristics
    }

    mutating func didDiscoverCharacteristics(
        peripheralID: UUID,
        serviceID: ObjectIdentifier,
        isOBDService: Bool,
        isReady: Bool,
        needsNotificationEnable: Bool,
        error: Error?
    ) -> Action {
        guard activePeripheralID == peripheralID, !completed else { return .ignore }
        // Ignore non-OBD service callbacks (Device Info 180A, Generic Access 1800, ISSC, etc.)
        // so a secondary-service failure never aborts a valid OBD link.
        guard isOBDService else { return .ignore }
        pendingOBDServices.remove(serviceID)

        if let error {
            lastOBDServiceError = error
        }

        if isReady {
            if needsNotificationEnable {
                waitingForNotification = true
                return .waitForNotification
            }
            completed = true
            return .succeed
        }

        if pendingOBDServices.isEmpty {
            completed = true
            return .fail(lastOBDServiceError ?? BLEManagerError.noOBDService)
        }
        return .continueWaiting
    }

    mutating func didUpdateNotificationState(
        peripheralID: UUID,
        isReadCharacteristic: Bool,
        isNotifying: Bool,
        isReady: Bool,
        error: Error?
    ) -> Action {
        guard activePeripheralID == peripheralID, !completed, isReadCharacteristic else {
            return .ignore
        }
        if let error {
            waitingForNotification = false
            lastOBDServiceError = error
            if pendingOBDServices.isEmpty {
                completed = true
                return .fail(error)
            }
            return .continueWaiting
        }
        if isReady && (isNotifying || waitingForNotification) {
            waitingForNotification = false
            completed = true
            return .succeed
        }
        return .continueWaiting
    }
}

class BLEPeripheralManager: NSObject, ObservableObject {
    func didWriteValue(_ peripheral: CBPeripheral, descriptor: CBDescriptor, error: (any Error)?) {

    }

    private let stateLock = NSLock()
    private var _connectedPeripheral: CBPeripheral?
    private var tracker = BLEDiscoveryTracker()
    /// Latches an early terminal discovery outcome if CoreBluetooth resolves before
    /// `waitForCharacteristicsSetup` registers its continuation.
    private var terminalOutcome: Result<CBPeripheral, Error>?

    var connectedPeripheral: CBPeripheral? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _connectedPeripheral
    }

    private let characteristicHandler: BLECharacteristicHandler

    weak var delegate: BLEPeripheralManagerDelegate?
    // Resumed from the CB queue (characteristics ready/failed), reset() on an
    // arbitrary thread, or the cancellation handler — take-once so those racing
    // paths can never double-resume the waiting continuation.
    private let setupCompletion = TakeOnceCompletion<CBPeripheral>()

    init(characteristicHandler: BLECharacteristicHandler) {
        self.characteristicHandler = characteristicHandler
        super.init()
    }

    /// Arms discovery state *before* `CBCentralManager.connect(_:)` is called so a fast
    /// or OS-cached peripheral can never resolve before `waitForCharacteristicsSetup`
    /// observes the result.
    func prepareForConnection(peripheral: CBPeripheral) {
        characteristicHandler.reset()
        stateLock.lock()
        terminalOutcome = nil
        tracker.activate(peripheralID: peripheral.identifier)
        stateLock.unlock()
    }

    func setPeripheral(_ peripheral: CBPeripheral?) {
        characteristicHandler.reset()
        stateLock.lock()
        let previous = _connectedPeripheral
        _connectedPeripheral = peripheral
        terminalOutcome = nil
        if let peripheral {
            tracker.activate(peripheralID: peripheral.identifier)
        } else {
            tracker.reset()
        }
        stateLock.unlock()

        previous?.delegate = nil
        peripheral?.delegate = self
        if let peripheral {
            peripheral.discoverServices(BLEPeripheralScanner.supportedServices)
        }
    }

    /// timeout may be .infinity (pending-connect mode: CoreBluetooth holds the
    /// connect until the dongle appears, so cancellation is the only way out —
    /// withTimeout runs the operation with no timeout child in that case).
    func waitForCharacteristicsSetup(timeout: TimeInterval) async throws {
        try await withTimeout(seconds: timeout) { [self] in
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let claimed = setupCompletion.set { peripheral, error in
                        if peripheral != nil {
                            continuation.resume()
                        } else if let error = error {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume(throwing: BLEManagerError.unknownError)
                        }
                    }
                    if !claimed {
                        continuation.resume(throwing: BLEManagerError.connectionInProgress)
                        return
                    }
                    // Check if discovery already reached a terminal state before set() ran.
                    stateLock.lock()
                    let early = terminalOutcome
                    terminalOutcome = nil
                    stateLock.unlock()
                    if let early {
                        switch early {
                        case .success(let peripheral):
                            setupCompletion.take()?(peripheral, nil)
                        case .failure(let error):
                            setupCompletion.take()?(nil, error)
                        }
                    }
                }
            } onCancel: { [self] in
                self.setupCompletion.take()?(nil, CancellationError())
            }
        }
    }

    private func completeSetup(_ outcome: Result<CBPeripheral, Error>) {
        let waiter: ((CBPeripheral?, Error?) -> Void)?
        stateLock.lock()
        waiter = setupCompletion.take()
        if waiter == nil {
            terminalOutcome = outcome
        }
        stateLock.unlock()

        switch outcome {
        case .success(let peripheral):
            waiter?(peripheral, nil)
            // Always notify delegate (including CoreBluetooth state-restored links with no waiter).
            delegate?.peripheralManager(self, didSetupCharacteristics: peripheral)
        case .failure(let error):
            waiter?(nil, error)
        }
    }

    func didDiscoverServices(_ peripheral: CBPeripheral, error: Error?) {
        let services = peripheral.services ?? []
        let obdServices = services.filter { BLEPeripheralScanner.supportedServices.contains($0.uuid) }

        stateLock.lock()
        guard _connectedPeripheral === peripheral else {
            stateLock.unlock()
            return
        }
        let action = tracker.didDiscoverServices(
            peripheralID: peripheral.identifier,
            obdServiceIDs: obdServices.map(ObjectIdentifier.init),
            error: error
        )
        stateLock.unlock()

        switch action {
        case .ignore:
            return
        case .fail(let err):
            if let error {
                obdError("Error discovering services: \(error.localizedDescription)", category: .bluetooth)
            } else {
                obdWarning("Peripheral \(peripheral.name ?? "Unnamed") exposes no OBD serial service", category: .bluetooth)
            }
            completeSetup(.failure(err))
        case .discoverCharacteristics:
            for service in services {
                obdInfo("Discovered service: \(service.uuid.uuidString)", category: .bluetooth)
                characteristicHandler.discoverCharacteristics(for: service, on: peripheral)
            }
        case .continueWaiting, .waitForNotification, .succeed:
            break
        }
    }

    func didDiscoverCharacteristics(_ peripheral: CBPeripheral, service: CBService, error: Error?) {
        stateLock.lock()
        let isCurrent = (_connectedPeripheral === peripheral)
        stateLock.unlock()
        guard isCurrent else { return }

        let isOBDService = BLEPeripheralScanner.supportedServices.contains(service.uuid)
        if error == nil, let characteristics = service.characteristics {
            characteristicHandler.setupCharacteristics(characteristics, on: peripheral)
        } else if let error, isOBDService {
            obdError("Error discovering OBD characteristics on \(service.uuid.uuidString): \(error.localizedDescription)", category: .bluetooth)
        }

        let isReady = characteristicHandler.isReady
        let needsNotify = characteristicHandler.needsNotificationEnable

        stateLock.lock()
        guard _connectedPeripheral === peripheral else {
            stateLock.unlock()
            return
        }
        let action = tracker.didDiscoverCharacteristics(
            peripheralID: peripheral.identifier,
            serviceID: ObjectIdentifier(service),
            isOBDService: isOBDService,
            isReady: isReady,
            needsNotificationEnable: needsNotify,
            error: error
        )
        stateLock.unlock()

        switch action {
        case .succeed:
            completeSetup(.success(peripheral))
        case .fail(let err):
            obdWarning("Peripheral \(peripheral.name ?? "Unnamed") has no usable OBD read/write characteristics", category: .bluetooth)
            completeSetup(.failure(err))
        case .waitForNotification:
            obdDebug("Waiting for OBD read characteristic notifications to enable", category: .bluetooth)
        case .ignore, .continueWaiting, .discoverCharacteristics:
            break
        }
    }

    func didUpdateNotificationState(_ peripheral: CBPeripheral, characteristic: CBCharacteristic, error: Error?) {
        stateLock.lock()
        guard _connectedPeripheral === peripheral else {
            stateLock.unlock()
            return
        }
        let isRead = (characteristic === characteristicHandler.readCharacteristic)
        let isReady = characteristicHandler.isReady
        let action = tracker.didUpdateNotificationState(
            peripheralID: peripheral.identifier,
            isReadCharacteristic: isRead,
            isNotifying: characteristic.isNotifying,
            isReady: isReady,
            error: error
        )
        stateLock.unlock()

        switch action {
        case .succeed:
            completeSetup(.success(peripheral))
        case .fail(let err):
            obdError("Failed to enable OBD notifications: \(err.localizedDescription)", category: .bluetooth)
            completeSetup(.failure(err))
        case .ignore, .continueWaiting, .waitForNotification, .discoverCharacteristics:
            break
        }
    }

    func didUpdateValue(_ peripheral: CBPeripheral, characteristic: CBCharacteristic, error: Error?) {
        stateLock.lock()
        let isCurrent = (_connectedPeripheral === peripheral)
        stateLock.unlock()
        guard isCurrent else { return }

        if let error = error {
            obdError("Error reading characteristic value: \(error.localizedDescription)", category: .bluetooth)
            return
        }

        guard let data = characteristic.value else { return }
        characteristicHandler.handleUpdatedValue(data, from: characteristic)
    }

    func reset() {
        characteristicHandler.reset()
        stateLock.lock()
        let previous = _connectedPeripheral
        _connectedPeripheral = nil
        terminalOutcome = nil
        tracker.reset()
        stateLock.unlock()
        previous?.delegate = nil
        setupCompletion.take()?(nil, BLEManagerError.peripheralNotConnected)
    }
}

extension BLEPeripheralManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        didDiscoverServices(peripheral, error: error)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        didDiscoverCharacteristics(peripheral, service: service, error: error)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        didUpdateNotificationState(peripheral, characteristic: characteristic, error: error)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        didUpdateValue(peripheral, characteristic: characteristic, error: error)
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        stateLock.lock()
        let isCurrent = (_connectedPeripheral === peripheral)
        stateLock.unlock()
        guard isCurrent else { return }
        characteristicHandler.drainPendingWrites(on: peripheral)
    }
}

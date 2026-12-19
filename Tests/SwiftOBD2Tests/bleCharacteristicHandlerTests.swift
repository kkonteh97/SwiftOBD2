import CoreBluetooth
@testable import SwiftOBD2
import XCTest

final class BLECharacteristicHandlerTests: XCTestCase {

    // MARK: - preferredWriteType

    func testPreferredWriteTypeFor2AF1PrefersWithoutResponse() {
        let both: CBCharacteristicProperties = [.write, .writeWithoutResponse]
        XCTAssertEqual(
            BLECharacteristicHandler.preferredWriteType(for: both, characteristicUUID: "2AF1"),
            .withoutResponse
        )
        XCTAssertEqual(
            BLECharacteristicHandler.preferredWriteType(for: [.writeWithoutResponse], characteristicUUID: "2af1"),
            .withoutResponse
        )
        XCTAssertEqual(
            BLECharacteristicHandler.preferredWriteType(for: [.write], characteristicUUID: "2AF1"),
            .withResponse
        )
        XCTAssertNil(
            BLECharacteristicHandler.preferredWriteType(for: [.read, .notify], characteristicUUID: "2AF1")
        )
    }

    func testPreferredWriteTypeForStandardCharacteristicsFallsBackToWithoutResponse() {
        let both: CBCharacteristicProperties = [.write, .writeWithoutResponse]
        XCTAssertEqual(
            BLECharacteristicHandler.preferredWriteType(for: both, characteristicUUID: "FFF2"),
            .withResponse
        )
        XCTAssertEqual(
            BLECharacteristicHandler.preferredWriteType(for: both, characteristicUUID: "FFE1"),
            .withResponse
        )
        XCTAssertEqual(
            BLECharacteristicHandler.preferredWriteType(for: [.writeWithoutResponse], characteristicUUID: "FFE1"),
            .withoutResponse
        )
        XCTAssertEqual(
            BLECharacteristicHandler.preferredWriteType(for: [.writeWithoutResponse], characteristicUUID: "FFF2"),
            .withoutResponse
        )
        XCTAssertNil(
            BLECharacteristicHandler.preferredWriteType(for: [.read, .notify], characteristicUUID: "FFF1")
        )
    }

    // MARK: - writeChunks

    func testWriteChunksRespectsMTUAndMinimumChunkSize() {
        let short = Data("ATZ\r".utf8)
        XCTAssertEqual(BLECharacteristicHandler.writeChunks(for: short, maxChunkLength: 20), [short])

        let payload45 = Data(repeating: 0x41, count: 45)
        let chunks20 = BLECharacteristicHandler.writeChunks(for: payload45, maxChunkLength: 20)
        XCTAssertEqual(chunks20.map(\.count), [20, 20, 5])
        XCTAssertEqual(chunks20.reduce(Data(), +), payload45)

        // MTU larger than 20 must actually use the larger limit (not hardcode 20).
        let chunks30 = BLECharacteristicHandler.writeChunks(for: payload45, maxChunkLength: 30)
        XCTAssertEqual(chunks30.map(\.count), [30, 15])
        XCTAssertEqual(chunks30.reduce(Data(), +), payload45)

        let chunks185 = BLECharacteristicHandler.writeChunks(for: payload45, maxChunkLength: 185)
        XCTAssertEqual(chunks185.map(\.count), [45])

        // Exact multiple of chunk length produces no trailing empty chunk.
        let payload40 = Data(repeating: 0x42, count: 40)
        let chunksExact = BLECharacteristicHandler.writeChunks(for: payload40, maxChunkLength: 20)
        XCTAssertEqual(chunksExact.map(\.count), [20, 20])

        // Zero and negative MTU clamp up to 20.
        XCTAssertEqual(BLECharacteristicHandler.writeChunks(for: payload45, maxChunkLength: 0).map(\.count), [20, 20, 5])
        XCTAssertEqual(BLECharacteristicHandler.writeChunks(for: payload45, maxChunkLength: -10).map(\.count), [20, 20, 5])
    }

    func testWriteChunksHandlesEmptyDataAndNonZeroStartIndexSlices() {
        XCTAssertEqual(BLECharacteristicHandler.writeChunks(for: Data(), maxChunkLength: 20), [])

        // A Data slice has startIndex > 0; chunking it must not trap.
        let raw = Data((0..<50).map { UInt8($0) })
        let slice = raw.dropFirst(5) // startIndex == 5, count == 45
        XCTAssertEqual(slice.startIndex, 5)
        let chunks = BLECharacteristicHandler.writeChunks(for: slice, maxChunkLength: 20)
        XCTAssertEqual(chunks.map(\.count), [20, 20, 5])
        XCTAssertEqual(chunks.reduce(Data(), +), Data(slice))
    }

    // MARK: - BLEDiscoveryTracker

    private final class DummyServiceToken {}

    func testDiscoveryFailsFastWhenNoOBDServicesExist() {
        var tracker = BLEDiscoveryTracker()
        let id = UUID()
        tracker.activate(peripheralID: id)

        let action = tracker.didDiscoverServices(peripheralID: id, obdServiceIDs: [], error: nil)
        guard case .fail(let error) = action else {
            return XCTFail("Expected .fail(.noOBDService), got \(action)")
        }
        XCTAssertEqual(error as? BLEManagerError, .noOBDService)
    }

    func testDiscoveryIgnoresNonOBDServiceErrorAndSucceedsOnSecondOBDService() {
        var tracker = BLEDiscoveryTracker()
        let id = UUID()
        tracker.activate(peripheralID: id)

        let token1 = DummyServiceToken()
        let token2 = DummyServiceToken()
        let token3 = DummyServiceToken()
        let obd1 = ObjectIdentifier(token1)
        let obd2 = ObjectIdentifier(token2)
        let nonObd = ObjectIdentifier(token3)
        _ = (token1, token2, token3)

        guard case .discoverCharacteristics = tracker.didDiscoverServices(
            peripheralID: id,
            obdServiceIDs: [obd1, obd2],
            error: nil
        ) else {
            return XCTFail("Expected .discoverCharacteristics")
        }

        // Error on a non-OBD service (e.g. Device Information 180A) must be ignored.
        let nonObdAction = tracker.didDiscoverCharacteristics(
            peripheralID: id,
            serviceID: nonObd,
            isOBDService: false,
            isReady: false,
            needsNotificationEnable: false,
            error: BLEManagerError.unknownError
        )
        guard case .ignore = nonObdAction else {
            return XCTFail("Non-OBD error must be ignored, got \(nonObdAction)")
        }

        // First OBD service fails, but second OBD service is still pending -> keep waiting.
        let firstAction = tracker.didDiscoverCharacteristics(
            peripheralID: id,
            serviceID: obd1,
            isOBDService: true,
            isReady: false,
            needsNotificationEnable: false,
            error: BLEManagerError.unknownCharacteristic
        )
        guard case .continueWaiting = firstAction else {
            return XCTFail("Should continue waiting while obd2 is pending, got \(firstAction)")
        }

        // Second OBD service provides valid read/write and needs notification enable first.
        let secondAction = tracker.didDiscoverCharacteristics(
            peripheralID: id,
            serviceID: obd2,
            isOBDService: true,
            isReady: true,
            needsNotificationEnable: true,
            error: nil
        )
        guard case .waitForNotification = secondAction else {
            return XCTFail("Should wait for CCCD notification confirmation, got \(secondAction)")
        }

        // Notification confirmation completes setup.
        let notifyAction = tracker.didUpdateNotificationState(
            peripheralID: id,
            isReadCharacteristic: true,
            isNotifying: true,
            isReady: true,
            error: nil
        )
        guard case .succeed = notifyAction else {
            return XCTFail("Expected .succeed after notifications enabled, got \(notifyAction)")
        }
    }

    func testDiscoveryFailsWhenAllOBDServicesCompleteWithoutUsableCharacteristics() {
        var tracker = BLEDiscoveryTracker()
        let id = UUID()
        tracker.activate(peripheralID: id)

        let obd1 = ObjectIdentifier(DummyServiceToken())
        _ = tracker.didDiscoverServices(peripheralID: id, obdServiceIDs: [obd1], error: nil)

        let action = tracker.didDiscoverCharacteristics(
            peripheralID: id,
            serviceID: obd1,
            isOBDService: true,
            isReady: false,
            needsNotificationEnable: false,
            error: nil
        )
        guard case .fail(let error) = action else {
            return XCTFail("Expected .fail(.noOBDService), got \(action)")
        }
        XCTAssertEqual(error as? BLEManagerError, .noOBDService)
    }

    func testDiscoveryIgnoresStalePeripheralCallbacksAndReset() {
        var tracker = BLEDiscoveryTracker()
        let oldID = UUID()
        let newID = UUID()
        tracker.activate(peripheralID: newID)

        let staleAction = tracker.didDiscoverServices(peripheralID: oldID, obdServiceIDs: [], error: nil)
        guard case .ignore = staleAction else {
            return XCTFail("Stale peripheral callback must be ignored, got \(staleAction)")
        }

        tracker.reset()
        let afterReset = tracker.didDiscoverServices(peripheralID: newID, obdServiceIDs: [], error: nil)
        guard case .ignore = afterReset else {
            return XCTFail("Callback after reset must be ignored, got \(afterReset)")
        }
    }

    // MARK: - OBDService.isWorthRetrying

    func testIsWorthRetryingClassifiesAllErrorTypes() {
        XCTAssertFalse(OBDService.isWorthRetrying(BLEManagerError.noOBDService))
        XCTAssertFalse(OBDService.isWorthRetrying(BLEManagerError.unsupported))
        XCTAssertFalse(OBDService.isWorthRetrying(BLEManagerError.unauthorized))
        XCTAssertFalse(OBDService.isWorthRetrying(OBDServiceError.noAdapterFound))
        XCTAssertFalse(OBDService.isWorthRetrying(OBDServiceError.adapterConnectionFailed(underlyingError: BLEManagerError.noOBDService)))
        XCTAssertFalse(OBDService.isWorthRetrying(OBDServiceError.adapterConnectionFailed(underlyingError: ELM327Error.noProtocolFound)))
        XCTAssertFalse(OBDService.isWorthRetrying(OBDServiceError.adapterConnectionFailed(underlyingError: ELM327Error.ignitionOff)))
        XCTAssertFalse(OBDService.isWorthRetrying(MFiAccessoryError.noDeclaredProtocols))
        XCTAssertFalse(OBDService.isWorthRetrying(CancellationError()))
        XCTAssertFalse(OBDService.isWorthRetrying(CommunicationError.cancelled))

        XCTAssertTrue(OBDService.isWorthRetrying(BLEManagerError.timeout))
        XCTAssertTrue(OBDService.isWorthRetrying(ELM327Error.timeout))
        XCTAssertTrue(OBDService.isWorthRetrying(OBDServiceError.adapterConnectionFailed(underlyingError: BLEManagerError.timeout)))
    }
}

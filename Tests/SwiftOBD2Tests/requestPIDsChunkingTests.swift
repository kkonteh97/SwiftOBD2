import CoreBluetooth
@testable import SwiftOBD2
import XCTest

final class RequestPIDsChunkingTests: XCTestCase {

    // MARK: - Array.chunked(into:)

    func testSplitsEvenlyDivisibleArray() {
        XCTAssertEqual(Array(1...6).chunked(into: 3), [[1, 2, 3], [4, 5, 6]])
    }

    func testLastChunkIsShorterWhenNotEvenlyDivisible() {
        XCTAssertEqual(
            Array(1...10).chunked(into: 6),
            [[1, 2, 3, 4, 5, 6], [7, 8, 9, 10]]
        )
    }

    func testArrayShorterThanChunkSizeYieldsOneChunk() {
        XCTAssertEqual([1, 2].chunked(into: 6), [[1, 2]])
    }

    func testEmptyArrayYieldsNoChunks() {
        XCTAssertTrue([Int]().chunked(into: 6).isEmpty)
        XCTAssertTrue([Int]().chunked(into: 0).isEmpty)
        XCTAssertTrue([Int]().chunked(into: -1).isEmpty)
    }

    func testExactMultipleOfChunkSizeHasNoTrailingEmptyChunk() {
        XCTAssertEqual(
            Array(1...12).chunked(into: 6),
            [[1, 2, 3, 4, 5, 6], [7, 8, 9, 10, 11, 12]]
        )
    }

    func testNonPositiveSizeOnNonEmptyArrayReturnsSingleChunk() {
        XCTAssertEqual([1, 2, 3].chunked(into: 0), [[1, 2, 3]])
        XCTAssertEqual([1, 2, 3].chunked(into: -3), [[1, 2, 3]])
    }

    // MARK: - OBDService.requestPIDs(_:unit:)

    func testRequestPIDsChunksLongListIntoMaxSixPIDQueriesAndMergesResults() async throws {
        let comm = RecordingComm { command in
            switch command {
            case "0104050A0B0C0D":
                // First chunk: 6 PIDs in two CAN frames (41 + 04 A + 05 A + 0A A + 0B A + 0C A B + 0D A = 14 bytes = 0x0E)
                return [
                    "7E8 10 0E 41 04 32 05 5A 0A",
                    "7E8 21 10 0B 64 0C 0B B8 0D",
                    "7E8 22 3C 00 00 00 00 00 00"
                ]
            case "01060E0F11":
                // Second chunk: 4 PIDs in two CAN frames (41 + 06 A + 0E A + 0F A + 11 A = 9 bytes = 0x09)
                return [
                    "7E8 10 09 41 06 80 0E 80 0F",
                    "7E8 21 46 11 40 00 00 00 00"
                ]
            default:
                return ["NO DATA"]
            }
        }
        let elm = ELM327(comm: comm)
        elm.canProtocol = ISO_15765_4_11bit_500k()
        let service = OBDService(elm327: elm)

        let commands: [OBDCommand] = [
            .mode1(.engineLoad),      // 04
            .mode1(.coolantTemp),     // 05
            .mode1(.fuelPressure),    // 0A
            .mode1(.intakePressure),  // 0B
            .mode1(.rpm),             // 0C
            .mode1(.speed),           // 0D
            .mode1(.shortFuelTrim1),  // 06
            .mode1(.timingAdvance),   // 0E
            .mode1(.intakeTemp),      // 0F
            .mode1(.throttlePos)      // 11
        ]

        let results = try await service.requestPIDs(commands, unit: .metric)

        XCTAssertEqual(comm.sentCommands, ["0104050A0B0C0D", "01060E0F11"])
        XCTAssertNotNil(results[.mode1(.engineLoad)])
        XCTAssertNotNil(results[.mode1(.coolantTemp)])
        XCTAssertNotNil(results[.mode1(.shortFuelTrim1)])
        XCTAssertNotNil(results[.mode1(.throttlePos)])
    }

    func testRequestPIDsWithEmptyListSendsNoCommands() async throws {
        let comm = RecordingComm { _ in ["NO DATA"] }
        let elm = ELM327(comm: comm)
        elm.canProtocol = ISO_15765_4_11bit_500k()
        let service = OBDService(elm327: elm)

        let results = try await service.requestPIDs([], unit: .metric)

        XCTAssertTrue(comm.sentCommands.isEmpty)
        XCTAssertTrue(results.isEmpty)
    }

    func testRequestPIDsContinuesAfterEmptyChunkResponse() async throws {
        let comm = RecordingComm { command in
            if command == "010E" {
                return ["7E8 03 41 0E 80"]
            }
            return ["NO DATA"]
        }
        let elm = ELM327(comm: comm)
        elm.canProtocol = ISO_15765_4_11bit_500k()
        let service = OBDService(elm327: elm)

        let commands: [OBDCommand] = [
            .mode1(.engineLoad),
            .mode1(.coolantTemp),
            .mode1(.fuelPressure),
            .mode1(.intakePressure),
            .mode1(.rpm),
            .mode1(.speed),
            .mode1(.timingAdvance)
        ]

        let results = try await service.requestPIDs(commands, unit: .metric)

        XCTAssertEqual(comm.sentCommands, ["0104050A0B0C0D", "010E"])
        XCTAssertEqual(results.count, 1)
        XCTAssertNotNil(results[.mode1(.timingAdvance)])
    }
}

private final class RecordingComm: CommProtocol {
    @Published var connectionState: ConnectionState = .connectedToVehicle
    var connectionStatePublisher: Published<ConnectionState>.Publisher { $connectionState }
    weak var obdDelegate: OBDServiceDelegate?

    private(set) var sentCommands: [String] = []
    private let responder: (String) -> [String]

    init(responder: @escaping (String) -> [String]) {
        self.responder = responder
    }

    func sendCommand(_ command: String, retries: Int) async throws -> [String] {
        sentCommands.append(command)
        return responder(command)
    }

    func sendMonitorCommand(_ command: String, duration: TimeInterval) async throws -> [String] { [] }
    func disconnectPeripheral() {}
    func connectAsync(timeout: TimeInterval, peripheral: CBPeripheral?) async throws {}
    func scanForPeripherals() async throws {}
    func reset() {}
}

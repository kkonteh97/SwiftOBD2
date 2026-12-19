import CoreBluetooth
import Foundation
@testable import SwiftOBD2
import XCTest

/// Verifies EVMSwiftOBD2 against the cross-platform golden fixtures in
/// `evmetricsobd/SharedData/obd/` when checked out inside the app monorepo.
/// Skips cleanly when SwiftOBD2 is built standalone outside the monorepo.
final class SharedOBDGoldenTests: XCTestCase {

    private static var sharedOBDDir: URL {
        // SwiftOBD2/Tests/SwiftOBD2Tests/SharedOBDGoldenTests.swift -> repo root
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SwiftOBD2Tests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // SwiftOBD2
            .deletingLastPathComponent() // evmetricsobd repo root
            .appendingPathComponent("evmetricsobd/SharedData/obd")
    }

    private func loadFixture<T: Decodable>(_ filename: String, as type: T.Type) throws -> T {
        let url = Self.sharedOBDDir.appendingPathComponent(filename)
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: url.path),
            "SharedData fixture \(filename) not present in standalone SwiftOBD2 checkout"
        )
        return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
    }

    private func hexData(_ hex: String) throws -> Data {
        let cleaned = hex.replacingOccurrences(of: " ", with: "")
        XCTAssertEqual(cleaned.count % 2, 0, "Odd hex length: \(hex)")
        var bytes: [UInt8] = []
        bytes.reserveCapacity(cleaned.count / 2)
        var i = cleaned.startIndex
        while i < cleaned.endIndex {
            let next = cleaned.index(i, offsetBy: 2)
            guard let byte = UInt8(cleaned[i..<next], radix: 16) else {
                XCTFail("Invalid hex byte in \(hex)")
                return Data()
            }
            bytes.append(byte)
            i = next
        }
        return Data(bytes)
    }

    // MARK: - ble_rules.json

    private struct BLERules: Decodable {
        struct Service: Decodable {
            let name: String
            let serviceUuid: String
            let notifyUuid: String
            let writeUuid: String
        }
        struct WriteTypeCase: Decodable {
            let name: String
            let characteristicUuid: String
            let properties: [String]
            let expected: String?
        }
        let services: [Service]
        let writeTypeCases: [WriteTypeCase]
    }

    func testBLERulesGoldenCases() throws {
        let rules = try loadFixture("ble_rules.json", as: BLERules.self)

        let expectedServices = rules.services.map { CBUUID(string: $0.serviceUuid) }
        XCTAssertEqual(BLEPeripheralScanner.supportedServices, expectedServices)

        for c in rules.writeTypeCases {
            var props: CBCharacteristicProperties = []
            for p in c.properties {
                switch p {
                case "read": props.insert(.read)
                case "write": props.insert(.write)
                case "writeWithoutResponse": props.insert(.writeWithoutResponse)
                case "notify": props.insert(.notify)
                case "indicate": props.insert(.indicate)
                default: XCTFail("Unknown property \(p) in \(c.name)")
                }
            }

            let actual = BLECharacteristicHandler.preferredWriteType(
                for: props,
                characteristicUUID: c.characteristicUuid
            )
            let expected: CBCharacteristicWriteType? = switch c.expected {
            case "withResponse": .withResponse
            case "withoutResponse": .withoutResponse
            case nil: nil
            default:
                {
                    XCTFail("Unknown expected write type \(c.expected ?? "") in \(c.name)")
                    return nil
                }()
            }
            XCTAssertEqual(actual, expected, c.name)
        }
    }

    // MARK: - dtc_cases.json

    private struct DTCCases: Decodable {
        struct ModePayloadCase: Decodable {
            let name: String
            let payloadHex: String
            let expectedCodes: [String]
        }
        struct UDSStatusCase: Decodable {
            let maskHex: String
            let isFault: Bool
            let status: DTCStatus
        }
        struct UDS19Expected: Decodable {
            let code: String
            let status: DTCStatus
        }
        struct UDS19Case: Decodable {
            let name: String
            let payloadHex: String
            let expected: [UDS19Expected]
        }
        struct UDS19RefusalLineCase: Decodable {
            let lines: [String]
            let isRefusal: Bool
        }
        let modePayloadCases: [ModePayloadCase]
        let udsStatusCases: [UDSStatusCase]
        let uds19Cases: [UDS19Case]
        let uds19RefusalLineCases: [UDS19RefusalLineCase]
    }

    func testDTCGoldenCases() throws {
        let golden = try loadFixture("dtc_cases.json", as: DTCCases.self)

        for c in golden.modePayloadCases {
            let payload = try hexData(c.payloadHex)
            let codeBytes = ELM327.dtcCodeBytes(payload, isLegacy: false)
            switch OBDCommand.Mode3.GET_DTC.properties.decode(data: codeBytes) {
            case .success(let decoded):
                XCTAssertEqual((decoded.troubleCode ?? []).map(\.code), c.expectedCodes, c.name)
            case .failure(let error):
                XCTFail("Failed to decode \(c.name): \(error)")
            }
        }

        for c in golden.udsStatusCases {
            let mask = try XCTUnwrap(UInt8(c.maskHex, radix: 16))
            XCTAssertEqual(ELM327.isFault(mask), c.isFault, "isFault mismatch for 0x\(c.maskHex)")
            XCTAssertEqual(ELM327.udsStatus(mask), c.status, "udsStatus mismatch for 0x\(c.maskHex)")
        }

        for c in golden.uds19Cases {
            let payload = try hexData(c.payloadHex)
            let actual = ELM327.parseUDS19Data(payload)
            XCTAssertEqual(actual.map(\.code), c.expected.map(\.code), c.name)
            XCTAssertEqual(actual.map(\.status), c.expected.map(\.status), c.name)
        }

        for c in golden.uds19RefusalLineCases {
            XCTAssertEqual(ELM327.isUDS19Refusal(c.lines), c.isRefusal, "Refusal mismatch for \(c.lines)")
        }
    }
}

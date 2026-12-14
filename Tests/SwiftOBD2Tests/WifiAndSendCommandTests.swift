@testable import SwiftOBD2
import Network
import XCTest

/// A minimal fake ELM327 Wi-Fi adapter on 127.0.0.1. It answers each command
/// in two TCP writes 50 ms apart, split in the middle of the data line, the way
/// real adapters and ELM327-emulator often split a reply.
final class FakeWifiAdapter {
    private let listener: NWListener
    private var connections: [NWConnection] = []
    private let replies: [String: String]

    init(replies: [String: String]) throws {
        self.replies = replies
        listener = try NWListener(using: .tcp, on: .any)
    }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in
            self?.connections.append(connection)
            connection.start(queue: .main)
            self?.read(connection, buffer: "")
        }
        return try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            listener.stateUpdateHandler = { [listener] state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    continuation.resume(returning: listener.port!.rawValue)
                case let .failed(error):
                    resumed = true
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: .main)
        }
    }

    func stop() {
        connections.forEach { $0.cancel() }
        listener.cancel()
    }

    private func read(_ connection: NWConnection, buffer: String) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] data, _, isComplete, error in
            guard let self = self, error == nil, !isComplete else { return }
            var buffer = buffer + String(decoding: data ?? Data(), as: UTF8.self)
            while let end = buffer.firstIndex(of: "\r") {
                let command = String(buffer[..<end])
                buffer.removeSubrange(...end)
                let reply = "\(self.replies[command] ?? "?") \r\r>"
                let half = reply.index(reply.startIndex, offsetBy: reply.count / 2)
                connection.send(content: Data(reply[..<half].utf8), completion: .idempotent)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    connection.send(content: Data(reply[half...].utf8), completion: .idempotent)
                }
            }
            self.read(connection, buffer: buffer)
        }
    }
}

final class WifiAndSendCommandTests: XCTestCase {
    // Replies captured from ELM327-emulator (scenario "car", ATH1 ATS1).
    let replies = [
        "010D": "7E8 03 41 0D 0A",       // speed 0x0A = 10 km/h
        "0105": "7E8 03 41 05 5F",       // coolant 0x5F - 40 = 55 °C
        "010C": "7E8 04 41 0C 14 5F",    // RPM 0x145F / 4 = 1303.75 rpm
    ]

    func testWifiReadsWholeReplyAndSendCommandDecodesEveryDataByte() async throws {
        let adapter = try FakeWifiAdapter(replies: replies)
        let port = try await adapter.start()
        defer { adapter.stop() }

        let wifi = WifiManager(host: "127.0.0.1", port: port)
        try await wifi.connectAsync(timeout: 5)

        // The reply arrives in two chunks; the whole reply must come back.
        let lines = try await wifi.sendCommand("010D", retries: 1)
        XCTAssertEqual(lines.map { $0.trimmingCharacters(in: .whitespaces) }, ["7E8 03 41 0D 0A"])

        let elm327 = ELM327(comm: wifi)
        elm327.canProtocol = ISO_15765_4_11bit_500k()
        let service = OBDService(connectionType: .wifi, elm327: elm327)

        let expected: [(OBDCommand, Double)] = [
            (.mode1(.speed), 10),
            (.mode1(.coolantTemp), 55),
            (.mode1(.rpm), 1303.75),
        ]
        for (command, value) in expected {
            let result = try await service.sendCommand(command).get()
            XCTAssertEqual(result.measurementResult?.value ?? .nan, value, accuracy: 0.001, command.properties.command)
        }
    }

    func testWifiConnectHonoursTimeout() async throws {
        // Grab a free port, then close it, so nothing is listening there.
        let adapter = try FakeWifiAdapter(replies: [:])
        let port = try await adapter.start()
        adapter.stop()

        let wifi = WifiManager(host: "127.0.0.1", port: port)
        let started = Date()
        do {
            try await wifi.connectAsync(timeout: 1)
            XCTFail("connectAsync should fail when nothing is listening")
        } catch {
            XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        }
    }
}

//
//  wifiManager.swift
//
//
//  Created by kemo konteh on 2/26/24.
//

import CoreBluetooth
import Foundation
import Network
import OSLog

protocol CommProtocol {
    func sendCommand(_ command: String, retries: Int) async throws -> [String]
    func disconnectPeripheral()
    func connectAsync(timeout: TimeInterval, peripheral: CBPeripheral?) async throws
    func scanForPeripherals() async throws
    var connectionStatePublisher: Published<ConnectionState>.Publisher { get }
    var obdDelegate: OBDServiceDelegate? { get set }
}

enum CommunicationError: Error {
    case invalidData
    case errorOccurred(Error)
}

class WifiManager: CommProtocol {
    @Published var connectionState: ConnectionState = .disconnected

    let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.example.app", category: "wifiManager")

    var obdDelegate: OBDServiceDelegate?

    var connectionStatePublisher: Published<ConnectionState>.Publisher { $connectionState }

    var tcp: NWConnection?

    let host: String
    let port: UInt16

    /// How long to wait for the adapter's ">" prompt after sending a command.
    /// The first request after power-on can take several seconds while the
    /// adapter searches for the vehicle's protocol.
    var responseTimeout: TimeInterval = 10

    init(host: String = "192.168.0.10", port: UInt16 = 35000) {
        self.host = host
        self.port = port
    }

    func connectAsync(timeout: TimeInterval, peripheral _: CBPeripheral? = nil) async throws {
        let host = NWEndpoint.Host(self.host)
        guard let port = NWEndpoint.Port(rawValue: self.port) else {
            throw CommunicationError.invalidData
        }
        let connection = NWConnection(host: host, port: port, using: .tcp)
        tcp = connection

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            // Every callback below runs on .main, so this flag needs no lock.
            // The state handler outlives the connect call: a later .failed
            // must not resume the continuation a second time.
            var finished = false
            let finish: (Result<Void, Error>) -> Void = { result in
                guard !finished else { return }
                finished = true
                continuation.resume(with: result)
            }

            connection.stateUpdateHandler = { [weak self] newState in
                guard let self = self else { return }
                switch newState {
                case .ready:
                    self.logger.info("Connected to \(host.debugDescription):\(port.debugDescription)")
                    self.connectionState = .connectedToAdapter
                    finish(.success(()))
                case let .waiting(error):
                    self.logger.warning("Connection waiting: \(error.localizedDescription)")
                case let .failed(error):
                    self.logger.error("Connection failed: \(error.localizedDescription)")
                    self.connectionState = .disconnected
                    finish(.failure(CommunicationError.errorOccurred(error)))
                default:
                    break
                }
            }
            connection.start(queue: .main)

            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard !finished else { return }
                self?.logger.error("Connection timed out after \(timeout)s")
                connection.cancel()
                self?.connectionState = .disconnected
                finish(.failure(CommunicationError.errorOccurred(NWError.posix(.ETIMEDOUT))))
            }
        }
    }

    func sendCommand(_ command: String, retries: Int) async throws -> [String] {
        guard let data = "\(command)\r".data(using: .ascii) else {
            throw CommunicationError.invalidData
        }
        logger.info("Sending: \(command)")
        return try await sendCommandInternal(data: data, retries: retries)
    }

    private func sendCommandInternal(data: Data, retries: Int) async throws -> [String] {
        for attempt in 1 ... retries {
            do {
                let response = try await sendAndReceiveData(data)
                if let lines = processResponse(response) {
                    return lines
                } else if attempt < retries {
                    logger.info("No data received, retrying attempt \(attempt + 1) of \(retries)...")
                    try await Task.sleep(nanoseconds: 100_000_000) // 0.5 seconds delay
                }
            } catch {
                if attempt == retries {
                    throw error
                }
                logger.warning("Attempt \(attempt) failed, retrying: \(error.localizedDescription)")
            }
        }
        throw CommunicationError.invalidData
    }

    private func sendAndReceiveData(_ data: Data) async throws -> String {
        guard let tcpConnection = tcp else {
             throw CommunicationError.invalidData
         }
        let logger = self.logger // Avoid capturing `self` directly
        let responseTimeout = self.responseTimeout

        // An ELM327 reply can arrive in several TCP chunks and is complete
        // only when the adapter sends its ">" prompt, so keep reading until
        // the prompt arrives, the peer closes, or the timeout passes.
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            // The connection runs on .main, so these vars are only touched there.
            var buffer = Data()
            var finished = false
            let finish: (Result<String, Error>) -> Void = { result in
                guard !finished else { return }
                finished = true
                continuation.resume(with: result)
            }
            let bufferText = { String(decoding: buffer, as: UTF8.self) }

            func readMore() {
                tcpConnection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { data, _, isComplete, error in
                    DispatchQueue.main.async {
                        guard !finished else { return }
                        if let error = error {
                            logger.error("Error receiving data: \(error.localizedDescription)")
                            finish(.failure(CommunicationError.errorOccurred(error)))
                            return
                        }
                        if let data = data { buffer.append(data) }
                        if buffer.contains(UInt8(ascii: ">")) || isComplete {
                            finish(buffer.isEmpty ? .failure(CommunicationError.invalidData) : .success(bufferText()))
                        } else {
                            readMore()
                        }
                    }
                }
            }

            tcpConnection.send(content: data, completion: .contentProcessed { error in
                DispatchQueue.main.async {
                    if let error = error {
                        logger.error("Error sending data: \(error.localizedDescription)")
                        finish(.failure(CommunicationError.errorOccurred(error)))
                        return
                    }
                    readMore()
                }
            })

            DispatchQueue.main.asyncAfter(deadline: .now() + responseTimeout) {
                guard !finished else { return }
                logger.warning("No \">\" prompt within \(responseTimeout)s; returning what arrived")
                finish(buffer.isEmpty ? .failure(CommunicationError.invalidData) : .success(bufferText()))
            }
        }
    }

    private func processResponse(_ response: String) -> [String]? {
        logger.info("Processing response: \(response)")
        var lines = response.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        guard !lines.isEmpty else {
            logger.warning("Empty response lines")
            return nil
        }

        if lines.last?.contains(">") == true {
            lines.removeLast()
        }

        if lines.first?.lowercased() == "no data" {
            return nil
        }

        return lines
    }

    func disconnectPeripheral() {
        tcp?.cancel()
    }

    func scanForPeripherals() async throws {}
}

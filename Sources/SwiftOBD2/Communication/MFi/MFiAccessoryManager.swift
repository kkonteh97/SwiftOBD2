import Foundation

/// Why an MFi connection attempt or exchange failed before reaching the ELM327.
public enum MFiAccessoryError: Error, LocalizedError, Equatable {
    /// The app's Info.plist declares no `UISupportedExternalAccessoryProtocols`, so iOS opens no
    /// session. MFi support is off until a release declares the approved strings.
    case noDeclaredProtocols
    /// No connected accessory speaks a declared protocol, within the timeout.
    case noAccessory
    /// iOS refused the session (`EASession` returned nil, or it came without streams).
    case sessionFailed(protocolString: String)
    /// A command was sent while another was still waiting for its reply. The running one carries
    /// on; this one can be tried again once it's done.
    case commandInFlight

    public var errorDescription: String? {
        switch self {
        case .noDeclaredProtocols:
            return "This version of the app doesn't support MFi adapters."
        case .noAccessory:
            return "No MFi adapter is connected. Pair it in Bluetooth settings, then try again."
        case .sessionFailed:
            return "The MFi adapter refused the connection."
        case .commandInFlight:
            return "The MFi adapter is still answering the previous command."
        }
    }
}

#if os(iOS)
import Combine
import CoreBluetooth
import ExternalAccessory

/// The transport for Apple MFi adapters over Bluetooth Classic (OBDLink MX+, vLinker FS and MS),
/// through the ExternalAccessory framework. Replaces the USB stub `SerialManager` for these
/// adapters.
///
/// - It opens a session only for a protocol string the app declares (`MFiProtocol.declared()`), so
///   it stays switched off until the Info.plist lists one.
/// - With no adapter connected it waits for one to connect, up to the timeout (`.infinity` waits
///   until `disconnectPeripheral()`), so auto-reconnect needs no polling.
/// - Streams run on their own thread (`StreamThread`); the byte handling is `MFiLinkCore`.
/// - The adapter's details go to `adapterInfoUpdated` under the BLE transport's keys.
///
/// `@unchecked Sendable`: each piece of state is confined to one thread, as marked below (the
/// stream thread or the main thread), and only touched from blocks sent there.
final class MFiAccessoryManager: NSObject, CommProtocol, StreamDelegate, @unchecked Sendable {
    typealias Selection = (accessory: ExternalAccessoryDevice, protocolString: String)

    @Published var connectionState: ConnectionState = .disconnected
    var connectionStatePublisher: Published<ConnectionState>.Publisher { $connectionState }
    weak var obdDelegate: OBDServiceDelegate?

    private let declaredProtocols: () -> [String]
    private let preferredSerial: () -> String?
    private let responseTimeout: TimeInterval
    private let thread = StreamThread(name: "SwiftOBD2.MFi")

    // Stream-thread state.
    private var core = MFiLinkCore(isClosed: true)
    private var session: EASession?
    private var connectedID: Int?
    /// Bumped by every `disconnectPeripheral()`, so a connect that was already under way when the
    /// user disconnected doesn't install its session afterwards.
    private var generation = 0

    // Main-thread state.
    private var currentWait: AccessoryWait?
    private var disconnectObserver: NSObjectProtocol?

    /// - Parameters:
    ///   - declaredProtocols: the protocol strings to open, in order of preference.
    ///   - preferredSerial: the serial number of the adapter the user chose, if any.
    ///   - responseTimeout: how long a command waits for the `>` prompt.
    init(
        declaredProtocols: @escaping () -> [String] = { MFiProtocol.declared() },
        preferredSerial: @escaping () -> String? = { ConfigurationService.shared.mfiAccessorySerial },
        responseTimeout: TimeInterval = 20
    ) {
        self.declaredProtocols = declaredProtocols
        self.preferredSerial = preferredSerial
        self.responseTimeout = responseTimeout
        super.init()
        disconnectObserver = NotificationCenter.default.addObserver(
            forName: .EAAccessoryDidDisconnect, object: nil, queue: nil
        ) { [weak self] note in
            guard let accessory = note.userInfo?[EAAccessoryKey] as? EAAccessory else { return }
            let id = accessory.connectionID
            self?.thread.perform { [weak self] in
                guard let self, self.connectedID == id else { return }
                self.linkLost(CommunicationError.connectionClosed)
            }
        }
    }

    deinit {
        if let disconnectObserver { NotificationCenter.default.removeObserver(disconnectObserver) }
        // Nothing else holds the manager now, so the stream-thread state can be read here. A
        // disconnect block that ran after the last reference went (it holds the manager weakly)
        // would have found nothing to close, so close the streams here; their delegate is
        // unowned and must not outlive the manager.
        if let session {
            if Thread.current === thread {
                Self.closeStreams(of: session)
            } else {
                thread.performAndWait { Self.closeStreams(of: session) }
            }
        }
        thread.stop()
    }

    // MARK: - CommProtocol

    func scanForPeripherals() async throws {
        // Bluetooth Classic accessories are paired in Settings or the picker, not scanned for.
        await MainActor.run {
            MFiAccessoryBrowser.shared.start()
            MFiAccessoryBrowser.shared.refresh()
        }
    }

    func connectAsync(timeout: TimeInterval, peripheral: CBPeripheral? = nil) async throws {
        let declared = declaredProtocols()
        guard !declared.isEmpty else { throw MFiAccessoryError.noDeclaredProtocols }
        let startGeneration = await onStreamThread { $0.generation }
        let selection = try await findAccessory(declared: declared, preferredSerial: preferredSerial(), timeout: timeout)
        try await openSession(selection, generation: startGeneration)
    }

    func sendCommand(_ command: String, retries: Int) async throws -> [String] {
        let attempts = max(1, retries)
        var lastError: Error = CommunicationError.invalidData
        for attempt in 1 ... attempts {
            do {
                return MFiLinkCore.lines(try await exchange(command))
            } catch {
                // A link that's gone won't answer a second time, and a cancelled caller isn't
                // waiting for one.
                if Self.isLinkLoss(error) || error is CancellationError { throw error }
                lastError = error
                if attempt < attempts { try? await Task.sleep(nanoseconds: 50_000_000) }
            }
        }
        throw lastError
    }

    func sendMonitorCommand(_ command: String, duration: TimeInterval) async throws -> [String] {
        try Task.checkCancellation()
        let token = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                thread.perform { [weak self] in
                    guard let self, !self.core.isClosed else {
                        continuation.resume(throwing: CommunicationError.connectionClosed)
                        return
                    }
                    self.core.beginMonitor(command, token: token) { continuation.resume(with: $0) }
                    self.flushOutput()
                    self.thread.perform(after: duration) { [weak self] in
                        self?.core.endMonitor(token: token)
                        self?.flushOutput()
                    }
                }
            }
        } onCancel: { [weak self] in
            // Hands over the frames so far and stops the monitor.
            self?.thread.perform { [weak self] in
                self?.core.endMonitor(token: token)
                self?.flushOutput()
            }
        }
    }

    func disconnectPeripheral() {
        DispatchQueue.main.async { [weak self] in
            self?.currentWait?.finish(nil, CommunicationError.cancelled)
            self?.currentWait = nil
        }
        thread.perform { [weak self] in
            guard let self else { return }
            self.generation += 1
            self.closeSession(CommunicationError.cancelled)
            self.connectionState = .disconnected
        }
        connectionState = .disconnected
    }

    func reset() { disconnectPeripheral() }

    // MARK: - Finding the accessory

    private static func connectedAccessories() -> [ExternalAccessoryDevice] {
        EAAccessoryManager.shared().connectedAccessories.map(ExternalAccessoryDevice.init)
    }

    /// A single wait for an accessory to connect. `finish` is called on the main thread only.
    private final class AccessoryWait: @unchecked Sendable {
        let slot = TakeOnceCompletion<Selection>()
        var observer: NSObjectProtocol?

        func finish(_ value: Selection?, _ error: Error?) {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
            slot.take()?(value, error)
        }
    }

    private func findAccessory(declared: [String], preferredSerial: String?, timeout: TimeInterval) async throws -> Selection {
        let now = await MainActor.run { () -> Selection? in
            MFiAccessoryBrowser.shared.start()
            return ExternalAccessoryDevice.select(from: Self.connectedAccessories(), declared: declared, preferredSerial: preferredSerial)
        }
        if let now { return now }

        obdInfo("MFi: no adapter connected yet, waiting\(timeout.isFinite ? " up to \(Int(timeout))s" : "")", category: .connection)
        let wait = AccessoryWait()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Selection, Error>) in
                _ = wait.slot.set { value, error in
                    if let value {
                        continuation.resume(returning: value)
                    } else {
                        continuation.resume(throwing: error ?? MFiAccessoryError.noAccessory)
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self else {
                        wait.finish(nil, CommunicationError.cancelled)
                        return
                    }
                    // One wait at a time: a newer connect replaces an older one.
                    self.currentWait?.finish(nil, CommunicationError.cancelled)
                    self.currentWait = wait
                    let check = { [weak self] in
                        guard let pick = ExternalAccessoryDevice.select(
                            from: Self.connectedAccessories(), declared: declared, preferredSerial: preferredSerial
                        ) else { return }
                        wait.finish(pick, nil)
                        if self?.currentWait === wait { self?.currentWait = nil }
                    }
                    wait.observer = NotificationCenter.default.addObserver(
                        forName: .EAAccessoryDidConnect, object: nil, queue: .main
                    ) { _ in check() }
                    // It may have connected between the first look and the observer.
                    check()
                    if timeout.isFinite {
                        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                            wait.finish(nil, MFiAccessoryError.noAccessory)
                        }
                    }
                }
            }
        } onCancel: {
            DispatchQueue.main.async { wait.finish(nil, CommunicationError.cancelled) }
        }
    }

    // MARK: - Session

    /// Runs `body` on the stream thread and returns its result.
    private func onStreamThread<T>(_ body: @escaping (MFiAccessoryManager) -> T) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            thread.perform { [self] in continuation.resume(returning: body(self)) }
        }
    }

    /// Whether a connect that started at `startGeneration` may still install its session: not if a
    /// disconnect came in since.
    static func mayInstall(startGeneration: Int, currentGeneration: Int) -> Bool {
        startGeneration == currentGeneration
    }

    private func openSession(_ selection: Selection, generation startGeneration: Int) async throws {
        let session = try await MainActor.run { () -> EASession in
            guard let accessory = EAAccessoryManager.shared().connectedAccessories
                .first(where: { $0.connectionID == selection.accessory.connectionID }) else {
                throw MFiAccessoryError.noAccessory
            }
            guard let session = EASession(accessory: accessory, forProtocol: selection.protocolString),
                  session.inputStream != nil, session.outputStream != nil else {
                throw MFiAccessoryError.sessionFailed(protocolString: selection.protocolString)
            }
            return session
        }

        // Installed and published on the stream thread, after any disconnect sent before it, so a
        // disconnect during the connect always wins.
        let installed = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            thread.perform { [weak self] in
                guard let self,
                      Self.mayInstall(startGeneration: startGeneration, currentGeneration: self.generation) else {
                    // Never opened or scheduled: dropping the session closes it.
                    continuation.resume(returning: false)
                    return
                }
                self.closeSession(CommunicationError.cancelled)
                self.session = session
                self.connectedID = selection.accessory.connectionID
                let core = MFiLinkCore()
                core.onDrainStarted = { [weak self] token in
                    self?.thread.perform(after: MFiLinkCore.drainWindow) { [weak self] in
                        self?.core.endDrain(token: token)
                        self?.flushOutput()
                    }
                }
                self.core = core
                for stream in [session.inputStream as Stream?, session.outputStream as Stream?].compactMap({ $0 }) {
                    stream.delegate = self
                    stream.schedule(in: .current, forMode: .default)
                    stream.open()
                }
                self.connectionState = .connectedToAdapter
                continuation.resume(returning: true)
            }
        }
        guard installed else {
            obdInfo("MFi: disconnected while connecting, session dropped", category: .connection)
            throw CommunicationError.cancelled
        }

        let accessory = selection.accessory
        obdInfo("MFi: connected to \(accessory.name) (\(accessory.modelNumber)) over \"\(selection.protocolString)\"", category: .connection)
        obdDelegate?.adapterInfoUpdated(accessory.adapterInfo(protocolString: selection.protocolString))
    }

    /// Stream thread only.
    private func closeSession(_ error: Error) {
        core.close(error)
        guard let session else { return }
        Self.closeStreams(of: session)
        self.session = nil
        connectedID = nil
    }

    /// Stream thread only: the streams are scheduled on its run loop.
    private static func closeStreams(of session: EASession) {
        for stream in [session.inputStream as Stream?, session.outputStream as Stream?].compactMap({ $0 }) {
            stream.delegate = nil
            stream.remove(from: .current, forMode: .default)
            stream.close()
        }
    }

    /// Stream thread only.
    private func linkLost(_ error: Error) {
        guard session != nil else { return }
        obdWarning("MFi: link lost (\(error.localizedDescription))", category: .connection)
        closeSession(error)
        connectionState = .disconnected
    }

    // MARK: - Exchange

    private func exchange(_ command: String) async throws -> String {
        try Task.checkCancellation()
        let token = UUID()
        let timeout = responseTimeout
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                thread.perform { [weak self] in
                    guard let self else {
                        continuation.resume(throwing: CommunicationError.connectionClosed)
                        return
                    }
                    self.core.beginCommand(command, token: token) { continuation.resume(with: $0) }
                    self.flushOutput()
                    self.thread.perform(after: timeout) { [weak self] in
                        self?.core.timeOut(token: token)
                        self?.flushOutput()
                    }
                }
            }
        } onCancel: { [weak self] in
            self?.thread.perform { [weak self] in
                self?.core.cancel(token: token)
                self?.flushOutput()
            }
        }
    }

    /// Stream thread only.
    private func flushOutput() {
        guard let output = session?.outputStream else { return }
        let ok = core.flush { bytes in
            guard output.hasSpaceAvailable else { return 0 }
            return output.write(bytes, maxLength: bytes.count)
        }
        if !ok {
            linkLost(CommunicationError.errorOccurred(output.streamError ?? CommunicationError.invalidData))
        }
    }

    /// Stream thread only.
    private func readAvailable() {
        guard let input = session?.inputStream else { return }
        var buffer = [UInt8](repeating: 0, count: 1024)
        while input.hasBytesAvailable {
            let count = input.read(&buffer, maxLength: buffer.count)
            if count < 0 {
                linkLost(CommunicationError.errorOccurred(input.streamError ?? CommunicationError.invalidData))
                return
            }
            if count == 0 { break }
            core.receive(Array(buffer.prefix(count)))
        }
    }

    static func isLinkLoss(_ error: Error) -> Bool {
        guard let error = error as? CommunicationError else { return false }
        switch error {
        case .connectionClosed, .errorOccurred, .cancelled: return true
        case .invalidData, .timeout: return false
        }
    }

    // MARK: - StreamDelegate (stream thread)

    func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        guard let session, aStream === session.inputStream || aStream === session.outputStream else { return }
        switch eventCode {
        case .hasBytesAvailable:
            readAvailable()
        case .hasSpaceAvailable:
            flushOutput()
        case .endEncountered:
            linkLost(CommunicationError.connectionClosed)
        case .errorOccurred:
            linkLost(CommunicationError.errorOccurred(aStream.streamError ?? CommunicationError.invalidData))
        default:
            break
        }
    }
}
#endif

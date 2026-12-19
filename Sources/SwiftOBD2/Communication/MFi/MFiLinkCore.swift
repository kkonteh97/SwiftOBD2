import Foundation

/// The ELM327 exchange over an ExternalAccessory session, kept apart from the streams so it can be
/// tested: the owner feeds it the bytes it reads, writes the bytes it queues, and tells it when a
/// deadline passes or the link goes.
///
/// It fixes the defects of the first USB stub (`SerialManager`):
/// - a reply split over several reads is put back together before the `>` prompt ends it;
/// - in monitor mode a frame split over two reads stays one frame, and a frame cut off at the end
///   is dropped rather than returned truncated;
/// - output the stream doesn't take in one write stays queued for the next `hasSpaceAvailable`,
///   never silently lost;
/// - a deadline fails the command with `CommunicationError.timeout`, a closed link with whatever
///   error the owner passes (`connectionClosed` for an end of stream).
///
/// Two rules keep a reply with the command that asked for it:
/// - **One exchange at a time.** A command or monitor started while another is running is refused
///   with `MFiAccessoryError.commandInFlight`; the running one is left alone, as the BLE transport
///   does. The ELM327 would otherwise be interrupted mid-reply.
/// - **Drain after an abandoned exchange.** A command that timed out or was cancelled, and a
///   monitor that was stopped, still get a late reply and `>` from the adapter. Until that stray
///   prompt arrives, or `drainWindow` passes, incoming bytes are thrown away and a new command is
///   held, then sent. The owner schedules the end of the window through `onDrainStarted`.
///
/// Not thread-safe: the owner calls it from one thread only (its stream thread).
final class MFiLinkCore {
    typealias ResponseHandler = (Result<String, Error>) -> Void
    typealias MonitorHandler = (Result<[String], Error>) -> Void

    /// How long to wait for the stray `>` of an abandoned exchange before sending the next command.
    static let drainWindow: TimeInterval = 0.3

    /// Called when a drain starts, with the token to pass to `endDrain(token:)` once
    /// `drainWindow` has passed.
    var onDrainStarted: ((UUID) -> Void)?

    private var outbound: [UInt8] = []
    private var receiveBuffer = ""

    private var pendingToken: UUID?
    private var pendingHandler: ResponseHandler?

    private var monitorToken: UUID?
    private var monitorHandler: MonitorHandler?
    private var monitorFrames: [String] = []
    private var monitorPartial = ""

    private var drainToken: UUID?
    /// A command (with its carriage return) waiting for a drain to end.
    private var heldOutput: String?

    /// A closed core fails every new command at once with `connectionClosed`.
    private(set) var isClosed: Bool

    init(isClosed: Bool = false) {
        self.isClosed = isClosed
    }

    var hasPendingOutput: Bool { !outbound.isEmpty }
    var isAwaitingResponse: Bool { pendingHandler != nil }
    var isMonitoring: Bool { monitorHandler != nil }
    var isDraining: Bool { drainToken != nil }
    private var isBusy: Bool { pendingHandler != nil || monitorHandler != nil }

    // MARK: Commands

    /// Queues `command` and waits for the reply up to the `>` prompt. Refused with
    /// `commandInFlight` while another command or monitor is running.
    func beginCommand(_ command: String, token: UUID, handler: @escaping ResponseHandler) {
        guard !isClosed else {
            handler(.failure(CommunicationError.connectionClosed))
            return
        }
        guard !isBusy else {
            handler(.failure(MFiAccessoryError.commandInFlight))
            return
        }
        receiveBuffer = ""
        pendingToken = token
        pendingHandler = handler
        send(command + "\r")
    }

    /// The deadline for the command started with `token` has passed. Ignored if that command
    /// already finished.
    func timeOut(token: UUID) {
        abandon(token: token, error: CommunicationError.timeout)
    }

    /// The caller of the command started with `token` went away (its task was cancelled). Fails it
    /// with `CancellationError`. Ignored if that command already finished.
    func cancel(token: UUID) {
        abandon(token: token, error: CancellationError())
    }

    /// Queues a monitor command (such as `ATMA`) and collects every complete line until
    /// `endMonitor(token:)`. Refused with `commandInFlight` while another exchange is running.
    func beginMonitor(_ command: String, token: UUID, handler: @escaping MonitorHandler) {
        guard !isClosed else {
            handler(.failure(CommunicationError.connectionClosed))
            return
        }
        guard !isBusy else {
            handler(.failure(MFiAccessoryError.commandInFlight))
            return
        }
        monitorToken = token
        monitorHandler = handler
        monitorFrames = []
        monitorPartial = ""
        send(command + "\r")
    }

    /// Ends the monitor started with `token`: hands over the frames and queues a carriage return,
    /// which stops the ELM327 monitoring, then drains its closing prompt. Ignored if that monitor
    /// already ended.
    func endMonitor(token: UUID) {
        guard monitorToken == token, monitorHandler != nil else { return }
        let wasSent = heldOutput == nil
        heldOutput = nil
        finishMonitor()
        guard wasSent else { return }
        enqueue("\r")
        startDrain()
    }

    /// The drain started with `token` has run its window: sends a held command. Ignored if that
    /// drain already ended.
    func endDrain(token: UUID) {
        guard drainToken == token else { return }
        finishDrain()
    }

    // MARK: Input

    func receive(_ bytes: [UInt8]) {
        guard !bytes.isEmpty, !isClosed else { return }
        let chunk = String(decoding: bytes, as: UTF8.self)

        if drainToken != nil {
            // The abandoned exchange's tail, up to and including its prompt, is thrown away. Nothing
            // after the prompt was asked for: a held command is only queued now.
            if chunk.contains(">") { finishDrain() }
            return
        }

        if monitorHandler != nil {
            monitorPartial += chunk
            var parts = monitorPartial.components(separatedBy: Self.lineBreaks)
            monitorPartial = parts.removeLast()
            monitorFrames += Self.cleaned(parts)
            return
        }

        receiveBuffer += chunk
        guard let prompt = receiveBuffer.firstIndex(of: ">") else { return }
        let raw = String(receiveBuffer[...prompt])
        // Anything after the prompt was not asked for; the next command starts clean.
        receiveBuffer = ""
        guard let handler = pendingHandler else { return }
        pendingHandler = nil
        pendingToken = nil
        handler(.success(raw))
    }

    // MARK: Output

    func enqueue(_ string: String) {
        outbound += Array(string.utf8)
    }

    /// Hands queued output to `write`, which returns how many bytes it took: 0 when the stream has
    /// no space (the rest waits for the next call), or a negative number on a write error.
    /// Returns false on a write error.
    @discardableResult
    func flush(_ write: ([UInt8]) -> Int) -> Bool {
        while !outbound.isEmpty {
            let written = write(outbound)
            if written < 0 { return false }
            if written == 0 { break }
            outbound.removeFirst(min(written, outbound.count))
        }
        return true
    }

    // MARK: Closing

    /// The link is gone: fails the waiting command with `error`, hands over any monitor frames
    /// and drops queued output. Every later command fails with `connectionClosed`.
    func close(_ error: Error) {
        isClosed = true
        outbound.removeAll()
        receiveBuffer = ""
        drainToken = nil
        heldOutput = nil
        failPending(error)
        finishMonitor()
    }

    // MARK: Helpers

    /// The lines of an ELM327 reply, without blank lines and without the `>` prompt, including a
    /// prompt some adapters put straight after the last line ("OK>", "41 0D 32>").
    static func lines(_ raw: String) -> [String] {
        cleaned(raw.components(separatedBy: lineBreaks))
    }

    private static let lineBreaks = CharacterSet(charactersIn: "\r\n")

    private static func cleaned(_ parts: [String]) -> [String] {
        parts.map { $0.replacingOccurrences(of: ">", with: "").trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Queues `output`, or holds it while a drain is running.
    private func send(_ output: String) {
        if drainToken != nil {
            heldOutput = output
        } else {
            enqueue(output)
        }
    }

    private func abandon(token: UUID, error: Error) {
        guard pendingToken == token else { return }
        // A command still held never reached the adapter, so nothing will come back for it.
        let wasSent = heldOutput == nil
        heldOutput = nil
        failPending(error)
        if wasSent { startDrain() }
    }

    private func startDrain() {
        let token = UUID()
        drainToken = token
        receiveBuffer = ""
        onDrainStarted?(token)
    }

    private func finishDrain() {
        drainToken = nil
        receiveBuffer = ""
        if let held = heldOutput {
            heldOutput = nil
            enqueue(held)
        }
    }

    private func failPending(_ error: Error) {
        guard let handler = pendingHandler else { return }
        pendingHandler = nil
        pendingToken = nil
        handler(.failure(error))
    }

    private func finishMonitor() {
        guard let handler = monitorHandler else { return }
        let frames = monitorFrames
        monitorHandler = nil
        monitorToken = nil
        monitorFrames = []
        monitorPartial = ""
        handler(.success(frames))
    }
}

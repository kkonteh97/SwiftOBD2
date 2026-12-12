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
/// Not thread-safe: the owner calls it from one thread only (its stream thread).
final class MFiLinkCore {
    typealias ResponseHandler = (Result<String, Error>) -> Void
    typealias MonitorHandler = ([String]) -> Void

    private var outbound: [UInt8] = []
    private var receiveBuffer = ""

    private var pendingToken: UUID?
    private var pendingHandler: ResponseHandler?

    private var monitorToken: UUID?
    private var monitorHandler: MonitorHandler?
    private var monitorFrames: [String] = []
    private var monitorPartial = ""

    /// A closed core fails every new command at once with `connectionClosed`.
    private(set) var isClosed: Bool

    init(isClosed: Bool = false) {
        self.isClosed = isClosed
    }

    var hasPendingOutput: Bool { !outbound.isEmpty }
    var isAwaitingResponse: Bool { pendingHandler != nil }
    var isMonitoring: Bool { monitorHandler != nil }

    // MARK: Commands

    /// Queues `command` and waits for the reply up to the `>` prompt. A command still waiting is
    /// failed with `cancelled` first, since its caller would otherwise wait forever.
    func beginCommand(_ command: String, token: UUID, handler: @escaping ResponseHandler) {
        guard !isClosed else {
            handler(.failure(CommunicationError.connectionClosed))
            return
        }
        failPending(CommunicationError.cancelled)
        finishMonitor()
        receiveBuffer = ""
        pendingToken = token
        pendingHandler = handler
        enqueue(command + "\r")
    }

    /// The deadline for the command started with `token` has passed. Ignored if that command
    /// already finished.
    func timeOut(token: UUID) {
        guard pendingToken == token else { return }
        failPending(CommunicationError.timeout)
    }

    /// Queues a monitor command (such as `ATMA`) and collects every complete line until
    /// `endMonitor(token:)`.
    func beginMonitor(_ command: String, token: UUID, handler: @escaping MonitorHandler) {
        guard !isClosed else {
            handler([])
            return
        }
        failPending(CommunicationError.cancelled)
        finishMonitor()
        monitorToken = token
        monitorHandler = handler
        enqueue(command + "\r")
    }

    /// Ends the monitor started with `token`: hands over the frames and queues a carriage return,
    /// which stops the ELM327 monitoring. Ignored if that monitor already ended.
    func endMonitor(token: UUID) {
        guard monitorToken == token, monitorHandler != nil else { return }
        finishMonitor()
        enqueue("\r")
    }

    // MARK: Input

    func receive(_ bytes: [UInt8]) {
        guard !bytes.isEmpty, !isClosed else { return }
        let chunk = String(decoding: bytes, as: UTF8.self)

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
        failPending(error)
        finishMonitor()
    }

    // MARK: Helpers

    /// The lines of an ELM327 reply, without blank lines and the `>` prompt.
    static func lines(_ raw: String) -> [String] {
        cleaned(raw.components(separatedBy: lineBreaks))
    }

    private static let lineBreaks = CharacterSet(charactersIn: "\r\n")

    private static func cleaned(_ parts: [String]) -> [String] {
        parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != ">" }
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
        handler(frames)
    }
}

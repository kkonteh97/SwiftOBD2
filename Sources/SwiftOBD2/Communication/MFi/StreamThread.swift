import Foundation

/// A thread with its own run loop, for stream delegates that shouldn't run on the main thread.
/// Blocks passed to `perform` run on it in order. It starts on first use and runs until `stop()`.
final class StreamThread: Thread, @unchecked Sendable {
    private let started = DispatchSemaphore(value: 0)
    private let startLock = NSLock()
    private var didStart = false
    /// Set on the thread itself before `started` is signalled; read only after that.
    private var cfRunLoop: CFRunLoop?

    init(name: String) {
        super.init()
        self.name = name
        qualityOfService = .userInitiated
    }

    override func main() {
        // A port keeps the run loop from returning at once while no stream is scheduled.
        RunLoop.current.add(Port(), forMode: .default)
        cfRunLoop = CFRunLoopGetCurrent()
        started.signal()
        while !isCancelled {
            autoreleasepool {
                _ = RunLoop.current.run(mode: .default, before: .distantFuture)
            }
        }
    }

    /// Runs `block` on the thread, after any block passed before it.
    func perform(_ block: @escaping () -> Void) {
        startIfNeeded()
        guard let loop = cfRunLoop else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue, block)
        CFRunLoopWakeUp(loop)
    }

    /// Runs `block` on the thread and waits for it. Never call it from the thread itself, or
    /// after `stop()`.
    func performAndWait(_ block: @escaping () -> Void) {
        let done = DispatchSemaphore(value: 0)
        perform {
            block()
            done.signal()
        }
        done.wait()
    }

    /// Runs `block` on the thread after `delay` seconds.
    func perform(after delay: TimeInterval, _ block: @escaping () -> Void) {
        perform {
            let timer = Timer(timeInterval: delay, repeats: false) { _ in block() }
            RunLoop.current.add(timer, forMode: .default)
        }
    }

    /// Ends the thread once the blocks already passed have run.
    func stop() {
        startLock.lock()
        let running = didStart
        startLock.unlock()
        guard running, let loop = cfRunLoop else { return }
        cancel()
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) {
            CFRunLoopStop(CFRunLoopGetCurrent())
        }
        CFRunLoopWakeUp(loop)
    }

    private func startIfNeeded() {
        startLock.lock()
        defer { startLock.unlock() }
        guard !didStart else { return }
        didStart = true
        start()
        started.wait()
    }
}

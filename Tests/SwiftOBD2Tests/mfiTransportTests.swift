@testable import SwiftOBD2
import XCTest

/// The MFi (ExternalAccessory) transport's byte handling, protocol matching and thread, without an
/// adapter: `MFiLinkCore` takes bytes in and hands bytes out, so streams aren't needed.
final class MFiLinkCoreTests: XCTestCase {
    private func bytes(_ string: String) -> [UInt8] { Array(string.utf8) }

    /// Drains the core's queued output as one string, as a stream with room for everything would.
    private func written(_ core: MFiLinkCore) -> String {
        var out: [UInt8] = []
        core.flush { chunk in
            out += chunk
            return chunk.count
        }
        return String(decoding: out, as: UTF8.self)
    }

    // MARK: Replies

    func testReplySplitOverSeveralReadsIsJoinedAtThePrompt() {
        let core = MFiLinkCore()
        var result: Result<String, Error>?
        core.beginCommand("0100", token: UUID()) { result = $0 }
        XCTAssertEqual(written(core), "0100\r")

        core.receive(bytes("41 00 BE"))
        core.receive(bytes(" 3F A8 13\r"))
        XCTAssertNil(result, "no prompt yet, so no reply")
        core.receive(bytes("\r>"))

        guard case .success(let raw)? = result else { return XCTFail("expected a reply, got \(String(describing: result))") }
        XCTAssertEqual(MFiLinkCore.lines(raw), ["41 00 BE 3F A8 13"])
        XCTAssertFalse(core.isAwaitingResponse)
    }

    func testBytesBeforeACommandAreNotPartOfItsReply() {
        let core = MFiLinkCore()
        core.receive(bytes("STOPPED\r"))
        var result: Result<String, Error>?
        core.beginCommand("ATRV", token: UUID()) { result = $0 }
        core.receive(bytes("12.6V\r\r>"))
        guard case .success(let raw)? = result else { return XCTFail("expected a reply") }
        XCTAssertEqual(MFiLinkCore.lines(raw), ["12.6V"])
    }

    func testNonASCIIBytesDoNotDropTheReply() {
        let core = MFiLinkCore()
        var result: Result<String, Error>?
        core.beginCommand("ATI", token: UUID()) { result = $0 }
        core.receive([0xFF] + bytes("ELM327 v1.5\r>"))
        guard case .success(let raw)? = result else { return XCTFail("expected a reply") }
        XCTAssertTrue(raw.contains("ELM327 v1.5"))
    }

    // MARK: Deadlines and overlaps

    func testDeadlineFailsTheCommandWithTimeout() {
        let core = MFiLinkCore()
        let token = UUID()
        var result: Result<String, Error>?
        core.beginCommand("0100", token: token) { result = $0 }
        core.timeOut(token: token)
        guard case .failure(CommunicationError.timeout)? = result else {
            return XCTFail("expected .timeout, got \(String(describing: result))")
        }
    }

    func testAnOldDeadlineDoesNotFailANewerCommand() {
        let core = MFiLinkCore()
        let first = UUID()
        core.beginCommand("0100", token: first) { _ in }
        core.receive(bytes("41 00 00 00 00 00\r>"))

        var result: Result<String, Error>?
        core.beginCommand("0105", token: UUID()) { result = $0 }
        core.timeOut(token: first)
        XCTAssertNil(result, "the first command's deadline must not touch the second")
        XCTAssertTrue(core.isAwaitingResponse)
    }

    func testANewCommandCancelsOneStillWaiting() {
        let core = MFiLinkCore()
        var first: Result<String, Error>?
        core.beginCommand("0100", token: UUID()) { first = $0 }
        core.beginCommand("0105", token: UUID()) { _ in }
        guard case .failure(CommunicationError.cancelled)? = first else {
            return XCTFail("expected .cancelled, got \(String(describing: first))")
        }
    }

    // MARK: Output

    func testOutputTheStreamDoesNotTakeWaitsForTheNextFlush() {
        let core = MFiLinkCore()
        core.beginCommand("ATSP6", token: UUID()) { _ in }

        var sent: [UInt8] = []
        // Room for 3 bytes, then none.
        var room = 3
        core.flush { chunk in
            let n = min(room, chunk.count)
            sent += chunk.prefix(n)
            room -= n
            return n
        }
        XCTAssertEqual(String(decoding: sent, as: UTF8.self), "ATS")
        XCTAssertTrue(core.hasPendingOutput)

        // hasSpaceAvailable: the rest goes, in order, nothing lost or repeated.
        XCTAssertEqual(written(core), "P6\r")
        XCTAssertFalse(core.hasPendingOutput)
    }

    func testAWriteErrorIsReported() {
        let core = MFiLinkCore()
        core.enqueue("ATZ\r")
        XCTAssertFalse(core.flush { _ in -1 })
    }

    // MARK: Monitor mode

    func testMonitorKeepsAFrameSplitOverTwoReadsWhole() {
        let core = MFiLinkCore()
        let token = UUID()
        var frames: [String]?
        core.beginMonitor("ATMA", token: token) { frames = $0 }
        XCTAssertEqual(written(core), "ATMA\r")

        core.receive(bytes("7E8 03 41 0D"))
        core.receive(bytes(" 32\r7E8 03 41 0C 1A\r7E8 03 4"))
        core.endMonitor(token: token)

        // The last frame was cut off, so it is dropped rather than returned truncated.
        XCTAssertEqual(frames, ["7E8 03 41 0D 32", "7E8 03 41 0C 1A"])
        XCTAssertEqual(written(core), "\r", "a carriage return stops the ELM327 monitoring")
        XCTAssertFalse(core.isMonitoring)
    }

    func testAnOldMonitorDeadlineDoesNotEndANewerMonitor() {
        let core = MFiLinkCore()
        let first = UUID()
        core.beginMonitor("ATMA", token: first) { _ in }
        core.endMonitor(token: first)

        var frames: [String]?
        core.beginMonitor("ATMA", token: UUID()) { frames = $0 }
        core.endMonitor(token: first)
        XCTAssertNil(frames)
        XCTAssertTrue(core.isMonitoring)
    }

    // MARK: Closing

    func testEndOfStreamFailsTheWaiterAndLaterCommands() {
        let core = MFiLinkCore()
        var result: Result<String, Error>?
        var frames: [String]?
        core.beginCommand("0100", token: UUID()) { result = $0 }
        core.enqueue("unsent")
        core.close(CommunicationError.connectionClosed)

        guard case .failure(CommunicationError.connectionClosed)? = result else {
            return XCTFail("expected .connectionClosed, got \(String(describing: result))")
        }
        XCTAssertFalse(core.hasPendingOutput, "output for a closed link is dropped")

        var later: Result<String, Error>?
        core.beginCommand("0100", token: UUID()) { later = $0 }
        guard case .failure(CommunicationError.connectionClosed)? = later else {
            return XCTFail("a closed core must fail new commands at once")
        }
        core.beginMonitor("ATMA", token: UUID()) { frames = $0 }
        XCTAssertEqual(frames, [])
    }

    func testClosingHandsOverTheMonitorFramesSoFar() {
        let core = MFiLinkCore()
        var frames: [String]?
        core.beginMonitor("ATMA", token: UUID()) { frames = $0 }
        core.receive(bytes("7E8 03 41 0D 32\r"))
        core.close(CommunicationError.connectionClosed)
        XCTAssertEqual(frames, ["7E8 03 41 0D 32"])
    }

    func testANewCoreStartsClosedOnlyWhenAsked() {
        XCTAssertTrue(MFiLinkCore(isClosed: true).isClosed)
        XCTAssertFalse(MFiLinkCore().isClosed)
    }
}

final class MFiAccessorySelectionTests: XCTestCase {
    private func device(_ id: Int, serial: String = "", protocols: [String]) -> ExternalAccessoryDevice {
        ExternalAccessoryDevice(
            connectionID: id, name: "Adapter \(id)", manufacturer: "Maker", modelNumber: "M\(id)",
            serialNumber: serial, firmwareRevision: "1.0", hardwareRevision: "A", protocolStrings: protocols
        )
    }

    func testProtocolStringsMatchExactly() {
        XCTAssertEqual(MFiProtocol.vgate, "com.vgatemall", "Vgate's parameters file: no space")
        let vgate = device(1, protocols: ["com.vgatemall"])
        XCTAssertEqual(vgate.protocolString(in: [MFiProtocol.vgate]), "com.vgatemall")
        // No fuzzy match: iOS opens only the exact string, so the spelling in Vgate's emails
        // (a space after the dot) must neither match nor be matched.
        XCTAssertNil(vgate.protocolString(in: ["com. vgatemall"]))
        XCTAssertNil(device(2, protocols: ["com. vgatemall"]).protocolString(in: [MFiProtocol.vgate]))
    }

    func testNothingIsSelectedWhileTheAppDeclaresNoProtocol() {
        let accessories = [device(1, protocols: [MFiProtocol.obdLink])]
        XCTAssertNil(ExternalAccessoryDevice.select(from: accessories, declared: []))
    }

    func testOtherAccessoriesAreIgnored() {
        let accessories = [device(1, protocols: ["com.example.headphones"])]
        XCTAssertNil(ExternalAccessoryDevice.select(from: accessories, declared: [MFiProtocol.obdLink]))
    }

    func testDeclaredOrderDecidesThenConnectionID() {
        let accessories = [
            device(5, protocols: [MFiProtocol.vgate]),
            device(9, protocols: [MFiProtocol.obdLink]),
            device(7, protocols: [MFiProtocol.obdLink]),
        ]
        let pick = ExternalAccessoryDevice.select(from: accessories, declared: [MFiProtocol.obdLink, MFiProtocol.vgate])
        XCTAssertEqual(pick?.accessory.connectionID, 7)
        XCTAssertEqual(pick?.protocolString, MFiProtocol.obdLink)
    }

    func testTheChosenSerialWins() {
        let accessories = [
            device(1, serial: "AAA", protocols: [MFiProtocol.obdLink]),
            device(2, serial: "BBB", protocols: [MFiProtocol.vgate]),
        ]
        let declared = [MFiProtocol.obdLink, MFiProtocol.vgate]
        XCTAssertEqual(ExternalAccessoryDevice.select(from: accessories, declared: declared, preferredSerial: "BBB")?.accessory.connectionID, 2)
        // A chosen adapter that isn't connected falls back to the usual order.
        XCTAssertEqual(ExternalAccessoryDevice.select(from: accessories, declared: declared, preferredSerial: "ZZZ")?.accessory.connectionID, 1)
    }

    func testDeclaredListFromInfoPlist() {
        XCTAssertEqual(MFiProtocol.declared(from: nil), [])
        XCTAssertEqual(MFiProtocol.declared(from: "com.obdlink"), [], "not an array")
        XCTAssertEqual(
            MFiProtocol.declared(from: ["com.obdlink", "", "com.vgatemall", "com.obdlink"]),
            ["com.obdlink", "com.vgatemall"]
        )
    }

    func testAdapterInfoUsesTheBLEKeys() {
        let info = ExternalAccessoryDevice(
            connectionID: 1, name: "vLinker MS 12345", manufacturer: "Vgate", modelNumber: "MS",
            serialNumber: "", firmwareRevision: "2.3", hardwareRevision: "B", protocolStrings: [MFiProtocol.vgate]
        ).adapterInfo(protocolString: MFiProtocol.vgate)
        XCTAssertEqual(info["Manufacturer"], "Vgate")
        XCTAssertEqual(info["Model"], "MS")
        XCTAssertEqual(info["Firmware Revision"], "2.3")
        XCTAssertEqual(info["Hardware Revision"], "B")
        XCTAssertEqual(info["Protocol"], "com.vgatemall")
        XCTAssertEqual(info["Name"], "vLinker MS 12345")
        XCTAssertNil(info["Serial Number"], "empty values are left out")
    }

    #if os(iOS)
    func testLinkLossErrorsAreNotRetried() {
        XCTAssertTrue(MFiAccessoryManager.isLinkLoss(CommunicationError.connectionClosed))
        XCTAssertTrue(MFiAccessoryManager.isLinkLoss(CommunicationError.cancelled))
        XCTAssertFalse(MFiAccessoryManager.isLinkLoss(CommunicationError.timeout))
        XCTAssertFalse(MFiAccessoryManager.isLinkLoss(MFiAccessoryError.noAccessory))
    }
    #endif
}

final class StreamThreadTests: XCTestCase {
    func testBlocksRunInOrderOffTheMainThread() {
        let thread = StreamThread(name: "test")
        defer { thread.stop() }
        let done = expectation(description: "blocks ran")
        var order: [Int] = []
        var onMain = true
        for i in 0 ..< 5 {
            thread.perform {
                order.append(i)
                onMain = Thread.isMainThread
                if i == 4 { done.fulfill() }
            }
        }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(order, [0, 1, 2, 3, 4])
        XCTAssertFalse(onMain)
    }

    func testDelayedBlockRuns() {
        let thread = StreamThread(name: "test")
        defer { thread.stop() }
        let fired = expectation(description: "delayed block ran")
        let start = Date()
        thread.perform(after: 0.2) { fired.fulfill() }
        wait(for: [fired], timeout: 2)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.19)
    }
}

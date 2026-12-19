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

    func testACommandSentWhileAnotherWaitsIsRefusedAndTheFirstCarriesOn() {
        let core = MFiLinkCore()
        var first: Result<String, Error>?
        var second: Result<String, Error>?
        core.beginCommand("0100", token: UUID()) { first = $0 }
        XCTAssertEqual(written(core), "0100\r")
        core.beginCommand("1902FF", token: UUID()) { second = $0 }
        guard case .failure(MFiAccessoryError.commandInFlight)? = second else {
            return XCTFail("expected .commandInFlight, got \(String(describing: second))")
        }
        XCTAssertEqual(written(core), "", "the refused command never reaches the adapter")
        XCTAssertNil(first)

        core.receive(bytes("41 00 BE 3F A8 13\r>"))
        guard case .success(let raw)? = first else { return XCTFail("the first command must still get its reply") }
        XCTAssertEqual(MFiLinkCore.lines(raw), ["41 00 BE 3F A8 13"])
    }

    func testAMonitorStartedDuringACommandIsRefused() {
        let core = MFiLinkCore()
        core.beginCommand("0100", token: UUID()) { _ in }
        var frames: Result<[String], Error>?
        core.beginMonitor("ATMA", token: UUID()) { frames = $0 }
        guard case .failure(MFiAccessoryError.commandInFlight)? = frames else {
            return XCTFail("expected .commandInFlight")
        }
        XCTAssertTrue(core.isAwaitingResponse)
    }

    // MARK: Prompt on the last line

    func testAPromptStuckToTheLastLineIsStripped() {
        XCTAssertEqual(MFiLinkCore.lines("OK>"), ["OK"])
        XCTAssertEqual(MFiLinkCore.lines("41 0D 32>"), ["41 0D 32"])
        XCTAssertEqual(MFiLinkCore.lines("41 00 BE 3F A8 13\r41 00 98 18 80 01>"), ["41 00 BE 3F A8 13", "41 00 98 18 80 01"])
        XCTAssertEqual(MFiLinkCore.lines("SEARCHING...\r41 0C 1A F8\r\r>"), ["SEARCHING...", "41 0C 1A F8"])
    }

    func testAReplyEndingInPromptOnTheSameLineCompletesTheCommand() {
        let core = MFiLinkCore()
        var result: Result<String, Error>?
        core.beginCommand("ATE0", token: UUID()) { result = $0 }
        core.receive(bytes("OK>"))
        guard case .success(let raw)? = result else { return XCTFail("expected a reply") }
        XCTAssertEqual(MFiLinkCore.lines(raw), ["OK"])
    }

    // MARK: Drain after an abandoned exchange

    func testALateReplyAfterATimeoutDoesNotAnswerTheNextCommand() {
        let core = MFiLinkCore()
        var drains: [UUID] = []
        core.onDrainStarted = { drains.append($0) }
        let slow = UUID()
        core.beginCommand("0902", token: slow) { _ in }
        XCTAssertEqual(written(core), "0902\r")
        core.timeOut(token: slow)
        XCTAssertEqual(drains.count, 1)
        XCTAssertTrue(core.isDraining)

        var result: Result<String, Error>?
        core.beginCommand("0100", token: UUID()) { result = $0 }
        XCTAssertEqual(written(core), "", "held until the stray prompt has gone")

        // The 0902 reply arrives late.
        core.receive(bytes("49 02 01 53 41 4A\r>"))
        XCTAssertNil(result, "the late reply belongs to the abandoned command")
        XCTAssertFalse(core.isDraining)
        XCTAssertEqual(written(core), "0100\r", "the held command goes once the prompt is drained")

        core.receive(bytes("41 00 BE 3F A8 13\r>"))
        guard case .success(let raw)? = result else { return XCTFail("expected 0100's own reply") }
        XCTAssertEqual(MFiLinkCore.lines(raw), ["41 00 BE 3F A8 13"])
    }

    func testAStoppedMonitorsPromptIsDrained() {
        let core = MFiLinkCore()
        var drains: [UUID] = []
        core.onDrainStarted = { drains.append($0) }
        let monitor = UUID()
        core.beginMonitor("ATMA", token: monitor) { _ in }
        _ = written(core)
        core.endMonitor(token: monitor)
        XCTAssertEqual(written(core), "\r")
        XCTAssertEqual(drains.count, 1)

        var result: Result<String, Error>?
        core.beginCommand("0100", token: UUID()) { result = $0 }
        core.receive(bytes("7E8 03 4\rSTOPPED\r\r>"))
        XCTAssertNil(result)
        XCTAssertEqual(written(core), "0100\r")
        core.receive(bytes("41 00 BE 3F A8 13\r>"))
        guard case .success(let raw)? = result else { return XCTFail("expected 0100's own reply") }
        XCTAssertEqual(MFiLinkCore.lines(raw), ["41 00 BE 3F A8 13"])
    }

    func testADrainWithNoStrayPromptEndsAfterItsWindow() {
        let core = MFiLinkCore()
        var drains: [UUID] = []
        core.onDrainStarted = { drains.append($0) }
        let slow = UUID()
        core.beginCommand("0902", token: slow) { _ in }
        _ = written(core)
        core.timeOut(token: slow)

        core.beginCommand("0100", token: UUID()) { _ in }
        XCTAssertEqual(written(core), "")
        core.endDrain(token: UUID())
        XCTAssertTrue(core.isDraining, "another drain's deadline must not end this one")
        core.endDrain(token: drains[0])
        XCTAssertFalse(core.isDraining)
        XCTAssertEqual(written(core), "0100\r")
    }

    func testCancellingFailsTheCommandAndDrains() {
        let core = MFiLinkCore()
        var drains = 0
        core.onDrainStarted = { _ in drains += 1 }
        let token = UUID()
        var result: Result<String, Error>?
        core.beginCommand("1902FF", token: token) { result = $0 }
        core.cancel(token: token)
        guard case .failure(let error)? = result, error is CancellationError else {
            return XCTFail("expected CancellationError, got \(String(describing: result))")
        }
        XCTAssertEqual(drains, 1, "the adapter still answers, so its reply is drained")
    }

    func testCancellingAHeldCommandStartsNoSecondDrain() {
        let core = MFiLinkCore()
        var drains = 0
        core.onDrainStarted = { _ in drains += 1 }
        let slow = UUID()
        core.beginCommand("0902", token: slow) { _ in }
        core.timeOut(token: slow)
        let held = UUID()
        core.beginCommand("0100", token: held) { _ in }
        core.cancel(token: held)
        XCTAssertEqual(drains, 1, "the held command never reached the adapter")
        core.receive(bytes(">"))
        XCTAssertEqual(written(core), "0902\r", "nothing else is sent once the drain ends")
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
        core.beginMonitor("ATMA", token: token) { frames = try? $0.get() }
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
        core.receive(bytes(">"))

        var frames: [String]?
        core.beginMonitor("ATMA", token: UUID()) { frames = try? $0.get() }
        core.endMonitor(token: first)
        XCTAssertNil(frames)
        XCTAssertTrue(core.isMonitoring)
    }

    // MARK: Closing

    func testEndOfStreamFailsTheWaiterAndLaterCommands() {
        let core = MFiLinkCore()
        var result: Result<String, Error>?
        var frames: Result<[String], Error>?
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
        guard case .failure(CommunicationError.connectionClosed)? = frames else {
            return XCTFail("a closed core must refuse a monitor")
        }
    }

    func testClosingHandsOverTheMonitorFramesSoFar() {
        let core = MFiLinkCore()
        var frames: [String]?
        core.beginMonitor("ATMA", token: UUID()) { frames = try? $0.get() }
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
        let vgate = device(1, protocols: ["com.vgatemall"])
        XCTAssertEqual(vgate.protocolString(in: ["com.vgatemall"]), "com.vgatemall")
        // No fuzzy match: iOS opens only the exact string, so the spelling in Vgate's emails
        // (a space after the dot) must neither match nor be matched.
        XCTAssertNil(vgate.protocolString(in: ["com. vgatemall"]))
        XCTAssertNil(device(2, protocols: ["com. vgatemall"]).protocolString(in: ["com.vgatemall"]))
    }

    func testNothingIsSelectedWhileTheAppDeclaresNoProtocol() {
        let accessories = [device(1, protocols: ["com.obdlink"])]
        XCTAssertNil(ExternalAccessoryDevice.select(from: accessories, declared: []))
    }

    func testOtherAccessoriesAreIgnored() {
        let accessories = [device(1, protocols: ["com.example.headphones"])]
        XCTAssertNil(ExternalAccessoryDevice.select(from: accessories, declared: ["com.obdlink"]))
    }

    func testDeclaredOrderDecidesThenConnectionID() {
        let accessories = [
            device(5, protocols: ["com.vgatemall"]),
            device(9, protocols: ["com.obdlink"]),
            device(7, protocols: ["com.obdlink"]),
        ]
        let pick = ExternalAccessoryDevice.select(from: accessories, declared: ["com.obdlink", "com.vgatemall"])
        XCTAssertEqual(pick?.accessory.connectionID, 7)
        XCTAssertEqual(pick?.protocolString, "com.obdlink")
    }

    func testTheChosenSerialWins() {
        let accessories = [
            device(1, serial: "AAA", protocols: ["com.obdlink"]),
            device(2, serial: "BBB", protocols: ["com.vgatemall"]),
        ]
        let declared = ["com.obdlink", "com.vgatemall"]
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
            serialNumber: "", firmwareRevision: "2.3", hardwareRevision: "B", protocolStrings: ["com.vgatemall"]
        ).adapterInfo(protocolString: "com.vgatemall")
        XCTAssertEqual(info["Manufacturer"], "Vgate")
        XCTAssertEqual(info["Model"], "MS")
        XCTAssertEqual(info["Firmware Revision"], "2.3")
        XCTAssertEqual(info["Hardware Revision"], "B")
        XCTAssertEqual(info["Protocol"], "com.vgatemall")
        XCTAssertEqual(info["Name"], "vLinker MS 12345")
        XCTAssertNil(info["Serial Number"], "empty values are left out")
    }

    func testTheConnectRetryRule() {
        XCTAssertFalse(OBDService.isWorthRetrying(CommunicationError.cancelled), "a disconnect must not start another connect")
        XCTAssertFalse(OBDService.isWorthRetrying(CancellationError()))
        XCTAssertFalse(OBDService.isWorthRetrying(MFiAccessoryError.noDeclaredProtocols))
        XCTAssertTrue(OBDService.isWorthRetrying(CommunicationError.connectionClosed))
        XCTAssertTrue(OBDService.isWorthRetrying(CommunicationError.timeout))
    }

    #if os(iOS)
    func testADisconnectDuringAConnectStopsTheInstall() {
        XCTAssertTrue(MFiAccessoryManager.mayInstall(startGeneration: 3, currentGeneration: 3))
        XCTAssertFalse(MFiAccessoryManager.mayInstall(startGeneration: 3, currentGeneration: 4))
    }

    func testLinkLossErrorsAreNotRetried() {
        XCTAssertTrue(MFiAccessoryManager.isLinkLoss(CommunicationError.connectionClosed))
        XCTAssertTrue(MFiAccessoryManager.isLinkLoss(CommunicationError.cancelled))
        XCTAssertFalse(MFiAccessoryManager.isLinkLoss(CommunicationError.timeout))
        XCTAssertFalse(MFiAccessoryManager.isLinkLoss(MFiAccessoryError.noAccessory))
        XCTAssertFalse(MFiAccessoryManager.isLinkLoss(MFiAccessoryError.commandInFlight), "a refused overlap is not a lost link")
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

    func testPerformAndWaitReturnsAfterTheBlock() {
        let thread = StreamThread(name: "test")
        defer { thread.stop() }
        var ran = false
        thread.performAndWait { ran = true }
        XCTAssertTrue(ran)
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

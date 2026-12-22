import Darwin
import Foundation
import Testing
@testable import HavmCore

/// Protocol framing, resynchronization, and lifecycle tests for ``GuestAgent``,
/// driven over real POSIX pipes with a scripted peer standing in for `qemu-ga`.
///
/// Blocking POSIX `read()` calls in the scripted peer run on a dedicated GCD
/// queue (never on Swift's cooperative thread pool), so low-core CI runners
/// cannot deadlock from cooperative-pool starvation when tests run in parallel.
@Suite struct GuestAgentTests {

    // MARK: - Wire framing helpers

    @Test func stripSentinelDiscardsLeadingGarbageAndCRLF() {
        var raw = Data("partial-garbage".utf8)
        raw.append(0xFF)
        raw.append(Data("{\"return\":42}\r\n".utf8))

        #expect(GuestAgent.stripSentinelPrefix(raw) == Data("{\"return\":42}".utf8))
    }

    @Test func syncReplyMatchesOnlyExactInt32ID() {
        var good = Data([0xFF])
        good.append(Data("{\"return\":12345}".utf8))
        #expect(GuestAgent.matchesSyncReply(good, expectedID: 12345))
        #expect(!GuestAgent.matchesSyncReply(good, expectedID: 54321))
        #expect(!GuestAgent.matchesSyncReply(Data("{\"return\":true}".utf8), expectedID: 1))
        #expect(!GuestAgent.matchesSyncReply(Data("{\"error\":{\"class\":\"GenericError\"}}".utf8), expectedID: 1))
    }

    @Test func parseErrorFormatsClassAndDescription() {
        let both = Data("{\"error\":{\"class\":\"CommandDisabled\",\"desc\":\"disabled by policy\"}}".utf8)
        #expect(GuestAgent.parseError(from: both) == "CommandDisabled: disabled by policy")

        let descOnly = Data("{\"error\":{\"desc\":\"spawn failed\"}}".utf8)
        #expect(GuestAgent.parseError(from: descOnly) == "spawn failed")

        let notAnError = Data("{\"return\":{}}".utf8)
        #expect(GuestAgent.parseError(from: notAnError) == nil)
    }

    // MARK: - Pipe-backed protocol flows

    @Test func shutdownSyncsAndSendsPowerdownCommand() async throws {
        let harness = PipeHarness()
        defer { harness.close() }

        let peer = harness.startPeer { () -> String? in
            guard let syncID = harness.readSyncID() else { return nil }
            harness.writeFromGuest(Data([0xFF]) + Data("{\"return\":\(syncID)}\n".utf8))
            return harness.readLineFromHost()
        }

        let result = await harness.agent.shutdown(timeout: 2)
        let shutdownCommand = await peer.value()

        #expect(result == .accepted)
        let commandData = try #require(shutdownCommand?.data(using: .utf8))
        let json = try #require(JSONSerialization.jsonObject(with: commandData) as? [String: Any])
        #expect(json["execute"] as? String == "guest-shutdown")
        let args = json["arguments"] as? [String: Any]
        #expect(args?["mode"] as? String == "powerdown")
    }

    @Test func syncRecoversFromLeadingGarbageAndStaleReplies() async {
        let harness = PipeHarness()
        defer { harness.close() }

        let peer = harness.startPeer { () -> String? in
            guard let syncID = harness.readSyncID() else { return nil }
            // Stale line, another wrong sync ID, then garbage + 0xFF + real reply.
            harness.writeFromGuest(Data("not json at all\n".utf8))
            harness.writeFromGuest(Data("{\"return\":999999999}\n".utf8))
            var synced = Data("pre-sentinel-junk".utf8)
            synced.append(0xFF)
            synced.append(Data("{\"return\":\(syncID)}\n".utf8))
            harness.writeFromGuest(synced)
            return harness.readLineFromHost()
        }

        let result = await harness.agent.shutdown(timeout: 2)
        let shutdownLine = await peer.value()

        #expect(result == .accepted)
        #expect(shutdownLine?.contains("guest-shutdown") == true)
    }

    @Test func shutdownFailsWhenGuestAgentReturnsError() async {
        let harness = PipeHarness(errorCheckDelay: 0.5)
        defer { harness.close() }

        let peer = harness.startPeer {
            guard let syncID = harness.readSyncID() else { return }
            harness.writeFromGuest(Data([0xFF]) + Data("{\"return\":\(syncID)}\n".utf8))
            _ = harness.readLineFromHost()
            harness.writeFromGuest(
                Data("{\"error\":{\"class\":\"CommandDisabled\",\"desc\":\"blocked\"}}\n".utf8)
            )
        }

        let result = await harness.agent.shutdown(timeout: 2)
        await peer.value()

        #expect(result == .failed)
    }

    @Test func shutdownCountsImmediateEOFAsAccepted() async {
        let harness = PipeHarness(errorCheckDelay: 0.5)
        defer { harness.close() }

        let peer = harness.startPeer {
            guard let syncID = harness.readSyncID() else { return }
            harness.writeFromGuest(Data([0xFF]) + Data("{\"return\":\(syncID)}\n".utf8))
            _ = harness.readLineFromHost()
            // Guest tears down and closes the virtio-serial port immediately.
            try? harness.guestWrite.close()
        }

        let result = await harness.agent.shutdown(timeout: 2)
        await peer.value()

        #expect(result == .accepted)
    }

    @Test func shutdownFailsPromptlyWhenAgentIsSilent() async {
        let harness = PipeHarness()
        defer { harness.close() }

        let start = Date()
        let result = await harness.agent.shutdown(timeout: 0.2)
        let elapsed = Date().timeIntervalSince(start)

        #expect(result == .failed)
        #expect(elapsed < 1.5)
    }

    @Test func disconnectedPortFailsImmediatelyUntilOpened() async {
        let harness = PipeHarness(initiallyConnected: false)
        defer { harness.close() }

        // Pre-open garbage should be discarded when the port opens.
        harness.writeFromGuest(Data("stale-before-open\n".utf8))
        #expect(await harness.agent.shutdown(timeout: 2) == .failed)

        harness.agent.markPortOpen(true)
        #expect(harness.agent.isConnected)

        let peer = harness.startPeer { () -> String? in
            guard let syncID = harness.readSyncID() else { return nil }
            harness.writeFromGuest(Data([0xFF]) + Data("{\"return\":\(syncID)}\n".utf8))
            return harness.readLineFromHost()
        }

        let result = await harness.agent.shutdown(timeout: 2)
        let shutdownLine = await peer.value()

        #expect(result == .accepted)
        #expect(shutdownLine?.contains("guest-shutdown") == true)
    }

    @Test func closeUnblocksInFlightShutdown() async {
        let harness = PipeHarness()
        defer { harness.close() }

        let syncArrived = harness.startPeer {
            _ = harness.readSyncID()
        }

        let shutdownTask = Task {
            await harness.agent.shutdown(timeout: 5)
        }

        // Wait (off the cooperative pool) until the host has sent the sync frame, then close.
        await syncArrived.value()
        harness.agent.close()

        let result = await shutdownTask.value
        #expect(result == .failed)
        #expect(!harness.agent.isConnected)
    }
}

// MARK: - Scripted peer harness

/// Future backed by a dedicated GCD queue so blocking POSIX I/O in test peers
/// never occupies Swift's cooperative thread pool.
final class PeerWork<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: T?
    private var waiter: CheckedContinuation<T, Never>?

    init(label: String, _ body: @escaping @Sendable () -> T) {
        let queue = DispatchQueue(label: label)
        queue.async { [self] in
            let output = body()
            lock.lock()
            if let cont = waiter {
                waiter = nil
                lock.unlock()
                cont.resume(returning: output)
            } else {
                result = output
                lock.unlock()
            }
        }
    }

    func value() async -> T {
        await withCheckedContinuation { cont in
            lock.lock()
            if let output = result {
                lock.unlock()
                cont.resume(returning: output)
            } else {
                waiter = cont
                lock.unlock()
            }
        }
    }
}

private final class PipeHarness: @unchecked Sendable {
    let hostToGuest = Pipe()
    let guestToHost = Pipe()
    let agent: GuestAgent

    var guestRead: FileHandle { hostToGuest.fileHandleForReading }
    var guestWrite: FileHandle { guestToHost.fileHandleForWriting }

    private var peerBuffer = Data()

    init(initiallyConnected: Bool = true, errorCheckDelay: TimeInterval = 0.05) {
        self.agent = GuestAgent(
            readHandle: guestToHost.fileHandleForReading,
            writeHandle: hostToGuest.fileHandleForWriting,
            initiallyConnected: initiallyConnected,
            errorCheckDelay: errorCheckDelay
        )
    }

    func startPeer<T: Sendable>(_ body: @escaping @Sendable () -> T) -> PeerWork<T> {
        PeerWork(label: "havm.test.guest-agent-peer.\(UUID().uuidString)", body)
    }

    func close() {
        agent.close()
        try? guestRead.close()
        try? guestWrite.close()
    }

    func writeFromGuest(_ data: Data) {
        try? guestWrite.write(contentsOf: data)
    }

    /// Read one `\n`-terminated line written by the host, stripping any leading `0xFF`.
    /// Uses `poll(2)` with a hard timeout so a broken peer can never hang CI.
    func readLineFromHost(timeoutMs: Int32 = 5_000) -> String? {
        let fd = guestRead.fileDescriptor
        var buf = [UInt8](repeating: 0, count: 1024)
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while true {
            if let nl = peerBuffer.firstIndex(of: UInt8(ascii: "\n")) {
                let raw = Data(peerBuffer[..<nl])
                peerBuffer.removeSubrange(...nl)
                let cleaned = GuestAgent.stripSentinelPrefix(raw)
                return String(data: cleaned, encoding: .utf8)
            }
            let remainingMs = Int32(max(0, deadline.timeIntervalSinceNow * 1000.0))
            guard remainingMs > 0 else { return nil }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, remainingMs)
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { return nil }
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                peerBuffer.append(contentsOf: buf[0..<n])
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return nil
            }
        }
    }

    /// Read a `guest-sync-delimited` command from the host and extract its `id`.
    func readSyncID() -> Int32? {
        guard let line = readLineFromHost(),
              let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["execute"] as? String == "guest-sync-delimited",
              let args = json["arguments"] as? [String: Any],
              let id = args["id"] as? Int else {
            return nil
        }
        return Int32(id)
    }
}

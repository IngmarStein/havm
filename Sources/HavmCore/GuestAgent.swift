import Darwin
import Foundation
import Logging
import Synchronization

/// Minimal QEMU Guest Agent (QGA) client over a virtio-serial port.
///
/// HA OS `generic-aarch64` bundles `qemu-guest-agent` and starts
/// `qemu-guest.service` automatically when `/dev/virtio-ports/org.qemu.guest_agent.0`
/// is attached and `systemd-detect-virt` reports `apple` (HA OS PR #5196).
/// Speaking QGA over Virtualization.framework's `VZVirtioConsoleDeviceConfiguration`
/// gives `havm` a zero-config, network-independent graceful shutdown path that
/// fails fast on older HA OS releases where `qemu-ga` is not running.
///
/// Protocol summary (`qga/qapi-schema.json`):
/// - Newline-delimited JSON over the byte stream.
/// - Resynchronize with `0xFF` + `guest-sync-delimited` before issuing a command;
///   the agent echoes `0xFF` + `{"return": <id>}\n`.
/// - `guest-shutdown` returns nothing on success (the guest halts) and returns
///   `{"error": ...}` immediately if it refuses or fails to spawn shutdown.
public final class GuestAgent: @unchecked Sendable {

    /// Virtio-serial port name watched by HA OS's `qemu-guest.service`.
    public static let portName = "org.qemu.guest_agent.0"

    /// Result of a `shutdown(timeout:)` attempt.
    public enum ShutdownResult: Equatable, Sendable {
        /// `qemu-ga` synced and accepted `guest-shutdown` without an immediate error.
        case accepted
        /// The port was not connected, sync timed out, I/O failed, or `qemu-ga` returned an error.
        case failed
    }

    private enum LineResult: Sendable {
        case line(Data)
        case timedOut
        case closed
    }

    private static let sentinel: UInt8 = 0xFF
    private static let maxBufferBytes = 64 * 1024

    private let ioQueue = DispatchQueue(label: "havm.guest-agent")
    private let logger: Logger

    /// Whether the guest currently has the virtio console port open.
    /// Updated from `VZVirtioConsoleDeviceDelegate` (`didOpen` / `didClose`).
    private let connectedState: Mutex<Bool>

    /// Serializes command execution so two concurrent callers cannot interleave
    /// frames or overwrite `pendingWaiter`.
    private let commandInFlight = Mutex(false)

    // Confined to `ioQueue` (except `deinit` after all references are gone).
    private let readHandle: FileHandle
    private let writeHandle: FileHandle
    private var readSource: DispatchSourceRead?
    private var readBuffer = Data()
    private var pendingWaiter: CheckedContinuation<LineResult, Never>?
    private var timeoutItem: DispatchWorkItem?
    private var isClosed = false
    private let errorCheckDelay: TimeInterval

    /// Whether the guest process has opened the virtio-serial port and the
    /// host-side channel is still open.
    public var isConnected: Bool {
        connectedState.withLock { $0 }
    }

    /// Create a guest agent client wrapping the host ends of the two virtio-serial pipes.
    ///
    /// - Parameters:
    ///   - readHandle: Host read end of the guest-to-host pipe.
    ///   - writeHandle: Host write end of the host-to-guest pipe.
    ///   - initiallyConnected: `false` when backed by a VM that has not booted yet
    ///     (flipped to `true` by `VZVirtioConsoleDeviceDelegate.didOpen`), `true`
    ///     when connected directly to a live peer in tests.
    ///   - errorCheckDelay: How long `shutdown` waits after writing `guest-shutdown`
    ///     to catch an immediate QGA JSON error before treating the request as accepted.
    public init(
        readHandle: FileHandle,
        writeHandle: FileHandle,
        initiallyConnected: Bool = true,
        errorCheckDelay: TimeInterval = 0.25,
        logger: Logger = Logger(label: "havm.guest-agent")
    ) {
        self.readHandle = readHandle
        self.writeHandle = writeHandle
        self.connectedState = Mutex(initiallyConnected)
        self.errorCheckDelay = errorCheckDelay
        self.logger = logger

        Self.configureNonBlocking(readHandle.fileDescriptor)
        Self.configureNonBlocking(writeHandle.fileDescriptor)
        _ = fcntl(writeHandle.fileDescriptor, F_SETNOSIGPIPE, 1)

        let source = DispatchSource.makeReadSource(
            fileDescriptor: readHandle.fileDescriptor,
            queue: ioQueue
        )
        source.setEventHandler { [weak self] in
            self?.handleReadable()
        }
        // Close the read descriptor only after GCD finishes cancelling the
        // kqueue registration, preventing FD-reuse races. Capture only the
        // handle so the source does not retain `self`.
        source.setCancelHandler {
            try? readHandle.close()
        }
        self.readSource = source
        source.resume()
    }

    deinit {
        if let source = readSource {
            source.cancel()
        }
        try? writeHandle.close()
    }

    /// Update whether the guest currently has the port open. Called by
    /// `VMController` from `VZVirtioConsoleDeviceDelegate`.
    public func markPortOpen(_ open: Bool) {
        connectedState.withLock { $0 = open }
        if open {
            // Flush any stale bytes buffered before the guest opened the port,
            // as recommended by `VZVirtioConsoleDeviceDelegate.didOpenPort`.
            ioQueue.async { [weak self] in
                self?.readBuffer.removeAll(keepingCapacity: false)
            }
        }
    }

    /// Close the host-side pipes and wake any pending reader. Safe to call
    /// multiple times.
    public func close() {
        connectedState.withLock { $0 = false }
        ioQueue.async { [self] in
            guard !isClosed else { return }
            isClosed = true
            readBuffer.removeAll(keepingCapacity: false)
            resolveWaiter(.closed)
            readSource?.cancel()
            readSource = nil
            try? writeHandle.close()
        }
    }

    /// Synchronize with `qemu-ga` via `guest-sync-delimited` and request a clean
    /// powerdown via `guest-shutdown`.
    public func shutdown(timeout: TimeInterval) async -> ShutdownResult {
        guard isConnected else { return .failed }
        let acquired = commandInFlight.withLock { busy -> Bool in
            guard !busy else { return false }
            busy = true
            return true
        }
        guard acquired else { return .failed }
        defer { commandInFlight.withLock { $0 = false } }

        let deadline = Date().addingTimeInterval(max(0, timeout))
        guard await sync(until: deadline) else {
            return .failed
        }

        let payload = Data("{\"execute\":\"guest-shutdown\",\"arguments\":{\"mode\":\"powerdown\"}}\n".utf8)
        guard await writeAll(payload) else {
            logger.debug("Guest agent: failed to write guest-shutdown")
            return .failed
        }

        // `guest-shutdown` sends no response on success, only an `{"error":...}`
        // object if the command is refused or fails immediately. Wait briefly so
        // an explicit refusal falls through to the next shutdown method.
        if errorCheckDelay > 0 {
            let checkDeadline = min(deadline, Date().addingTimeInterval(errorCheckDelay))
            if checkDeadline > Date() {
                switch await waitForLine(until: checkDeadline) {
                case .line(let raw):
                    if let errorMessage = Self.parseError(from: raw) {
                        logger.warning("Guest agent rejected shutdown: \(errorMessage)")
                        return .failed
                    }
                    // Any non-error JSON reply (unexpected, or a belated return)
                    // still counts as accepted.
                    return .accepted
                case .timedOut, .closed:
                    // Silence or EOF while the guest tears down is the normal
                    // success path for `guest-shutdown`.
                    return .accepted
                }
            }
        }
        return .accepted
    }

    /// Perform the QGA `guest-sync-delimited` handshake to verify the agent is
    /// alive and resynchronize the virtio-serial byte stream.
    func sync(until deadline: Date) async -> Bool {
        let syncID = Int32.random(in: 1...Int32.max)
        await flushBuffer()

        var frame = Data([Self.sentinel])
        frame.append(Data("{\"execute\":\"guest-sync-delimited\",\"arguments\":{\"id\":\(syncID)}}\n".utf8))
        guard await writeAll(frame) else {
            logger.debug("Guest agent: failed to write guest-sync-delimited")
            return false
        }

        while Date() < deadline {
            switch await waitForLine(until: deadline) {
            case .line(let raw):
                if Self.matchesSyncReply(raw, expectedID: syncID) {
                    return true
                }
                // Discard stale output or pre-sync garbage and keep reading
                // until the matching sync reply arrives or the deadline expires.
                logger.debug("Guest agent: ignoring non-matching line during sync")
            case .timedOut:
                logger.debug("Guest agent: guest-sync-delimited timed out")
                return false
            case .closed:
                logger.debug("Guest agent: channel closed during sync")
                return false
            }
        }
        return false
    }

    // MARK: - Protocol parsing

    private struct SyncReply: Decodable {
        let returnValue: Int32
        enum CodingKeys: String, CodingKey { case returnValue = "return" }
    }

    private struct ErrorEnvelope: Decodable {
        struct Detail: Decodable {
            let `class`: String?
            let desc: String?
        }
        let error: Detail
    }

    /// Strip any leading garbage up to and including the last `0xFF` sentinel
    /// byte, plus any trailing CR/LF.
    static func stripSentinelPrefix(_ line: Data) -> Data {
        var slice = line[...]
        if let idx = slice.lastIndex(of: sentinel) {
            slice = slice[slice.index(after: idx)...]
        }
        while let last = slice.last, last == UInt8(ascii: "\r") || last == UInt8(ascii: "\n") {
            slice = slice.dropLast()
        }
        return Data(slice)
    }

    static func matchesSyncReply(_ line: Data, expectedID: Int32) -> Bool {
        let cleaned = stripSentinelPrefix(line)
        guard !cleaned.isEmpty,
              let reply = try? JSONDecoder().decode(SyncReply.self, from: cleaned) else {
            return false
        }
        return reply.returnValue == expectedID
    }

    static func parseError(from line: Data) -> String? {
        let cleaned = stripSentinelPrefix(line)
        guard !cleaned.isEmpty,
              let envelope = try? JSONDecoder().decode(ErrorEnvelope.self, from: cleaned) else {
            return nil
        }
        switch (envelope.error.class, envelope.error.desc) {
        case let (cls?, desc?) where !desc.isEmpty:
            return "\(cls): \(desc)"
        case let (_, desc?) where !desc.isEmpty:
            return desc
        case let (cls?, _):
            return cls
        default:
            return "unknown QGA error"
        }
    }

    // MARK: - Non-blocking pipe I/O (confined to `ioQueue`)

    private static func configureNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private func flushBuffer() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            ioQueue.async { [self] in
                readBuffer.removeAll(keepingCapacity: false)
                cont.resume()
            }
        }
    }

    private func writeAll(_ data: Data) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            ioQueue.async { [self] in
                guard !isClosed else {
                    cont.resume(returning: false)
                    return
                }
                let fd = writeHandle.fileDescriptor
                let ok = data.withUnsafeBytes { rawBuffer -> Bool in
                    guard let base = rawBuffer.baseAddress else { return true }
                    var offset = 0
                    while offset < rawBuffer.count {
                        let written = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                        if written > 0 {
                            offset += written
                        } else if written < 0 && errno == EINTR {
                            continue
                        } else {
                            return false
                        }
                    }
                    return true
                }
                cont.resume(returning: ok)
            }
        }
    }

    private func waitForLine(until deadline: Date) async -> LineResult {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<LineResult, Never>) in
                ioQueue.async { [self] in
                    if let line = extractNextLine() {
                        cont.resume(returning: .line(line))
                        return
                    }
                    if isClosed {
                        cont.resume(returning: .closed)
                        return
                    }
                    let remaining = deadline.timeIntervalSinceNow
                    guard remaining > 0 else {
                        cont.resume(returning: .timedOut)
                        return
                    }
                    pendingWaiter = cont
                    let timer = DispatchWorkItem { [weak self] in
                        self?.resolveWaiter(.timedOut)
                    }
                    timeoutItem = timer
                    ioQueue.asyncAfter(deadline: .now() + remaining, execute: timer)
                }
            }
        } onCancel: { [weak self] in
            guard let self else { return }
            self.ioQueue.async {
                self.resolveWaiter(.closed)
            }
        }
    }

    private func handleReadable() {
        guard !isClosed else { return }
        let fd = readHandle.fileDescriptor
        var chunk = [UInt8](repeating: 0, count: 4096)

        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                readBuffer.append(contentsOf: chunk[0..<n])
                if readBuffer.count > Self.maxBufferBytes {
                    readBuffer.removeFirst(readBuffer.count - Self.maxBufferBytes)
                }
                if pendingWaiter != nil, let line = extractNextLine() {
                    resolveWaiter(.line(line))
                }
            } else if n == 0 {
                // EOF: guest/VM closed its write end of the pipe.
                isClosed = true
                connectedState.withLock { $0 = false }
                readSource?.cancel()
                readSource = nil
                if pendingWaiter != nil, let line = extractNextLine() {
                    resolveWaiter(.line(line))
                } else {
                    resolveWaiter(.closed)
                }
                return
            } else {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                isClosed = true
                connectedState.withLock { $0 = false }
                readSource?.cancel()
                readSource = nil
                resolveWaiter(.closed)
                return
            }
        }
    }

    private func extractNextLine() -> Data? {
        guard let newline = readBuffer.firstIndex(of: UInt8(ascii: "\n")) else {
            return nil
        }
        let line = Data(readBuffer[..<newline])
        readBuffer.removeSubrange(...newline)
        return line
    }

    private func resolveWaiter(_ result: LineResult) {
        timeoutItem?.cancel()
        timeoutItem = nil
        guard let waiter = pendingWaiter else { return }
        pendingWaiter = nil
        waiter.resume(returning: result)
    }
}

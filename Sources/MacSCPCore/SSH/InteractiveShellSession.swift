import Foundation
import Darwin
import CSSH2

/// 100% embedded, in-process interactive SSH2 PTY session powering MacSCP's native PuTTY `SwiftTerm` emulator.
/// Uses a dedicated `EmbeddedSSHClient` (`libssh2` + OpenSSL 3.6) with non-blocking `poll()` + wakeup pipe
/// for instant keystroke delivery, live PTY resizing (`libssh2_channel_request_pty_size_ex`), keepalives,
/// initial directory `cd`, and PuTTY-style session output logging — zero `/usr/bin/ssh` and zero `Terminal.app`!
public final class InteractiveShellSession: @unchecked Sendable {
    private let makeClient: @Sendable () async throws -> EmbeddedSSHClient
    private let terminalSettings: PuTTYTerminalSettings
    private let initialDirectory: String?

    private let lock = NSLock()
    private var outgoingBuffer = Data()
    private var pendingResize: (cols: Int, rows: Int)?
    private var wakeupReadFD: Int32 = -1
    private var wakeupWriteFD: Int32 = -1
    private var logFileHandle: FileHandle?
    private var stopRequested = false
    private var isClosed = false

    public var onOutput: (@Sendable (Data) -> Void)?
    public var onClose: (@Sendable (Error?) -> Void)?

    public init(
        makeClient: @escaping @Sendable () async throws -> EmbeddedSSHClient,
        terminalSettings: PuTTYTerminalSettings,
        initialDirectory: String? = nil
    ) {
        self.makeClient = makeClient
        self.terminalSettings = terminalSettings
        self.initialDirectory = initialDirectory
    }

    deinit {
        close()
    }

    public func start(cols: Int = 80, rows: Int = 24) {
        if let logPath = terminalSettings.logFilePath, !logPath.isEmpty {
            try? startLogging(to: URL(fileURLWithPath: logPath))
        }

        // Create non-blocking wakeup pipe so send()/resize()/close() interrupt poll() immediately
        var fds: [Int32] = [-1, -1]
        if Darwin.pipe(&fds) == 0 {
            _ = fcntl(fds[0], F_SETFL, fcntl(fds[0], F_GETFL, 0) | O_NONBLOCK)
            _ = fcntl(fds[1], F_SETFL, fcntl(fds[1], F_GETFL, 0) | O_NONBLOCK)
            lock.withLock {
                self.wakeupReadFD = fds[0]
                self.wakeupWriteFD = fds[1]
            }
        }

        let initialCols = max(20, cols)
        let initialRows = max(5, rows)

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                let client = try await self.makeClient()
                if self.lock.withLock({ self.stopRequested }) {
                    await client.disconnect()
                    self.finish(error: nil)
                    return
                }
                self.runPTYLoop(client: client, initialCols: initialCols, initialRows: initialRows)
            } catch {
                self.finish(error: error)
            }
        }
    }

    public func send(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.withLock {
            outgoingBuffer.append(data)
        }
        signalWakeup()
    }

    public func send(text: String) {
        send(Data(text.utf8))
    }

    public func resize(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        lock.withLock {
            pendingResize = (cols, rows)
        }
        signalWakeup()
    }

    public func close() {
        lock.withLock {
            stopRequested = true
        }
        signalWakeup()
        stopLogging()
    }

    // MARK: - PuTTY-Style Session Output Logging

    public var isLogging: Bool {
        lock.withLock { logFileHandle != nil }
    }

    public func startLogging(to url: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        let header = "\n=~=~=~=~=~=~=~=~=~=~=~= SCP for Mac PuTTY log \(ISO8601DateFormatter().string(from: Date())) =~=~=~=~=~=~=~=~=~=~=~=\n"
        try handle.write(contentsOf: Data(header.utf8))
        lock.withLock { logFileHandle = handle }
    }

    public func stopLogging() {
        let handle = lock.withLock { () -> FileHandle? in
            let h = logFileHandle
            logFileHandle = nil
            return h
        }
        try? handle?.close()
    }

    // MARK: - Non-Blocking Embedded libssh2 PTY Event Loop

    private func runPTYLoop(client: EmbeddedSSHClient, initialCols: Int, initialRows: Int) {
        defer {
            client.disconnectSync()
            closeWakeupPipe()
        }

        guard let sess = client.rawSession else {
            finish(error: SSHTransportError.disconnected)
            return
        }
        let sockFD = client.rawSocketFD
        guard sockFD >= 0 else {
            finish(error: SSHTransportError.disconnected)
            return
        }

        // Open session channel, request PTY, and launch interactive shell (blocking setup)
        libssh2_session_set_blocking(sess, 1)

        let chanType = "session"
        guard let channel = chanType.withCString({ cType in
            libssh2_channel_open_ex(
                sess,
                cType,
                UInt32(chanType.utf8.count),
                UInt32(2 * 1024 * 1024),
                UInt32(LIBSSH2_CHANNEL_PACKET_DEFAULT),
                nil,
                0
            )
        }) else {
            let code = libssh2_session_last_errno(sess)
            finish(error: SSHTransportError.libssh2Error(code: code, message: EmbeddedSSHClient.sessionErrorMessage(sess, fallbackCode: code)))
            return
        }

        defer {
            libssh2_session_set_blocking(sess, 1)
            libssh2_session_set_timeout(sess, 1_500)
            _ = libssh2_channel_send_eof(channel)
            _ = libssh2_channel_close(channel)
            _ = libssh2_channel_free(channel)
        }

        // Best-effort COLORTERM=truecolor (servers may ignore depending on AcceptEnv)
        _ = "COLORTERM".withCString { k in
            "truecolor".withCString { v in
                libssh2_channel_setenv_ex(channel, k, 9, v, 9)
            }
        }

        let termType = terminalSettings.terminalType.isEmpty ? "xterm-256color" : terminalSettings.terminalType
        let ptyRC = termType.withCString { cTerm in
            libssh2_channel_request_pty_ex(
                channel,
                cTerm,
                UInt32(termType.utf8.count),
                nil,
                0,
                Int32(initialCols),
                Int32(initialRows),
                0,
                0
            )
        }
        guard ptyRC == 0 else {
            finish(error: SSHTransportError.libssh2Error(code: ptyRC, message: "PTY request failed: \(EmbeddedSSHClient.sessionErrorMessage(sess, fallbackCode: ptyRC))"))
            return
        }

        let shellRC = "shell".withCString { cShell in
            libssh2_channel_process_startup(channel, cShell, 5, nil, 0)
        }
        guard shellRC == 0 else {
            finish(error: SSHTransportError.libssh2Error(code: shellRC, message: "Shell startup failed: \(EmbeddedSSHClient.sessionErrorMessage(sess, fallbackCode: shellRC))"))
            return
        }

        // Merge stderr into stdout for a natural PTY stream
        _ = libssh2_channel_handle_extended_data2(channel, LIBSSH2_CHANNEL_EXTENDED_DATA_MERGE)

        // Switch session to non-blocking mode for low-latency bidirectional poll()
        libssh2_session_set_blocking(sess, 0)

        if let dir = initialDirectory, !dir.isEmpty {
            let cmd = "cd \(SCPFallbackService.shellQuote(dir)) && clear\n"
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.30) { [weak self] in
                self?.send(text: cmd)
            }
        }

        var readBuf = [CChar](repeating: 0, count: 16_384)
        var closeError: Error? = nil

        while true {
            if lock.withLock({ stopRequested }) {
                break
            }

            // 1. Apply pending PTY resize if any
            if let resizeTarget = lock.withLock({ () -> (Int, Int)? in
                let r = pendingResize
                pendingResize = nil
                return r
            }) {
                let rc = libssh2_channel_request_pty_size_ex(
                    channel,
                    Int32(resizeTarget.0),
                    Int32(resizeTarget.1),
                    0,
                    0
                )
                if rc == LIBSSH2_ERROR_EAGAIN {
                    // Put it back to retry on next cycle
                    lock.withLock {
                        if pendingResize == nil { pendingResize = resizeTarget }
                    }
                }
            }

            // 2. Flush queued keyboard/stdin bytes to remote channel
            var hasRemainingOutput = false
            let pendingData = lock.withLock { () -> Data in
                let d = outgoingBuffer
                outgoingBuffer.removeAll(keepingCapacity: true)
                return d
            }
            if !pendingData.isEmpty {
                var offset = 0
                var writeFailed = false
                pendingData.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
                    while offset < pendingData.count {
                        let n = libssh2_channel_write_ex(channel, 0, base.advanced(by: offset), pendingData.count - offset)
                        if n > 0 {
                            offset += n
                        } else if Int32(n) == LIBSSH2_ERROR_EAGAIN {
                            break
                        } else {
                            let code = Int32(n)
                            closeError = SSHTransportError.libssh2Error(code: code, message: EmbeddedSSHClient.sessionErrorMessage(sess, fallbackCode: code))
                            writeFailed = true
                            break
                        }
                    }
                }
                if writeFailed { break }
                if offset < pendingData.count {
                    let remainder = pendingData.subdata(in: offset..<pendingData.count)
                    lock.withLock {
                        outgoingBuffer.insert(contentsOf: remainder, at: 0)
                    }
                    hasRemainingOutput = true
                }
            }

            // 3. Drain all immediately available bytes from remote PTY
            var streamBroken = false
            while true {
                let n = libssh2_channel_read_ex(channel, 0, &readBuf, readBuf.count)
                if n > 0 {
                    let chunk = readBuf.withUnsafeBytes { raw in
                        Data(bytes: raw.baseAddress!, count: n)
                    }
                    appendToLogIfNeeded(chunk)
                    onOutput?(chunk)
                } else if n == 0 {
                    break
                } else if Int32(n) == LIBSSH2_ERROR_EAGAIN {
                    break
                } else {
                    let code = Int32(n)
                    if code != LIBSSH2_ERROR_SOCKET_DISCONNECT && code != LIBSSH2_ERROR_CHANNEL_CLOSED {
                        closeError = SSHTransportError.libssh2Error(code: code, message: EmbeddedSSHClient.sessionErrorMessage(sess, fallbackCode: code))
                    }
                    streamBroken = true
                    break
                }
            }
            if streamBroken { break }

            // 4. Check clean channel EOF
            if libssh2_channel_eof(channel) != 0 {
                break
            }

            // 5. Periodic keepalive
            var secondsToNext: Int32 = 10
            let kaRC = libssh2_keepalive_send(sess, &secondsToNext)
            if kaRC != 0 && kaRC != LIBSSH2_ERROR_EAGAIN {
                closeError = SSHTransportError.libssh2Error(code: kaRC, message: "Keepalive failed: \(EmbeddedSSHClient.sessionErrorMessage(sess, fallbackCode: kaRC))")
                break
            }

            // 6. Wait efficiently via POSIX poll() on SSH socket + wakeup pipe
            let directions = libssh2_session_block_directions(sess)
            var sockEvents: Int16 = Int16(POLLIN)
            if (directions & LIBSSH2_SESSION_BLOCK_OUTBOUND) != 0 || hasRemainingOutput {
                sockEvents |= Int16(POLLOUT)
            }

            let wakeRead = lock.withLock { wakeupReadFD }
            var pfds: [pollfd] = [pollfd(fd: sockFD, events: sockEvents, revents: 0)]
            if wakeRead >= 0 {
                pfds.append(pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0))
            }

            let timeoutMs = Int32(min(1_000, max(100, Int(secondsToNext) * 1_000)))
            let pollRC = Darwin.poll(&pfds, nfds_t(pfds.count), timeoutMs)
            if pollRC < 0 {
                if errno == EINTR { continue }
                break
            }

            // Drain wakeup pipe bytes so it doesn't stay level-triggered
            if pfds.count > 1 && (pfds[1].revents & Int16(POLLIN)) != 0 {
                var sink = [UInt8](repeating: 0, count: 64)
                while Darwin.read(wakeRead, &sink, sink.count) > 0 {}
            }

            if (pfds[0].revents & Int16(POLLNVAL)) != 0 {
                break
            }
        }

        finish(error: closeError)
    }

    private func signalWakeup() {
        let fd = lock.withLock { wakeupWriteFD }
        guard fd >= 0 else { return }
        var b: UInt8 = 1
        _ = Darwin.write(fd, &b, 1)
    }

    private func closeWakeupPipe() {
        let (r, w) = lock.withLock { () -> (Int32, Int32) in
            let rf = wakeupReadFD
            let wf = wakeupWriteFD
            wakeupReadFD = -1
            wakeupWriteFD = -1
            return (rf, wf)
        }
        if r >= 0 { Darwin.close(r) }
        if w >= 0 { Darwin.close(w) }
    }

    private func appendToLogIfNeeded(_ data: Data) {
        let handle = lock.withLock { logFileHandle }
        try? handle?.write(contentsOf: data)
    }

    private func finish(error: Error?) {
        let shouldNotify = lock.withLock { () -> Bool in
            if isClosed { return false }
            isClosed = true
            return true
        }
        stopLogging()
        if shouldNotify {
            onClose?(error)
        }
    }
}

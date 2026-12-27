import Foundation
import Darwin

/// Live interactive PTY SSH shell session powering MacSCP's native PuTTY `SwiftTerm` emulator.
/// Allocates a real macOS POSIX pseudo-terminal (`openpty`) and runs multiplexed `/usr/bin/ssh -tt`
/// (NEVER delegating to macOS Terminal.app!), supporting live `TIOCSWINSZ` resize, initial directory cd,
/// and PuTTY-style session output logging.
public final class InteractiveShellSession: @unchecked Sendable {
    private let controlMaster: OpenSSHControlMaster
    private let terminalSettings: PuTTYTerminalSettings
    private let initialDirectory: String?

    private let lock = NSLock()
    private var masterFD: Int32 = -1
    private var slaveFD: Int32 = -1
    private var process: Process?
    private var readSource: DispatchSourceRead?
    private var logFileHandle: FileHandle?
    private var isClosed = false
    private let ioQueue = DispatchQueue(label: "com.macscp.pty.io", qos: .userInteractive)

    public var onOutput: (@Sendable (Data) -> Void)?
    public var onClose: (@Sendable (Error?) -> Void)?

    public init(
        controlMaster: OpenSSHControlMaster,
        terminalSettings: PuTTYTerminalSettings,
        initialDirectory: String? = nil
    ) {
        self.controlMaster = controlMaster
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

        var mFD: Int32 = -1
        var sFD: Int32 = -1
        var ws = winsize(
            ws_row: UInt16(max(5, rows)),
            ws_col: UInt16(max(20, cols)),
            ws_xpixel: 0,
            ws_ypixel: 0
        )

        guard openpty(&mFD, &sFD, nil, nil, &ws) == 0 else {
            let err = SSHTransportError.connectionFailed(details: "openpty failed: \(String(cString: strerror(errno)))")
            finish(error: err)
            return
        }

        lock.withLock {
            self.masterFD = mFD
            self.slaveFD = sFD
        }

        let slaveHandle = FileHandle(fileDescriptor: sFD, closeOnDealloc: false)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")

        var args = controlMaster.baseMuxArgs()
        args.append("-tt")
        args.append(controlMaster.targetSpec)
        proc.arguments = args

        var env = ProcessInfo.processInfo.environment
        env["TERM"] = terminalSettings.terminalType.isEmpty ? "xterm-256color" : terminalSettings.terminalType
        env["COLORTERM"] = "truecolor"
        if MacSCPKeyAgent.shared.isRunning {
            env["SSH_AUTH_SOCK"] = MacSCPKeyAgent.shared.socketPath
        }
        proc.environment = env

        proc.standardInput = slaveHandle
        proc.standardOutput = slaveHandle
        proc.standardError = slaveHandle

        proc.terminationHandler = { [weak self] _ in
            self?.finish(error: nil)
        }

        do {
            try proc.run()
            // Close slave FD in parent after child inherited it so EOF arrives cleanly when child exits
            Darwin.close(sFD)
            lock.withLock {
                self.slaveFD = -1
                self.process = proc
            }

            // Set master FD non-blocking and start DispatchSource reader
            let flags = fcntl(mFD, F_GETFL)
            _ = fcntl(mFD, F_SETFL, flags | O_NONBLOCK)

            let source = DispatchSource.makeReadSource(fileDescriptor: mFD, queue: ioQueue)
            source.setEventHandler { [weak self] in
                self?.readAvailableBytes()
            }
            source.setCancelHandler { [weak self] in
                guard let self else { return }
                let fd = self.lock.withLock { () -> Int32 in
                    let f = self.masterFD
                    self.masterFD = -1
                    return f
                }
                if fd >= 0 { Darwin.close(fd) }
            }
            lock.withLock { self.readSource = source }
            source.resume()

            if let dir = initialDirectory, !dir.isEmpty {
                let cmd = "cd \(SCPFallbackService.shellQuote(dir)) && clear\n"
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    self?.send(text: cmd)
                }
            }
        } catch {
            Darwin.close(sFD)
            Darwin.close(mFD)
            lock.withLock {
                self.masterFD = -1
                self.slaveFD = -1
            }
            finish(error: error)
        }
    }

    public func send(_ data: Data) {
        guard !data.isEmpty else { return }
        ioQueue.async { [weak self] in
            guard let self else { return }
            let fd = self.lock.withLock { self.masterFD }
            guard fd >= 0 else { return }
            data.withUnsafeBytes { ptr in
                guard let base = ptr.baseAddress else { return }
                var written = 0
                while written < data.count {
                    let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                    if n <= 0 { break }
                    written += n
                }
            }
        }
    }

    public func send(text: String) {
        send(Data(text.utf8))
    }

    public func resize(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        let fd = lock.withLock { masterFD }
        guard fd >= 0 else { return }
        var ws = winsize(
            ws_row: UInt16(rows),
            ws_col: UInt16(cols),
            ws_xpixel: 0,
            ws_ypixel: 0
        )
        _ = ioctl(fd, TIOCSWINSZ, &ws)
    }

    public func close() {
        let (proc, source, sFD) = lock.withLock { () -> (Process?, DispatchSourceRead?, Int32) in
            isClosed = true
            let p = process
            process = nil
            let src = readSource
            readSource = nil
            let sf = slaveFD
            slaveFD = -1
            return (p, src, sf)
        }
        source?.cancel()
        if sFD >= 0 { Darwin.close(sFD) }
        if let proc, proc.isRunning {
            proc.terminate()
        }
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
        let header = "\n=~=~=~=~=~=~=~=~=~=~=~= MacSCP PuTTY log \(ISO8601DateFormatter().string(from: Date())) =~=~=~=~=~=~=~=~=~=~=~=\n"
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

    private func readAvailableBytes() {
        let fd = lock.withLock { masterFD }
        guard fd >= 0 else { return }

        var buf = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                let chunk = Data(buf[0..<n])
                appendToLogIfNeeded(chunk)
                onOutput?(chunk)
            } else if n == 0 {
                finish(error: nil)
                break
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    break
                }
                finish(error: nil)
                break
            }
        }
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
        let source = lock.withLock { () -> DispatchSourceRead? in
            let s = readSource
            readSource = nil
            return s
        }
        source?.cancel()
        stopLogging()
        if shouldNotify {
            onClose?(error)
        }
    }
}

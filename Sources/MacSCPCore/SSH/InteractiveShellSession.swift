import Foundation
import NIO
import NIOSSH
import Citadel

/// Live interactive PTY SSH shell session powering MacSCP's native PuTTY terminal view.
/// Supports dynamic window resizing (SIGWINCH), initial working directory navigation, and session file logging.
public final class InteractiveShellSession: @unchecked Sendable {
    private let client: SSHClient
    private let terminalSettings: PuTTYTerminalSettings
    private let initialDirectory: String?

    private let lock = NSLock()
    private var stdinWriter: TTYStdinWriter?
    private var runTask: Task<Void, Never>?
    private var logFileHandle: FileHandle?
    private var isClosed = false

    public var onOutput: (@Sendable (Data) -> Void)?
    public var onClose: (@Sendable (Error?) -> Void)?

    public init(
        client: SSHClient,
        terminalSettings: PuTTYTerminalSettings,
        initialDirectory: String? = nil
    ) {
        self.client = client
        self.terminalSettings = terminalSettings
        self.initialDirectory = initialDirectory
    }

    deinit {
        stopLogging()
        runTask?.cancel()
    }

    public func start(cols: Int = 80, rows: Int = 24) {
        if let logPath = terminalSettings.logFilePath, !logPath.isEmpty {
            try? startLogging(to: URL(fileURLWithPath: logPath))
        }

        let ptyRequest = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true,
            term: terminalSettings.terminalType,
            terminalCharacterWidth: max(20, cols),
            terminalRowHeight: max(5, rows),
            terminalPixelWidth: 0,
            terminalPixelHeight: 0,
            terminalModes: SSHTerminalModes([:])
        )

        runTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.client.withPTY(ptyRequest) { inbound, outbound in
                    self.lock.lock()
                    self.stdinWriter = outbound
                    self.lock.unlock()

                    if let dir = self.initialDirectory, !dir.isEmpty {
                        let cmd = "cd \(SCPFallbackService.shellQuote(dir)) && clear\n"
                        try? await outbound.write(ByteBuffer(string: cmd))
                    }

                    for try await event in inbound {
                        let buf: ByteBuffer
                        switch event {
                        case .stdout(let b): buf = b
                        case .stderr(let b): buf = b
                        }
                        let data = Data(buf.readableBytesView)
                        self.appendToLogIfNeeded(data)
                        self.onOutput?(data)
                    }
                }
                self.finish(error: nil)
            } catch {
                self.finish(error: error)
            }
        }
    }

    public func send(_ data: Data) {
        lock.lock()
        let writer = stdinWriter
        lock.unlock()
        guard let writer, !data.isEmpty else { return }

        var buf = ByteBufferAllocator().buffer(capacity: data.count)
        buf.writeBytes(data)
        Task {
            try? await writer.write(buf)
        }
    }

    public func send(text: String) {
        send(Data(text.utf8))
    }

    public func resize(cols: Int, rows: Int) {
        lock.lock()
        let writer = stdinWriter
        lock.unlock()
        guard let writer, cols > 0, rows > 0 else { return }

        Task {
            try? await writer.changeSize(cols: cols, rows: rows, pixelWidth: 0, pixelHeight: 0)
        }
    }

    public func close() {
        lock.lock()
        isClosed = true
        stdinWriter = nil
        lock.unlock()
        runTask?.cancel()
        stopLogging()
    }

    // MARK: - PuTTY-Style Session Output Logging

    public var isLogging: Bool {
        lock.lock()
        defer { lock.unlock() }
        return logFileHandle != nil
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

        lock.lock()
        logFileHandle = handle
        lock.unlock()
    }

    public func stopLogging() {
        lock.lock()
        let handle = logFileHandle
        logFileHandle = nil
        lock.unlock()
        try? handle?.close()
    }

    private func appendToLogIfNeeded(_ data: Data) {
        lock.lock()
        let handle = logFileHandle
        lock.unlock()
        try? handle?.write(contentsOf: data)
    }

    private func finish(error: Error?) {
        lock.lock()
        let alreadyClosed = isClosed
        isClosed = true
        stdinWriter = nil
        lock.unlock()
        stopLogging()
        if !alreadyClosed {
            onClose?(error)
        }
    }
}

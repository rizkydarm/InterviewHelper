import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct ACPExecutableDiscovery: Sendable {
    let environment: [String: String]
    let knownPaths: [String]
    let isExecutableFile: @Sendable (String) -> Bool

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        knownPaths: [String]? = nil,
        isExecutableFile: @escaping @Sendable (String) -> Bool = ACPExecutableDiscovery.defaultIsExecutableFile
    ) {
        self.environment = environment
        if let knownPaths {
            self.knownPaths = knownPaths
        } else {
            var defaults = [
                "/opt/homebrew/bin/agy",
                "/usr/local/bin/agy",
            ]
            let home = NSHomeDirectory()
            if !home.isEmpty && home.hasPrefix("/") {
                let normalizedHome = home.hasSuffix("/") ? String(home.dropLast()) : home
                defaults.append(normalizedHome + "/.local/bin/agy")
                defaults.append(normalizedHome + "/bin/agy")
            }
            self.knownPaths = defaults
        }
        self.isExecutableFile = isExecutableFile
    }

    static func defaultIsExecutableFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: path)
    }

    func resolve(preferredPath: String?) -> String? {
        var candidates: [String] = []
        var seen: Set<String> = []

        func addCandidate(_ rawPath: String) {
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("/"), seen.insert(trimmed).inserted else {
                return
            }
            candidates.append(trimmed)
        }

        if let preferredPath {
            addCandidate(preferredPath)
        }

        if let pathEnv = environment["PATH"] {
            for entry in pathEnv.split(separator: ":", omittingEmptySubsequences: true) {
                let dir = String(entry).trimmingCharacters(in: .whitespacesAndNewlines)
                guard dir.hasPrefix("/") else { continue }
                let normalized = dir.hasSuffix("/") ? String(dir.dropLast()) : dir
                addCandidate(normalized + "/agy")
            }
        }

        for knownPath in knownPaths {
            addCandidate(knownPath)
        }

        for candidate in candidates {
            if isExecutableFile(candidate) {
                return candidate
            }
        }
        return nil
    }
}

/// Per-child monotonic ordering clock shared between stdout capture (before `AsyncStream` enqueue)
/// and stdin prompt dispatch (`WriteGate.tryAcquireForDispatch`).
/// Safety invariant for `@unchecked Sendable`: `epoch` is guarded exclusively by `lock`.
final class ACPDispatchClock: @unchecked Sendable {
    private let lock = NSLock()
    private var epoch: UInt64 = 0

    func currentEpoch() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return epoch
    }

    func advance() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        epoch &+= 1
        return epoch
    }
}

enum ACPChildEvent: Sendable {
    case stdout(Data, captureEpoch: UInt64? = nil)
    case exited(Int32)
}

protocol ACPChildProcess: Sendable {
    var events: AsyncStream<ACPChildEvent> { get }
    var dispatchClock: ACPDispatchClock? { get }
    func write(_ data: Data, shouldSend: @escaping @Sendable () -> Bool) async throws
    func write(
        _ data: Data,
        shouldSend: @escaping @Sendable () -> Bool,
        onCommit: @escaping @Sendable () -> Void
    ) async throws
    func terminate() async
}

extension ACPChildProcess {
    var dispatchClock: ACPDispatchClock? { nil }

    func write(_ data: Data) async throws {
        try await write(data, shouldSend: { true })
    }

    func write(
        _ data: Data,
        shouldSend: @escaping @Sendable () -> Bool,
        onCommit: @escaping @Sendable () -> Void
    ) async throws {
        try await write(data, shouldSend: {
            guard shouldSend() else { return false }
            onCommit()
            return true
        })
    }
}

struct ACPChildSpawnResult: Sendable {
    let child: any ACPChildProcess
    let workingDirectoryPath: String
}

protocol ACPChildFactory: Sendable {
    func resolveExecutable(preferredPath: String?) -> String?
    func spawn(executablePath: String) throws -> ACPChildSpawnResult
}

struct LiveACPChildFactory: ACPChildFactory {
    let discovery: ACPExecutableDiscovery
    let beforeStdoutCapture: (@Sendable () -> Void)?
    let beforeStdinWrite: (@Sendable () -> Void)?
    let beforeStdinWriteSyscall: (@Sendable () -> Void)?
    let afterFinalStdinWrite: (@Sendable () -> Void)?

    init(
        discovery: ACPExecutableDiscovery = ACPExecutableDiscovery(),
        beforeStdoutCapture: (@Sendable () -> Void)? = nil,
        beforeStdinWrite: (@Sendable () -> Void)? = nil,
        beforeStdinWriteSyscall: (@Sendable () -> Void)? = nil,
        afterFinalStdinWrite: (@Sendable () -> Void)? = nil
    ) {
        self.discovery = discovery
        self.beforeStdoutCapture = beforeStdoutCapture
        self.beforeStdinWrite = beforeStdinWrite
        self.beforeStdinWriteSyscall = beforeStdinWriteSyscall
        self.afterFinalStdinWrite = afterFinalStdinWrite
    }

    func resolveExecutable(preferredPath: String?) -> String? {
        discovery.resolve(preferredPath: preferredPath)
    }

    func spawn(executablePath: String) throws -> ACPChildSpawnResult {
        let dirURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("InterviewNoteHelper-acp-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: dirURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw MatchTransportError.processFailed
        }

        do {
            let child = try LiveACPChild(
                executablePath: executablePath,
                workingDirectoryURL: dirURL,
                beforeStdoutCapture: beforeStdoutCapture,
                beforeStdinWrite: beforeStdinWrite,
                beforeStdinWriteSyscall: beforeStdinWriteSyscall,
                afterFinalStdinWrite: afterFinalStdinWrite
            )
            return ACPChildSpawnResult(child: child, workingDirectoryPath: dirURL.path)
        } catch {
            try? FileManager.default.removeItem(at: dirURL)
            throw MatchTransportError.processFailed
        }
    }
}

/// Manages a single `agy acp` `Process` with dedicated pipes and an empty working directory.
/// Safety invariant for `@unchecked Sendable`: mutable lifecycle state is guarded by `lock`,
/// stdin writes/closure are serialized on `stdinQueue`, and nonblocking stdout drains are
/// serialized with each stdin write attempt and final epoch commit via `ioOrderLock` (lock order:
/// `ioOrderLock` -> `lock` | `WriteGate.lock` -> `clock.lock`; caller guards and `poll` never hold locks).
final class LiveACPChild: ACPChildProcess, @unchecked Sendable {
    let events: AsyncStream<ACPChildEvent>

    private static let maxSingleDrainBytes = 1024 * 1024

    private struct StdoutDrainResult {
        let data: Data
        let sawEOF: Bool
        let overflowed: Bool
    }

    private struct State {
        var stdoutEOF = false
        var stdoutClosed = false
        var exitStatus: Int32? = nil
        var terminated = false
        var streamFinished = false
        var stdinClosed = false
        var wakePipeClosed = false
    }

    private let process: Process
    private let stdinPipe: Pipe
    private let stdoutPipe: Pipe
    private let stderrPipe: Pipe
    private let wakePipe: Pipe
    private let workingDirectoryURL: URL
    private let continuation: AsyncStream<ACPChildEvent>.Continuation
    private let beforeStdoutCapture: (@Sendable () -> Void)?
    private let beforeStdinWrite: (@Sendable () -> Void)?
    private let beforeStdinWriteSyscall: (@Sendable () -> Void)?
    private let afterFinalStdinWrite: (@Sendable () -> Void)?
    private let clock = ACPDispatchClock()
    private let ioOrderLock = NSLock()
    private let lock = NSLock()
    private let stdinQueue = DispatchQueue(label: "com.interviewnotehelper.acp.stdin", qos: .userInitiated)
    private let lifecycleQueue = DispatchQueue(label: "com.interviewnotehelper.acp.lifecycle", qos: .utility)
    private var state = State()

    var dispatchClock: ACPDispatchClock? {
        clock
    }

    var processIdentifier: Int32 {
        process.processIdentifier
    }

    init(
        executablePath: String,
        workingDirectoryURL: URL,
        beforeStdoutCapture: (@Sendable () -> Void)? = nil,
        beforeStdinWrite: (@Sendable () -> Void)? = nil,
        beforeStdinWriteSyscall: (@Sendable () -> Void)? = nil,
        afterFinalStdinWrite: (@Sendable () -> Void)? = nil
    ) throws {
        let (stream, continuation) = AsyncStream<ACPChildEvent>.makeStream()
        self.events = stream
        self.continuation = continuation
        self.workingDirectoryURL = workingDirectoryURL
        self.beforeStdoutCapture = beforeStdoutCapture
        self.beforeStdinWrite = beforeStdinWrite
        self.beforeStdinWriteSyscall = beforeStdinWriteSyscall
        self.afterFinalStdinWrite = afterFinalStdinWrite

        let process = Process()
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let wakePipe = Pipe()

        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = ["acp"]
        process.currentDirectoryURL = workingDirectoryURL
        // Preserve normal user login environment (no shell, no token scraping).
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        Self.configureNonBlocking(stdinPipe.fileHandleForWriting.fileDescriptor)
        Self.configureNonBlocking(stdoutPipe.fileHandleForReading.fileDescriptor)
        Self.configureNonBlocking(wakePipe.fileHandleForReading.fileDescriptor)
        Self.configureNonBlocking(wakePipe.fileHandleForWriting.fileDescriptor)

        self.process = process
        self.stdinPipe = stdinPipe
        self.stdoutPipe = stdoutPipe
        self.stderrPipe = stderrPipe
        self.wakePipe = wakePipe

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] _ in
            self?.beforeStdoutCapture?()
            self?.handleStdoutReadable()
        }

        // Drain stderr separately and discard all content.
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                try? handle.close()
            }
        }

        process.terminationHandler = { [weak self] proc in
            self?.handleProcessExit(status: proc.terminationStatus)
        }

        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            try? stdinPipe.fileHandleForWriting.close()
            try? stdinPipe.fileHandleForReading.close()
            try? stdoutPipe.fileHandleForReading.close()
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForWriting.close()
            try? wakePipe.fileHandleForReading.close()
            try? wakePipe.fileHandleForWriting.close()
            continuation.finish()
            throw MatchTransportError.processFailed
        }

        // Close parent copies of child-side descriptors so EOF propagates on child exit.
        try? stdinPipe.fileHandleForReading.close()
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()
    }

    deinit {
        closeWakePipe()
    }

    func write(_ data: Data, shouldSend: @escaping @Sendable () -> Bool) async throws {
        try await write(data, shouldSend: shouldSend, onCommit: {})
    }

    func write(
        _ data: Data,
        shouldSend: @escaping @Sendable () -> Bool,
        onCommit: @escaping @Sendable () -> Void
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            stdinQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: MatchTransportError.processFailed)
                    return
                }

                let initiallyOpen = self.withLock { state in
                    !state.terminated && !state.stdinClosed
                }
                guard initiallyOpen else {
                    continuation.resume(throwing: MatchTransportError.processFailed)
                    return
                }

                // Evaluate the final dispatch guard without holding `ioOrderLock` so stdout
                // readability handling never blocks during guard execution. The dispatch epoch
                // remains at the prior epoch until the final stdin write completes under
                // `ioOrderLock` in `writeAllInterruptibleOrdered`.
                guard shouldSend() else {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                self.beforeStdinWrite?()

                do {
                    try self.writeAllInterruptibleOrdered(data, onCommitLocked: onCommit)
                    continuation.resume()
                } catch {
                    self.withLock { state in
                        state.stdinClosed = true
                    }
                    try? self.stdinPipe.fileHandleForWriting.close()
                    continuation.resume(throwing: MatchTransportError.processFailed)
                }
            }
        }
    }

    func terminate() async {
        let shouldFinishStream = withLock { state -> Bool in
            state.terminated = true
            state.stdinClosed = true
            if state.streamFinished {
                return false
            }
            state.streamFinished = true
            return true
        }

        // Interrupt any blocked stdin write immediately before signaling child or draining stdinQueue.
        signalWakePipe()

        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil

        if shouldFinishStream {
            continuation.finish()
        }

        if process.isRunning {
            process.terminate()
            for _ in 0..<10 {
                if !process.isRunning { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if process.isRunning {
                #if canImport(Darwin) || canImport(Glibc)
                let pid = process.processIdentifier
                if pid > 0 {
                    _ = kill(pid, SIGKILL)
                }
                #endif
                for _ in 0..<10 {
                    if !process.isRunning { break }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            }
        }

        await closeStdinSerialized()
        closeWakePipe()
        closeStdoutProtected()
        try? stderrPipe.fileHandleForReading.close()

        try? FileManager.default.removeItem(at: workingDirectoryURL)
    }

    #if canImport(Glibc)
    private static let ignoreSIGPIPEOnce: Void = {
        _ = Glibc.signal(SIGPIPE, SIG_IGN)
    }()
    #endif

    private static func configureNonBlocking(_ fd: Int32) {
        #if canImport(Darwin) || canImport(Glibc)
        guard fd >= 0 else { return }
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        #endif
        #if canImport(Darwin)
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        #elseif canImport(Glibc)
        _ = Self.ignoreSIGPIPEOnce
        #endif
    }

    private func signalWakePipe() {
        let wakeFD: Int32? = withLock { state in
            guard !state.wakePipeClosed else { return nil }
            return wakePipe.fileHandleForWriting.fileDescriptor
        }
        guard let wakeFD, wakeFD >= 0 else { return }
        var byte: UInt8 = 1
        #if canImport(Darwin)
        _ = Darwin.write(wakeFD, &byte, 1)
        #elseif canImport(Glibc)
        _ = Glibc.write(wakeFD, &byte, 1)
        #endif
    }

    private func closeWakePipe() {
        let shouldClose = withLock { state -> Bool in
            guard !state.wakePipeClosed else { return false }
            state.wakePipeClosed = true
            return true
        }
        guard shouldClose else { return }
        try? wakePipe.fileHandleForReading.close()
        try? wakePipe.fileHandleForWriting.close()
    }

    /// Writes `data` to nonblocking `stdinFD`, covering the entire interval through the final
    /// stdin write: before every write attempt, drains any already-readable stdout bytes under
    /// `ioOrderLock` at the prior epoch; after the final byte enters the kernel stdin pipe, drains
    /// stdout again under the same `ioOrderLock` at the prior epoch (preserving prior-epoch tagging
    /// including partial frames across the drain-to-write gap); and only then invokes
    /// `onCommitLocked` (advancing the epoch) before releasing `ioOrderLock`.
    private func writeAllInterruptibleOrdered(
        _ data: Data,
        onCommitLocked: () -> Void
    ) throws {
        if data.isEmpty {
            ioOrderLock.lock()
            let stillOpen = withLock { state in
                !state.terminated && !state.stdinClosed
            }
            guard stillOpen else {
                ioOrderLock.unlock()
                throw MatchTransportError.processFailed
            }
            let priorEpoch = clock.currentEpoch()
            let pending = drainStdoutNonBlockingLocked()
            emitDrainedStdoutLocked(pending, captureEpoch: priorEpoch)
            if pending.sawEOF || pending.overflowed {
                ioOrderLock.unlock()
                throw MatchTransportError.processFailed
            }
            onCommitLocked()
            ioOrderLock.unlock()
            return
        }

        let stdinFD = stdinPipe.fileHandleForWriting.fileDescriptor
        let wakeReadFD = wakePipe.fileHandleForReading.fileDescriptor

        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else {
                return
            }
            let totalCount = rawBuffer.count
            var offset = 0

            while offset < totalCount {
                ioOrderLock.lock()

                let stillOpen = withLock { state in
                    !state.terminated && !state.stdinClosed
                }
                guard stillOpen else {
                    ioOrderLock.unlock()
                    throw MatchTransportError.processFailed
                }

                // Drain any stdout bytes readable before this stdin write attempt and emit them
                // under the prior epoch so they strictly precede post-write output in `AsyncStream`.
                let priorEpoch = clock.currentEpoch()
                let pending = drainStdoutNonBlockingLocked()
                emitDrainedStdoutLocked(pending, captureEpoch: priorEpoch)
                if pending.sawEOF || pending.overflowed {
                    ioOrderLock.unlock()
                    throw MatchTransportError.processFailed
                }

                let pointer = baseAddress.advanced(by: offset)
                let remaining = totalCount - offset
                beforeStdinWriteSyscall?()
                #if canImport(Darwin)
                let written = Darwin.write(stdinFD, pointer, remaining)
                #elseif canImport(Glibc)
                let written = Glibc.write(stdinFD, pointer, remaining)
                #else
                let written = -1
                #endif

                if written > 0 {
                    offset += written
                    if offset >= totalCount {
                        afterFinalStdinWrite?()
                        // Drain again under the same lock after the final write and before epoch
                        // commit so any bytes written by the child in the drain-to-write gap
                        // (including partial frames) retain `priorEpoch`.
                        let postWritePending = drainStdoutNonBlockingLocked()
                        emitDrainedStdoutLocked(postWritePending, captureEpoch: priorEpoch)
                        if postWritePending.sawEOF || postWritePending.overflowed {
                            ioOrderLock.unlock()
                            throw MatchTransportError.processFailed
                        }
                        onCommitLocked()
                        ioOrderLock.unlock()
                        return
                    }
                    ioOrderLock.unlock()
                    continue
                }
                if written == 0 {
                    ioOrderLock.unlock()
                    throw MatchTransportError.processFailed
                }

                let err = errno
                ioOrderLock.unlock()

                if err == EINTR {
                    continue
                }
                if err == EAGAIN || err == EWOULDBLOCK {
                    var fds: [pollfd] = [
                        pollfd(fd: stdinFD, events: Int16(POLLOUT), revents: 0),
                        pollfd(fd: wakeReadFD, events: Int16(POLLIN), revents: 0),
                    ]
                    let pollResult: Int32 = fds.withUnsafeMutableBufferPointer { buffer in
                        #if canImport(Darwin)
                        return Darwin.poll(buffer.baseAddress, nfds_t(buffer.count), 100)
                        #elseif canImport(Glibc)
                        return Glibc.poll(buffer.baseAddress, nfds_t(buffer.count), 100)
                        #else
                        return -1
                        #endif
                    }
                    if pollResult < 0 {
                        if errno == EINTR {
                            continue
                        }
                        throw MatchTransportError.processFailed
                    }
                    let wakeRevents = fds[1].revents
                    if (wakeRevents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                        throw MatchTransportError.processFailed
                    }
                    let stdinRevents = fds[0].revents
                    if (stdinRevents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                        throw MatchTransportError.processFailed
                    }
                    continue
                }

                throw MatchTransportError.processFailed
            }
        }
    }

    private func closeStdinSerialized() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            stdinQueue.async { [weak self] in
                try? self?.stdinPipe.fileHandleForWriting.close()
                continuation.resume()
            }
        }
    }

    private func handleStdoutReadable() {
        ioOrderLock.lock()
        let captureEpoch = clock.currentEpoch()
        let drained = drainStdoutNonBlockingLocked()
        emitDrainedStdoutLocked(drained, captureEpoch: captureEpoch)
        ioOrderLock.unlock()
    }

    /// Drains all currently readable bytes from the nonblocking stdout pipe without blocking.
    /// Must be called while holding `ioOrderLock`.
    private func drainStdoutNonBlockingLocked() -> StdoutDrainResult {
        let canRead = withLock { state in
            !state.terminated && !state.streamFinished && !state.stdoutClosed && !state.stdoutEOF
        }
        guard canRead else {
            return StdoutDrainResult(data: Data(), sawEOF: false, overflowed: false)
        }

        let fd = stdoutPipe.fileHandleForReading.fileDescriptor
        guard fd >= 0 else {
            return StdoutDrainResult(data: Data(), sawEOF: false, overflowed: false)
        }

        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var sawEOF = false
        var overflowed = false

        while collected.count < Self.maxSingleDrainBytes {
            let maxToRead = min(buffer.count, Self.maxSingleDrainBytes - collected.count)
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
                guard let baseAddress = rawBuffer.baseAddress else { return 0 }
                #if canImport(Darwin)
                return Darwin.read(fd, baseAddress, maxToRead)
                #elseif canImport(Glibc)
                return Glibc.read(fd, baseAddress, maxToRead)
                #else
                return -1
                #endif
            }

            if bytesRead > 0 {
                collected.append(contentsOf: buffer[0..<bytesRead])
                if collected.count >= Self.maxSingleDrainBytes {
                    overflowed = true
                    break
                }
                continue
            }

            if bytesRead == 0 {
                sawEOF = true
                break
            }

            let err = errno
            if err == EINTR {
                continue
            }
            if err == EAGAIN || err == EWOULDBLOCK {
                break
            }
            sawEOF = true
            break
        }

        return StdoutDrainResult(data: collected, sawEOF: sawEOF, overflowed: overflowed)
    }

    /// Emits drained stdout bytes and EOF state into `AsyncStream` while `ioOrderLock` is still held,
    /// guaranteeing FIFO order in `AsyncStream` matches dispatch epoch order.
    private func emitDrainedStdoutLocked(_ drained: StdoutDrainResult, captureEpoch: UInt64) {
        if !drained.data.isEmpty {
            let canEmit = withLock { state in
                !state.terminated && !state.streamFinished
            }
            if canEmit {
                continuation.yield(.stdout(drained.data, captureEpoch: captureEpoch))
            }
        }

        if drained.sawEOF {
            let exitToEmit = withLock { state -> Int32? in
                state.stdoutEOF = true
                guard !state.streamFinished else {
                    return nil
                }
                if let status = state.exitStatus {
                    state.streamFinished = true
                    return status
                }
                return nil
            }
            if let exitToEmit {
                continuation.yield(.exited(exitToEmit))
                continuation.finish()
            }
            lifecycleQueue.async { [weak self] in
                guard let self else { return }
                self.stdoutPipe.fileHandleForReading.readabilityHandler = nil
                self.closeStdoutProtected()
            }
        }
    }

    private func closeStdoutProtected() {
        ioOrderLock.lock()
        let shouldClose = withLock { state -> Bool in
            guard !state.stdoutClosed else { return false }
            state.stdoutClosed = true
            return true
        }
        if shouldClose {
            try? stdoutPipe.fileHandleForReading.close()
        }
        ioOrderLock.unlock()
    }

    private func handleProcessExit(status: Int32) {
        enum ExitAction {
            case emitNow(Int32)
            case scheduleGrace
            case none
        }

        let action = withLock { state -> ExitAction in
            state.exitStatus = status
            state.stdinClosed = true
            guard !state.streamFinished else {
                return .none
            }
            if state.stdoutEOF {
                state.streamFinished = true
                return .emitNow(status)
            }
            return .scheduleGrace
        }

        signalWakePipe()

        switch action {
        case .emitNow(let code):
            continuation.yield(.exited(code))
            continuation.finish()
        case .scheduleGrace:
            lifecycleQueue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
                self?.forceFinishAfterExitGrace()
            }
        case .none:
            break
        }
    }

    private func forceFinishAfterExitGrace() {
        let codeToEmit = withLock { state -> Int32? in
            guard !state.streamFinished, let status = state.exitStatus else {
                return nil
            }
            state.streamFinished = true
            return status
        }

        guard let codeToEmit else { return }
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        closeStdoutProtected()
        continuation.yield(.exited(codeToEmit))
        continuation.finish()
    }

    private func withLock<T>(_ body: (inout State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&state)
    }
}

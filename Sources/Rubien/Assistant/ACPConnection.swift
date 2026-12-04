#if os(macOS)
import Darwin
import Foundation
import RubienCore

// MARK: - ACP connection (one `agy acp` process)
//
// Request correlation, timeouts, and inbound dispatch for one Agent Client Protocol
// process over `SpawnedAgentProcess`. Deliberately small (plan decision 11): Codex's
// correlation lives inside its broker and is entangled with thread leases.
//
// Ordering is the load-bearing property. stdout is read by ONE task that handles
// each frame to completion before reading the next: a notification or agent→client
// request is awaited through its handler, and a response resumes its waiter only
// after every earlier frame was handled. A `session/prompt` waiter therefore never
// observes its result before the `session/update`s that preceded it.

enum ACPConnectionError: Error, Equatable {
    /// The process exited or was closed. `notice` describes an unexpected exit
    /// (exit status plus a stderr excerpt); a deliberate close carries nil.
    case closed(notice: String?)
    case timedOut(method: String)
    case remote(ACPRemoteError)
}

/// Inbound callbacks. Each runs to completion before the next frame is read.
struct ACPConnectionHandlers: Sendable {
    var notification: @Sendable (_ method: String, _ params: ACPJSONObject) async -> Void
    var request: @Sendable (_ id: ACPMessageID, _ method: String, _ params: ACPJSONObject) async -> Void
}

actor ACPConnection {
    private final class Pending {
        let method: String
        let continuation: CheckedContinuation<Result<ACPJSONObject, ACPConnectionError>, Never>
        let onResponse: (@Sendable () async -> Void)?
        var timeoutTask: Task<Void, Never>?

        init(
            method: String,
            continuation: CheckedContinuation<Result<ACPJSONObject, ACPConnectionError>, Never>,
            onResponse: (@Sendable () async -> Void)?
        ) {
            self.method = method
            self.continuation = continuation
            self.onResponse = onResponse
        }
    }

    /// Holder for the waiter table so the continuation body (synchronous, but not
    /// actor-isolated by type) can register without touching actor state directly.
    private final class PendingTable {
        var entries: [Int: Pending] = [:]
    }

    static let closeGrace: TimeInterval = 2
    static let terminateGrace: TimeInterval = 1

    let process: SpawnedAgentProcess
    private let handlers: ACPConnectionHandlers
    private let stderr = StderrRingBuffer()
    private let table = PendingTable()
    private var nextRequestID = 1
    private var started = false
    private(set) var isClosed = false
    private var deliberateClose = false
    private var exitNotice: String?
    private var closedWaiters: [CheckedContinuation<Void, Never>] = []
    private var finishedReading = false
    private let readerStop = ReaderStop()
    private let logger = RubienLogger(subsystem: "com.rubien.assistant", category: "ACPConnection")

    private init(process: SpawnedAgentProcess, handlers: ACPConnectionHandlers) {
        self.process = process
        self.handlers = handlers
    }

    /// Spawn the agent in its own process group. Readers start with `start()`, so
    /// the caller can publish the connection before any inbound frame is handled.
    static func spawn(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: String,
        handlers: ACPConnectionHandlers
    ) throws -> ACPConnection {
        let process = try SpawnedAgentProcess.spawn(
            executablePath: executablePath,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory)
        return ACPConnection(process: process, handlers: handlers)
    }

    func start() {
        guard !started else { return }
        started = true

        let (lines, continuation) = AsyncStream<String>.makeStream()
        let descriptor = process.stdoutHandle.fileDescriptor
        let stop = readerStop
        // `read(2)` on a background thread: it returns whatever the pipe holds
        // (`FileHandle.read(upToCount:)` waits for the full count or EOF, which
        // would stall an interactive protocol). Framed by bytes so CRLF and split
        // UTF-8 sequences decode exactly once. The descriptor stays open until
        // this reader has returned (`close()` waits for it), so a read can never
        // land on a reused descriptor number.
        DispatchQueue.global(qos: .userInitiated).async {
            var framer = ACPLineFramer()
            Self.readAvailable(descriptor, stop: stop) { chunk in
                for line in framer.append(chunk) { continuation.yield(line) }
            }
            stop.readerReturned()
            if let rest = framer.finish() { continuation.yield(rest) }
            continuation.finish()
        }
        Task { [self] in
            for await line in lines {
                await route(line)
            }
            await readerFinished()
        }

        let ring = stderr
        let stderrHandle = process.stderrHandle
        DispatchQueue.global(qos: .utility).async {
            AgentProcessOutputDrain.drain(stderrHandle, onChunk: ring.append)
            ring.finish()
        }
    }

    /// Read until EOF, a read error, or `stop`, delivering each chunk as it
    /// arrives. Waits in `poll(2)` on the pipe and the stop signal together, so a
    /// stop wakes the reader without closing the descriptor under it.
    private static func readAvailable(_ descriptor: Int32, stop: ReaderStop, onChunk: (Data) -> Void) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while !stop.isRequested {
            var fds = [pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)]
            if let wake = stop.wakeDescriptor {
                fds.append(pollfd(fd: wake, events: Int16(POLLIN), revents: 0))
            }
            // Without a wake pipe, recheck the stop flag a few times a second.
            let ready = Darwin.poll(&fds, nfds_t(fds.count), stop.wakeDescriptor == nil ? 100 : -1)
            if ready < 0 {
                if errno == EINTR { continue }
                return
            }
            if ready == 0 || fds[0].revents == 0 { continue }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                onChunk(Data(buffer[0..<count]))
            } else if count < 0, errno == EINTR || errno == EAGAIN {
                continue
            } else {
                return
            }
        }
    }

    // MARK: Outbound

    /// Send a request and await its result. `timeout == nil` waits until the
    /// response, an exit, or `close()` (used for `session/prompt`, which lasts as
    /// long as the turn). `onResponse` runs in frame order when the response
    /// arrives, before any later frame is handled: the provider uses it to close
    /// a prompt so updates that follow its result are never attributed to it.
    func request(
        _ method: String,
        params: [String: Any],
        timeout: TimeInterval?,
        onResponse: (@Sendable () async -> Void)? = nil
    ) async throws -> ACPJSONObject {
        guard !isClosed else { throw ACPConnectionError.closed(notice: exitNotice) }
        let id = nextRequestID
        nextRequestID += 1
        let line = ACPProtocol.request(id: id, method: method, params: params)
        let table = self.table
        let process = self.process
        let outcome: Result<ACPJSONObject, ACPConnectionError> = await withCheckedContinuation { continuation in
            let pending = Pending(method: method, continuation: continuation, onResponse: onResponse)
            if let timeout {
                pending.timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(max(0.001, timeout)))
                    guard !Task.isCancelled else { return }
                    await self?.timeoutRequest(id)
                }
            }
            table.entries[id] = pending
            process.writeLine(line)
        }
        return try outcome.get()
    }

    func notify(_ method: String, params: [String: Any]) {
        guard !isClosed else { return }
        process.writeLine(ACPProtocol.notification(method: method, params: params))
    }

    func respond(id: ACPMessageID, result: [String: Any]) {
        guard !isClosed else { return }
        process.writeLine(ACPProtocol.response(id: id, result: result))
    }

    func respondError(id: ACPMessageID, code: Int, message: String) {
        guard !isClosed else { return }
        process.writeLine(ACPProtocol.errorResponse(id: id, code: code, message: message))
    }

    // MARK: Lifecycle

    /// Close stdin (Antigravity exits on EOF and reaps its MCP children), then a
    /// bounded SIGTERM/SIGKILL of the whole group. Returns once the process is
    /// reaped or the bounded cleanup gave up. Pending requests fail with
    /// `.closed(notice: nil)`.
    func close() async {
        deliberateClose = true
        if !isClosed {
            isClosed = true
            failAllPending(.closed(notice: nil))
        }
        process.closeStdin()
        if await process.wait(timeout: Self.closeGrace) == nil {
            process.signalGroup(SIGTERM)
            if await process.wait(timeout: Self.terminateGrace) == nil {
                process.signalGroup(SIGKILL)
                if await process.wait(timeout: Self.closeGrace) == nil {
                    logger.error("agy acp pid=\(self.process.pid) did not exit after SIGKILL")
                }
            }
        }
        // The group is gone, so stdout normally reached EOF already. Stop the
        // reader anyway (a descriptor that escaped the group could hold the pipe
        // open), and close the output handles only once it has returned: closing
        // under a reader between reads would let it read a reused descriptor.
        readerStop.request()
        if started { await readerStop.waitUntilReturned() }
        process.closeOutputHandles()
        if !started { finishedReading = true }
        await waitUntilReaderFinished()
    }

    /// The process id, for diagnostics and tests.
    nonisolated var pid: pid_t { process.pid }

    // MARK: Inbound

    private func route(_ line: String) async {
        guard let inbound = ACPProtocol.decodeInbound(line: line) else {
            if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                logger.info("ignored a non-JSON line from agy acp (\(line.utf8.count) bytes)")
            }
            return
        }
        switch inbound {
        case .response(let id, let result, let error):
            guard case .number(let requestID) = id,
                  let pending = table.entries.removeValue(forKey: requestID)
            else {
                logger.info("ignored an unmatched ACP response")
                return
            }
            pending.timeoutTask?.cancel()
            if let onResponse = pending.onResponse { await onResponse() }
            if let error {
                pending.continuation.resume(returning: .failure(.remote(error)))
            } else {
                pending.continuation.resume(returning: .success(ACPJSONObject(result ?? [:])))
            }
        case .request(let id, let method, let params):
            await handlers.request(id, method, ACPJSONObject(params))
        case .notification(let method, let params):
            await handlers.notification(method, ACPJSONObject(params))
        }
    }

    private func timeoutRequest(_ id: Int) {
        guard let pending = table.entries.removeValue(forKey: id) else { return }
        logger.error("ACP request \(pending.method) timed out")
        pending.continuation.resume(returning: .failure(.timedOut(method: pending.method)))
    }

    /// stdout EOF. Wait (bounded) for the exit status so an unexpected exit can be
    /// described, then fail whatever is still waiting.
    private func readerFinished() async {
        if !deliberateClose {
            // A normal crash closes stdout just before exiting; sweep any helper
            // that kept the group alive once the leader is gone.
            let status = await process.wait(timeout: Self.closeGrace)
            if status == nil {
                process.signalGroup(SIGKILL)
                _ = await process.wait(timeout: Self.closeGrace)
            }
            if !deliberateClose {
                exitNotice = await AgentProcessExit.crashNotice(
                    waitStatus: status ?? -1, stderr: stderr)
                    .replacingOccurrences(of: "The assistant", with: "Antigravity")
            }
        }
        isClosed = true
        failAllPending(.closed(notice: deliberateClose ? nil : exitNotice))
        finishedReading = true
        let waiters = closedWaiters
        closedWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// Resolves once stdout reached EOF and every waiter was failed.
    func waitUntilReaderFinished() async {
        if finishedReading { return }
        await withCheckedContinuation { closedWaiters.append($0) }
    }

    /// The unexpected-exit description, once the reader has finished.
    var unexpectedExitNotice: String? { deliberateClose ? nil : exitNotice }

    private func failAllPending(_ error: ACPConnectionError) {
        let entries = table.entries
        table.entries.removeAll()
        for (_, pending) in entries {
            pending.timeoutTask?.cancel()
            pending.continuation.resume(returning: .failure(error))
        }
    }
}

/// Stops the stdout reader without closing the descriptor it reads. A pipe
/// whose write end `request()` closes wakes the reader's `poll(2)`; the reader
/// owns and closes the read end. Each end is closed exactly once, by its owner.
private final class ReaderStop: @unchecked Sendable {
    private let lock = NSLock()
    private var requested = false
    private var returned = false
    private var returnWaiters: [CheckedContinuation<Void, Never>] = []
    private var wakeWrite: Int32 = -1
    /// The read end, owned by the reader thread; -1 when no wake pipe exists.
    private let wakeRead: Int32

    init() {
        var fds: [Int32] = [-1, -1]
        if Darwin.pipe(&fds) == 0 {
            _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
            _ = fcntl(fds[1], F_SETFD, FD_CLOEXEC)
            wakeRead = fds[0]
            wakeWrite = fds[1]
        } else {
            wakeRead = -1
        }
    }

    deinit {
        // Neither end was handed off (the reader never ran or `request()` never
        // came): close what is still owned here.
        if wakeWrite >= 0 { _ = Darwin.close(wakeWrite) }
        if wakeRead >= 0, !returned { _ = Darwin.close(wakeRead) }
    }

    var wakeDescriptor: Int32? { wakeRead >= 0 ? wakeRead : nil }

    var isRequested: Bool {
        lock.lock(); defer { lock.unlock() }
        return requested
    }

    func request() {
        lock.lock()
        requested = true
        let descriptor = wakeWrite
        wakeWrite = -1
        lock.unlock()
        if descriptor >= 0 { _ = Darwin.close(descriptor) }
    }

    /// Called by the reader thread once it will never read again.
    func readerReturned() {
        lock.lock()
        returned = true
        let waiters = returnWaiters
        returnWaiters.removeAll()
        lock.unlock()
        if wakeRead >= 0 { _ = Darwin.close(wakeRead) }
        for waiter in waiters { waiter.resume() }
    }

    func waitUntilReturned() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if returned {
                lock.unlock()
                continuation.resume()
            } else {
                returnWaiters.append(continuation)
                lock.unlock()
            }
        }
    }
}
#endif

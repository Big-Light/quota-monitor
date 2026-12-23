import Darwin
import Foundation

/// A bounded, read-only stdio session. The app keeps no server daemon or network listener.
package struct CodexClient: Sendable {
    package static var executable: URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let bundles = ["/Applications", home + "/Applications"].flatMap { folder in
            ["ChatGPT", "Codex"].flatMap { app in
                let base = "\(folder)/\(app).app/Contents/Resources"
                return [base + "/codex-cli/CodexCLI.app/Contents/MacOS/codex", base + "/codex"]
            }
        }
        let candidates = bundles + ["/opt/homebrew/bin/codex", "/usr/local/bin/codex", home + "/.local/bin/codex"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    let binary: URL?
    let timeout: TimeInterval
    package init() { binary = nil; timeout = 28 }
    init(binary: URL, timeout: TimeInterval) { self.binary = binary; self.timeout = timeout }

    package enum Event: Sendable {
        case reading(Reading)
        case profile(scope: String, maskedEmail: String)
    }

    package func events(skippingProfileFor scope: String?, retrySend: Bool) -> AsyncThrowingStream<Event, Error> {
        AsyncThrowingStream { stream in
            let task = Task.detached(priority: .utility) {
                do {
                    try read(skippingProfileFor: scope, retrySend: retrySend) { stream.yield($0) }
                    stream.finish()
                } catch {
                    stream.finish(throwing: error)
                }
            }
            stream.onTermination = { _ in task.cancel() }
        }
    }

    func read(skippingProfileFor scope: String? = nil, retrySend: Bool = true, emit: (Event) -> Void) throws {
        guard let cli = binary ?? Self.executable else { throw MonitorError.missingCLI }
        let session = PipeSession(timeout: timeout)
        do {
            try session.start(cli)
            defer { session.stop() }
            _ = try session.request("initialize", id: 1, params: [
                "clientInfo": ["name": "quota_monitor", "title": "Quota Monitor", "version": "1.0.2"]
            ])
            try session.send(["method": "initialized"])
            let limits: [String: Any]
            do {
                limits = try session.limits(id: 3, params: ["excludeResetCreditDetails": true], retrySend: retrySend)
            } catch MonitorError.incompatible {
                // Older versions may not accept a params object.
                limits = try session.limits(id: 4, params: nil, retrySend: retrySend)
            }
            let at = Date().stamp
            let identified = ResponseDecoder.nonempty(limits["accountId"] as? String) != nil
            // Older servers need an authenticated account to identify the ledger partition.
            var account: Data?
            if !identified {
                let result = try session.request("account/read", id: 2, params: ["refreshToken": false])
                account = try JSONSerialization.data(withJSONObject: result)
            }
            let reading = try ResponseDecoder.parse(account: account,
                limits: JSONSerialization.data(withJSONObject: limits), at: at)
            emit(.reading(reading))

            // The same server can return valid quotas while account/read times out.
            // A display-only lookup must never delay persistence or invalidate a sample.
            guard identified, scope != reading.scope, !Task.isCancelled,
                  let profile = try? session.request("account/read", id: 2, params: ["refreshToken": false]),
                  let details = profile["account"] as? [String: Any],
                  details["type"] as? String == "chatgpt",
                  let email = ResponseDecoder.mask(details["email"] as? String) else { return }
            emit(.profile(scope: reading.scope, maskedEmail: email))
        } catch let error as MonitorError {
            throw error
        } catch {
            throw MonitorError.transport
        }
    }
}

private final class PipeSession {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let until: TimeInterval
    private var buffer = Data()

    init(timeout: TimeInterval) {
        until = ProcessInfo.processInfo.systemUptime + timeout
    }

    func start(_ binary: URL) throws {
        process.executableURL = binary
        process.arguments = ["app-server", "--listen", "stdio://"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.qualityOfService = .utility
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        process.environment = environment
        // A CLI dying between reads must not terminate the status item with SIGPIPE.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
        // Give the child a chance to shut down cleanly on EOF. Only ever signal our own child.
        for _ in 0..<15 where process.isRunning { usleep(20_000) }
        guard process.isRunning else { return }
        process.terminate()
        for _ in 0..<10 where process.isRunning { usleep(20_000) }
        if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
    }

    func send(_ value: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: value)
        data.append(0x0A)
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    func limits(id: Int, params: [String: Any]?, retrySend: Bool) throws -> [String: Any] {
        let method = "account/rateLimits/read"
        do {
            return try request(method, id: id, params: params)
        } catch MonitorError.network where retrySend && until - ProcessInfo.processInfo.systemUptime > 2 {
            // Only retry this read-only RPC on a failed send. Keep the original session deadline
            // and use a new request ID so late replies cannot become a second sample.
            for _ in 0..<10 {
                guard process.isRunning, !Task.isCancelled else { throw MonitorError.network }
                usleep(100_000)
            }
            return try request(method, id: id + 2, params: params)
        }
    }

    func request(_ method: String, id: Int, params: [String: Any]?) throws -> [String: Any] {
        var payload: [String: Any] = ["method": method, "id": id]
        if let params { payload["params"] = params }
        try send(payload)
        while true {
            let data = try nextLine()
            guard let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw MonitorError.invalidData
            }
            // Updated notifications are sparse. Only the full read with the requested id is authoritative.
            guard response["method"] == nil, response["id"] as? Int == id else { continue }
            if let error = response["error"] as? [String: Any] {
                throw MonitorError.rpc(code: error["code"] as? Int, message: error["message"] as? String)
            }
            guard let result = response["result"] as? [String: Any] else { throw MonitorError.invalidData }
            return result
        }
    }

    private func nextLine() throws -> Data {
        var chunk = [UInt8](repeating: 0, count: 8192)
        let descriptor = output.fileHandleForReading.fileDescriptor
        while true {
            let timeLeft = until - ProcessInfo.processInfo.systemUptime
            guard timeLeft > 0, !Task.isCancelled else { throw MonitorError.timeout }
            if let separator = buffer.firstIndex(of: 10) {
                let line = Data(buffer[..<separator])
                buffer.removeSubrange(...separator)
                if !line.isEmpty { return line }
                continue
            }
            guard buffer.count < 2_097_152 else { throw MonitorError.invalidData }
            var pfd = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let result = Darwin.poll(&pfd, 1, Int32(min(500, ceil(timeLeft * 1000))))
            if result == 0 || (result < 0 && errno == EINTR) { continue }
            guard result > 0 else { throw MonitorError.transport }
            let length = Darwin.read(descriptor, &chunk, chunk.count)
            if length < 0 && errno == EINTR { continue }
            guard length > 0 else { throw MonitorError.transport }
            buffer.append(contentsOf: chunk.prefix(length))
        }
    }
}

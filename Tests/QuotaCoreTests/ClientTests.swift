import Foundation
import XCTest
@testable import QuotaCore

final class ClientTests: XCTestCase {
    private func events(_ source: String, timeout: TimeInterval = 2, skip: String? = nil, retrySend: Bool = true,
                        observe: (CodexClient.Event) -> Void = { _ in }) throws -> [CodexClient.Event] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try ("#!/bin/sh\n" + source).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        var result = [CodexClient.Event]()
        try CodexClient(binary:url,timeout:timeout).read(skippingProfileFor: skip, retrySend: retrySend) { event in
            observe(event)
            result.append(event)
        }
        return result
    }
    private func cli(_ source: String, timeout: TimeInterval = 2) throws -> Reading {
        let output = try events(source, timeout: timeout)
        guard case .reading(let reading) = output.first else { throw MonitorError.invalidData }
        return reading
    }
    private let handshake = #"""
        read -r init
        echo '{"id":1,"result":{}}'
        read -r notice
        read -r limits
        case "$limits" in *rateLimits*) ;; *) exit 1 ;; esac

        """#
    private let account = #"""
        read -r profile
        echo '{"id":2,"result":{"account":{"type":"chatgpt","email":"demo@example.org","planType":"plus"}}}'

        """#
    private let identified = #"""
        echo '{"id":3,"result":{"accountId":"first","rateLimitsByLimitId":{"codex":{"planType":"plus","primary":{"windowDurationMins":300,"usedPercent":76},"secondary":{"windowDurationMins":10080,"usedPercent":55}}}}}'

        """#
    private let unidentified = #"""
        echo '{"id":3,"result":{"rateLimits":{"primary":{"windowDurationMins":300,"usedPercent":7}}}}'

        """#
    private let timeoutResponse = #"""
        read -r profile
        echo '{"id":2,"error":{"code":-32603,"message":"operation timed out: sensitive-test-value"}}'
        """#

    func testIgnoresSparseAndMismatchedNotifications() throws {
        let result = try cli(handshake + #"""
            echo '{"method":"account/rateLimits/updated","params":{"rateLimits":{"limitId":"codex"}}}'
            echo '{"id":5,"result":{}}'

            """# + unidentified + account)
        XCTAssertEqual(result.windows.first?.used, 7)
        XCTAssertNil(result.windows.first?.reset)
        XCTAssertNil(result.credits)
        XCTAssertEqual(result.maskedAccount, "d•••@example.org")
    }

    func testProfileTimeoutPreservesBothWindowsAndOriginalScope() throws {
        let output = try events(handshake + identified + timeoutResponse)
        XCTAssertEqual(output.count, 1)
        guard case .reading(let value) = output.first else { return XCTFail("Missing reading") }
        XCTAssertEqual(value.windows.map(\.used), [76,55])
        XCTAssertEqual(value.plan, "plus")
        XCTAssertNil(value.maskedAccount)
        let previous = try ResponseDecoder.parse(
            account: Data(#"{"account":{"type":"chatgpt","email":"demo@example.org"}}"#.utf8),
            limits: Data(#"{"accountId":"first","rateLimits":{"primary":{"windowDurationMins":300,"usedPercent":73}}}"#.utf8),
            at: 100)
        XCTAssertEqual(value.scope, previous.scope)
    }

    func testProfileArrivesAfterReadingAndStaysScoped() throws {
        let output = try events(handshake + identified + account)
        guard output.count == 2, case .reading(let first) = output[0],
              case .profile(let scope, let email) = output[1] else { return XCTFail("Unexpected order") }
        XCTAssertEqual(scope, first.scope)
        XCTAssertEqual(email, "d•••@example.org")
        let cached = try events(handshake + identified + account, skip: scope)
        XCTAssertEqual(cached.count, 1)
        let changed = try events(handshake + identified.replacingOccurrences(of: "first", with: "second") + account,
                                 skip: scope)
        guard changed.count == 2, case .reading(let other) = changed[0],
              case .profile(let otherScope, _) = changed[1] else { return XCTFail("Missing new profile") }
        XCTAssertNotEqual(other.scope, first.scope)
        XCTAssertEqual(otherScope, other.scope)
    }

    func testHangingProfileDoesNotInvalidateReading() throws {
        // Allow for the OS checking a newly created executable before the handshake.
        let output = try events(handshake + identified + "read -r profile\nexec /bin/sleep 6", timeout:2)
        XCTAssertEqual(output.count, 1)
        guard case .reading = output.first else { return XCTFail("Lost the quota reading") }
    }

    func testUnidentifiedQuotaRequiresSuccessfulAccountRead() {
        var emitted = 0
        XCTAssertThrowsError(try events(handshake + unidentified + timeoutResponse) { _ in emitted += 1 }) {
            XCTAssertEqual($0 as? MonitorError,.timeout)
            XCTAssertFalse($0.localizedDescription.contains("sensitive-test-value"))
        }
        XCTAssertEqual(emitted, 0)
    }

    func testQuotaTimeoutEmitsNothing() {
        var emitted = 0
        let error = #"echo '{"id":3,"error":{"code":-32603,"message":"request timed out"}}'"#
        XCTAssertThrowsError(try events(handshake + error) { _ in emitted += 1 }) {
            XCTAssertEqual($0 as? MonitorError,.timeout)
        }
        XCTAssertEqual(emitted, 0)
    }

    func testFailedSendThenSuccessfulRetryStoresOnlyTheRealSample() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try Ledger(file:root.appendingPathComponent("isolated.sqlite"))
        let unavailable = #"echo '{"id":3,"error":{"code":-32603,"message":"failed to fetch rate limits: error sending request for url (https://example.org/private)"}}'"#
        var received = [Reading]()
        XCTAssertThrowsError(try events(handshake + unavailable) {
            if case .reading(let reading) = $0 { received.append(reading) }
        }) {
            XCTAssertEqual($0 as? MonitorError, .network)
            XCTAssertFalse($0.localizedDescription.contains("example.org"))
        }
        XCTAssertTrue(received.isEmpty)
        XCTAssertNil(try store.dashboard())
        let success = try cli(handshake + identified + timeoutResponse)
        _ = try store.record(success)
        _ = try store.record(success)
        let cycles = try store.cycles(scope:success.scope)
        XCTAssertEqual(cycles.count, 2)
        XCTAssertEqual(cycles.map(\.used).sorted(), [55,76])
        for cycle in cycles {
            XCTAssertEqual(try store.points(scope:success.scope,cycle:cycle.id).count, 1)
        }
    }

    func testResendUsesANewIDAndIgnoresTheLateFirstResult() throws {
        let failed = #"""
            echo '{"id":3,"error":{"code":-32603,"message":"error sending request for url"}}'
            read -r retry
            case "$retry" in *rateLimits*) ;; *) exit 1 ;; esac
            echo '{"id":3,"result":{"accountId":"first","rateLimits":{"primary":{"windowDurationMins":300,"usedPercent":1}}}}'

            """#
        let reply = identified.replacingOccurrences(of: #""id":3"#, with: #""id":5"#)
        let source = handshake + failed + reply + timeoutResponse
        let result = try events(source, timeout:5)
        XCTAssertEqual(result.count, 1)
        guard case .reading(let sample) = result.first else { return XCTFail("Missing quota") }
        XCTAssertEqual(sample.windows.map(\.used), [76,55])
        XCTAssertThrowsError(try events(source, timeout:5, retrySend:false)) {
            XCTAssertEqual($0 as? MonitorError, .network)
        }
    }

    func testResendStopsAtOneAndDoesNotRetryRateLimiting() {
        let failed = #"""
            echo '{"id":3,"error":{"code":-32603,"message":"error sending request"}}'
            read -r retry
            echo '{"id":5,"error":{"code":-32603,"message":"error sending request"}}'
            read -r extra
            """#
        XCTAssertThrowsError(try cli(handshake + failed, timeout:5)) {
            XCTAssertEqual($0 as? MonitorError, .network)
        }
        XCTAssertThrowsError(try cli(handshake + failed.replacingOccurrences(of:"-32603",with:"429"), timeout:5)) {
            XCTAssertEqual($0 as? MonitorError, .rateLimited)
        }
    }

    func testExplicitAuthenticationErrorIsNotIgnored() {
        let unauthorized = #"echo '{"id":3,"error":{"code":401,"message":"sensitive-test-value"}}'"#
        XCTAssertThrowsError(try cli(handshake + unauthorized)) {
            XCTAssertEqual($0 as? MonitorError, .needsLogin)
        }
    }

    func testSanitizesErrors() throws {
        XCTAssertThrowsError(try cli(handshake + #"echo '{"id":3,"error":{"code":500,"message":"sensitive-test-value"}}'"#)) {
            XCTAssertEqual($0 as? MonitorError,.service)
            XCTAssertFalse($0.localizedDescription.contains("sensitive-test-value"))
        }
    }
    func testTransportEOF() {
        XCTAssertThrowsError(try cli("exit 0")) { XCTAssertEqual($0 as? MonitorError,.transport) }
    }
    func testTimeout() {
        XCTAssertThrowsError(try cli("exec /bin/sleep 2", timeout: 0.15)) { XCTAssertEqual($0 as? MonitorError,.timeout) }
    }
    func testLegacyFallback() throws {
        let result = try cli(handshake + #"""
            echo '{"id":3,"error":{"code":-32602}}'
            read -r retry
            echo '{"id":4,"result":{"rateLimits":{"primary":{"windowDurationMins":10080,"usedPercent":93}}}}'

            """# + account)
        XCTAssertEqual(result.windows.first?.remaining, 7)
    }
    func testMissingLogin() {
        XCTAssertThrowsError(try cli(handshake + unidentified + #"""
            read -r profile
            echo '{"id":2,"result":{"account":null}}'
            """#)) { XCTAssertEqual($0 as? MonitorError,.needsLogin) }
    }
}

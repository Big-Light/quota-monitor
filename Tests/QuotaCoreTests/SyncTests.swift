import Foundation
import XCTest
@testable import QuotaCore

final class SyncTests: XCTestCase {
    func testSanitizedNetworkFailureAndExplicitStatus() throws {
        let detail = "failed to fetch rate limits: error sending request for url (https://example.org/id/401?secret=private)"
        let problem = MonitorError.rpc(code: -32603, message: detail)
        XCTAssertEqual(problem, .network)
        let record = SyncIncident(since: 50, reason: problem)
        let encoded = try JSONEncoder().encode(record)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("private"))
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("example.org"))
        XCTAssertEqual(MonitorError.rpc(code: -32603, message: "unexpected status 401"), .needsLogin)
        XCTAssertEqual(MonitorError.rpc(code: -32603, message: "HTTP/2 429"), .rateLimited)
        XCTAssertEqual(MonitorError.rpc(code: -32603, message: "status code: 403"), .denied)
        XCTAssertEqual(MonitorError.rpc(code: -32001, message: "Server overloaded; retry later."), .overloaded)
        XCTAssertEqual(MonitorError.rpc(code: -32603, message: "timed out"), .timeout)
        XCTAssertEqual(MonitorError.rpc(code: 429, message: "error sending request"), .rateLimited)
    }

    func testTwoQuickRetriesThenBoundedBackoff() {
        for issue: MonitorError in [.transport, .service, .expired] {
            let seconds = (1...10).map { PollPolicy.delay(interval: 60, failures: $0, issue: issue) }
            XCTAssertEqual(seconds, [4,15,45,90,180,360,720,1440,1800,1800])
        }
        for issue: MonitorError in [.network, .timeout] {
            let seconds = (1...8).map { PollPolicy.delay(interval:60, failures:$0, issue:issue) }
            XCTAssertEqual(seconds, [4,15,45,60,60,60,60,60])
            XCTAssertEqual(PollPolicy.delay(interval:300,failures:10,issue:issue),300)
            XCTAssertEqual(PollPolicy.delay(interval:60,failures:10,issue:issue,offline:true),1800)
        }
        for issue: MonitorError in [.rateLimited, .needsLogin, .denied, .invalidData, .storage, .unsupported, .missingCLI] {
            XCTAssertFalse(issue.quickRetry)
            XCTAssertEqual(PollPolicy.delay(interval:60, failures:1, issue:issue), 120)
            XCTAssertEqual(PollPolicy.delay(interval:60, failures:2, issue:issue), 240)
        }
        for n in 1...10 {
            let base = min(1800,15 << (n - 1))
            let delay = PollPolicy.delay(interval:60, failures:n, issue:.overloaded)
            XCTAssertTrue((base...min(1800,base + base/5)).contains(delay))
        }
    }

    func testManualFailureDoesNotPostponeANetworkRetryOrBypassRateLimits() {
        XCTAssertEqual(PollPolicy.preserveRetry(delay:60,previous:130,began:100,now:101,issue:.network),29)
        XCTAssertEqual(PollPolicy.preserveRetry(delay:4,previous:130,began:100,now:101,issue:.network),4)
        XCTAssertEqual(PollPolicy.preserveRetry(delay:60,previous:110,began:100,now:128,issue:.timeout),1)
        XCTAssertEqual(PollPolicy.preserveRetry(delay:60,previous:100,began:100,now:101,issue:.network),60)
        XCTAssertEqual(PollPolicy.preserveRetry(delay:120,previous:130,began:100,now:101,issue:.rateLimited),120)
    }

    func testExhaustQuickRetriesOrStaleDataShowsInterruption() {
        let first = SyncIncident(since: 100, reason: .network)
        XCTAssertTrue(first.isRetrying(lastSample: 40, now: 101, interval: 60))
        XCTAssertFalse(first.isRetrying(lastSample: nil, now: 101, interval: 60))
        XCTAssertFalse(first.isRetrying(lastSample: -20, now: 101, interval: 60))
        let second = SyncIncident(since: 105, reason: .timeout, previous: first)
        XCTAssertTrue(second.isRetrying(lastSample: 40, now: 130, interval: 60))
        XCTAssertFalse(second.isRetrying(lastSample: 40, now: 165, interval: 60))
        let third = SyncIncident(since: 130, reason: .network, previous: second)
        XCTAssertFalse(third.isRetrying(lastSample: 40, now: 130, interval: 60))
        XCTAssertFalse(SyncIncident(since: 100, reason:.needsLogin).isRetrying(lastSample:40,now:100,interval:60))
    }

    func testRestartRecoveryCadenceAndIndependentIncidents() throws {
        let first = SyncIncident(since: 100, reason: .network)
        let saved = try JSONEncoder().encode(first)
        let restored = try JSONDecoder().decode(SyncIncident.self, from:saved)
        var next = SyncIncident(since: 104, reason: .network, previous: restored)
        XCTAssertEqual(next.began, 100)
        XCTAssertEqual(next.failures, 2)
        XCTAssertEqual(PollPolicy.cadenceStart(began:119,now:120,interval:60,incident:next), 100)
        XCTAssertEqual(PollPolicy.cadenceStart(began:158,now:160,interval:60,incident:next), 158)
        next.resolve(at: 120)
        XCTAssertFalse(next.pending)
        XCTAssertEqual(next.recovered, 120)
        XCTAssertEqual(PollPolicy.cadenceStart(began:130,now:131,interval:60,incident:next), 130)
        let second = SyncIncident(since: 200, reason: .network, previous: next)
        XCTAssertEqual(second.began,200)
        XCTAssertEqual(second.failures,1)
        XCTAssertNil(second.recovered)
    }
}

import Foundation
import XCTest
@testable import QuotaCore

final class ReadingTests: XCTestCase {
    let account = Data(#"{"account":{"type":"chatgpt","email":"example@example.org","planType":"plus"},"userId":"test-user"}"#.utf8)
    func decode(_ limits: String) throws -> Reading {
        try ResponseDecoder.parse(account: account, limits: Data(limits.utf8), at: 1000)
    }
    func testBucketSelectionAndReversedWindows() throws {
        let sample = try decode(#"{"rateLimits":{"limitId":"other"},"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":78,"windowDurationMins":10080,"resetsAt":1500},"secondary":{"usedPercent":22,"windowDurationMins":300,"resetsAt":2500}},"other":{"primary":"ignore"}},"rateLimitResetCredits":{"availableCount":2,"credits":[]},"ordinaryUsageAllowed":false}"#)
        XCTAssertEqual(sample.windows.map(\.kind), [.weekly,.fiveHours])
        XCTAssertEqual(sample.windows.map(\.remaining), [22,78])
        XCTAssertEqual(sample.credits, 2)
        XCTAssertEqual(sample.allowed, false)
        XCTAssertEqual(sample.plan, "plus")
        XCTAssertEqual(sample.scope.count, 64)
        XCTAssertEqual(sample.maskedAccount, "e•••@example.org")
    }
}

extension ReadingTests {
    func testNoProfileRequiresARealAccountIdentifier() throws {
        for id in ["null", #""""#, #""  ""#, "42"] {
            let limits = Data(#"{"accountId":\#(id),"rateLimits":{"primary":{"windowDurationMins":300,"usedPercent":14}}}"#.utf8)
            XCTAssertThrowsError(try ResponseDecoder.parse(account:nil, limits:limits, at:1000)) {
                XCTAssertEqual($0 as? MonitorError, .invalidData)
            }
        }
    }

    func testRejectsBadWindowUnknownBucketAndStaleData() {
        let inputs = [
            #"{"rateLimits":{"primary":{"usedPercent":-1,"windowDurationMins":300}}}"#,
            #"{"rateLimits":{"primary":{"usedPercent":101,"windowDurationMins":300}}}"#,
            #"{"rateLimits":{"primary":{"usedPercent":20,"windowDurationMins":15}}}"#,
            #"{"rateLimits":{"primary":{"usedPercent":20,"windowDurationMins":300,"resetsAt":1000}}}"#,
            #"{"rateLimits":{"primary":{"usedPercent":20,"windowDurationMins":300,"resetsAt":1797256442000}}}"#,
            #"{"rateLimits":{"primary":{"usedPercent":20,"windowDurationMins":300}},"rateLimitsByLimitId":{"other":{}}}"#,
            #"{"rateLimits":{"limitId":"model_alias","primary":{"usedPercent":20,"windowDurationMins":300}}}"#,
            #"{"rateLimits":{"primary":{"usedPercent":12,"windowDurationMins":300},"secondary":{"usedPercent":51,"windowDurationMins":300}}}"#,
            #"{"rateLimits":{"secondary":{"usedPercent":null,"windowDurationMins":10080}}}"#,
            #"{"rateLimits":null}"#, "not-json"
        ]
        for input in inputs { XCTAssertThrowsError(try decode(input),input) }
    }

    func testPartialAndUnknownRemainDistinctFromZero() throws {
        let partial = try decode(#"{"rateLimits":{"primary":{"usedPercent":99,"windowDurationMins":300,"resetsAt":540},"secondary":{"usedPercent":0,"windowDurationMins":10080,"resetsAt":null}},"rateLimitResetCredits":null}"#)
        XCTAssertEqual(partial.windows.count,1)
        XCTAssertNil(partial.windows[0].reset)
        XCTAssertNil(partial.credits)
        XCTAssertNil(partial.allowed)
        XCTAssertEqual(partial.windows[0].remaining,100)
        let explicit = try decode(#"{"rateLimits":{"secondary":{"usedPercent":0,"windowDurationMins":10080}},"rateLimitResetCredits":{"availableCount":0,"credits":null}}"#)
        XCTAssertEqual(explicit.credits,0)
    }
}

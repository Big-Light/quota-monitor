import Foundation
import XCTest
@testable import QuotaCore

final class AnalyticsTests: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    func store() throws -> Ledger { try Ledger(file: root.appendingPathComponent("test.db")) }
    func record(_ db: Ledger, _ t: Stamp, _ used: Int, _ due: Stamp, kind: WindowKind = .weekly) throws -> Cycle {
        let update = try db.record(Reading(at:t,scope:"private-hash",plan:"plus",
                                           windows:[QuotaWindow(kind:kind,used:used,reset:due)],maskedAccount:"x••@test.com"))
        return try XCTUnwrap(update.dashboard.active[kind])
    }

    func testArithmeticMeansAndIndependentWindows() throws {
        let db = try store()
        _ = try record(db,100,80,500)
        _ = try record(db,200,30,600,kind:.fiveHours)
        _ = try record(db,500,100,6000)
        _ = try record(db,601,5,7000,kind:.fiveHours)
        _ = try record(db,6010,9,10000)
        let items = try db.cycles(scope:"private-hash")
        let weekly = Statistics(items,kind:.weekly)
        let short = Statistics(items,kind:.fiveHours)
        XCTAssertEqual(weekly.completed,2)
        XCTAssertEqual(weekly.normal,2)
        XCTAssertEqual(weekly.average,90)
        XCTAssertEqual(weekly.exhausted,1)
        XCTAssertEqual(weekly.low,80)
        XCTAssertEqual(weekly.high,100)
        XCTAssertEqual(short.completed,1)
        XCTAssertEqual(short.average,30)
        XCTAssertEqual(Statistics(items,kind:.weekly,since:501).average,100)
        XCTAssertNil(Statistics(items,kind:.weekly,since:6011).average)
        XCTAssertNil(TimeFilter.all.since(10))
        for filter in [TimeFilter.week, .month, .quarter] {
            XCTAssertEqual(filter.since(10000000),10000000 - Int64(filter.rawValue)*86400)
        }
    }

    func testExportSummariesAndRawSamplesToDifferentFiles() throws {
        let db = try store()
        _ = try record(db,100,80,500)
        _ = try record(db,450,89,500)
        _ = try record(db,515,2,3000)
        for type in ExportKind.allCases {
            let file = root.appendingPathComponent(type.rawValue + ".csv")
            try db.export(type,scope:"private-hash",to:file)
            let string = try String(contentsOf:file,encoding:.utf8)
            XCTAssertFalse(string.contains("private-hash"))
            XCTAssertFalse(string.contains("test.com"))
            XCTAssertTrue(string.contains("1970-01-01T00:07:30Z"))
            XCTAssertTrue(string.contains(#""89","11""#))
            XCTAssertEqual(string.split(whereSeparator:\.isNewline).count, type == .cycles ? 3 : 4)
            try db.export(type,scope:"private-hash",to:file)
            XCTAssertEqual(try String(contentsOf:file,encoding:.utf8),string)
        }
        XCTAssertThrowsError(try db.export(.cycles, scope:"private-hash", to:root.appendingPathComponent("test.db")))
    }

    func testForecastRequiresMatureFreshAndConsistentData() throws {
        let db = try store()
        var active = try record(db,100,10,20000,kind:.fiveHours)
        for i in 1...36 {
            active = try record(db,100+Stamp(i)*60,10+i,20000,kind:.fiveHours)
        }
        let points = try db.points(scope:"private-hash",cycle:active.id)
        XCTAssertEqual(Analytics.exhaustion(points:points,cycle:active,now:2260),5500)
        XCTAssertNil(Analytics.exhaustion(points:points,cycle:active,now:3000))
        XCTAssertNil(Analytics.exhaustion(points:Array(points.suffix(5)),cycle:active,now:2260))
        var gappy = points
        gappy.removeSubrange(2...6)
        XCTAssertNil(Analytics.exhaustion(points:gappy,cycle:active,now:2260))
        XCTAssertNil(Analytics.exhaustion(points:[],cycle:active,now:2260))
        XCTAssertEqual(Analytics.compact(points).count,points.count)
    }

    func testCompactionPreservesStepEdgesAndGaps() {
        let points = (0..<500).map { i in
            Point(cycle:1, at:Stamp(i)*60 + (i >= 300 ? 500 : 0), used: i < 100 ? 0 : 5, reset:100000)
        }
        XCTAssertEqual(Analytics.compact(points), [0,99,100,299,300,499].map { points[$0] })
    }

    func testNotificationsAndBackoff() throws {
        let db = try store()
        let ok = try record(db,10,80,1000)
        let low = try record(db,70,81,1000)
        let depleted = try record(db,130,100,1000)
        XCTAssertNil(Alert.forCycle(ok,threshold:20))
        XCTAssertEqual(Alert.forCycle(low,threshold:20)?.type,.low)
        XCTAssertEqual(Alert.forCycle(depleted,threshold:20)?.type,.empty)
        _ = try record(db,1001,1,9000)
        XCTAssertEqual(Alert.forCycle(try db.cycles(scope:"private-hash").last!,threshold:20)?.type,.normal)
        XCTAssertNil(Alert.offline(since:100,at:999,minutes:15))
        XCTAssertEqual(Alert.offline(since:100,at:1000,minutes:15)?.type,.offline)
        XCTAssertEqual(PollPolicy.delay(interval:60,failures:0),60)
        XCTAssertEqual(PollPolicy.delay(interval:60,failures:1),120)
        XCTAssertEqual(PollPolicy.delay(interval:60,failures:10),1800)
        XCTAssertEqual(PollPolicy.delay(interval:60,failures:0,checking:true),7)
    }
}

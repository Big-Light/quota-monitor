import Foundation

package enum ExportKind: String, Sendable, CaseIterable {
    case cycles, samples
    package var label: String { self == .cycles ? "周期记录" : "采集明细" }
}

package extension Ledger {
    func export(_ type: ExportKind, scope: String, to file: URL) throws {
        guard file.pathExtension.lowercased() == "csv" else { throw MonitorError.storage }
        let manager = FileManager.default
        let temp = file.deletingLastPathComponent().appendingPathComponent(".quota-\(UUID().uuidString).tmp")
        guard manager.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw MonitorError.storage
        }
        defer { try? manager.removeItem(at: temp) }
        let output = try FileHandle(forWritingTo: temp)
        defer { try? output.close() }
        var buffer = Data([0xef,0xbb,0xbf])
        func line(_ fields: [String]) throws {
            let row = fields.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
            buffer.append(contentsOf: (row.joined(separator: ",") + "\r\n").utf8)
            if buffer.count >= 65536 {
                try output.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
            }
        }
        let formatter = ISO8601DateFormatter()
        func iso(_ stamp: Stamp?) -> String {
            stamp.map { formatter.string(from: Date(stamp: $0)) } ?? ""
        }
        switch type {
        case .cycles:
            try line(["周期ID","额度标识","窗口分钟","开始下界UTC","首次采集UTC","开始上界UTC","推算起点UTC","首次返回期限UTC","原定重置UTC",
                      "最近计划重置UTC","最后采集UTC","结束上界UTC","最短观测秒数","最长可能秒数",
                      "已用%","未用%","峰值%","结束原因","判定依据","完整性","备注","采集次数"])
            for c in try cycles(scope:scope) {
                try line([String(c.id),"codex",String(c.kind.rawValue),iso(c.startEarliest),iso(c.firstAt),c.waitingForUse ? "" : iso(c.activeFirst),
                          iso(c.estimatedStart),iso(c.originalReset),iso(c.initialDeadline),iso(c.deadline),iso(c.lastAt),iso(c.endUpper),
                          String(c.minDuration),c.maxDuration.map(String.init) ?? "",String(c.used),
                          String(c.remaining),String(c.peak),c.reason?.title ?? (c.waitingForUse ? "等待使用" : "进行中"),
                          c.evidence?.explanation ?? "",c.quality.summary,c.quality.notes.joined(separator: "、"),String(c.count)])
            }
        case .samples:
            try line(["周期ID","额度标识","窗口分钟","采集UTC","已用%","剩余%","预计重置UTC","采集间隔秒"])
            try db.each("""
                SELECT c.id,c.minutes,s.at,s.used,s.next_reset,s.cadence
                FROM cycles c JOIN samples s ON s.cycle=c.id WHERE c.scope=? ORDER BY c.id,s.at
                """, [.text(scope)]) { row in
                    try line([String(row.int(0)),"codex",String(row.int(1)),iso(row.int(2)),String(row.int(3)),
                              String(100-row.int(3)),iso(row.optionalInt(4)),String(row.int(5))])
                }
        }
        try output.write(contentsOf: buffer)
        try output.synchronize()
        try output.close()
        if manager.fileExists(atPath: file.path) {
            _ = try manager.replaceItemAt(file, withItemAt: temp)
        } else {
            try manager.moveItem(at: temp, to: file)
        }
    }
}

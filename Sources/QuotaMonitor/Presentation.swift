import SwiftUI
import QuotaCore

enum Display {
    static func moment(_ value: Stamp?, year: Bool = false, second: Bool = false) -> String {
        guard let value else { return "未提供" }
        let date = Date(stamp:value)
        let calendar = Calendar.autoupdatingCurrent
        let parts = calendar.dateComponents([.year,.month,.day,.hour,.minute,.second], from:date)
        let prefix = year || !calendar.isDate(date,equalTo:Date(),toGranularity:.year) ? "\(parts.year ?? 0)年" : ""
        return prefix + "\(parts.month ?? 0)月\(parts.day ?? 0)日 " + time(value, second:second)
    }
    static func time(_ value: Stamp, second: Bool = false) -> String {
        let parts = Calendar.autoupdatingCurrent.dateComponents([.hour,.minute,.second],from:Date(stamp:value))
        return String(format:"%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
            + (second ? String(format:":%02d", parts.second ?? 0) : "")
    }
    static func lastSync(_ value: Stamp?) -> String {
        guard let value else { return "尚未同步" }
        if Calendar.autoupdatingCurrent.isDateInToday(Date(stamp:value)) { return time(value,second:true) }
        return moment(value)
    }
    static func duration(_ raw: Stamp) -> String {
        let seconds = max(0,raw)
        let days = seconds / 86400, hours = (seconds % 86400) / 3600, minutes = (seconds % 3600) / 60
        if days > 0 { return "\(days) 天 \(hours) 小时" }
        if hours > 0 { return "\(hours) 小时 \(minutes) 分" }
        if minutes > 0 { return "\(minutes) 分 \(seconds % 60) 秒" }
        return "\(seconds) 秒"
    }
    static func preciseDuration(_ seconds: Stamp) -> String {
        let span = String(format:"%02lld:%02lld:%02lld", (seconds / 3600) % 24, (seconds / 60) % 60, seconds % 60)
        return seconds >= 86400 ? "\(seconds / 86400) 天 " + span : span
    }
    static func countdown(_ deadline: Stamp?, _ now: Stamp) -> String {
        guard let deadline else { return "暂无重置时间" }
        if deadline <= now { return "等待官方更新" }
        return duration(deadline - now) + "后重置"
    }
    static func average(_ value: Double?) -> String {
        value.map { String(format:"%.1f%%",$0) } ?? "—"
    }
    static func range(_ cycle: Cycle) -> String {
        if cycle.waitingForUse { return "最近返回的期限 " + moment(cycle.deadline) + "（浮动）" }
        let start = cycle.estimatedStart.map { "约 " + moment($0) } ?? "首见 " + moment(cycle.firstAt)
        return start + " – " + moment(cycle.deadline)
    }
    static func tint(_ remaining: Int, threshold: Int) -> Color {
        if remaining == 0 { return .red }
        if remaining < threshold { return .orange }
        return .quota
    }
}

extension Color {
    static let quota = Color(nsColor:NSColor(name:nil) { appearance in
        let dark = appearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua
        return dark ? NSColor(srgbRed:0.21,green:0.81,blue:0.69,alpha:1)
                    : NSColor(srgbRed:0.0,green:0.52,blue:0.46,alpha:1)
    })
    static let subtle = Color(nsColor:.separatorColor).opacity(0.48)
}

struct Meter: View {
    let value: Int
    let tint: Color
    var height: CGFloat = 7
    var metric = "剩余额度"
    var body: some View {
        GeometryReader { area in
            Capsule().fill(Color.secondary.opacity(0.14))
                .overlay(alignment:.leading) {
                    Capsule().fill(tint).frame(width:area.size.width * CGFloat(value) / 100)
                }
        }
        .frame(height:height)
        .accessibilityElement()
        .accessibilityLabel(metric)
        .accessibilityValue("\(value)%")
    }
}

extension MonitorError {
    var diagnosticName: String {
        switch self {
        case .network: "请求发送异常"
        case .timeout: "请求超时"
        case .transport, .missingCLI: "本机连接异常"
        case .needsLogin, .unsupported, .denied: "账户或访问异常"
        case .rateLimited: "查询限流"
        case .overloaded: "服务繁忙"
        case .service: "服务异常"
        case .storage, .newerDatabase: "存储异常"
        case .clock: "系统时间异常"
        case .expired: "等待额度重置"
        case .invalidData, .noWindows, .incompatible: "接口数据异常"
        }
    }
}

struct SyncBadge: View {
    @ObservedObject var model: Monitor
    var body: some View {
        HStack(spacing:5) {
            Circle().fill(model.issue != nil || model.data?.checking == true ? .orange : model.fresh ? Color.quota : .secondary)
                .frame(width:7,height:7)
            Text(model.connectionLabel).font(.caption).foregroundStyle(.secondary)
        }
        .help(model.syncNotice ?? "通过本机 Codex App Server 同步")
    }
}

struct RefreshButton: View {
    @ObservedObject var model: Monitor
    var body: some View {
        Button(action:model.refresh) {
            if model.busy { ProgressView().controlSize(.small).frame(width:18,height:18) }
            else { Image(systemName:"arrow.clockwise").frame(width:18,height:18) }
        }
        .disabled(model.busy)
        .help("立即刷新 ⌘R")
        .accessibilityLabel("立即刷新")
    }
}

struct Notice: View {
    let text: String
    var body: some View {
        Label(text,systemImage:"exclamationmark.triangle")
            .font(.callout).foregroundStyle(.orange)
            .fixedSize(horizontal:false,vertical:true).frame(maxWidth:.infinity,alignment:.leading)
    }
}

struct InsetSection<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        content.frame(maxWidth:.infinity,alignment:.leading)
            .padding(18)
            .background(.background.opacity(0.72),in:RoundedRectangle(cornerRadius:13))
            .overlay { RoundedRectangle(cornerRadius:13).strokeBorder(Color.subtle,lineWidth:0.6) }
    }
}

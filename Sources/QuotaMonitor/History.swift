import SwiftUI
import Charts
import QuotaCore

struct Overview: View {
    @ObservedObject var model: Monitor
    let current: Cycle?
    let history: [Cycle]
    let scope: String

    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:17) {
                TimelineView(.periodic(from:.now,by:1)) { time in
                    InsetSection {
                        HStack(spacing:21) {
                            ForEach(WindowKind.allCases) { kind in
                                if kind == .weekly { Divider() }
                                let data = model.data
                                QuotaStrip(kind:kind,cycle:data?.available.contains(kind) == true ? data?.active[kind] : nil,
                                           now:time.date.stamp,threshold:model.prefs.threshold(kind),expanded:true)
                            }
                        }.fixedSize(horizontal:false,vertical:true)
                    }
                }
                HStack {
                    Text(model.kind.label + "额度").font(.title3.weight(.semibold))
                    Spacer()
                    Button("全部历史",systemImage:"chevron.right") { model.page = .history }
                        .labelStyle(.titleAndIcon).buttonStyle(.link)
                }
                SummaryRow(stats:Statistics(history,kind:model.kind))
                if let current {
                    InsetSection {
                        UsageCurve(cycle:current,library:model.library,scope:scope,height:167)
                    }
                } else {
                    ContentUnavailableView("尚无当前周期",systemImage:"waveform.path.ecg",
                                           description:Text("等待官方返回此窗口。"))
                }
                HStack(alignment:.firstTextBaseline) {
                    Text("可用额外重置  " + (model.data?.credits.map { "\($0) 次" } ?? "未提供"))
                    Spacer()
                    if history.isEmpty { Text("所选范围内还没有已结束周期。") }
                    else { Text("平均值仅按同类已结束周期计算。") }
                }.font(.caption).foregroundStyle(.secondary)
            }.padding(22)
        }
    }
}

private struct SummaryRow: View {
    let stats: Statistics
    var body: some View {
        HStack(spacing:12) {
            metric("平均利用率",Display.average(stats.average))
            Divider()
            metric("已完成周期",String(stats.completed))
            Divider()
            metric("提前重置",String(stats.early))
            Divider()
            metric("额度耗尽",String(stats.exhausted))
        }
        .fixedSize(horizontal:false,vertical:true)
        .padding(.vertical,4)
    }
    func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment:.leading,spacing:5) {
            Text(label).font(.callout).foregroundStyle(.secondary)
            Text(value).font(.system(size:23,weight:.semibold,design:.rounded)).monospacedDigit()
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
}

struct HistoryPage: View {
    let history: [Cycle]
    let kind: WindowKind
    let filter: TimeFilter
    let inspect: (Cycle) -> Void
    @State private var selected: Int64?
    @State private var page = 0
    private let pageSize = 18
    private var stats: Statistics { Statistics(history,kind:kind) }
    private var chartCycles: [Cycle] { Array(history.dropFirst(page * pageSize).prefix(pageSize).reversed()) }

    var body: some View {
        if history.isEmpty {
            ContentUnavailableView {
                Label("尚无已结束周期",systemImage:"chart.bar")
            } description: {
                Text(filter == .all ? "官方额度重置后，上一期的利用率会保存在这里。" : "所选时间范围内没有已结束周期。可切换到「全部」或等待下次重置。")
            }
        } else {
            VStack(alignment:.leading,spacing:12) {
                SummaryRow(stats:stats)
                HStack(spacing:16) {
                    key(.quota,"正常 \(stats.normal)")
                    key(.orange,"提前 \(stats.early)")
                    if stats.unknown > 0 { key(.secondary,"未知 \(stats.unknown)") }
                    key(.secondary.opacity(0.2),"未使用")
                    Spacer()
                    if history.count > pageSize {
                        Button { page += 1 } label: { Image(systemName:"chevron.left") }
                            .disabled((page + 1) * pageSize >= history.count).help("更早的周期")
                        Text("\(page + 1) / \((history.count + pageSize - 1) / pageSize)").monospacedDigit()
                        Button { page -= 1 } label: { Image(systemName:"chevron.right") }
                            .disabled(page == 0).help("更新的周期")
                    }
                }.font(.caption).foregroundStyle(.secondary).buttonStyle(.borderless)
                UtilizationBars(cycles:chartCycles,inspect:inspect).frame(height:136)
                HStack(spacing:15) {
                    Text("最高 \(stats.high ?? 0)%   最低 \(stats.low ?? 0)%")
                    Spacer()
                    Text("按发现重置的时间筛选 · \(stats.incomplete) 期记录不完整")
                }.font(.caption).foregroundStyle(.secondary)
                table.frame(minHeight:140)
                Text("已用取最后有效值，重置原因根据快照推断。平均利用率为各期百分比的算术平均。双击行可查看详情。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            .padding(.horizontal,20).padding(.top,10).padding(.bottom,14)
            .onChange(of:kind) { page = 0; selected = nil }
            .onChange(of:filter) { page = 0; selected = nil }
            .onChange(of:history.count) { page = min(page,max(0,(history.count - 1) / pageSize)) }
        }
    }

    private func key(_ color: Color, _ label: String) -> some View {
        HStack(spacing:5) { RoundedRectangle(cornerRadius:2).fill(color).frame(width:10,height:10); Text(label) }
    }

    private var table: some View {
        Table(history,selection:$selected) {
            TableColumn("首次采集") { c in Text(Display.moment(c.firstAt)).font(.callout) }.width(min:105,ideal:132)
            TableColumn("发现重置") { c in Text(Display.moment(c.endUpper)).font(.callout) }.width(min:105,ideal:132)
            TableColumn("已用") { c in Text("\(c.used)%").monospacedDigit().fontWeight(.medium) }.width(46)
            TableColumn("未用") { c in Text("\(c.remaining)%").monospacedDigit().foregroundStyle(.secondary) }.width(46)
            TableColumn("结束原因") { c in
                Text(c.reason?.title ?? "—").foregroundStyle(c.reason == .early ? Color.orange : .primary)
                    .help(c.evidence?.explanation ?? "")
            }.width(min:70,ideal:76)
            TableColumn("完整性") { c in Text(c.quality.summary).foregroundStyle(.secondary) }.width(min:68,ideal:74)
            TableColumn("") { c in
                Button { inspect(c) } label: { Image(systemName:"info.circle") }
                    .buttonStyle(.borderless).help("查看周期详情").accessibilityLabel("查看周期详情")
            }.width(28)
        }
        .contextMenu(forSelectionType:Int64.self) { ids in
            Button("查看详情") { if let cycle = history.first(where:{ ids.contains($0.id) }) { inspect(cycle) } }
        } primaryAction: { ids in
            if let cycle = history.first(where:{ ids.contains($0.id) }) { inspect(cycle) }
        }
    }
}

private struct UtilizationBars: View {
    let cycles: [Cycle]
    let inspect: (Cycle) -> Void
    private func tint(_ cycle: Cycle) -> Color {
        switch cycle.reason {
        case .early: .orange
        case .unknown: .secondary
        default: .quota
        }
    }
    var body: some View {
        Chart {
            ForEach(cycles) { cycle in
                let label = String(cycle.id)
                BarMark(x:.value("周期",label),yStart:.value("起点",0),yEnd:.value("未用",100),width:.fixed(18))
                    .foregroundStyle(.secondary.opacity(0.14))
                    .cornerRadius(3)
                    .accessibilityLabel(Display.moment(cycle.endUpper))
                    .accessibilityValue("未用 \(cycle.remaining)%")
                BarMark(x:.value("周期",label),yStart:.value("起点",0),yEnd:.value("已用",cycle.used),width:.fixed(18))
                    .foregroundStyle(tint(cycle)).cornerRadius(3)
                    .accessibilityLabel(cycle.reason?.title ?? "周期")
                    .accessibilityValue("已用 \(cycle.used)%")
            }
        }
        .chartYScale(domain:0...100)
        .chartYAxis {
            AxisMarks(position:.leading,values:[0,50,100]) { value in
                AxisGridLine()
                if let num = value.as(Int.self) { AxisValueLabel { Text("\(num)%") } }
            }
        }
        .chartXAxis {
            AxisMarks { value in
                if let id = value.as(String.self), let item = cycles.first(where:{ String($0.id) == id }),
                   let end = item.endUpper {
                    AxisValueLabel(collisionResolution:.greedy) {
                        Text(Date(stamp:end),format:.dateTime.month(.defaultDigits).day())
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle().fill(.clear).contentShape(Rectangle()).onTapGesture { location in
                    guard let anchor = proxy.plotFrame else { return }
                    let frame = geometry[anchor]
                    if frame.contains(location), let value: String = proxy.value(atX:location.x - frame.minX),
                       let item = cycles.first(where:{ String($0.id) == value }) { inspect(item) }
                }
            }
        }
    }
}

struct CycleDetail: View {
    let cycle: Cycle
    let library: Library
    let scope: String
    @Environment(\.dismiss) private var dismiss

    private var duration: String {
        guard let maxDuration = cycle.maxDuration else { return "已观测 " + Display.preciseDuration(cycle.minDuration) }
        return Display.preciseDuration(cycle.minDuration) + " 至 " + Display.preciseDuration(maxDuration)
    }
    var body: some View {
        VStack(alignment:.leading,spacing:15) {
            HStack {
                Text(cycle.kind.label + "额度 · " + (cycle.reason?.title ?? "进行中")).font(.title2.bold())
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            HStack(spacing:24) {
                Text("已用 \(cycle.used)%").foregroundStyle(Color.quota)
                Text("未用 \(cycle.remaining)%")
                Spacer()
                Text("采集 \(cycle.count) 次").foregroundStyle(.secondary)
            }.font(.headline).monospacedDigit()
            Divider()
            Grid(alignment:.leading,horizontalSpacing:20,verticalSpacing:8) {
                line("额度标识","codex · \(cycle.kind.rawValue) 分钟 · #\(cycle.id)")
                if cycle.waitingForUse {
                    line("开始时间","等待首次使用，期限尚未固定")
                } else if let first = cycle.startEarliest {
                    line("开始范围",interval(first,cycle.activeFirst))
                } else {
                    line("开始时间",cycle.estimatedStart.map { "约 " + Display.moment($0,second:true) + "（按窗口长度推算）" } ?? "未知")
                }
                line("首次采集",Display.moment(cycle.firstAt,second:true))
                if !cycle.waitingForUse {
                    line("原定重置",Display.moment(cycle.initialDeadline,second:true))
                }
                if cycle.initialDeadline != cycle.deadline {
                    line(cycle.waitingForUse ? "浮动期限" : "调整后重置",Display.moment(cycle.deadline,second:true))
                }
                if let end = cycle.endUpper {
                    line("结束范围",interval(cycle.lastAt,end))
                }
                line("最后采集",Display.moment(cycle.lastAt,second:true))
                line("持续时间",cycle.waitingForUse ? "尚未开始计时" : duration)
                line("数据完整性",cycle.quality.notes.isEmpty ? "连续采集" : cycle.quality.notes.joined(separator:"、"))
            }.font(.callout).textSelection(.enabled)
            if let evidence = cycle.evidence {
                Text(evidence.explanation + " 结束用量按最后有效采集估算。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            Divider()
            UsageCurve(cycle:cycle,library:library,scope:scope,height:142)
        }
        .padding(24).frame(width:575).fixedSize(horizontal:false,vertical:true)
    }

    private func interval(_ a: Stamp, _ b: Stamp) -> String {
        Display.moment(a,second:true) + " 至 " + Display.moment(b,second:true)
    }
    private func line(_ label: String, _ value: String) -> some View {
        GridRow { Text(label).foregroundStyle(.secondary); Text(value).fixedSize(horizontal:false,vertical:true) }
    }
}

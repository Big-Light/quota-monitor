import SwiftUI
import Charts
import QuotaCore

private struct Vertex: Identifiable {
    let sample: Point
    let segment: Int
    var id: Stamp { sample.at }

    static func make(_ source: [Point]) -> [Vertex] {
        var vertices: [Vertex] = []
        var start = 0
        for i in source.indices {
            if i == source.count - 1 || Analytics.discontinuous(source[i],source[i+1]) {
                vertices += Analytics.compact(Array(source[start...i])).map { Vertex(sample:$0,segment:start) }
                start = i + 1
            }
        }
        return vertices
    }
}

struct UsageCurve: View {
    let cycle: Cycle
    let library: Library
    let scope: String
    var height: CGFloat = 180
    var forecast = false
    @State private var points: [Point] = []
    @State private var vertices: [Vertex] = []
    @State private var failure = false
    @State private var selection: Date?
    @State private var prediction: Stamp?
    @State private var showWindow = false

    private var upper: Int {
        min(100, max(20, (cycle.peak / 20 + 1) * 20))
    }
    private var domain: ClosedRange<Date> {
        let start = (showWindow ? cycle.estimatedStart : nil) ?? cycle.activeFirst
        let end = cycle.endUpper ?? (showWindow ? cycle.deadline : nil) ?? cycle.lastAt
        return Date(stamp:start)...Date(stamp:max(start + 60,end))
    }
    private var axisValues: AxisMarkValues {
        let span = domain.upperBound.timeIntervalSince(domain.lowerBound)
        if span >= 86400 {
            return .stride(by:.day,count:max(1,Int(ceil(span / 518400))))
        }
        return .automatic(desiredCount:5)
    }
    private var marker: Stamp? { cycle.endUpper ?? (showWindow ? cycle.deadline : nil) }
    private var highlighted: Point? {
        guard let stamp = selection?.stamp else { return nil }
        // Choose the closest actual observation, never interpolate between two samples.
        let index = points.partitioningIndex { $0.at >= stamp }
        let candidates = [index - 1, index].compactMap { points.indices.contains($0) ? points[$0] : nil }
        return candidates.min { abs($0.at - stamp) < abs($1.at - stamp) }
    }
    private var dataKey: String { "\(cycle.id)-\(cycle.lastAt)" }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                if let sample = highlighted {
                    Text(Display.moment(sample.at,second:true) + "   已用 \(sample.used)%")
                        .font(.callout.weight(.medium)).monospacedDigit()
                } else {
                    Label("累计已用",systemImage:"chart.xyaxis.line")
                        .font(.headline).symbolRenderingMode(.hierarchical).foregroundStyle(Color.quota)
                    Text("· \(cycle.beganAfterIdle ? points.count : cycle.count) 次采集").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if !cycle.waitingForUse && (cycle.deadline != nil || cycle.endUpper != nil) {
                    Picker("横轴",selection:$showWindow) {
                        Text("采集时段").tag(false)
                        Text("整个周期").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().frame(width:158).controlSize(.small)
                }
            }
            if failure {
                Notice(text:"未能读取本期采集记录。")
            } else if vertices.isEmpty || vertices[0].sample.cycle != cycle.id {
                ProgressView().frame(maxWidth:.infinity,minHeight:height)
            } else {
                chart.frame(height:height)
                if let marker {
                    let text = cycle.endUpper == nil ? "官方预计重置" : "首次观测到新周期"
                    Label(text + "  " + Display.moment(marker),systemImage:"arrow.triangle.2.circlepath")
                        .font(.caption).foregroundStyle(.secondary)
                } else if cycle.count == 1 {
                    Text("已有首个样本，下一次同步后可查看变化。").font(.caption).foregroundStyle(.secondary)
                }
                if forecast, cycle.reason == nil {
                    Divider()
                    forecastLabel
                }
            }
        }
        .task(id:dataKey) {
            do {
                let samples = try await library.points(scope,id:cycle.id).filter { $0.at >= cycle.activeFirst }
                guard !Task.isCancelled else { return }
                if points.first?.cycle != cycle.id { selection = nil; showWindow = false }
                points = samples
                vertices = Vertex.make(cycle.waitingForUse ? samples.map {
                    Point(cycle:$0.cycle,at:$0.at,used:$0.used,reset:nil,cadence:$0.cadence)
                } : samples)
                prediction = Analytics.exhaustion(points:samples,cycle:cycle,now:Date().stamp)
                failure = false
            } catch { failure = true }
        }
    }

    private var chart: some View {
        Chart {
            ForEach(vertices) { vertex in
                let date = Date(stamp:vertex.sample.at)
                LineMark(x:.value("采集时间",date),y:.value("已用比例",vertex.sample.used),
                         series:.value("采集段",vertex.segment))
                    .interpolationMethod(.stepEnd)
                    .lineStyle(StrokeStyle(lineWidth:2,lineCap:.round,lineJoin:.round))
                    .foregroundStyle(Color.quota)
                if vertices.count < 32 || vertex.id == cycle.lastAt || vertex.id == cycle.firstAt {
                    PointMark(x:.value("采集时间",date),y:.value("已用比例",vertex.sample.used))
                        .symbolSize(vertex.id == cycle.lastAt ? 42 : 14)
                        .foregroundStyle(Color.quota)
                }
            }
            if let marker {
                RuleMark(x:.value("重置",Date(stamp:marker)))
                    .foregroundStyle(cycle.reason == .early ? Color.orange : Color.secondary)
                    .lineStyle(StrokeStyle(lineWidth:1.5,dash:[5,4]))
            }
            if let sample = highlighted {
                RuleMark(x:.value("选中时间",Date(stamp:sample.at)))
                    .foregroundStyle(.secondary.opacity(0.5))
                PointMark(x:.value("选中时间",Date(stamp:sample.at)),y:.value("用量",sample.used))
                    .foregroundStyle(Color.accentColor).symbolSize(48)
            }
        }
        .chartLegend(.hidden)
        .chartXScale(domain:domain,range:.plotDimension(startPadding:7,endPadding:7))
        .chartYScale(domain:0...upper,range:.plotDimension(startPadding:4,endPadding:4))
        .chartYAxis {
            AxisMarks(position:.leading,values:Array(stride(from:0,through:upper,by:upper / 4))) { value in
                AxisGridLine(stroke:StrokeStyle(lineWidth:0.5,dash:[3,3]))
                if let num = value.as(Int.self) { AxisValueLabel { Text("\(num)%") } }
            }
        }
        .chartXAxis {
            AxisMarks(values:axisValues) { value in
                AxisTick()
                if let date = value.as(Date.self) {
                    AxisValueLabel(collisionResolution:.greedy) {
                        let span = domain.upperBound.timeIntervalSince(domain.lowerBound)
                        if span >= 86400 {
                            Text(date,format:.dateTime.month().day())
                        } else {
                            Text(Display.time(date.stamp,second:span < 300))
                        }
                    }
                }
            }
        }
        .chartXSelection(value:$selection)
        .accessibilityLabel("本期已用比例，最近 \(cycle.used)%")
    }

    @ViewBuilder private var forecastLabel: some View {
        HStack(alignment:.firstTextBaseline) {
            Image(systemName:"clock").foregroundStyle(.secondary)
            if cycle.used == 100 {
                Text("本期额度已耗尽")
            } else if let prediction, prediction > Date().stamp,
                      Date().stamp - cycle.lastAt < Stamp(max(180,cycle.latest.cadence * 2)) {
                Text("按近期较快的消耗速度，可能在 \(Display.moment(prediction)) 耗尽。")
            } else {
                Text("暂无可靠的到期前耗尽预测")
                    .help("需要至少 8 次连续采集、4 次增长、增加至少 5 个百分点，且近期消耗稳定。5 小时额度至少观察 30 分钟，每周额度至少 6 小时。")
            }
        }.foregroundStyle(.secondary).font(.callout)
    }
}

private extension Array {
    func partitioningIndex(where condition: (Element) -> Bool) -> Int {
        var low = 0, high = count
        while low < high {
            let middle = (low + high) / 2
            if condition(self[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}

struct TrendPage: View {
    @ObservedObject var model: Monitor
    let cycles: [Cycle]
    let scope: String
    @State private var selectedID: Int64?
    @State private var detail: Cycle?
    private var selected: Cycle? { cycles.first { $0.id == selectedID } ?? cycles.first }

    var body: some View {
        if let selected {
            ScrollView {
                VStack(alignment:.leading,spacing:17) {
                    HStack {
                        Picker("查看周期",selection:Binding(get:{ selected.id },set:{ selectedID = $0 })) {
                            ForEach(cycles) { cycle in
                                Text((cycle.reason?.title ?? "当前周期") + " · " + Display.moment(cycle.activeFirst)).tag(cycle.id)
                            }
                        }.frame(maxWidth:390,alignment:.leading)
                        Spacer()
                        Button("周期详情") { detail = selected }
                    }
                    InsetSection {
                        UsageCurve(cycle:selected,library:model.library,scope:scope,height:225,forecast:true)
                    }
                    InsetSection {
                        TimelineView(.periodic(from:.now,by:30)) { time in
                            Comparison(cycle:selected,at:selected.endUpper == nil ? time.date.stamp : selected.lastAt)
                        }
                    }
                    Label("折线按真实样本绘制，长时间断线会留白。拖动图表可查看附近的采集值。",systemImage:"info.circle")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(22)
            }
            .sheet(item:$detail) { item in CycleDetail(cycle:cycles.first { $0.id == item.id } ?? item,library:model.library,scope:scope) }
        } else {
            ContentUnavailableView("暂无该窗口的数据",systemImage:"chart.xyaxis.line",
                                   description:Text("收到有效的额度数据后，会自动绘制趋势。"))
        }
    }
}

private struct Comparison: View {
    let cycle: Cycle
    let at: Stamp
    var body: some View {
        VStack(alignment:.leading,spacing:13) {
            Text(cycle.reason == nil ? "本期进度" : "上期结束前的最后记录").font(.headline)
            row("剩余额度",value:cycle.remaining,color:.quota)
            if let fraction = cycle.fractionOfTimeLeft(at:at) {
                row("剩余时间",value:Int((fraction * 100).rounded()),color:.blue)
            }
            Text(cycle.waitingForUse ? "期限仍随查询移动，暂不计算时间占比。" : "时间占比按估算起点和当时的官方期限计算。起点不明时仅展示额度。")
                .foregroundStyle(.secondary).font(.caption)
        }
    }
    private func row(_ title: String, value: Int, color: Color) -> some View {
        HStack(spacing:12) {
            Text(title)
            Meter(value:value,tint:color,metric:title)
            Text("\(value)%").monospacedDigit().frame(width:45,alignment:.trailing)
        }
    }
}

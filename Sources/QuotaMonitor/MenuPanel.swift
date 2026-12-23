import SwiftUI
import QuotaCore

struct MenuPanel: View {
    @ObservedObject var model: Monitor
    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            HStack(spacing:10) {
                Image(nsImage:NSApplication.shared.applicationIconImage)
                    .resizable().frame(width:34,height:34)
                VStack(alignment:.leading,spacing:3) {
                    Text(model.plan).font(.headline).lineLimit(1)
                    Text(model.maskedAccount ?? (model.fresh ? "当前 Codex 账户" : model.data == nil ? "Quota Monitor" : "上次同步的账户"))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength:4)
                SyncBadge(model:model)
                RefreshButton(model:model).buttonStyle(.borderless)
            }.padding(.horizontal,18).padding(.vertical,15)
            Divider()
            if let message = model.syncNotice {
                Notice(text:message + (model.data == nil ? "" : " 以下是上次记录。"))
                    .padding(.horizontal,18).padding(.top,12)
            } else if model.data?.allowed == false {
                Notice(text:"官方显示当前常规用量受限，请查看用量页。")
                    .padding(.horizontal,18).padding(.top,12)
            }
            if let data = model.data {
                TimelineView(.periodic(from:.now,by:1)) { context in
                    VStack(alignment:.leading,spacing:16) {
                        ForEach(WindowKind.allCases) { kind in
                            if kind == .weekly { Divider() }
                            QuotaStrip(kind:kind, cycle:data.available.contains(kind) ? data.active[kind] : nil,
                                       now:context.date.stamp,threshold:model.prefs.threshold(kind))
                        }
                    }
                }.padding(18)
                Divider()
                VStack(spacing:9) {
                    HStack {
                        Text("历史平均利用率")
                        Spacer()
                        Text("5H " + Display.average(data.averages[.fiveHours]) + "   W " + Display.average(data.averages[.weekly]))
                            .monospacedDigit().help("分别计算所有已结束周期的算术平均值")
                    }
                    HStack {
                        Text("可用额外重置")
                        Spacer()
                        Text(data.credits.map { "\($0) 次" } ?? "未提供")
                    }
                    HStack {
                        Text("最近同步")
                        Spacer()
                        Text(Display.lastSync(data.at)).monospacedDigit()
                    }
                }
                .font(.callout).foregroundStyle(.secondary)
                .padding(.horizontal,18).padding(.vertical,13)
            } else {
                VStack(spacing:10) {
                    if model.busy { ProgressView().controlSize(.small) }
                    else { Image(systemName:"icloud.slash").font(.title2) }
                    Text(model.busy ? "正在读取套餐额度…" : "尚无有效记录")
                }
                .foregroundStyle(.secondary).frame(maxWidth:.infinity,minHeight:116)
            }
            Divider()
            HStack(spacing:15) {
                Button { model.openPage?(.overview) } label: {
                    Label("查看统计", systemImage:"chart.bar")
                }.buttonStyle(.borderless)
                Spacer()
                Link(destination:Monitor.usagePage) { Image(systemName:"arrow.up.forward.app") }
                    .help("官方用量页").accessibilityLabel("官方用量页")
                Button { model.openPage?(.settings) } label: { Image(systemName:"gearshape") }
                    .help("设置 ⌘,").accessibilityLabel("设置")
                Button { model.quit?() } label: { Image(systemName:"power") }
                    .help("退出 Quota Monitor ⌘Q").accessibilityLabel("退出")
            }
            .buttonStyle(.plain).font(.system(size:14)).foregroundStyle(.secondary)
            .padding(.horizontal,18).padding(.vertical,13)
        }
        .frame(width:350)
        .fixedSize(horizontal:false,vertical:true)
    }
}

struct QuotaStrip: View {
    let kind: WindowKind
    let cycle: Cycle?
    let now: Stamp
    let threshold: Int
    var expanded = false
    var body: some View {
        VStack(alignment:.leading,spacing:9) {
            HStack(alignment:.firstTextBaseline,spacing:5) {
                Text(kind.label + "额度").font(.headline)
                Spacer()
                if let cycle, (cycle.deadline ?? .max) > now {
                    Text("剩余").font(.caption).foregroundStyle(.secondary)
                    Text("\(cycle.remaining)%").font(.system(size:expanded ? 26 : 21,weight:.semibold,design:.rounded))
                        .monospacedDigit()
                        .foregroundStyle(Display.tint(cycle.remaining,threshold:threshold))
                } else {
                    Text("—").foregroundStyle(.secondary)
                }
            }
            if let cycle {
                let expired = (cycle.deadline ?? .max) <= now
                Meter(value:cycle.remaining,tint:expired ? .secondary : Display.tint(cycle.remaining,threshold:threshold))
                HStack(spacing:4) {
                    Text(expired ? "上期已用 \(cycle.used)%" : "已用 \(cycle.used)%")
                    Spacer()
                    if cycle.waitingForUse {
                        Text("等待首次使用，期限尚未固定")
                    } else if cycle.pending != nil {
                        Text("正在复查用量变化").foregroundStyle(.orange)
                    } else {
                        Text(Display.countdown(cycle.deadline,now)).monospacedDigit()
                    }
                }.font(.callout)
                Text(Display.range(cycle)).font(.caption).foregroundStyle(.secondary)
                    .help("起点为估算值。重置时间取自官方，详情请查看统计窗口。")
                    .lineLimit(1).minimumScaleFactor(0.8)
            } else {
                Text("本次未返回这个窗口").font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

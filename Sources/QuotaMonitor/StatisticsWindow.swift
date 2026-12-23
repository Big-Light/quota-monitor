import SwiftUI
import QuotaCore

struct StatisticsWindow: View {
    @ObservedObject var model: Monitor
    @State private var cycles: [Cycle] = []
    @State private var loadError = false
    @State private var loading = true
    @State private var loadedKind: WindowKind?
    @State private var loadedScope: String?
    @State private var selected: Cycle?
    private var scope: String? { model.data?.scope }

    private var visible: [Cycle] {
        guard loadedKind == model.kind, loadedScope == scope else { return [] }
        return cycles
    }
    private var history: [Cycle] {
        let since = model.filter.since(Date().stamp) ?? 0
        return visible.filter { ($0.endUpper ?? -1) >= since }
    }
    private var current: Cycle? { visible.first { $0.reason == nil } }
    private var queryID: String {
        (scope ?? "") + "-\(model.kind.rawValue)-\(model.data?.at ?? 0)"
    }

    var body: some View {
        NavigationSplitView {
            List(Page.allCases,selection:$model.page) { page in
                Label(page.rawValue,systemImage:page.symbol).tag(page)
            }
            .navigationSplitViewColumnWidth(min:154,ideal:174,max:216)
            .safeAreaInset(edge:.bottom) {
                VStack(alignment:.leading,spacing:7) {
                    Text(model.plan).font(.headline).lineLimit(1)
                    SyncBadge(model:model)
                    Text("同步于 " + Display.lastSync(model.data?.at)).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.8)
                }.frame(maxWidth:.infinity,alignment:.leading).padding(18)
            }
        } detail: {
            VStack(spacing:0) {
                if model.page != .settings {
                    HStack {
                        Picker("额度窗口",selection:$model.kind) {
                            ForEach([WindowKind.weekly,.fiveHours]) { value in Text(value.label).tag(value) }
                        }.labelsHidden().pickerStyle(.segmented).frame(width:154)
                        Spacer()
                        if model.page != .trend {
                            Picker("统计范围",selection:$model.filter) {
                                ForEach(TimeFilter.allCases) { value in Text(value.title).tag(value) }
                            }.labelsHidden().pickerStyle(.segmented).frame(width:245)
                        }
                    }.padding(.horizontal,22).padding(.vertical,13)
                    Divider()
                    if let message = model.syncNotice {
                        Notice(text:message + (model.data == nil ? "" : " 当前显示缓存记录。"))
                            .padding(.horizontal,22).padding(.top,12)
                    } else if model.data?.allowed == false {
                        Notice(text:"官方显示当前常规用量受限，额度比例仅供参考。").padding(.horizontal,22).padding(.top,12)
                    }
                }
                content
            }
            .frame(maxWidth:.infinity,maxHeight:.infinity)
            .background(Color(nsColor:.windowBackgroundColor))
            .navigationTitle(model.page.rawValue)
            .toolbar {
                ToolbarItemGroup(placement:.primaryAction) {
                    Link(destination:Monitor.usagePage) { Label("官方用量页",systemImage:"arrow.up.forward.app") }
                        .help("在浏览器中查看官方用量页")
                    RefreshButton(model:model)
                }
            }
        }
        .task(id:queryID) {
            guard let scope else { loading = false; return }
            let kind = model.kind
            if scope != loadedScope || kind != loadedKind { loading = true; selected = nil }
            do {
                let list = try await model.library.cycles(scope,kind:kind)
                guard !Task.isCancelled else { return }
                cycles = list
                loadedKind = kind
                loadedScope = scope
                loadError = false
            } catch { loadError = true }
            loading = false
        }
        .sheet(item:$selected) { cycle in
            if let scope {
                CycleDetail(cycle:cycle,library:model.library,scope:scope)
            }
        }
    }

    @ViewBuilder private var content: some View {
        if model.page == .settings {
            SettingsView(model:model)
        } else if loading || (model.data == nil && model.busy) {
            ProgressView("正在读取记录…").frame(maxWidth:.infinity,maxHeight:.infinity)
        } else if loadError {
            ContentUnavailableView("无法读取记录",systemImage:"externaldrive.badge.exclamationmark",
                                   description:Text("请检查数据目录权限后刷新。"))
        } else if let scope {
            switch model.page {
            case .overview:
                Overview(model:model,current:current,history:history,scope:scope)
            case .history:
                HistoryPage(history:history,kind:model.kind,filter:model.filter) { selected = $0 }
            case .trend:
                TrendPage(model:model,cycles:visible,scope:scope)
            case .settings: EmptyView()
            }
        } else {
            ContentUnavailableView("尚无额度记录",systemImage:"chart.xyaxis.line",
                                   description:Text("首次同步成功后，这里会显示来自官方的用量。"))
        }
    }
}

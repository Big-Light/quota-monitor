import SwiftUI
import QuotaCore
import ServiceManagement

struct SettingsView: View {
    @ObservedObject var model: Monitor
    @Environment(\.controlActiveState) private var active
    private var login: Binding<Bool> {
        Binding(get:{ model.loginStatus == .enabled || model.loginStatus == .requiresApproval },
                set:{ model.setLogin($0) })
    }
    private var notices: Binding<Bool> {
        Binding(get:{ model.prefs.notifications },set:{ model.enableNotices($0) })
    }

    var body: some View {
        Form {
            Section("通用") {
                Picker("采集频率",selection:$model.prefs.interval) {
                    ForEach([60,120,300,600,900],id:\.self) { seconds in
                        Text("每 \(seconds / 60) 分钟").tag(seconds)
                    }
                }
                Picker("菜单栏显示",selection:$model.prefs.usedInMenu) {
                    Text("剩余额度").tag(false)
                    Text("已用额度").tag(true)
                }
                LabeledContent("菜单栏预览") {
                    Button(model.menuTitle) { model.openMenu?() }
                        .monospacedDigit().help("显示额度面板 ⌘0")
                }
                Toggle("登录时自动启动",isOn:login)
                if model.loginStatus == .requiresApproval {
                    Button("前往系统设置允许登录项") { SMAppService.openSystemSettingsLoginItems() }
                }
            }
            Section("系统通知") {
                Toggle("启用通知",isOn:notices)
                if model.noticesDenied {
                    Text("通知权限已关闭。可在「系统设置 → 通知 → Quota Monitor」中开启。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if model.prefs.notifications {
                    threshold("5 小时剩余低于",enabled:$model.prefs.warnShort,value:$model.prefs.shortLimit)
                    threshold("每周剩余低于",enabled:$model.prefs.warnWeek,value:$model.prefs.weekLimit)
                    Toggle("额度耗尽",isOn:$model.prefs.depleted)
                    Toggle("正常重置",isOn:$model.prefs.normalReset)
                    Toggle("可能提前重置",isOn:$model.prefs.earlyReset)
                    HStack {
                        Toggle("持续无法同步",isOn:$model.prefs.offline)
                        Picker("等待时长",selection:$model.prefs.offlineMinutes) {
                            ForEach([15,30,60,120],id:\.self) { value in Text("\(value) 分钟").tag(value) }
                        }.labelsHidden().frame(width:110).disabled(!model.prefs.offline)
                    }
                }
            }
            Section("本地数据") {
                LabeledContent("存储位置") {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([Monitor.file])
                    } label: {
                        Label("~/Library/Application Support/Quota Monitor",systemImage:"folder")
                            .lineLimit(1).truncationMode(.middle)
                    }.buttonStyle(.link).help(Monitor.file.path)
                }
                HStack {
                    Text("导出 CSV")
                    Spacer()
                    if model.exporting { ProgressView().controlSize(.small) }
                    ForEach(ExportKind.allCases,id:\.self) { type in
                        Button(type.label + "…") { model.export(type) }.disabled(model.data == nil || model.exporting)
                    }
                }
                Text("仅导出当前账户的额度记录。CSV 时间为 UTC，界面按系统本地时区显示。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("连接与版本") {
                LabeledContent("Codex App Server") { SyncBadge(model:model) }
                if let problem = model.incident {
                    if let end = problem.recovered {
                        LabeledContent("最近恢复") {
                            Text("\(Display.lastSync(end)) · \(problem.reason.diagnosticName) · \(problem.failures) 次失败 · 历时 \(Display.duration(end - problem.began))")
                                .font(.callout).foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing).fixedSize(horizontal:false,vertical:true)
                        }
                    } else {
                        Notice(text:problem.reason.localizedDescription + " 自 \(Display.lastSync(problem.began)) 起连续失败 \(problem.failures) 次。")
                    }
                }
                LabeledContent("最近同步",value:Display.lastSync(model.data?.at))
                if let time = model.nextSync { LabeledContent(model.issue == nil ? "下次采集" : "下次重试",value:Display.time(time,second:true)) }
                LabeledContent("Quota Monitor",value:"版本 " + ((Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.2"))
                Text("读取 codex 套餐额度，涵盖 Codex、Work 及共享此额度的智能体功能。聊天模式和独立模型限额另计，具体以官方用量页为准。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                Link("查看官方用量页",destination:Monitor.usagePage)
            }
        }
        .formStyle(.grouped)
        .task {
            model.loginStatus = SMAppService.mainApp.status
            await model.checkPermission()
        }
        .onChange(of:active) {
            if active == .key {
                model.loginStatus = SMAppService.mainApp.status
                Task { await model.checkPermission() }
            }
        }
        .alert("Quota Monitor",isPresented:Binding(get:{ model.settingsMessage != nil },set:{ if !$0 { model.settingsMessage = nil } })) {
            Button("好") { model.settingsMessage = nil }
        } message: { Text(model.settingsMessage ?? "") }
    }

    private func threshold(_ label: String, enabled: Binding<Bool>, value: Binding<Int>) -> some View {
        HStack {
            Toggle(label,isOn:enabled)
            Stepper("\(value.wrappedValue)%",value:value,in:1...99)
                .frame(width:86).monospacedDigit().disabled(!enabled.wrappedValue)
        }
    }
}

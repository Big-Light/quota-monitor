import AppKit
import SwiftUI
import Network
import UserNotifications

@main
struct QuotaApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate, UNUserNotificationCenterDelegate {
    private let monitor = Monitor()
    private let popover = NSPopover()
    private let path = NWPathMonitor()
    private var item: NSStatusItem!
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength:NSStatusItem.variableLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(showPopover)
            button.font = .monospacedDigitSystemFont(ofSize:13,weight:.medium)
            button.setAccessibilityLabel("Quota Monitor")
        }
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        monitor.didChangeTitle = { [weak self] in self?.updateTitle() }
        monitor.openPage = { [weak self] page in self?.show(page) }
        monitor.openMenu = { [weak self] in self?.showPopover() }
        monitor.quit = { NSApp.terminate(nil) }
        updateTitle()
        setupMenu()
        UNUserNotificationCenter.current().delegate = self
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector:#selector(wokeUp), name:NSWorkspace.didWakeNotification, object:nil)
        path.pathUpdateHandler = { [weak self] path in
            let offline = path.status != .satisfied
            Task { @MainActor in
                self?.monitor.updateNetwork(offline:offline)
            }
        }
        path.start(queue:DispatchQueue(label:"QuotaMonitor.Network",qos:.utility))
        monitor.start()
    }

    @objc private func wokeUp() { monitor.refresh() }
    private func updateTitle() {
        item.button?.title = monitor.menuTitle
        let mode = monitor.prefs.usedInMenu ? "已用" : "剩余"
        item.button?.toolTip = "\(monitor.plan) · \(mode)额度\n\(monitor.connectionLabel) · 点击查看详情"
        item.button?.setAccessibilityLabel("Quota Monitor \(mode) \(monitor.menuTitle)")
    }

    @objc private func showPopover() {
        if popover.isShown { popover.performClose(nil); return }
        guard let button = item.button else { return }
        let root = MenuPanel(model:monitor).environment(\.locale,Locale(identifier:"zh-Hans"))
        // AppKit anchors the initial frame. A zero-sized host can expand above the menu bar.
        let host = NSHostingController(rootView:root)
        let size = host.view.fittingSize
        host.view.setFrameSize(size)
        popover.contentViewController = host
        popover.contentSize = size
        let bottom: NSRectEdge = button.isFlipped ? .maxY : .minY
        popover.show(relativeTo:button.bounds, of:button, preferredEdge:bottom)
        NSApp.activate(ignoringOtherApps:true)
        popover.contentViewController?.view.window?.makeKey()
    }

    func popoverDidClose(_ notification: Notification) {
        // Release the countdown timeline and hosting hierarchy while hidden.
        popover.contentViewController = nil
    }

    private func setupMenu() {
        let bar = NSMenu()
        let application = NSMenuItem()
        let menu = NSMenu(title:"Quota Monitor")
        menu.addItem(withTitle:"显示额度面板",action:#selector(showPopover),keyEquivalent:"0").target = self
        menu.addItem(withTitle:"统计窗口",action:#selector(showOverview),keyEquivalent:"1").target = self
        menu.addItem(withTitle:"设置…",action:#selector(showSettings),keyEquivalent:",").target = self
        menu.addItem(withTitle:"刷新",action:#selector(refresh),keyEquivalent:"r").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle:"关闭窗口",action:#selector(NSWindow.performClose(_:)),keyEquivalent:"w")
        menu.addItem(withTitle:"退出 Quota Monitor",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
        application.submenu = menu
        bar.addItem(application)
        let edit = NSMenuItem()
        let editing = NSMenu(title:"编辑")
        editing.addItem(withTitle:"剪切",action:#selector(NSText.cut(_:)),keyEquivalent:"x")
        editing.addItem(withTitle:"复制",action:#selector(NSText.copy(_:)),keyEquivalent:"c")
        editing.addItem(withTitle:"粘贴",action:#selector(NSText.paste(_:)),keyEquivalent:"v")
        editing.addItem(withTitle:"全选",action:#selector(NSText.selectAll(_:)),keyEquivalent:"a")
        edit.submenu = editing
        bar.addItem(edit)
        NSApp.mainMenu = bar
    }

    @objc private func refresh() { monitor.refresh() }
    @objc private func showOverview() { show(.overview) }
    @objc private func showSettings() { show(.settings) }

    private func show(_ page: Page) {
        popover.performClose(nil)
        monitor.page = page
        if window == nil {
            let view = StatisticsWindow(model:monitor).environment(\.locale,Locale(identifier:"zh-Hans"))
            let host = NSHostingController(rootView:view)
            let win = NSWindow(contentViewController:host)
            win.styleMask = [.titled,.closable,.miniaturizable,.resizable,.fullSizeContentView]
            win.title = "Quota Monitor"
            win.toolbarStyle = .unified
            win.titlebarAppearsTransparent = true
            win.setContentSize(NSSize(width:960,height:690))
            win.contentMinSize = NSSize(width:820,height:570)
            win.center()
            win.setFrameAutosaveName("Statistics")
            win.isReleasedWhenClosed = false
            win.delegate = self
            window = win
        }
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps:true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) { window = nil }

    func applicationShouldHandleReopen(_ sender:NSApplication, hasVisibleWindows flag:Bool) -> Bool {
        show(monitor.page)
        return true
    }
    func applicationWillTerminate(_ notification:Notification) {
        path.cancel()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    nonisolated func userNotificationCenter(_ center:UNUserNotificationCenter,
                                            willPresent notification:UNNotification) async -> UNNotificationPresentationOptions {
        [.banner,.list]
    }
    nonisolated func userNotificationCenter(_ center:UNUserNotificationCenter,
                                            didReceive response:UNNotificationResponse) async {
        await show(.overview)
    }
}

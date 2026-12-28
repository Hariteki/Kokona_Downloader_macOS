import AppKit
import SwiftUI

/// 记忆窗口位置（只恢复位置）；不在任何屏幕可见范围内时居中。
enum WindowFrameStore {
    static let mainKey = "Kokona.mainWindow.frame"
    static let settingsKey = "Kokona.settingsWindow.frame"

    static func save(_ window: NSWindow, key: String) {
        UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: key)
    }

    static func restore(_ window: NSWindow, key: String) {
        guard let raw = UserDefaults.standard.string(forKey: key) else {
            window.center()
            return
        }
        let saved = NSRectFromString(raw)
        guard saved.width > 0, saved.height > 0 else {
            window.center()
            return
        }
        let candidate = NSRect(origin: saved.origin, size: window.frame.size)
        let visibleEnough = NSScreen.screens.contains { screen in
            let inter = screen.visibleFrame.intersection(candidate)
            return inter.width >= 120 && inter.height >= 60
        }
        guard visibleEnough else {
            window.center()
            return
        }
        window.setFrameOrigin(candidate.origin)
        // 窗口首次显示前标题栏高度未稳定，下一轮事件循环按保存时的左上角重新对齐
        let savedX = saved.origin.x
        let savedTop = saved.maxY
        DispatchQueue.main.async {
            let height = window.frame.height
            window.setFrameOrigin(NSPoint(x: savedX, y: savedTop - height))
        }
    }
}

/// 独立设置窗口（避开 SwiftUI Settings 场景的版本差异）。
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private weak var state: AppState?
    private var window: NSWindow?
    private var isSettingUpWindow = false

    init(state: AppState) {
        self.state = state
        super.init()
    }

    func show() {
        guard let state else { return }
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: SettingsLayout.width, height: SettingsLayout.height),
                             styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "设置"
            w.isReleasedWhenClosed = false
            w.isOpaque = false
            w.backgroundColor = .clear
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.delegate = self
            isSettingUpWindow = true
            window = w
            w.contentViewController = NSHostingController(
                rootView: SettingsView(onClose: { [weak self] in self?.close() }).environmentObject(state))
            w.setContentSize(NSSize(width: SettingsLayout.width, height: SettingsLayout.height))
            WindowFrameStore.restore(w, key: WindowFrameStore.settingsKey)
            isSettingUpWindow = false
        } else {
            // 每次打开重建内容视图以重置草稿，保持窗口位置不变
            let origin = window?.frame.origin
            window?.contentViewController = NSHostingController(
                rootView: SettingsView(onClose: { [weak self] in self?.close() }).environmentObject(state))
            window?.setContentSize(NSSize(width: SettingsLayout.width, height: SettingsLayout.height))
            if let origin { window?.setFrameOrigin(origin) }
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func close() {
        window?.close()
    }

    // MARK: - NSWindowDelegate

    func windowDidMove(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, w === window, !isSettingUpWindow else { return }
        WindowFrameStore.save(w, key: WindowFrameStore.settingsKey)
    }

    func windowWillClose(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, w === window else { return }
        WindowFrameStore.save(w, key: WindowFrameStore.settingsKey)
    }
}

/// 一次性等待闸门：超时与异步关闭竞争时保证 continuation 只恢复一次。
private final class TerminationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Bool?
    private var continuation: CheckedContinuation<Bool, Never>?

    func wait() async -> Bool {
        await withCheckedContinuation { cont in
            lock.lock()
            if let result {
                lock.unlock()
                cont.resume(returning: result)
                return
            }
            continuation = cont
            lock.unlock()
        }
    }

    func finish(_ finishedInTime: Bool) {
        lock.lock()
        guard result == nil else {
            lock.unlock()
            return
        }
        result = finishedInTime
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: finishedInTime)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    weak var state: AppState?
    private let openURLRelay = OpenURLRelay()
    private var mainWindow: NSWindow?
    private var settingsController: SettingsWindowController?
    private var isTerminating = false
    private var terminateReplySent = false
    private var attachAttempts = 0
    private var isSettingUpMainWindow = false
    /// 退出时等待异步关闭的总超时（秒）。
    private static let shutdownTimeoutSeconds: TimeInterval = 7

    @MainActor
    func configure(with state: AppState) {
        self.state = state
        openURLRelay.attach { [weak state] url in
            state?.handleOpenURL(url)
        }
        self.settingsController = SettingsWindowController(state: state)
        state.showMainWindowHandler = { [weak self] in self?.showMainWindow() }
        state.openSettingsHandler = { [weak self] in self?.showSettings() }
        state.host.api.onPairConfirmRequested = { [weak self] installId in
            await MainActor.run {
                self?.confirmExtensionPairing(installId: installId) ?? false
            }
        }
    }

    @MainActor
    private func confirmExtensionPairing(installId: String) -> Bool {
        showMainWindow()
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "允许浏览器扩展连接？"
        alert.informativeText = "浏览器扩展正在请求与海兔下载器配对。\n只有在你刚刚安装扩展或重新发起配对时才应允许。\n\n配对标识：\(String(installId.prefix(12)))…"
        // 默认按钮给「拒绝」，回车不会误批准；Esc 等同拒绝
        alert.addButton(withTitle: "拒绝")
        alert.addButton(withTitle: "允许")
        alert.buttons.first?.keyEquivalent = "\u{1b}"
        return alert.runModal() == .alertSecondButtonReturn
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        if let bundleId = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if let other = others.first {
                other.activate(options: [.activateAllWindows])
                NSApp.terminate(nil)
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        attachMainWindow()
    }

    private func attachMainWindow() {
        guard mainWindow == nil else { return }
        if let w = NSApp.windows.first(where: {
            !($0 is NSPanel) && $0.canBecomeMain && $0.title != "设置" && $0.styleMask.contains(.titled)
        }) {
            mainWindow = w
            isSettingUpMainWindow = true
            defer { isSettingUpMainWindow = false }
            w.delegate = self
            w.isReleasedWhenClosed = false
            w.title = "海兔下载器"
            w.styleMask.remove(.resizable)
            w.contentMinSize = NSSize(width: AppWindowMetrics.width, height: AppWindowMetrics.height)
            w.contentMaxSize = NSSize(width: AppWindowMetrics.width, height: AppWindowMetrics.height)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.setContentSize(NSSize(width: AppWindowMetrics.width, height: AppWindowMetrics.height))
            w.standardWindowButton(.zoomButton)?.isEnabled = false
            WindowFrameStore.restore(w, key: WindowFrameStore.mainKey)
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else if attachAttempts < 30 {
            attachAttempts += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.attachMainWindow()
            }
        }
    }

    @MainActor
    func showMainWindow() {
        if mainWindow == nil { attachMainWindow() }
        if mainWindow?.isMiniaturized == true { mainWindow?.deminiaturize(nil) }
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @MainActor
    func showSettings() {
        if settingsController == nil, let state {
            settingsController = SettingsWindowController(state: state)
        }
        settingsController?.show()
    }

    // MARK: - NSWindowDelegate

    func windowDidMove(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, w === mainWindow, !isSettingUpMainWindow else { return }
        WindowFrameStore.save(w, key: WindowFrameStore.mainKey)
    }

    func windowWillClose(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, w === mainWindow else { return }
        WindowFrameStore.save(w, key: WindowFrameStore.mainKey)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === mainWindow else { return true }
        if !isTerminating, state?.host.settings.currentSettings.minimizeToTrayOnClose == true {
            sender.orderOut(nil)
            return false
        }
        return true
    }

    // MARK: - NSApplicationDelegate

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        let minimize = state?.host.settings.currentSettings.minimizeToTrayOnClose ?? true
        return !minimize
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let relay = openURLRelay
        Task { @MainActor in
            for url in urls {
                relay.receive(url)
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isTerminating {
            // 已回复过终止则直接放行；仍在等待关闭时继续等那唯一一次 reply
            return terminateReplySent ? .terminateNow : .terminateLater
        }
        guard let state else { return .terminateNow }
        isTerminating = true
        let host = state.host
        let timeout = AppDelegate.shutdownTimeoutSeconds
        Task { @MainActor [weak self] in
            let finishedInTime = await AppDelegate.awaitShutdownOrTimeout(seconds: timeout) {
                await state.shutdown()
            }
            if !finishedInTime {
                // 超时：同步强停引擎并落盘，避免退出挂起与残留子进程
                host.fastShutdown()
            }
            self?.replyTerminateOnce()
        }
        return .terminateLater
    }

    @MainActor
    private func replyTerminateOnce() {
        guard !terminateReplySent else { return }
        terminateReplySent = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    @MainActor
    private static func awaitShutdownOrTimeout(seconds: TimeInterval,
                                               operation: @escaping @MainActor () async -> Void) async -> Bool {
        let gate = TerminationGate()
        Task { @MainActor in
            await operation()
            gate.finish(true)
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) {
            gate.finish(false)
        }
        return await gate.wait()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let mainWindow {
            WindowFrameStore.save(mainWindow, key: WindowFrameStore.mainKey)
        }
        if let state {
            state.host.fastShutdown()
        }
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }
}

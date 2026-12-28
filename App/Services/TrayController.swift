import AppKit

/// 菜单栏托盘：菜单 + 图标外圈总进度。
@MainActor
final class TrayController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private weak var state: AppState?
    private var lastProgress: Double = -1
    private var activeCount = 0
    private var pausedCount = 0

    private let pauseAllItem = NSMenuItem(title: "全部暂停", action: nil, keyEquivalent: "")
    private let resumeAllItem = NSMenuItem(title: "全部继续", action: nil, keyEquivalent: "")

    init(state: AppState) {
        self.state = state
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        if let button = statusItem.button {
            button.image = TrayController.makeIcon(progress: 0)
            button.image?.isTemplate = true
            button.toolTip = "海兔下载器"
        }

        let menu = NSMenu()
        menu.delegate = self

        let showItem = NSMenuItem(title: "显示主界面", action: #selector(onShowMain), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)

        let newItem = NSMenuItem(title: "新建下载…", action: #selector(onNewDownload), keyEquivalent: "n")
        newItem.target = self
        menu.addItem(newItem)

        menu.addItem(.separator())

        pauseAllItem.target = self
        pauseAllItem.action = #selector(onPauseAll)
        menu.addItem(pauseAllItem)

        resumeAllItem.target = self
        resumeAllItem.action = #selector(onResumeAll)
        menu.addItem(resumeAllItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "设置…", action: #selector(onSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出海兔下载器", action: #selector(onQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    func update(tasks: [TaskItem], running: Bool) {
        let relevant = tasks.filter {
            $0.state == .active || $0.state == .waiting || $0.state == .paused || $0.state == .seeding
        }
        let total = relevant.reduce(Int64(0)) { $0 + max(0, $1.totalLength) }
        let completed = relevant.reduce(Int64(0)) { $0 + max(0, $1.displayCompletedLength) }
        let progress = total > 0 ? Double(completed) / Double(total) : 0
        activeCount = tasks.filter { $0.state == .active || $0.state == .waiting || $0.state == .seeding }.count
        pausedCount = tasks.filter { $0.state == .paused }.count
        pauseAllItem.title = activeCount > 0 ? "全部暂停（\(activeCount)）" : "全部暂停"
        resumeAllItem.title = pausedCount > 0 ? "全部继续（\(pausedCount)）" : "全部继续"
        pauseAllItem.isEnabled = activeCount > 0
        resumeAllItem.isEnabled = pausedCount > 0

        let rounded = (progress * 1000).rounded() / 1000
        if abs(rounded - lastProgress) > 0.004 || statusItem.button?.image == nil {
            lastProgress = rounded
            statusItem.button?.image = TrayController.makeIcon(progress: rounded)
            statusItem.button?.image?.isTemplate = true
        }
        if !running {
            statusItem.button?.toolTip = "海兔下载器 · 引擎未启动"
        } else if activeCount == 0 {
            statusItem.button?.toolTip = "海兔下载器 · 无进行中任务"
        } else {
            statusItem.button?.toolTip = "海兔下载器 · 总进度 \(Format.percent(progress))"
        }
    }

    /// 18x18 模板图标：进度环 + 向下箭头。
    private static func makeIcon(progress: Double) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size)
        image.lockFocus()
        defer { image.unlockFocus() }

        let center = NSPoint(x: 9, y: 9)
        let radius: CGFloat = 6.6
        let track = NSBezierPath()
        track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        track.lineWidth = 1.8
        NSColor.black.withAlphaComponent(0.28).setStroke()
        track.stroke()

        if progress > 0.001 {
            let arc = NSBezierPath()
            let startAngle: CGFloat = 90
            let endAngle: CGFloat = 90 - 360 * CGFloat(min(1, max(0, progress)))
            arc.appendArc(withCenter: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: true)
            arc.lineWidth = 2.0
            arc.lineCapStyle = .round
            NSColor.black.setStroke()
            arc.stroke()
        }

        let arrow = NSBezierPath()
        arrow.move(to: NSPoint(x: 9, y: 11.6))
        arrow.line(to: NSPoint(x: 9, y: 5.5))
        arrow.move(to: NSPoint(x: 6.3, y: 8.2))
        arrow.line(to: NSPoint(x: 9, y: 5.4))
        arrow.line(to: NSPoint(x: 11.7, y: 8.2))
        arrow.lineWidth = 1.6
        arrow.lineCapStyle = .round
        arrow.lineJoinStyle = .round
        NSColor.black.setStroke()
        arrow.stroke()

        return image
    }

    @objc private func onShowMain() {
        state?.showMainWindow()
    }

    @objc private func onNewDownload() {
        state?.showMainWindow()
        state?.showNewDownload = true
    }

    @objc private func onPauseAll() {
        Task { await state?.pauseAll() }
    }

    @objc private func onResumeAll() {
        Task { await state?.resumeAll() }
    }

    @objc private func onSettings() {
        state?.openSettings()
    }

    @objc private func onQuit() {
        NSApp.terminate(nil)
    }

    nonisolated func menuWillOpen(_ menu: NSMenu) {
        Task { @MainActor in
            state?.refreshMenuState()
        }
    }
}

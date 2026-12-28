import AppKit
import SwiftUI
import KokonaCore

/// 进度浮窗数据源。
@MainActor
final class FloatingProgressModel: ObservableObject {
    @Published var tasks: [TaskItem] = []
}

/// 始终置顶的进度浮窗：最多显示 3 个活动任务，无活动任务时自动隐藏。
@MainActor
final class FloatingProgressController {
    private weak var state: AppState?
    private let model = FloatingProgressModel()
    private var panel: NSPanel?
    private var didSetInitialPosition = false
    /// 用户手动关闭后，这一批下载任务期间不再自动弹出。
    private var isDismissed = false
    private var dismissedTaskIDs: Set<String> = []

    init(state: AppState) {
        self.state = state
    }

    func update(tasks: [TaskItem]) {
        let active = tasks.filter { $0.state == .active || $0.state == .waiting || $0.state == .seeding || $0.state == .paused }
        let downloading = active.filter { $0.state == .active || $0.state == .waiting || $0.state == .seeding }
        guard !downloading.isEmpty else {
            isDismissed = false
            dismissedTaskIDs.removeAll()
            panel?.orderOut(nil)
            return
        }
        if isDismissed {
            let currentIDs = Set(downloading.map(\.gid))
            if currentIDs.isSubset(of: dismissedTaskIDs) { return }
            isDismissed = false
            dismissedTaskIDs.removeAll()
        }
        // 正在下载的排前面，暂停的排后面，避免浮窗只看到暂停任务
        let order: [TaskState: Int] = [.active: 0, .waiting: 1, .seeding: 2, .paused: 3]
        model.tasks = active.sorted {
            let l = order[$0.state] ?? 4, r = order[$1.state] ?? 4
            return l == r ? $0.taskNumber < $1.taskNumber : l < r
        }
        ensurePanel()
        applyAppearance()
        layoutPanel(taskCount: active.count)
        panel?.orderFrontRegardless()
    }

    private func dismiss() {
        isDismissed = true
        dismissedTaskIDs = Set(model.tasks
            .filter { $0.state == .active || $0.state == .waiting || $0.state == .seeding }
            .map(\.gid))
        panel?.orderOut(nil)
    }

    /// NSPanel 不继承主窗口的配色方案，需按应用外观设置同步。
    private func applyAppearance() {
        guard let panel else { return }
        switch state?.settings.theme ?? .system {
        case .system: panel.appearance = nil
        case .light: panel.appearance = NSAppearance(named: .aqua)
        case .dark: panel.appearance = NSAppearance(named: .darkAqua)
        }
    }

    private func ensurePanel() {
        guard panel == nil else { return }
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.hidesOnDeactivate = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        // 拖动交给标题区拖拽视图，避免背景拖动吞掉按钮点击
        p.isMovableByWindowBackground = false
        p.becomesKeyOnlyIfNeeded = true
        let hosting = NSHostingView(rootView: ProgressPanelView(
            model: model,
            onShowMain: { [weak self] in
                self?.state?.showMainWindow()
            },
            onClose: { [weak self] in
                self?.dismiss()
            }
        ))
        hosting.wantsLayer = true
        p.contentView = hosting
        panel = p
    }

    private func layoutPanel(taskCount: Int) {
        guard let panel else { return }
        let width: CGFloat = 320
        let visible = min(3, taskCount)
        let height: CGFloat = 44 + CGFloat(visible) * 56 + (taskCount > 3 ? 21 : 0)
        let oldFrame = panel.frame
        if !didSetInitialPosition {
            didSetInitialPosition = true
            let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
            let x = screen.maxX - width - 18
            let y = screen.maxY - height - 18
            panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
        } else {
            let x = oldFrame.maxX - width
            let y = oldFrame.maxY - height
            panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
        }
    }
}

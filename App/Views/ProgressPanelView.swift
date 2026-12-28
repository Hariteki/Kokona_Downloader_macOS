import AppKit
import SwiftUI

/// 标题区拖拽热区：只处理拖动，不拦截按钮点击。
private struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
        override var acceptsFirstResponder: Bool { false }
    }

    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ nsView: DragView, context: Context) {}
}

/// 进度浮窗内容：最多 3 个任务，其余折叠提示；前景只用黑白，不用主题色。
struct ProgressPanelView: View {
    @ObservedObject var model: FloatingProgressModel
    let onShowMain: () -> Void
    let onClose: () -> Void
    @Environment(\.colorScheme) private var scheme

    private var ink: Color { scheme == .dark ? .white : .black }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(ink)
                    Text("下载任务 \(model.tasks.count) 个")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(ink)
                }
                .overlay(WindowDragArea())
                Spacer()
                Button {
                    onShowMain()
                } label: {
                    Text("主界面")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(ink)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(ink.opacity(0.12)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("打开主窗口")
                .accessibilityLabel("打开主窗口")
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(ink.opacity(0.85))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(ink.opacity(0.08)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("关闭悬浮窗")
                .accessibilityLabel("关闭悬浮窗")
            }

            ForEach(Array(model.tasks.prefix(3))) { task in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(task.name.isEmpty ? task.gid : task.name)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text(Format.percent(task.displayProgress))
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(ink)
                    }
                    ProgressBar(progress: task.displayProgress, tint: ink, height: 4)
                    HStack(spacing: 6) {
                        if task.isVerifying {
                            Text("校验中")
                        } else if task.state == .paused {
                            Text("已暂停")
                        } else if task.state == .seeding {
                            Text("做种中 · ↑ \(Format.speed(task.uploadSpeed))")
                        } else if task.state == .waiting {
                            Text("等待中")
                        } else {
                            Text("↓ \(Format.speed(task.downloadSpeed))")
                            if task.downloadSpeed > 0 {
                                Text("· 剩余 \(Format.eta(task.eta))")
                            }
                        }
                        Spacer()
                        Text("\(Format.bytes(task.displayCompletedLength)) / \(Format.bytes(task.totalLength))")
                    }
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                }
                .padding(.horizontal, 1)
                .padding(.vertical, 2)
            }

            if model.tasks.count > 3 {
                Text("还有 \(model.tasks.count - 3) 个任务…")
                    .font(.system(size: 10.5))
                    .foregroundStyle(ink.opacity(0.85))
            }
        }
        .padding(12)
        .foregroundStyle(ink)
        .glassRounded(radius: 22)
    }
}

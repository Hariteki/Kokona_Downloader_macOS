import SwiftUI
import KokonaCore

struct ProgressBar: View {
    var progress: Double
    var tint: Color
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(scheme == .dark ? 0.18 : 0.14))
                let p = max(0, min(1, progress))
                Capsule()
                    .fill(
                        LinearGradient(colors: [tint.opacity(0.85), tint],
                                       startPoint: .leading, endPoint: .trailing)
                    )
                    .frame(width: p <= 0 ? 0 : max(4, geo.size.width * p))
                    .shadow(color: tint.opacity(0.35), radius: 3, x: 0, y: 1)
            }
        }
        .frame(height: 6)
    }
}

struct TaskRowView: View {
    let task: TaskItem
    let isSelected: Bool
    @EnvironmentObject private var state: AppState
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    private var accent: Color { AppThemes.accentColor(id: state.settings.themeColorId, scheme: scheme) }

    /// 元信息次级文字：浅色模式统一用黑色，保证可读性。
    private var metaColor: Color {
        scheme == .dark ? Color.primary.opacity(0.84) : Color.black
    }

    private var stateColor: Color {
        switch task.state {
        case .active: return accent
        case .waiting, .paused: return AppSemanticColors.warning(scheme)
        case .completed: return AppSemanticColors.success(scheme)
        case .failed: return AppSemanticColors.danger(scheme)
        case .seeding: return AppSemanticColors.info(scheme)
        case .removed: return AppSemanticColors.muted(scheme)
        }
    }

    /// 浅色模式状态图标的半透明深色底。
    private var stateFill: Color {
        switch task.state {
        case .active: return accent.opacity(0.6738449260752689)
        case .waiting, .paused: return Color(hex: "FF8200").opacity(0.7625268817204301)
        case .completed: return Color(hex: "00D975")
        case .failed: return Color(hex: "FF2024").opacity(0.78)
        case .seeding: return Color(hex: "00AFFF").opacity(0.78)
        case .removed: return Color(hex: "37404C").opacity(0.78)
        }
    }

    private var stateOnFill: Color {
        switch task.state {
        case .active: return .white
        case .waiting, .paused: return Color(hex: "FFE9CE")
        case .completed: return Color(hex: "D6FBE6")
        case .failed: return Color(hex: "FFE8E8")
        case .seeding: return Color(hex: "E4EEFF")
        case .removed: return Color(hex: "EEF1F6")
        }
    }

    private var progressTint: Color {
        if task.state == .active { return accent }
        return scheme == .dark ? Color.white.opacity(0.30) : Color.primary.opacity(0.28)
    }

    private var stateGlyph: String {
        if isVerifyingActive { return "checkmark.shield.fill" }
        switch task.state {
        case .active: return "arrow.down"
        case .waiting: return "clock"
        case .paused: return "pause.fill"
        case .completed: return "checkmark"
        case .failed: return "exclamationmark"
        case .seeding: return "arrow.up"
        case .removed: return "minus"
        }
    }

    @ViewBuilder
    private var stateIconView: some View {
        if scheme == .dark {
            Image(systemName: stateIcon)
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(stateColor)
                .symbolRenderingMode(.hierarchical)
                .frame(width: 30)
        } else {
            ZStack {
                Circle()
                    .fill(stateFill)
                    .frame(width: 28, height: 28)
                Image(systemName: stateGlyph)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(stateOnFill)
            }
            .frame(width: 30)
        }
    }

    private var isVerifyingActive: Bool {
        task.isVerifying && task.state == .active
    }

    private var stateIcon: String {
        if isVerifyingActive { return "checkmark.shield.fill" }
        switch task.state {
        case .active: return "arrow.down.circle.fill"
        case .waiting: return "clock.fill"
        case .paused: return "pause.circle.fill"
        case .completed: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.circle.fill"
        case .seeding: return "arrow.up.circle.fill"
        case .removed: return "minus.circle.fill"
        }
    }

    private var isPausable: Bool {
        task.state == .active || task.state == .waiting || task.state == .seeding
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            stateIconView

            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .center, spacing: 8) {
                    Text(task.name.isEmpty ? (task.urls.first ?? task.gid) : task.name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(scheme == .dark ? Color.primary : Color.black)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text(Format.percent(task.displayProgress))
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(scheme == .dark ? Color.primary : Color.black)
                }

                ProgressBar(progress: task.displayProgress, tint: progressTint)

                // 固定宽度槽位：数字变化时后续内容不左右跳动
                HStack(spacing: task.isBt ? 6 : 8) {
                    if isVerifyingActive {
                        HStack(spacing: 4) {
                            Text("正在校验已有文件")
                            Text(Format.bytes(task.displayCompletedLength))
                                .frame(width: 58, alignment: .trailing)
                            Text("/")
                            Text(Format.bytes(task.totalLength))
                                .frame(width: 58, alignment: .leading)
                        }
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(metaColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(width: 224, alignment: .leading)
                    } else {
                        HStack(spacing: 2) {
                            Text(Format.bytes(task.completedLength))
                                .frame(width: task.isBt ? 50 : 58, alignment: .trailing)
                            Text("/")
                            Text(Format.bytes(task.totalLength))
                                .frame(width: task.isBt ? 50 : 58, alignment: .leading)
                        }
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(metaColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    }
                    if task.state == .active && !isVerifyingActive {
                        if task.downloadSpeed > 0 {
                            Text("↓ \(Format.speed(task.downloadSpeed))")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(accent)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .frame(width: task.isBt ? 64 : 84, alignment: .leading)
                        }
                        if task.uploadSpeed > 0 {
                            Text("↑ \(Format.speed(task.uploadSpeed))")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(metaColor)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .frame(width: task.isBt ? 64 : 84, alignment: .leading)
                        }
                        if task.downloadSpeed > 0 {
                            Text("剩余 \(Format.eta(task.eta))")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(metaColor)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .frame(width: task.isBt ? 72 : 84, alignment: .leading)
                        }
                    }
                    if (task.state == .active || task.state == .waiting || task.state == .seeding) && !isVerifyingActive {
                        if task.isBt {
                            Text("种子 \(task.numSeeders) · 节点 \(task.connections)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(metaColor)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                                .frame(width: 58, alignment: .leading)
                        } else {
                            let conns = task.connections > 0 ? task.connections : task.split
                            if conns > 0 {
                                Text("\(conns) 连接")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(metaColor)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                    .frame(width: 48, alignment: .leading)
                            }
                        }
                    }
                    if task.state == .waiting {
                        Text("排队等待空闲槽位")
                            .font(.system(size: 11))
                            .foregroundStyle(stateColor)
                    }
                    if task.state == .paused {
                        Text("断点已保留")
                            .font(.system(size: 11))
                            .foregroundStyle(metaColor)
                    }
                    if task.state == .failed, let msg = task.errorMessage, !msg.isEmpty {
                        Text(msg)
                            .font(.system(size: 11))
                            .foregroundStyle(AppSemanticColors.danger(scheme))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                // 元信息保持单行：超长时轻微缩放，不换行也不裁切
                .lineLimit(1)
                .minimumScaleFactor(0.82)
            }

            HStack(spacing: 6) {
                if isPausable {
                    Button {
                        Task { await state.pause(task) }
                    } label: {
                        Image(systemName: "pause.fill")
                    }
                    .glassIconButtonStyle(size: 29)
                    .help("暂停")
                } else if task.state == .paused {
                    Button {
                        Task { await state.resume(task) }
                    } label: {
                        Image(systemName: "play.fill")
                    }
                    .glassIconButtonStyle(size: 29)
                    .help("继续")
                }
                Button {
                    state.revealInFinder(task)
                } label: {
                    Image(systemName: "folder")
                }
                .glassIconButtonStyle(size: 29)
                .help("在 Finder 中显示")
                Button {
                    Task { await state.remove(task) }
                } label: {
                    Image(systemName: "trash")
                }
                .glassIconButtonStyle(tint: scheme == .dark ? AppSemanticColors.danger(scheme) : Color(hex: "FF2628"),
                                      size: 29)
                .help("删除任务")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .cardStyle(radius: 14, emphasized: isSelected, accent: accent, showShadow: false)
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white.opacity(hovering && scheme == .dark ? 0.05 : 0))
                .allowsHitTesting(false)
        )
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.16), value: isSelected)
        .animation(.easeOut(duration: 0.16), value: hovering)
    }
}

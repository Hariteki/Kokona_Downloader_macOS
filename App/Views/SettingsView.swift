import SwiftUI
import AppKit
import KokonaCore

enum SettingsLayout {
    static let width: CGFloat = 560
    static let height: CGFloat = 400
}

private enum SettingsCategory: String, CaseIterable, Identifiable {
    case general, download, bitTorrent, extensionBridge

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "通用"
        case .download: return "下载"
        case .bitTorrent: return "BitTorrent"
        case .extensionBridge: return "扩展"
        }
    }

    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .download: return "arrow.down.circle"
        case .bitTorrent: return "arrow.triangle.2.circlepath"
        case .extensionBridge: return "puzzlepiece.extension"
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.colorScheme) private var scheme
    let onClose: () -> Void

    @State private var draft = AppSettings()
    @State private var limitText = ""
    @State private var seedRatioText = "1.0"
    @State private var seedTimeText = "0"
    @State private var btPortText = "51413"
    @State private var errorText = ""
    @State private var loaded = false
    @State private var category: SettingsCategory = .general
    @State private var pairedExtensionCount = 0
    @State private var showUnpairConfirm = false
    @State private var loadedIntercept = true

    private var accent: Color { AppThemes.accentColor(id: draft.themeColorId, scheme: scheme) }
    private var accentFill: Color { AppThemes.accentFillColor(id: draft.themeColorId, scheme: scheme) }
    private var accentBase: Color { AppThemes.accentBaseColor(id: draft.themeColorId) }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider().overlay(Color.primary.opacity(0.10))
            contentArea
        }
        .frame(width: SettingsLayout.width, height: SettingsLayout.height)
        .background(AppBackdrop(accent: accentBase))
        .tint(accentFill)
        .preferredColorScheme(draft.theme == .system ? nil : (draft.theme == .dark ? .dark : .light))
        .onAppear(perform: load)
        .onChange(of: category) { _ in errorText = "" }
        .confirmationDialog("解除全部扩展配对？", isPresented: $showUnpairConfirm, titleVisibility: .visible) {
            Button("全部解除", role: .destructive) {
                state.host.pairing.revokeAll()
                pairedExtensionCount = state.host.pairing.count
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("所有已配对的浏览器扩展都需要重新配对才能继续使用。")
        }
    }

    /// 内容滚动区 + 底部操作栏：macOS 26+ 用系统安全区栏与柔和滚动边缘模糊。
    @ViewBuilder
    private var contentArea: some View {
        if #available(macOS 26.0, *) {
            ScrollView {
                scrollContent
            }
            .id(category)
            .scrollEdgeEffectStyle(.soft, for: .bottom)
            .scrollEdgeEffectStyle(.soft, for: .top)
            .safeAreaBar(edge: .bottom) {
                footer
            }
        } else {
            VStack(spacing: 0) {
                ScrollView {
                    scrollContent
                }
                .id(category)
                footer
            }
        }
    }

    @ViewBuilder
    private var scrollContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch category {
            case .general: generalPage
            case .download: downloadPage
            case .bitTorrent: bitTorrentPage
            case .extensionBridge: extensionPage
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 36)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 左侧分类导航

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(SettingsCategory.allCases.enumerated()), id: \.element.id) { index, item in
                let selected = category == item
                Button {
                    category = item
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: item.icon)
                            .font(.system(size: 12.5, weight: .medium))
                            .frame(width: 18)
                        Text(item.title)
                            .font(.system(size: 13, weight: selected ? .semibold : .regular))
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(selected ? Color.primary : Color.primary.opacity(scheme == .dark ? 0.82 : 0.68))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(selected ? accent.opacity(scheme == .dark ? 0.32 : 0.16) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                .help("\(item.title)（⌘\(index + 1)）")
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.top, 36)
        .frame(width: 140)
    }

    // MARK: - 通用

    private var generalPage: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("主题与外观")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(AppTextColors.secondary(scheme))
                    .padding(.leading, 2)
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 0) {
                        ForEach(AppThemes.builtIn) { def in
                            themeSwatch(def)
                        }
                    }
                    cardDivider
                    settingRow("外观") {
                        AppearanceSegmentedControl(selection: $draft.theme, accent: accentFill,
                                                  onAccent: AppThemes.onAccentColor(id: draft.themeColorId, scheme: scheme))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            sectionCard("行为") {
                toggleRow("下载完成通知", isOn: $draft.notificationsEnabled)
                cardDivider
                toggleRow("关闭时最小化到托盘", isOn: $draft.minimizeToTrayOnClose)
                cardDivider
                toggleRow("开机自动启动", isOn: $draft.launchAtStartup)
            }
        }
    }

    private func themeSwatch(_ def: AppThemeDefinition) -> some View {
        let selected = draft.themeColorId == def.id
        return Button {
            draft.themeColorId = def.id
        } label: {
            ZStack {
                Circle()
                    .fill(AppThemes.swatchColor(def))
                    .frame(width: 24, height: 24)
                if selected {
                    Circle()
                        .strokeBorder(AppThemes.swatchColor(def), lineWidth: 2)
                        .frame(width: 31, height: 31)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(def.name)
        .accessibilityLabel(def.name)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    // MARK: - 下载

    private var downloadPage: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionCard("保存位置") {
                settingRow("下载目录") {
                    TextField("例如 /Users/you/Downloads", text: $draft.defaultDownloadDir)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .frame(minWidth: 176, maxWidth: .infinity)
                        .help(draft.defaultDownloadDir)
                        .accessibilityLabel("下载目录")
                    Button("浏览…") { chooseDirectory() }
                        .secondaryActionStyle(color: accentFill)
                }
            }
            sectionCard("连接与速度") {
                settingRow("最大同时下载任务数") {
                    Stepper(value: $draft.maxConcurrentDownloads, in: 1...32) {
                        Text("\(draft.maxConcurrentDownloads) 个")
                            .font(.system(size: 12, design: .monospaced))
                            .frame(minWidth: 36, alignment: .trailing)
                    }
                    .fixedSize()
                }
                cardDivider
                settingRow("单任务默认线程数") {
                    Stepper(value: $draft.defaultConnections, in: 1...64) {
                        Text("\(draft.defaultConnections) 连接")
                            .font(.system(size: 12, design: .monospaced))
                            .frame(minWidth: 48, alignment: .trailing)
                    }
                    .fixedSize()
                }
                cardDivider
                settingRow("全局限速") {
                    TextField("不限速", text: $limitText)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 72)
                    Text("MB/s")
                        .font(.system(size: 12))
                        .foregroundStyle(AppTextColors.secondary(scheme))
                        .frame(width: 36, alignment: .leading)
                }
            }
            sectionCard("高级") {
                toggleRow("HTTPS 尝试 HTTP/2（实验）", isOn: $draft.http2Enabled, caption: "修改后需重启应用生效")
            }
        }
    }

    // MARK: - BitTorrent

    private var bitTorrentPage: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionCard("功能") {
                toggleRow("启用 BitTorrent 与磁力链接", isOn: $draft.btEnabled)
                cardDivider
                toggleRow("下载完成后做种", isOn: $draft.btSeedEnabled)
                cardDivider
                toggleRow("自动更新 BT Tracker", isOn: $draft.btTrackersEnabled)
            }
            sectionCard("做种与网络") {
                HStack(alignment: .top, spacing: 12) {
                    compactField("做种分享率", text: $seedRatioText, placeholder: "1.0")
                        .disabled(!draft.btSeedEnabled)
                    compactField("做种时长（分钟）", text: $seedTimeText, placeholder: "0")
                        .disabled(!draft.btSeedEnabled)
                    compactField("监听端口", text: $btPortText, placeholder: "51413")
                        .disabled(!draft.btEnabled)
                }
                .padding(.vertical, 6)
            }
            Text("BT 端口与做种参数修改后需重启应用生效；分享率/时长填 0 表示不限制。")
                .font(.system(size: 11))
                .foregroundStyle(AppTextColors.secondary(scheme))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 2)
        }
    }

    private func compactField(_ title: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(AppTextColors.secondary(scheme))
                .lineLimit(1)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                .frame(maxWidth: .infinity)
                .accessibilityLabel(title)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 浏览器扩展

    private var extensionPage: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionCard("浏览器扩展") {
                toggleRow("自动接管浏览器下载", isOn: $draft.interceptBrowserDownloads)
                cardDivider
                settingRow("已配对扩展") {
                    Text(pairedExtensionCount == 0
                         ? "暂无已连接的扩展"
                         : "已连接 \(pairedExtensionCount) 个扩展")
                        .font(.system(size: 12))
                        .foregroundStyle(pairedExtensionCount == 0
                                         ? AppTextColors.secondary(scheme)
                                         : Color.primary.opacity(0.94))
                        .lineLimit(1)
                    Button("全部解除配对…") {
                        showUnpairConfirm = true
                    }
                    .compactCapsuleButtonStyle(color: accentFill)
                    .disabled(pairedExtensionCount == 0)
                }
            }
            sectionCard("手动配对（备用）") {
                settingRow("地址") {
                    Text(verbatim: "http://127.0.0.1:\(draft.apiPort)/")
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                }
                cardDivider
                settingRow("密钥") {
                    Text(draft.apiSecret)
                        .font(.system(size: 12, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(draft.apiSecret)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    Button("复制密钥") {
                        state.copyToPasteboard(state.host.settings.currentSettings.apiSecret)
                    }
                    .compactCapsuleButtonStyle(color: accentFill)
                }
            }
            Text("官方浏览器扩展安装后会自动发起连接，首次配对时客户端会弹出确认窗口，请点击「允许」；上方地址与密钥仅用于手动配对或其他客户端。")
                .font(.system(size: 11))
                .foregroundStyle(AppTextColors.secondary(scheme))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 2)
        }
    }

    // MARK: - 底部操作栏

    private var footer: some View {
        HStack(spacing: 10) {
            if !errorText.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .accessibilityHidden(true)
                    Text(errorText)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(errorText)
                }
                .foregroundStyle(AppSemanticColors.danger(scheme))
                .accessibilityElement(children: .combine)
                .accessibilityLabel("错误：\(errorText)")
            }
            Spacer(minLength: 8)
            Button("取消") { onClose() }
                .secondaryActionStyle(color: accentFill)
                .keyboardShortcut(.cancelAction)
            Button("保存") { save() }
                .primaryActionStyle(color: accentFill)
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
    }

    // MARK: - 卡片与行组件

    private func sectionCard<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(AppTextColors.secondary(scheme))
                .padding(.leading, 2)
            VStack(spacing: 0) {
                content()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardStyle(radius: 10, showShadow: false)
        }
    }

    private var cardDivider: some View {
        Divider().opacity(0.5)
    }

    private func settingRow<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary.opacity(0.94))
                .lineLimit(1)
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                control()
            }
        }
        .frame(minHeight: 32)
    }

    private func toggleRow(_ title: String, isOn: Binding<Bool>, caption: String? = nil) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.primary.opacity(0.94))
                if let caption {
                    Text(caption)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(accentFill)
                .accessibilityLabel(title)
        }
        .frame(minHeight: 32)
    }

    // MARK: - 数据加载与保存

    private func load() {
        guard !loaded else { return }
        loaded = true
        var s = state.settings
        if s.themeColorId.isEmpty { s.themeColorId = "system" }
        draft = s
        loadedIntercept = s.interceptBrowserDownloads
        limitText = Format.mbText(fromBytes: s.globalSpeedLimit)
        seedRatioText = String(format: "%g", s.seedRatio)
        seedTimeText = String(format: "%g", s.seedTimeMinutes)
        btPortText = String(s.btPort)
        pairedExtensionCount = state.host.pairing.count
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: draft.defaultDownloadDir.isEmpty ? state.settings.defaultDownloadDir : draft.defaultDownloadDir)
        if panel.runModal() == .OK, let url = panel.url {
            draft.defaultDownloadDir = url.path
        }
    }

    private func save() {
        errorText = ""
        guard let limit = Format.mbPerSecond(from: limitText) else {
            errorText = "全局限速格式不正确：请输入 MB/s 数字或留空"
            return
        }
        guard let ratio = Double(seedRatioText.trimmingCharacters(in: .whitespaces)), ratio >= 0, ratio.isFinite else {
            errorText = "做种分享率格式不正确"
            return
        }
        guard let seedMinutes = Double(seedTimeText.trimmingCharacters(in: .whitespaces)), seedMinutes >= 0, seedMinutes.isFinite else {
            errorText = "做种时长格式不正确"
            return
        }
        guard let port = Int(btPortText.trimmingCharacters(in: .whitespaces)), port >= 1024, port <= 65535 else {
            errorText = "BT 监听端口必须在 1024–65535 之间"
            return
        }
        var finalDraft = draft
        // 扩展可能在我们打开设置期间改过接管开关：用户没动这一项时保留外部最新值
        if draft.interceptBrowserDownloads == loadedIntercept {
            finalDraft.interceptBrowserDownloads = state.settings.interceptBrowserDownloads
        }
        finalDraft.globalSpeedLimit = limit
        finalDraft.seedRatio = ratio
        finalDraft.seedTimeMinutes = seedMinutes
        finalDraft.btPort = port
        if finalDraft.themeColorId.isEmpty { finalDraft.themeColorId = "system" }
        if let err = state.saveSettings(finalDraft) {
            errorText = err
            return
        }
        onClose()
    }
}

// MARK: - 等宽外观分段控件

/// 三段等宽的外观选择控件，切换时整体尺寸不变。
private struct AppearanceSegmentedControl: View {
    @Binding var selection: ThemeMode
    let accent: Color
    let onAccent: Color
    @Environment(\.colorScheme) private var scheme

    private static let options: [(mode: ThemeMode, title: String)] = [
        (.system, "跟随系统"), (.light, "浅色"), (.dark, "深色")
    ]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(Self.options.enumerated()), id: \.element.mode) { _, option in
                AppearanceSegmentButton(
                    title: option.title,
                    selected: selection == option.mode,
                    accent: accent,
                    onAccent: onAccent
                ) {
                    selection = option.mode
                }
            }
        }
        .frame(width: 204, height: 26)
        .background(
            Capsule()
                .fill(Color.primary.opacity(scheme == .dark ? 0.11 : 0.07))
        )
        .clipShape(Capsule())
    }
}

private struct AppearanceSegmentButton: View {
    let title: String
    let selected: Bool
    let accent: Color
    let onAccent: Color
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? onAccent : Color.primary.opacity(scheme == .dark ? 0.92 : 0.78))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    Capsule()
                        .fill(selected
                              ? accent
                              : (hovered ? Color.primary.opacity(scheme == .dark ? 0.07 : 0.05) : Color.clear))
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

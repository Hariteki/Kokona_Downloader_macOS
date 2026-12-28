import SwiftUI
import AppKit
import KokonaCore

struct MainWindowView: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.colorScheme) private var scheme
    @State private var showClearConfirm = false
    @FocusState private var searchFocused: Bool

    private var accent: Color { AppThemes.accentColor(id: state.settings.themeColorId, scheme: scheme) }
    private var accentFill: Color { AppThemes.accentFillColor(id: state.settings.themeColorId, scheme: scheme) }
    private var accentBase: Color { AppThemes.accentBaseColor(id: state.settings.themeColorId) }

    private var colorSchemeOverride: ColorScheme? {
        switch state.settings.theme {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var body: some View {
        ZStack {
            AppBackdrop(accent: accentBase)

            VStack(spacing: 0) {
                actionBar
                filterBar
                if #available(macOS 26.0, *), !state.filteredTasks.isEmpty {
                    // 列表滚到状态栏下方时用柔和渐变模糊过渡；用 safeAreaInset 避免窗口未激活时出现顶部横线
                    listContent
                        .scrollEdgeEffectStyle(.soft, for: .bottom)
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            bottomBar
                        }
                } else {
                    listContent
                    bottomBar
                }
            }
            .ignoresSafeArea(.container, edges: .top)
        }
        .tint(accentFill)
        .preferredColorScheme(colorSchemeOverride)
        .frame(width: AppWindowMetrics.width, height: AppWindowMetrics.height)
        .sheet(isPresented: $state.showNewDownload) {
            NewDownloadView().environmentObject(state)
        }
        .sheet(item: $state.magnetRequest) { req in
            MagnetConfirmView(request: req).environmentObject(state)
        }
        .alert(item: $state.alert) { alert in
            Alert(title: Text(alert.title), message: Text(alert.message),
                  dismissButton: .default(Text("知道了")))
        }
        .confirmationDialog("清除任务列表？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清除列表（不删除文件）", role: .destructive) {
                Task { await state.clearAll() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清空全部任务记录，已下载的文件不会被删除。")
        }
    }

    // MARK: - 主操作栏（左侧：新建下载 / 全部暂停 / 全部继续；右侧：工具图标按钮，同一水平线）

    private var actionBar: some View {
        HStack(spacing: 8) {
            Button {
                state.showNewDownload = true
            } label: {
                Label("新建下载", systemImage: "plus")
            }
            .primaryActionStyle(color: accentFill)
            .help("新建下载（⌘N）")

            Button {
                Task { await state.pauseAll() }
            } label: {
                Label("全部暂停", systemImage: "pause.fill")
            }
            .secondaryActionStyle(color: accentFill)
            .disabled(state.count(for: .active) == 0)
            .help("全部暂停（⇧⌘P）")

            Button {
                Task { await state.resumeAll() }
            } label: {
                Label("全部继续", systemImage: "play.fill")
            }
            .secondaryActionStyle(color: accentFill)
            .disabled(state.count(for: .paused) == 0)
            .help("全部继续（⇧⌘R）")

            Spacer(minLength: 8)

            GlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        state.openDownloadFolder()
                    } label: {
                        Image(systemName: "folder")
                    }
                    .glassIconButtonStyle(size: 32)
                    .help("打开下载目录")
                    .accessibilityLabel("打开下载目录")

                    Button {
                        showClearConfirm = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .glassIconButtonStyle(size: 32)
                    .disabled(state.tasks.isEmpty)
                    .help("清除任务列表")
                    .accessibilityLabel("清除任务列表")

                    Button {
                        state.openSettings()
                    } label: {
                        Image(systemName: "gearshape.fill")
                    }
                    .glassIconButtonStyle(size: 32)
                    .help("设置（⌘,）")
                    .accessibilityLabel("设置")
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 38)
        .padding(.bottom, 10)
    }

    // MARK: - 状态筛选 + 搜索（顶层 Liquid Glass 控件）

    private var filterBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 18) {
                ForEach(TaskFilter.allCases) { filter in
                    filterTab(filter)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)

            Spacer(minLength: 10)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(scheme == .dark ? Color.primary.opacity(0.85) : Color.black)
                    .accessibilityHidden(true)
                TextField("搜索任务", text: $state.searchText,
                          prompt: Text("搜索任务")
                            .foregroundColor(scheme == .dark ? Color.primary.opacity(0.62) : Color.black.opacity(0.60)))
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundStyle(scheme == .dark ? Color.primary : Color.black)
                    .focused($searchFocused)
                    .accessibilityLabel("搜索任务")
                if !state.searchText.isEmpty {
                    Button {
                        state.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(scheme == .dark ? Color.primary.opacity(0.85) : Color.black)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("清除搜索")
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 8)
            .padding(.vertical, 7)
            // 宽度随窗口收缩，避免最小窗口下挤压缩短筛选页签
            .frame(minWidth: 140, maxWidth: 240)
            .glassPill(fallbackFill: Color.primary.opacity(scheme == .dark ? 0.12 : 0.05))
            .overlay(
                Capsule().strokeBorder(accent.opacity(searchFocused ? 0.75 : 0), lineWidth: 1.5)
            )
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 8)
    }

    private func filterTab(_ filter: TaskFilter) -> some View {
        let selected = state.filter == filter
        let count = state.count(for: filter)
        return Button {
            state.filter = filter
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(filter.title)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                Text("\(count)")
                    .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                    .monospacedDigit()
                    .foregroundStyle(selected
                                     ? accent
                                     : (scheme == .dark ? Color.primary.opacity(0.74) : Color.black))
            }
            .foregroundStyle(selected
                             ? accent
                             : (scheme == .dark ? Color.primary.opacity(0.92) : Color.black))
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.15), value: selected)
        .accessibilityLabel("\(filter.title)，\(count) 项")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    // MARK: - 任务列表（内容层使用标准材质卡片）

    @ViewBuilder
    private var listContent: some View {
        if state.filteredTasks.isEmpty {
            emptyState
        } else {
            List {
                ForEach(state.filteredTasks) { task in
                    TaskRowView(task: task, isSelected: task.gid == state.selectedGid)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 5, leading: 18, bottom: 5, trailing: 18))
                        .listRowBackground(Color.clear)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            state.revealInFinder(task)
                        }
                        .onTapGesture {
                            state.selectedGid = task.gid
                        }
                        .contextMenu {
                            taskMenu(task)
                        }
                }
                .onMove { source, destination in
                    state.moveTasks(in: state.filteredTasks, from: source, to: destination)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Color.clear)
        }
    }

    @ViewBuilder
    private func taskMenu(_ task: TaskItem) -> some View {
        if task.state == .active || task.state == .waiting || task.state == .seeding {
            Button("暂停") { Task { await state.pause(task) } }
        }
        if task.state == .paused {
            Button("继续") { Task { await state.resume(task) } }
        }
        Button("在 Finder 中显示") { state.revealInFinder(task) }
        if let path = task.filePath, !path.isEmpty {
            Button("复制文件路径") { state.copyToPasteboard(path) }
        }
        if let url = task.urls.first, !url.isEmpty {
            Button("复制下载链接") { state.copyToPasteboard(url) }
        }
        if task.state == .paused || task.state == .completed || task.state == .failed {
            Button("重新下载") { Task { await state.redownload(task) } }
        }
        Divider()
        Button("上移") { state.moveTaskBy(gid: task.gid, delta: -1) }
        Button("下移") { state.moveTaskBy(gid: task.gid, delta: 1) }
        Divider()
        Button(role: .destructive) {
            Task { await state.remove(task) }
        } label: {
            Text("删除任务")
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: state.tasks.isEmpty ? "arrow.down.circle" : "line.3.horizontal.decrease.circle")
                .font(.system(size: 52, weight: .light))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(accent.opacity(0.95))
                .shadow(color: accent.opacity(0.35), radius: 14)
            Text(state.tasks.isEmpty ? "暂无下载任务" : "没有匹配的任务")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(scheme == .dark ? Color.primary : Color.black)
            Text(state.tasks.isEmpty ? "点击「新建下载」或按 ⌘N 添加第一个任务，也可以安装浏览器扩展自动接管下载。" : "试试切换筛选条件或清空搜索关键词。")
                .font(.system(size: 12.5))
                .foregroundStyle(scheme == .dark ? Color.primary.opacity(0.84) : Color.black.opacity(0.78))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 320)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(30)
    }

    // MARK: - 底部状态栏（纯文字）

    private var bottomBar: some View {
        let statusColor: Color = state.startupFailed
            ? AppSemanticColors.danger(scheme)
            : (state.isRunning ? AppSemanticColors.success(scheme) : AppSemanticColors.warning(scheme))
        let statusText: String = state.startupFailed
            ? "引擎启动失败"
            : (state.isRunning ? "引擎运行中" : "引擎启动中…")
        return HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.5))
                .shadow(color: statusColor.opacity(0.45), radius: 3)
            Text(statusText)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(scheme == .dark ? Color.primary.opacity(0.96) : Color.black)
                .help(state.startupFailed ? "请检查设置中的端口是否被占用，或重新打开应用" : "")
            Text("活动 \(state.activeCount) · 等待 \(state.waitingCount) · 已结束 \(state.stoppedCount)")
                .font(.system(size: 11.5))
                .monospacedDigit()
                .foregroundStyle(scheme == .dark ? Color.primary.opacity(0.82) : Color.black)
                .lineLimit(1)
            Spacer(minLength: 6)
            Text("↓ \(Format.speed(state.totalSpeed))")
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(accent)
                .lineLimit(1)
            Text("v\(state.host.api.version)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(scheme == .dark ? Color.primary.opacity(0.68) : Color.black)
                .lineLimit(1)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
    }
}

import SwiftUI
import AppKit

struct NewDownloadView: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    @State private var urlsText: String = ""
    @State private var directory: String = ""
    @State private var connections: Int = 8
    @State private var speedText: String = ""
    @State private var errorText: String = ""
    @State private var submitting: Bool = false

    private var accentFill: Color { AppThemes.accentFillColor(id: state.settings.themeColorId, scheme: scheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("新建下载")
                .font(.system(size: 16, weight: .semibold))

            VStack(alignment: .leading, spacing: 5) {
                Text("下载地址")
                    .font(.system(size: 12, weight: .semibold))
                Text("每行一个地址，支持 HTTP / HTTPS / FTP / 磁力链接")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                ZStack(alignment: .topLeading) {
                    if urlsText.isEmpty {
                        Text(verbatim: "https://example.com/file.zip\nmagnet:?xt=urn:btih:…")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(AppTextColors.tertiary(scheme))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }
                    TextEditor(text: $urlsText)
                        .disabled(submitting)
                        .font(.system(size: 12, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .padding(5)
                        .accessibilityLabel("下载地址")
                }
                .frame(height: 84)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(.thinMaterial)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(scheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.12), lineWidth: 1)
                )
            }

            if !errorText.isEmpty {
                ScrollView {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .accessibilityHidden(true)
                        Text(errorText)
                            .font(.system(size: 12, weight: .medium))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .foregroundStyle(AppSemanticColors.danger(scheme))
                }
                .frame(maxHeight: 64)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("错误：\(errorText)")
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("保存目录")
                    .font(.system(size: 12, weight: .semibold))
                HStack(spacing: 8) {
                    TextField("留空使用默认下载目录", text: $directory)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5))
                        .disabled(submitting)
                        .help(directory)
                        .accessibilityLabel("保存目录")
                    Button("浏览…") { chooseDirectory() }
                        .secondaryActionStyle(color: accentFill)
                        .disabled(submitting)
                }
            }

            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("线程数")
                        .font(.system(size: 12, weight: .semibold))
                    Stepper(value: $connections, in: 1...64) {
                        Text("\(connections) 连接")
                            .font(.system(size: 12.5, design: .monospaced))
                            .monospacedDigit()
                            .frame(minWidth: 48, alignment: .trailing)
                    }
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text("单任务限速")
                        .font(.system(size: 12, weight: .semibold))
                    HStack(spacing: 6) {
                        TextField("不限速", text: $speedText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12.5, design: .monospaced))
                            .frame(width: 84)
                            .disabled(submitting)
                            .accessibilityLabel("单任务限速（MB/s）")
                        Text("MB/s")
                            .font(.system(size: 12))
                            .foregroundStyle(AppTextColors.secondary(scheme))
                    }
                }
                Spacer(minLength: 0)
            }

            Spacer(minLength: 0)

            HStack(spacing: 10) {
                Spacer()
                Button("取消") { dismiss() }
                    .disabled(submitting)
                    .secondaryActionStyle(color: accentFill)
                    .keyboardShortcut(.cancelAction)
                Button {
                    submit()
                } label: {
                    Text(submitting ? "添加中…" : "开始下载")
                        .frame(minWidth: 56)
                }
                .primaryActionStyle(color: accentFill)
                .disabled(submitting || urlsText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .interactiveDismissDisabled(submitting)
        .padding(16)
        .frame(width: 460, height: 416)
        .background(
            ZStack {
                VisualEffectBackground(material: .popover, blendingMode: .behindWindow)
                Color.black.opacity(scheme == .dark ? 0.10 : 0.0)
            }
        )
        .tint(accentFill)
        .preferredColorScheme(state.settings.theme == .system ? nil : (state.settings.theme == .dark ? .dark : .light))
        .onAppear {
            let s = state.settings
            directory = s.defaultDownloadDir
            connections = max(1, min(64, s.defaultConnections == 0 ? 8 : s.defaultConnections))
        }
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: directory.isEmpty ? state.settings.defaultDownloadDir : directory)
        if panel.runModal() == .OK, let url = panel.url {
            directory = url.path
        }
    }

    private func submit() {
        errorText = ""
        submitting = true
        let text = urlsText
        let dir = directory
        let conns = connections
        let speed = speedText
        Task { @MainActor in
            let failure = await state.addDownloads(urlsText: text, directory: dir, connections: conns,
                                                   speedLimitMBText: speed)
            submitting = false
            if let failure {
                errorText = failure.message
                if let retryText = failure.retryText { urlsText = retryText }
            } else {
                dismiss()
            }
        }
    }
}

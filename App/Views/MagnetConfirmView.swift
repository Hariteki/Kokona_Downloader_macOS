import SwiftUI
import AppKit

struct MagnetConfirmView: View {
    let request: MagnetRequest
    @EnvironmentObject private var state: AppState
    @Environment(\.colorScheme) private var scheme
    @State private var directory: String

    private var accentFill: Color { AppThemes.accentFillColor(id: state.settings.themeColorId, scheme: scheme) }

    init(request: MagnetRequest) {
        self.request = request
        _directory = State(initialValue: request.directory)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("是否下载此磁力链接？")
                    .font(.system(size: 16, weight: .semibold))
                Text(request.name)
                    .font(.system(size: 12.5))
                    .foregroundStyle(AppTextColors.secondary(scheme))
                    .lineLimit(2)
                    .help(request.name)
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("磁力链接")
                    .font(.system(size: 12, weight: .semibold))
                ScrollView {
                    Text(request.magnet)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 84)
                .padding(9)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(scheme == .dark ? 0.14 : 0.05))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(scheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.10), lineWidth: 1)
                )

                Text("保存目录")
                    .font(.system(size: 12, weight: .semibold))
                HStack(spacing: 8) {
                    TextField("留空使用默认下载目录", text: $directory)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5))
                        .help(directory)
                        .accessibilityLabel("保存目录")
                    Button("浏览…") { chooseDirectory() }
                        .secondaryActionStyle(color: accentFill)
                }
            }
            .padding(14)
            .cardStyle(radius: 12)

            Spacer(minLength: 0)

            HStack(spacing: 10) {
                Spacer()
                Button("取消") {
                    state.cancelMagnet()
                }
                .secondaryActionStyle(color: accentFill)
                .keyboardShortcut(.cancelAction)
                Button("开始下载") {
                    state.confirmMagnet(request, directory: directory)
                }
                .primaryActionStyle(color: accentFill)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 560, height: 400)
        .background(
            ZStack {
                VisualEffectBackground(material: .popover, blendingMode: .behindWindow)
                Color.black.opacity(scheme == .dark ? 0.10 : 0.0)
            }
        )
        .tint(accentFill)
        .preferredColorScheme(state.settings.theme == .system ? nil : (state.settings.theme == .dark ? .dark : .light))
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
}

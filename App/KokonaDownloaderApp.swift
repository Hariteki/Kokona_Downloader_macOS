import SwiftUI
import KokonaCore

@main
struct KokonaDownloaderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var state = AppState()

    var body: some Scene {
        Window("海兔下载器", id: "main") {
            MainWindowView()
                .environmentObject(state)
                .onAppear {
                    appDelegate.configure(with: state)
                    state.start()
                }
                .onOpenURL { url in
                    state.handleOpenURL(url)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultSize(width: AppWindowMetrics.width, height: AppWindowMetrics.height)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新建下载…") {
                    state.showMainWindow()
                    state.showNewDownload = true
                }
                .keyboardShortcut("n", modifiers: .command)
            }
            CommandGroup(after: .newItem) {
                Button("全部暂停") {
                    Task { await state.pauseAll() }
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(state.count(for: .active) == 0)

                Button("全部继续") {
                    Task { await state.resumeAll() }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(state.count(for: .paused) == 0)
            }
            CommandGroup(replacing: .appSettings) {
                Button("设置…") {
                    state.openSettings()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}

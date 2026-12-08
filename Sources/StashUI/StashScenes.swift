import AppKit
import SwiftUI

/// Все сцены приложения. Точка входа (`StashApp`) только подключает их — экраны живут в библиотеке,
/// чтобы `stash-snapshots` мог рендерить их без запуска приложения (Е8).
public struct StashScenes: Scene {
    @State private var model = AppModel()

    public init() {}

    public var body: some Scene {
        Window("stash", id: "main") {
            Group {
                if model.vault == nil { LockView() } else { MainView() }
            }
            .frame(minWidth: 720, minHeight: 480)
            .environment(model)
            .tint(.cobalt)
            .task { await model.start() }
        }
        .defaultSize(width: 1340, height: 880)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Заблокировать сейф") { model.lock() }
                    .keyboardShortcut("l")
                    .disabled(model.vault == nil)
            }
        }
        Settings {
            SettingsView().frame(width: 520, height: 560).environment(model).tint(.cobalt)
        }
    }
}

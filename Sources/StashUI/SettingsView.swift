import AppKit
import StashCore
import SwiftUI

/// Настройки (⌘, и пункт сайдбара): сейфы, безопасность текущего сейфа, блокировка, демо.
struct SettingsView: View {
    @Environment(AppModel.self) private var model

    @State private var showPassword = false
    @State private var newKey: ShownKey?
    @State private var keySaved = false
    @State private var confirmDemo = false
    @State private var error: String?

    var body: some View {
        @Bindable var model = model
        @Bindable var automation = AutomationSettings.shared
        ScrollView {
            VStack(spacing: 12) {
                SettingsCard("Сейфы") {
                    ForEach(model.vaults) { info in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(info.name)
                                Spacer()
                                Text(info.sizeBytes.formatted(.byteCount(style: .file))).foregroundStyle(.secondary)
                            }
                            Text((info.url.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath)
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        }
                    }
                }
                SettingsCard(model.vault.map { "Сейф «\($0.name)»" } ?? "Текущий сейф") {
                    if let vault = model.vault, let info = model.currentInfo, info.protection == .password {
                        Button("Сменить пароль…") { showPassword = true }
                        Button("Перевыпустить ключ восстановления…") { Task { await regenerateKey() } }
                        SettingsToggle("Открывать по Touch ID", isOn: Binding(
                            get: { info.touchIDEnabled },
                            set: { on in Task { await attempt { try await model.setTouchID(on, for: vault) } } }
                        ))
                        .disabled(!Vault.isTouchIDAvailable)
                    } else {
                        Text(model.vault == nil ? "Откройте сейф, чтобы менять его настройки" : "Сейф без пароля")
                            .foregroundStyle(.secondary)
                    }
                }
                SettingsCard("Блокировка") {
                    SettingsToggle("Блокировать при сне и блокировке экрана", isOn: $model.lockOnSleep)
                    Picker("Автоблокировка", selection: $model.autolockMinutes) {
                        Text("1 мин").tag(1)
                        Text("5 мин").tag(5)
                        Text("15 мин").tag(15)
                        Text("Никогда").tag(0)
                    }
                }
                if let workspace = model.workspace {
                    SourcesSection(workspace: workspace)
                    // Окно ⌘, живёт вне `MainView`: сейф передаём явно.
                    RulesSection().environment(workspace)
                }
                BackupSection(workspace: model.workspace)
                SettingsCard("Уведомления") {
                    SettingsToggle("Сводка за прошлый месяц", isOn: $automation.notifySummary)
                    SettingsToggle("«Требует внимания»", isOn: $automation.notifyAttention)
                    Text("Приходят, пока открыт сейф: данные зашифрованы, без него считать нечего.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                CLISection()
                UpdatesSection()
                SettingsCard("Демо") {
                    Button("Пересоздать демо…") { confirmDemo = true }
                }
            }
            .frame(maxWidth: 760)
            .screenInsets()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color.canvas)
        .task { model.refreshVaults() }
        .sheet(isPresented: $showPassword) { ChangePasswordView() }
        .sheet(item: $newKey.animation()) { key in
            VStack(alignment: .trailing, spacing: 16) {
                RecoveryKeyView(key: key.value, saved: $keySaved)
                Button("Готово") { newKey = nil }
                    .buttonStyle(.borderedProminent)
                    .disabled(!keySaved)
            }
            .padding(24)
            .frame(width: 440)
            .interactiveDismissDisabled()
        }
        .confirmationDialog("Пересоздать демо?", isPresented: $confirmDemo) {
            Button("Пересоздать", role: .destructive) { Task { await recreateDemo() } }
        } message: {
            Text("Демо-сейф будет удалён и сгенерирован заново.")
        }
        .alert("Ошибка", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") {}
        } message: {
            Text(error ?? "")
        }
    }

    private func attempt(_ work: () async throws -> Void) async {
        do { try await work() } catch { self.error = error.localizedDescription }
    }

    private func regenerateKey() async {
        await attempt {
            guard let key = try await model.regenerateRecoveryKey() else { return }
            keySaved = false
            newKey = ShownKey(value: key)
        }
    }

    private func recreateDemo() async {
        await attempt {
            if model.vault?.name == DemoGenerator.vaultName { model.lock() }
            try await model.recreateDemo()
        }
    }
}

struct SettingsCard<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        Card(title: title) {
            VStack(alignment: .leading, spacing: 10) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct SettingsToggle: View {
    let title: String
    @Binding var isOn: Bool

    init(_ title: String, isOn: Binding<Bool>) {
        self.title = title
        _isOn = isOn
    }

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
        }
    }
}

/// Обновления: версия, проверка релизов на GitHub, ссылка на DMG.
private struct UpdatesSection: View {
    var body: some View {
        @Bindable var updates = UpdateChecker.shared
        SettingsCard("Обновления") {
            LabeledContent("Версия") { Text(updates.current ?? "—") }
            if let release = updates.available {
                HStack {
                    Text("Доступна версия \(release.version)").fontWeight(.semibold)
                    Button("Скачать…") { updates.openRelease() }
                }
            }
            SettingsToggle("Проверять раз в день", isOn: $updates.enabled)
            HStack(spacing: 8) {
                Button("Проверить сейчас") { Task { await updates.check() } }.disabled(updates.busy)
                if updates.busy { ProgressView().controlSize(.small).accessibilityLabel("Проверка обновлений") }
            }
            if let status = updates.status { Text(status).font(.callout).foregroundStyle(.secondary) }
            Text("Обновление — DMG со страницы релиза: перетащите stash в «Программы» с заменой. Сейфы и настройки останутся.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }
}

/// Источники: курсы ЦБ, токен T-Invest, цены и выплаты (Е4, И12).
private struct SourcesSection: View {
    let workspace: Workspace
    @State private var token = ""
    @State private var hasToken = false
    @State private var tokenError: String?

    var body: some View {
        SettingsCard("Источники") {
            LabeledContent("Курс ЦБ") {
                Text(["USD", "CNY"].compactMap { c in
                    workspace.lastFX[c].map { "\(c) \($0.rate.formatted(.number.precision(.fractionLength(2...4)))) ₽ на \(Fmt.day($0.day, year: true))" }
                }.joined(separator: " · ").nonEmpty ?? "—")
            }
            if let status = workspace.fxStatus {
                Text(status).font(.callout).foregroundStyle(.secondary)
            }
            Button("Обновить с cbr.ru") { Task { await workspace.updateFX() } }
            Divider()
            LabeledContent("Токен T-Invest") {
                HStack {
                    SecureField(hasToken ? "задан — введите новый, чтобы заменить" : "только чтение, из приложения Т-Банка", text: $token)
                        .frame(minWidth: 260)
                    Button("Сохранить") { save(token) }.disabled(token.isEmpty)
                    if hasToken { Button("Удалить") { save("") } }
                }
            }
            if let tokenError { Text(tokenError).font(.callout).foregroundStyle(.red) }
            Text("Цены и выплаты бумаг MOEX. Токен хранится в зашифрованном сейфе, агенту не виден.")
                .font(.callout).foregroundStyle(.secondary)
            if let status = workspace.marketStatus {
                Text(status).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            HStack(spacing: 8) {
                Button("Обновить цены и выплаты") { Task { await workspace.updateMarket() } }
                    .disabled(workspace.marketBusy)
                if workspace.marketBusy {
                    ProgressView().controlSize(.small).accessibilityLabel("Цены и выплаты обновляются")
                }
            }
        }
        .task(id: workspace.vault.name) { await load() }
    }

    private func load() async {
        hasToken = (try? await workspace.read { try TInvest.storedToken($0) != nil }) ?? false
    }

    private func save(_ value: String) {
        Task {
            do {
                try await workspace.write { try TInvest.setToken($0, value) }
                token = ""
                tokenError = nil
                await load()
                if hasToken { await workspace.updateMarket() }
            } catch {
                tokenError = error.localizedDescription
            }
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

/// Бэкапы (И4–И6): папка, раз в день, «Сделать сейчас», последний бэкап открытого сейфа.
private struct BackupSection: View {
    let workspace: Workspace?
    @State private var busy = false

    var body: some View {
        @Bindable var automation = AutomationSettings.shared
        SettingsCard("Бэкапы") {
            LabeledContent("Папка") {
                HStack {
                    Text(automation.backupFolder.path(percentEncoded: false)).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                    Button("Выбрать…") { choose() }
                }
            }
            SettingsToggle("Раз в день, пока открыт сейф", isOn: $automation.dailyBackup)
            if let workspace {
                LabeledContent("Последний бэкап «\(workspace.vault.name)»") {
                    Text(workspace.lastBackup.map { Fmt.day($0, year: true) } ?? "ещё не было")
                }
                if let status = workspace.backupStatus {
                    Text(status).font(.callout).foregroundStyle(.red)
                }
            }
            HStack {
                if let workspace {
                    Button("Сделать сейчас") {
                        busy = true
                        Task { await workspace.backupIfDue(force: true); busy = false }
                    }
                    .disabled(busy)
                }
                Button("Показать в Finder") {
                    try? FileManager.default.createDirectory(at: automation.backupFolder, withIntermediateDirectories: true)
                    NSWorkspace.shared.activateFileViewerSelecting([automation.backupFolder])
                }
            }
            Text("Восстановить — перенести копию в папку сейфов, она откроется тем же паролем.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = AutomationSettings.shared.backupFolder
        if panel.runModal() == .OK, let url = panel.url { AutomationSettings.shared.backupFolder = url }
    }
}

/// Команда `stash` для агента: симлинк в `~/.local/bin` на CLI из бандла (`CLIInstall`).
private struct CLISection: View {
    @State private var status = CLIInstall.status()
    @State private var error: String?

    var body: some View {
        SettingsCard("Команда stash") {
            LabeledContent(CLIInstall.defaultLink.path(percentEncoded: false).replacing(NSHomeDirectory(), with: "~")) {
                HStack {
                    Text(statusText).foregroundStyle(.secondary)
                    if status != .unavailable && status != .installed && status != .occupied {
                        Button(status == .notInstalled ? "Установить" : "Переустановить") { install() }
                    }
                }
            }
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            Text("Через неё с данными работает ваш агент (Claude Code, Codex). Если терминал не находит stash, добавьте в ~/.zshrc строку export PATH=\"$HOME/.local/bin:$PATH\".")
                .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    private var statusText: String {
        switch status {
        case .unavailable: "нет в этой сборке"
        case .notInstalled: "не установлена"
        case .installed: "установлена"
        case .linkedElsewhere: "ведёт на другую копию stash"
        case .occupied: "занято другим файлом"
        }
    }

    private func install() {
        do {
            try CLIInstall.install()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        status = CLIInstall.status()
    }
}

private struct ShownKey: Identifiable {
    let id = UUID()
    let value: RecoveryKey
}

private struct ChangePasswordView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var repeated = ""
    @State private var isBusy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Новый пароль").font(.title2.bold())
            NewPasswordFields(password: $password, repeated: $repeated)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                if isBusy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Отмена", role: .cancel) { dismiss() }
                Button("Сменить") { Task { await save() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!NewPasswordFields.isValid(password, repeated) || isBusy)
            }
        }
        .padding(24)
        .frame(width: 400)
        .interactiveDismissDisabled(isBusy)
    }

    private func save() async {
        isBusy = true
        defer { isBusy = false }
        do {
            try await model.changePassword(to: password)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

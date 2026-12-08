import Foundation
import Observation
import StashCore
import UserNotifications

/// Настройки автоматики (И5–И9): общие для всех сейфов, живут в UserDefaults.
@MainActor @Observable
final class AutomationSettings {
    static let shared = AutomationSettings()

    var backupFolder: URL { didSet { defaults.set(backupFolder.path, forKey: "backupFolder") } }
    var dailyBackup: Bool { didSet { defaults.set(dailyBackup, forKey: "dailyBackup") } }
    var notifySummary: Bool { didSet { defaults.set(notifySummary, forKey: "notifySummary") } }
    var notifyAttention: Bool { didSet { defaults.set(notifyAttention, forKey: "notifyAttention") } }

    static let defaultBackupFolder = VaultStore.defaultRoot.appending(path: "Backups", directoryHint: .isDirectory)

    @ObservationIgnored private let defaults = UserDefaults.standard

    private init() {
        backupFolder = defaults.string(forKey: "backupFolder").map { URL(filePath: $0, directoryHint: .isDirectory) }
            ?? Self.defaultBackupFolder
        dailyBackup = defaults.object(forKey: "dailyBackup") as? Bool ?? true
        notifySummary = defaults.object(forKey: "notifySummary") as? Bool ?? true
        notifyAttention = defaults.object(forKey: "notifyAttention") as? Bool ?? true
    }
}

/// Уведомления macOS. Разрешение спрашивается при первом уведомлении (И9).
enum Notifier {
    static func send(_ title: String, _ body: String) async {
        let center = UNUserNotificationCenter.current()
        guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

extension Workspace {
    /// Бэкап открытого сейфа, если сегодняшнего нет (И5). `force` — кнопка «Сделать сейчас».
    func backupIfDue(force: Bool = false) async {
        let settings = AutomationSettings.shared
        guard force || settings.dailyBackup else { return }
        let dir = settings.backupFolder, vault = vault, today = today
        do {
            let last = try Vault.lastBackup(of: vault.name, in: dir)
            if force || last != today {
                try await Task.detached { try vault.backup(to: dir, day: today) }.value
            }
            lastBackup = today
            backupStatus = nil
        } catch {
            lastBackup = try? Vault.lastBackup(of: vault.name, in: dir)
            backupStatus = "Бэкап не сделан: \(error.localizedDescription)"
        }
    }

    /// Сводка за прошлый месяц (И7) и новые пункты «Требует внимания» (И8).
    func notifyIfDue() async {
        let settings = AutomationSettings.shared, defaults = UserDefaults.standard, today = today
        let month = today.monthStart(-1)
        let summaryKey = "summaryMonth.\(vault.name)", attentionKey = "attention.\(vault.name)"

        if settings.notifySummary, defaults.string(forKey: summaryKey) != month.text,
           let report = try? await read({ try Ledger($0).report(from: month, to: month.monthEnd, in: "RUB") }) {
            defaults.set(month.text, forKey: summaryKey)
            let name = month.date.formatted(.dateTime.month(.wide).locale(Locale(identifier: "ru_RU")))
            await Notifier.send(
                "\(name.prefix(1).uppercased() + name.dropFirst()) в stash",
                "Потрачено \(Fmt.money(report.expensesTotal, "RUB")), заработано \(Fmt.money(report.incomeTotal, "RUB")), сохранено \(Fmt.money(report.net, "RUB"))")
        }

        guard let items = try? await read({ try Ledger($0).attention(today: today) }) else { return }
        let seen = Set(defaults.stringArray(forKey: attentionKey) ?? [])
        let keyed = items.map { ("\($0.rule.rawValue)|\($0.action.account ?? "")", $0) }
        defaults.set(keyed.map(\.0), forKey: attentionKey)
        guard settings.notifyAttention else { return }
        for (key, item) in keyed where !seen.contains(key) {
            await Notifier.send(item.title, item.detail)
        }
    }
}

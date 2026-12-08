import AppKit
import Foundation
import Observation
import StashCore

/// Проверка обновлений: при запуске и раз в сутки, пока приложение открыто. Сейф не нужен.
/// Нашлась версия новее — плашка в сайдбаре и карточка в Настройках ведут на страницу релиза с DMG.
@MainActor @Observable
final class UpdateChecker {
    static let shared = UpdateChecker()

    var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: "checkUpdates")
            if enabled { Task { await check() } } else { available = nil; status = nil }
        }
    }
    private(set) var available: AppUpdate.Release?
    private(set) var status: String?
    private(set) var busy = false
    /// `nil` при `swift run`: без Info.plist версии нет, проверять не с чем.
    let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var loop: Task<Void, Never>?

    private init() {
        enabled = defaults.object(forKey: "checkUpdates") as? Bool ?? true
    }

    func start() {
        guard loop == nil else { return }
        loop = Task {
            while !Task.isCancelled {
                if enabled { await check() }
                try? await Task.sleep(for: .seconds(24 * 3600))
            }
        }
    }

    func check() async {
        guard let current else { status = "Версия неизвестна: приложение запущено не из stash.app"; return }
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let (data, response) = try await URLSession.shared.data(from: AppUpdate.latestURL)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw APIError(.internalError, "GitHub ответил \((response as? HTTPURLResponse)?.statusCode ?? 0)")
            }
            let release = try AppUpdate.parse(data)
            available = AppUpdate.isNewer(release.version, than: current) ? release : nil
            status = available == nil ? "Установлена последняя версия · проверено \(Date().formatted(date: .omitted, time: .shortened))" : nil
        } catch {
            status = "Не проверить обновления: \(error.localizedDescription)"
        }
    }

    func openRelease() {
        if let available { NSWorkspace.shared.open(available.page) }
    }
}

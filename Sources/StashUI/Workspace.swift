import Foundation
import GRDB
import Observation
import StashCore
import SwiftUI

/// Период экранов (Е1): пресеты календарных отрезков до сегодня и свой диапазон.
struct PeriodSelection: Codable, Equatable, Sendable {
    enum Preset: String, Codable, CaseIterable, Identifiable, Sendable {
        case thisMonth, lastMonth, quarter, year, all, custom
        var id: Self { self }
        var title: String {
            switch self {
            case .thisMonth: "Этот месяц"
            case .lastMonth: "Прошлый месяц"
            case .quarter: "Квартал"
            case .year: "Год"
            case .all: "Всё время"
            case .custom: "Свой период…"
            }
        }
    }

    var preset: Preset = .thisMonth
    var from: Day?
    var to: Day?

    /// Границы периода. `earliest` — самая ранняя дата данных сейфа (для «всё время»).
    func range(today: Day, earliest: Day?) -> (from: Day, to: Day) {
        switch preset {
        case .thisMonth: (today.monthStart(), today)
        case .lastMonth: (today.monthStart(-1), today.monthStart(-1).monthEnd)
        case .quarter: (Day(y: today.y, m: (today.m - 1) / 3 * 3 + 1, d: 1), today)
        case .year: (Day(y: today.y, m: 1, d: 1), today)
        case .all: (min(earliest ?? today.monthStart(), today), today)
        case .custom: (from ?? today.monthStart(), max(to ?? today, from ?? today))
        }
    }
}

/// Что показывают экраны и когда перечитывать (Е1, Е3). Один на открытый сейф.
///
/// `revision` растёт после каждой записи в сейф — из ⌘K, из настроек или от агента через сокет:
/// `DatabaseRegionObservation` на всю базу. Экраны грузят данные в `.task(id: workspace.key)`.
@MainActor @Observable
final class Workspace {
    let vault: Vault
    var period: PeriodSelection { didSet { save(period, "period") } }
    /// Валюта отчёта: `RUB` или `USD`.
    var currency: String { didSet { UserDefaults.standard.set(currency, forKey: "currency") } }
    private(set) var revision = 0
    /// Самая ранняя дата данных — для «всё время» и подписи периода. Обновляется с ревизией.
    private(set) var earliest: Day?

    @ObservationIgnored private var observation: AnyDatabaseCancellable?
    @ObservationIgnored private var dailyTimer: Timer?

    /// Курсы ЦБ (Е4, И18): последний известный курс по валютам и как прошло последнее обновление — для настроек.
    private(set) var lastFX: [String: (day: Day, rate: Double)] = [:]
    private(set) var fxStatus: String?
    /// Цены и выплаты: итог последнего обновления — для настроек. Ошибки — ещё и в «Требует внимания».
    private(set) var marketStatus: String?
    private(set) var marketBusy = false
    /// Бэкап (И5): день последнего и ошибка, если не получилось — для настроек.
    var lastBackup: Day?
    var backupStatus: String?

    init(vault: Vault) {
        self.vault = vault
        period = Self.load("period") ?? PeriodSelection()
        currency = UserDefaults.standard.string(forKey: "currency") ?? "RUB"
        earliest = try? vault.db.read { try DataBounds.earliest($0) }
        lastBackup = try? Vault.lastBackup(of: vault.name, in: AutomationSettings.shared.backupFolder)
    }

    /// Начать следить за записями в сейф (в приложении; снимкам экранов не нужно).
    func observe() {
        guard observation == nil else { return }
        observation = DatabaseRegionObservation(tracking: .fullDatabase).start(in: vault.db) { error in
            NSLog("stash: наблюдение за сейфом остановилось: \(error)")
        } onChange: { [weak self] _ in
            Task { @MainActor in self?.bump() }
        }
    }

    func stop() {
        observation?.cancel()
        observation = nil
        dailyTimer?.invalidate()
        dailyTimer = nil
    }

    /// Автоматика открытого сейфа при открытии и раз в 6 часов: курс ЦБ (Е4), бэкап (И5), уведомления (И7, И8).
    /// Нет сети — тихо, до следующего раза.
    func startDaily() {
        guard dailyTimer == nil else { return }
        Task { await daily() }
        dailyTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.daily() }
        }
    }

    private func daily() async {
        await updateFX()
        await updateMarket()
        await backupIfDue()
        await notifyIfDue()
    }

    /// Курсы ЦБ по валютам `CBR.codes`: по каждой — недостающие дни.
    func updateFX() async {
        let today = today
        var added = 0, failures: [String] = []
        for currency in CBR.codes.keys.sorted().reversed() { // USD, затем CNY
            do {
                guard let range = try await read({ try CBR.missingRange($0, currency, today: today) }) else { continue }
                let (data, response) = try await URLSession.shared.data(from: CBR.url(currency, from: range.from, to: range.to))
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw APIError(.internalError, "cbr.ru ответил \((response as? HTTPURLResponse)?.statusCode ?? 0)")
                }
                let rates = try CBR.parse(data)
                added += try await write { try CBR.store($0, rates, currency: currency) }
            } catch {
                failures.append("\(currency): \(error.localizedDescription)")
            }
        }
        fxStatus = failures.isEmpty ? "Обновлено \(Fmt.day(today)): новых курсов \(added)"
            : "Курс ЦБ не обновился — \(failures.joined(separator: "; "))"
        lastFX = (try? await read { db -> [String: (day: Day, rate: Double)] in
            var out: [String: (day: Day, rate: Double)] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT currency, date, rate FROM fx_rate f
                WHERE date = (SELECT MAX(date) FROM fx_rate WHERE currency = f.currency)
                """) {
                let date: String = row["date"]
                out[row["currency"]] = (try Day(date), row["rate"])
            }
            return out
        }) ?? [:]
    }

    /// Цены и выплаты инструментов из T-Invest и CoinGecko. Сеть синхронная (`HTTP.live`) — вне main.
    func updateMarket() async {
        guard !marketBusy else { return }
        marketBusy = true
        defer { marketBusy = false }
        let vault = vault, today = today
        do {
            let r = try await Task.detached { try Market.refresh(vault.db, today: today, fetch: HTTP.live) }.value
            marketStatus = r.errors.isEmpty
                ? "Обновлено \(Fmt.day(today)): инструментов \(r.instruments), цен \(r.prices), выплат новых \(r.payouts)"
                : "Обновилось не всё: \(r.errors.joined(separator: "; "))"
        } catch {
            marketStatus = "Цены не обновились: \(error.localizedDescription)"
        }
    }

    private func bump() {
        revision += 1
        earliest = try? vault.db.read { try DataBounds.earliest($0) }
    }

    var today: Day { Day.today }
    var range: (from: Day, to: Day) { period.range(today: today, earliest: earliest) }

    /// Ключ перезагрузки экранов: период, валюта, данные, день.
    struct Key: Hashable { let from: Day, to: Day, currency: String, revision: Int }
    var key: Key { let r = range; return Key(from: r.from, to: r.to, currency: currency, revision: revision) }

    /// Чтение из сейфа не на main.
    func read<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        let vault = vault
        return try await Task.detached { try vault.db.read(body) }.value
    }

    /// Запись в сейф не на main (⌘K, «Обновить»). Ревизия вырастет сама через наблюдение.
    func write<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        let vault = vault
        return try await Task.detached { try vault.db.write(body) }.value
    }

    private func save<T: Encodable>(_ value: T, _ key: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: key)
    }

    private static func load<T: Decodable>(_ key: String) -> T? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
}

extension Day {
    /// Сегодня по местному календарю.
    static var today: Day {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: .now)
        return Day(y: c.year!, m: c.month!, d: c.day!)
    }

    var date: Date { Calendar.current.date(from: DateComponents(year: y, month: m, day: d))! }

    init(_ date: Date) {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        self.init(y: c.year!, m: c.month!, d: c.day!)
    }
}

/// Входные данные экрана: что грузить. Экран = `load` (ядро, синхронно) + чистое отображение.
struct ScreenContext: Sendable {
    let from: Day
    let to: Day
    let currency: String
    let today: Day
}

/// Загружает данные экрана при смене периода, валюты или данных и показывает чистое отображение.
/// Снимки экранов зовут `load` и отображение напрямую, без этого контейнера.
struct Loaded<Value: Sendable, Content: View>: View {
    @Environment(Workspace.self) private var workspace
    let load: @Sendable (Database, ScreenContext) throws -> Value
    @ViewBuilder let content: (Value) -> Content
    @State private var state: LoadState = .loading

    enum LoadState { case loading, ready(Value), failed(String) }

    var body: some View {
        Group {
            switch state {
            case .loading: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready(let value): content(value)
            case .failed(let message):
                ContentUnavailableView("Не посчитать", systemImage: "exclamationmark.triangle", description: Text(message))
            }
        }
        .task(id: workspace.key) {
            let r = workspace.range
            let context = ScreenContext(from: r.from, to: r.to, currency: workspace.currency, today: workspace.today)
            let load = load
            do {
                let value = try await workspace.read { try load($0, context) }
                state = .ready(value)
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }
}

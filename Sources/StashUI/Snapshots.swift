import AppKit
import GRDB
import StashCore
import SwiftUI

/// PNG экранов на демо-сейфе без запуска приложения (Е8). Данные — `XData.load`, отображение — `XContent`,
/// как в приложении, только без `Loaded` (в `ImageRenderer` не работают `.task` и `List`).
public enum Snapshots {
    /// «Сегодня» для снимков — фиксированное, чтобы картинки сравнивались между прогонами.
    static let today = try! Day("2026-12-04")
    static let size = CGSize(width: 1180, height: 1500)

    @MainActor
    public static func render(to dir: URL) async throws -> [URL] {
        let root = FileManager.default.temporaryDirectory.appending(path: "stash-snapshots-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try DemoGenerator.recreate(in: VaultStore(root: root), today: today.text)
        defer { try? vault.close() }
        let empty = try VaultStore(root: root).create(name: "Пустой", password: nil).0
        defer { try? empty.close() }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        func ctx(_ preset: PeriodSelection.Preset, _ currency: String = "RUB") -> ScreenContext {
            let r = PeriodSelection(preset: preset).range(today: today, earliest: try? vault.db.read { try DataBounds.earliest($0) })
            return ScreenContext(from: r.from, to: r.to, currency: currency, today: today)
        }
        func load<T>(_ f: (GRDB.Database, ScreenContext) throws -> T, _ c: ScreenContext) throws -> T {
            try vault.db.read { try f($0, c) }
        }

        var shots: [(String, AnyView, ColorScheme)] = []
        let emptyContext = ScreenContext(from: today.monthStart(), to: today, currency: "RUB", today: today)
        let emptyData = try await empty.db.read { db in
            (try FlowsData.load(.expenses)(db, emptyContext),
             try PortfolioData.load(.securities)(db, emptyContext), try PortfolioData.load(.crypto)(db, emptyContext),
             try ForecastData.load(db, emptyContext), try EventsData.load(db, emptyContext))
        }
        shots.append(("expenses-empty", AnyView(FlowsContent(data: emptyData.0)), .light))
        shots.append(("securities-empty", AnyView(PortfolioContent(data: emptyData.1)), .light))
        shots.append(("crypto-empty", AnyView(PortfolioContent(data: emptyData.2)), .dark))
        shots.append(("forecast-empty", AnyView(ForecastContent(data: emptyData.3)), .light))
        shots.append(("events-empty", AnyView(EventsContent(data: emptyData.4)), .dark))
        for (suffix, currency) in [("", "RUB"), ("-usd", "USD")] {
            shots.append(("overview\(suffix)", AnyView(OverviewContent(data: try load(OverviewData.load, ctx(.thisMonth, currency)))), .light))
            shots.append(("expenses\(suffix)", AnyView(FlowsContent(data: try load(FlowsData.load(.expenses), ctx(.lastMonth, currency)))), .light))
            shots.append(("income\(suffix)", AnyView(FlowsContent(data: try load(FlowsData.load(.income), ctx(.lastMonth, currency)))), .light))
            shots.append(("capital\(suffix)", AnyView(CapitalContent(data: try load(CapitalData.load, ctx(.year, currency)))), .light))
        }
        shots.append(("overview-dark", AnyView(OverviewContent(data: try load(OverviewData.load, ctx(.thisMonth)))), .dark))
        shots.append(("expenses-dark", AnyView(FlowsContent(data: try load(FlowsData.load(.expenses), ctx(.lastMonth)),
                                                                open: ["c:Супермаркеты"])), .dark))
        shots.append(("capital-dark", AnyView(CapitalContent(data: try load(CapitalData.load, ctx(.year)))), .dark))

        // Портфель: «Бумаги» за год с раскрытой бумагой на двух счетах, вкладка «Выплаты», «Крипта».
        let securities = try load(PortfolioData.load(.securities), ctx(.year))
        let twoAccounts = securities.all.holdings.first { $0.parts.count > 1 }.map { Set([$0.instrumentId]) } ?? []
        shots.append(("securities", AnyView(PortfolioContent(data: securities, expanded: twoAccounts)), .light))
        shots.append(("securities-payouts", AnyView(PortfolioContent(data: securities, tab: .payouts)), .light))
        shots.append(("securities-dark", AnyView(PortfolioContent(data: securities, account: securities.all.accounts.first)), .dark))
        shots.append(("securities-coupons", AnyView(PayoutsSection(data: securities).screenInsets()), .light))
        shots.append(("securities-coupons-3y", AnyView(PayoutsSection(data: securities, range: .threeYears, bucket: .quarter).screenInsets()), .dark))
        shots.append(("securities-coupons-3y-months", AnyView(PayoutsSection(data: securities, range: .threeYears).screenInsets()), .light))
        shots.append(("securities-coupons-1m", AnyView(PayoutsSection(data: securities, range: .month).screenInsets()), .light))
        let crypto = try load(PortfolioData.load(.crypto), ctx(.year))
        shots.append(("crypto", AnyView(PortfolioContent(data: crypto, expanded: Set(crypto.all.holdings.prefix(1).map(\.instrumentId)), mix: .accounts)), .light))

        // «Доходы» прошлого месяца: «Инвестиции» по классам, строки классов раскрыты по бумагам.
        shots.append(("income-investments", AnyView(FlowsContent(data: try load(FlowsData.load(.income), ctx(.lastMonth)),
                                                                 open: ["c:Облигации", "c:Акции", "c:Крипта"])), .light))

        // «+ Позиция»: докупка бумаги, которая уже есть на другом счёте (средняя пересчитывается), и монета.
        func position(_ request: PositionRequest, fill: (PositionForm) -> Void) throws -> AnyView {
            AnyView(try vault.db.read { try PositionSheet.rendered($0, today: today, request: request, fill: fill) }.padding(40))
        }
        if let shared = securities.all.holdings.first(where: { $0.parts.count > 1 }) {
            shots.append(("position-form", try position(PositionRequest(group: .securities, account: shared.parts[0].account)) {
                $0.instrument = shared.instrumentId; $0.quantity = "50"
                $0.average = shared.nominal == nil ? "100" : "97,5"
            }, .light))
        }
        shots.append(("position-form-crypto-dark", try position(PositionRequest(group: .crypto)) { _ in }, .dark))

        // События: список и карточка, форма отметки операций с тратами за даты.
        let events = try load(EventsData.load, ctx(.thisMonth))
        shots.append(("events", AnyView(EventsContent(data: events)), .light))
        shots.append(("events-dark", AnyView(EventsContent(data: events)), .dark))
        if let item = events.items.first(where: { $0.summary.opCount > 0 }) {
            let form = EventForm(marking: item, today: today)
            let (from, to) = (form.from!, form.to!)
            let candidates = try load({ db, c in try Events.candidates(db, from: from, to: to, tag: item.summary.name, in: c.currency) }, ctx(.thisMonth))
            form.setCandidates(candidates)
            shots.append(("events-form", AnyView(EventsContent(data: events, form: form)), .light))
        }

        // Прогноз: текущий месяц и один из следующих раскрыты.
        let forecast = try load(ForecastData.load, ctx(.thisMonth))
        let open = Set(forecast.months.prefix(2).map(\.month))
        shots.append(("forecast", AnyView(ForecastContent(data: forecast, expanded: open)), .light))
        // Хвост экрана («Запланированное») не влезает в кадр: отдельный снимок без месяцев.
        shots.append(("forecast-plans", AnyView(ForecastContent(data: ForecastData(months: [], plans: forecast.plans, currency: forecast.currency, today: today))), .light))
        shots.append(("forecast-dark", AnyView(ForecastContent(data: forecast)), .dark))
        // «Выплаты по активам» — внизу экрана: отдельный снимок без месяцев и планов.
        shots.append(("forecast-payouts", AnyView(ForecastContent(data: ForecastData(months: [], plans: [], payouts: forecast.payouts, currency: forecast.currency, today: today))), .light))

        // ⌘K: форма с превью на демо (ядро считает «что изменится» синхронно).
        func entry(_ request: EntryRequest, fill: (EntryForm) -> Void) throws -> AnyView {
            AnyView(try vault.db.read { try EntrySheet.rendered($0, today: today, request: request, fill: fill) }.padding(40))
        }
        shots.append(("entry-expense", try entry(EntryRequest(kind: .expense, account: "Основная карта")) {
            $0.amount = "2450"; $0.category = "Кафе и рестораны"; $0.merchant = "Кофейня «Зерно»"
        }, .light))
        shots.append(("entry-transfer-dark", try entry(EntryRequest(kind: .transfer, account: "Основная карта")) {
            $0.toAccount = "Наличные $"; $0.amount = "9300"; $0.amountTo = "100"
        }, .dark))
        shots.append(("entry-debt", try entry(EntryRequest(kind: .debt, account: "Олег")) {
            $0.amount = "5000"; $0.returned = true; $0.account = "Основная карта"
        }, .light))
        shots.append(("entry-new-account", try entry(EntryRequest(kind: .balance)) {
            $0.balanceAccount = nil; $0.newAccountName = "Вклад"; $0.newAccountClass = "deposit"; $0.newAccountCurrency = "USD"
            $0.amount = "1500"
        }, .light))
        shots.append(("entry-error", try entry(EntryRequest(kind: .expense, account: "Наличные $")) {
            $0.amount = "12.345"
        }, .light))

        var files: [URL] = []
        for (name, view, scheme) in shots {
            let url = dir.appending(path: "\(name).png")
            try png(view, scheme: scheme).write(to: url)
            files.append(url)
        }
        // Расходы за год с раскрытыми событиями в узком окне.
        let yearExpenses = try load(FlowsData.load(.expenses), ctx(.year))
        let eventRows = Set(yearExpenses.separate.events.map { "e:\($0.tag)" })
        for (name, view) in [("expenses-events-compact", AnyView(FlowsContent(data: yearExpenses, open: eventRows))),
                             ("forecast-compact", AnyView(ForecastContent(data: forecast))),
                             ("events-compact", AnyView(EventsContent(data: events)))] {
            let url = dir.appending(path: "\(name).png")
            try png(view, scheme: .light, size: CGSize(width: 640, height: 1500)).write(to: url)
            files.append(url)
        }
        let overview = try load(OverviewData.load, ctx(.thisMonth))
        for (name, width, scheme) in [("window-overview", 1340.0, ColorScheme.light),
                                      ("window-overview-dark", 1340.0, .dark),
                                      ("window-overview-compact", 760.0, .light)] {
            let window = AppChrome(section: .overview, vaultName: DemoGenerator.vaultName, isDemo: true,
                                   select: { _ in }, record: {}, lock: {}) {
                PeriodControls(preset: .thisMonth, currency: "RUB", select: { _ in }, setCurrency: { _ in })
            } content: {
                OverviewContent(data: overview)
            }
            let url = dir.appending(path: "\(name).png")
            try png(AnyView(window), scheme: scheme, size: CGSize(width: width, height: 1500)).write(to: url)
            files.append(url)
        }
        return files
    }

    @MainActor
    static func png(_ view: AnyView, scheme: ColorScheme, size: CGSize = Self.size) throws -> Data {
        let framed = view
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Color.canvas)
            .tint(.cobalt)
            .environment(\.colorScheme, scheme)
            .environment(\.locale, Locale(identifier: "ru_RU"))
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 2
        guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff), let data = rep.representation(using: .png, properties: [:]) else {
            throw APIError(.internalError, "Не отрендерить снимок")
        }
        return data
    }
}

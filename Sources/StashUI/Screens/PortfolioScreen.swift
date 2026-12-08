import Charts
import GRDB
import StashCore
import SwiftUI

/// «Бумаги» и «Крипта» (И21–И25): KPI, таблица со сведением по счетам,
/// вкладки, раскрытие по счетам, состав.
struct PortfolioData: Sendable {
    let group: Portfolio.Group
    let currency: String
    let today: Day
    /// Все счета группы.
    let all: PortfolioSummary
    /// По каждому счёту — для фильтра «Счёт».
    let byAccount: [String: PortfolioSummary]
    /// Выплаты бумаг за 12 месяцев назад и 36 вперёд (без крипты); возврат номинала — тоже.
    let payouts: [PayoutLine]

    /// От завтра на 12 месяцев вперёд.
    var upcoming: [PayoutLine] { payouts.filter { $0.payDate > today && $0.payDate < today.monthStart(12) } }

    static func load(_ group: Portfolio.Group) -> @Sendable (Database, ScreenContext) throws -> PortfolioData {
        { db, ctx in
            let all = try Portfolio.summary(db, group: group, from: ctx.from, to: ctx.to, in: ctx.currency)
            var byAccount: [String: PortfolioSummary] = [:]
            for account in all.accounts {
                byAccount[account] = try Portfolio.summary(db, group: group, from: ctx.from, to: ctx.to, in: ctx.currency, account: account)
            }
            let payouts = group == .securities
                ? try Portfolio.payouts(db, from: ctx.today.monthStart(-11), to: ctx.today.monthStart(36).previous, today: ctx.today, in: ctx.currency)
                : []
            return PortfolioData(group: group, currency: ctx.currency, today: ctx.today, all: all, byAccount: byAccount, payouts: payouts)
        }
    }
}

struct PortfolioContent: View {
    let data: PortfolioData
    @State var account: String?
    @State var tab: Tab = .general
    @State var expanded: Set<Int64> = []
    @State var mix: Mix = .first
    @State private var positionRequest: PositionRequest?
    @Environment(Workspace.self) private var workspace: Workspace?

    enum Tab: Hashable { case general, payouts, profit }
    enum Mix: Hashable { case first, accounts }

    private var crypto: Bool { data.group == .crypto }
    private var summary: PortfolioSummary { account.flatMap { data.byAccount[$0] } ?? data.all }

    var body: some View {
        content.sheet(item: $positionRequest) { request in
            if let workspace { PositionSheet(request: request).environment(workspace) }
        }
    }

    @ViewBuilder private var content: some View {
        if data.all.holdings.isEmpty {
            ScreenEmpty(title: crypto ? "Монет пока нет" : "Бумаг пока нет",
                        symbol: crypto ? "bitcoinsign.circle" : "chart.line.uptrend.xyaxis",
                        message: crypto ? "Добавьте позицию или пришлите агенту скриншот активов биржи или кошелька."
                                        : "Добавьте позицию или пришлите агенту скриншот активов брокера.") {
                Button("+ Позиция") { positionRequest = PositionRequest(group: data.group) }.buttonStyle(.outline)
            }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                kpis
                table
                if !crypto && !data.payouts.isEmpty { PayoutsSection(data: data) }
                composition
            }
            .screenInsets()
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    // MARK: KPI

    private var kpis: some View {
        let s = summary, cur = data.currency
        let invested = dec(s.invested), profit = dec(s.profit)
        let percent = invested == 0 ? "" : " (\(profit >= 0 ? "+" : "")"
            + Fmt.share(profit / invested * 100).replacingOccurrences(of: " %", with: "\u{202F}%") + ")"
        let sincePurchase = "с покупки \(Fmt.money(s.profit, cur, sign: true))\(percent) · вложено \(Fmt.money(s.invested, cur))"
        let period = Fmt.period(s.from, s.to)
        return CardRow {
            Card { Kpi(label: "Стоимость", value: Fmt.money(s.value, cur),
                       note: crypto ? sincePurchase : sincePurchase + " · деньги на счетах \(Fmt.money(s.cash, cur))") }
            Card { Kpi(label: "Прибыль · \(period)", value: Fmt.money(s.periodProfit, cur, sign: true),
                       note: crypto ? "цена монет и продажи · в «Доходах» строкой «Крипта»" : "цена открытых позиций и продажи",
                       valueColor: color(dec(s.periodProfit))) }
            if crypto {
                Card { Kpi(label: "Монеты", value: "\(s.holdings.count)",
                           note: "на \(s.accounts.count) \(s.accounts.count == 1 ? "площадке" : "площадках")") }
            } else {
                let ahead = data.upcoming.filter { $0.kind != "principal" }.compactMap { $0.amount.map(dec) }.reduce(Decimal(0), +)
                Card { Kpi(label: "Выплаты · \(period)", value: Fmt.money(s.periodPayouts, cur),
                           note: account == nil ? "на руки · впереди за 12 мес. \(Fmt.money("\(ahead)", cur))" : "на руки") }
                Card { Kpi(label: "Результат · \(period)", value: Fmt.money(s.periodResult, cur, sign: true),
                           note: "прибыль \(Fmt.money(s.periodProfit, cur, sign: true)) · выплаты \(Fmt.money(s.periodPayouts, cur, sign: true))",
                           valueColor: color(dec(s.periodResult))) }
            }
        }
    }

    // MARK: таблица

    private var table: some View {
        Card {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(crypto ? "Монеты" : "Бумаги").font(StashTypography.heading(15))
                    Text(crypto ? "одна строка на монету · раскрой, чтобы увидеть площадки" : "одна строка на бумагу · раскрой, чтобы увидеть счета")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                RefreshPricesButton()
                Button("+ Позиция") { positionRequest = PositionRequest(group: data.group, account: account) }
                    .buttonStyle(.outline)
            }
            HStack {
                PillPicker(items: [nil] + data.all.accounts.map(Optional.some), selection: $account) { $0 ?? "Все" }
                Spacer()
                if !crypto {
                    PillPicker(items: [Tab.general, .payouts, .profit], selection: $tab) {
                        switch $0 { case .general: "Общее"; case .payouts: "Выплаты"; case .profit: "Прибыль" }
                    }
                }
            }
            Text(crypto ? "CoinGecko · курс ЦБ" : "T-Invest · курс ЦБ").font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
            VStack(spacing: 0) {
                row(cells: headers.map { Cell($0) }, name: Text(crypto ? "Монета" : "Бумага"), header: true)
                ForEach(summary.holdings, id: \.instrumentId) { h in
                    let open = expanded.contains(h.instrumentId)
                    Button {
                        if open { expanded.remove(h.instrumentId) } else { expanded.insert(h.instrumentId) }
                    } label: {
                        row(cells: cells(h), name: VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption2.weight(.bold))
                                Text(h.name).font(StashTypography.instrumentName)
                            }
                            .foregroundStyle(Color.cobalt)
                            Text(subtitle(h)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        })
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if open {
                        ForEach(h.parts, id: \.account) { part in
                            row(cells: partCells(h, part), name: Text(part.account).font(.callout).foregroundStyle(.secondary).padding(.leading, 18))
                                .background(Color.well)
                        }
                    }
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.hair))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    private struct Cell {
        var main: String
        var sub: String?
        var color: Color?
        init(_ main: String, _ sub: String? = nil, _ color: Color? = nil) { (self.main, self.sub, self.color) = (main, sub, color) }
    }

    private var headers: [String] {
        if crypto { return ["Количество", "Средняя цена", "Цена", "Стоимость", "Прибыль", "Доля"] }
        switch tab {
        case .general: return ["Количество", "Средняя цена", "Цена", "Стоимость", "Прибыль", "Доля"]
        case .payouts: return ["Количество", "За период", "Следующая", "Сумма", "Стоимость", "Доля"]
        case .profit: return ["Вложено", "Стоимость", "Прибыль", "За период", "Выплаты", "Доля"]
        }
    }

    private func cells(_ h: PortfolioHolding) -> [Cell] {
        let cur = data.currency
        let share = Cell(h.share.map { Fmt.percent(String(format: "%.1f", Fmt.plot($0))) } ?? "—")
        let value = Cell(Fmt.money(h.value, cur), h.kind == "bond" ? "с НКД" : nil)
        let profit = Cell(Fmt.money(h.profit, cur, sign: true), profitPercent(h), color(dec(h.profit)))
        let quantity = Cell(Fmt.quantity(h.quantity) + (crypto ? " \(h.ticker ?? "")" : ""))
        switch crypto ? .general : tab {
        case .general:
            return [quantity, Cell(unitPrice(h, h.averagePrice, clean: false)), Cell(unitPrice(h, h.price, clean: true)), value, profit, share]
        case .payouts:
            let next = data.upcoming.first { $0.instrumentId == h.instrumentId }
            return [quantity, Cell(Fmt.money(h.periodPayouts, cur)),
                    Cell(next.map { Fmt.day($0.payDate, year: $0.payDate.y != data.today.y) } ?? "—", next.map(payoutKind)),
                    // Сумма следующей выплаты — по всем счетам; при фильтре по счёту не показываем.
                    Cell(account == nil ? next?.amount.map { (next?.status == .estimate ? "≈ " : "") + Fmt.money($0, cur) } ?? "—" : "—"), value, share]
        case .profit:
            return [Cell(Fmt.money(h.invested, cur)), value, profit, Cell(Fmt.money(h.periodResult, cur, sign: true), nil, color(dec(h.periodResult))),
                    Cell(Fmt.money(h.periodPayouts, cur)), share]
        }
    }

    private func partCells(_ h: PortfolioHolding, _ p: PortfolioHolding.Part) -> [Cell] {
        let quantity = Cell(Fmt.quantity(p.quantity) + (crypto ? " \(h.ticker ?? "")" : ""))
        let value = Cell(Fmt.money(p.value, data.currency))
        switch crypto ? .general : tab {
        case .general: return [quantity, Cell(unitPrice(h, p.averagePrice, clean: false)), Cell(""), value, Cell(""), Cell("")]
        case .payouts: return [quantity, Cell(""), Cell(""), Cell(""), value, Cell("")]
        case .profit: return [Cell(""), value, Cell(""), Cell(""), Cell(""), Cell("")]
        }
    }

    private func row(cells: [Cell], name: some View, header: Bool = false) -> some View {
        HStack(alignment: .center, spacing: 12) {
            name.frame(maxWidth: .infinity, alignment: .leading)
            ForEach(Array(cells.enumerated()), id: \.offset) { index, cell in
                VStack(alignment: .trailing, spacing: 2) {
                    Text(cell.main).foregroundStyle(cell.color ?? (header ? Color.inkSecondary : Color.ink))
                    if let sub = cell.sub { Text(sub).font(.caption).foregroundStyle(cell.color ?? .secondary) }
                }
                .frame(width: index == cells.count - 1 ? 64 : 112, alignment: .trailing)
            }
        }
        .font(header ? StashTypography.text(13, weight: 600) : StashTypography.text(14))
        .monospacedDigit()
        .lineLimit(1).minimumScaleFactor(0.8)
        .padding(.horizontal, 10).padding(.vertical, header ? 9 : 8)
        .background(header ? Color.well : .clear)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.hair).frame(height: 1) }
    }

    // MARK: состав

    private var composition: some View {
        let s = summary
        let rows: [(String, Decimal)]
        switch mix {
        case .first where crypto:
            rows = s.holdings.map { ("\($0.name) · \($0.ticker ?? "")", dec($0.value)) }
        case .first:
            var byClass: [String: Decimal] = [:]
            for h in s.holdings { byClass[h.assetClass, default: 0] += dec(h.value) }
            rows = Schema.instrumentClasses.compactMap { c in byClass[c].map { (Fmt.accountClass[c] ?? c, $0) } }
        case .accounts:
            var byAccount: [String: Decimal] = [:]
            for h in s.holdings { for p in h.parts { byAccount[p.account, default: 0] += dec(p.value) } }
            rows = s.accounts.compactMap { a in byAccount[a].map { (a, $0) } }
        }
        let total = rows.reduce(Decimal(0)) { $0 + $1.1 }
        let top = rows.map(\.1).max() ?? 1
        return Card {
            HStack {
                Text("Состав").font(StashTypography.heading(15))
                Spacer()
                PillPicker(items: [Mix.first, .accounts], selection: $mix) {
                    $0 == .first ? (crypto ? "Монеты" : "Классы") : (crypto ? "Площадки" : "Счета")
                }
            }
            VStack(spacing: 9) {
                ForEach(Array(rows.sorted { $0.1 > $1.1 }.enumerated()), id: \.offset) { index, item in
                    HStack(spacing: 12) {
                        RoundedRectangle(cornerRadius: 2).fill(Color.chart[index % Color.chart.count]).frame(width: 9, height: 9)
                        Text(item.0).frame(width: 260, alignment: .leading).lineLimit(1)
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.well)
                                Capsule().fill(Color.chart[index % Color.chart.count])
                                    .frame(width: geo.size.width * CGFloat(Fmt.plot("\(item.1)") / max(Fmt.plot("\(top)"), 1)))
                            }
                        }
                        .frame(height: 8)
                        Text(Fmt.money("\(item.1)", data.currency)).frame(width: 110, alignment: .trailing)
                        Text(total == 0 ? "—" : Fmt.share(item.1 / total * 100)).foregroundStyle(.secondary).frame(width: 56, alignment: .trailing)
                    }
                    .font(.callout).monospacedDigit()
                }
            }
        }
    }

    // MARK: оформление

    private func dec(_ text: String) -> Decimal { Decimal(string: text) ?? 0 }
    private func color(_ v: Decimal) -> Color { v < 0 ? .neg : .pos }

    private func subtitle(_ h: PortfolioHolding) -> String {
        let accounts = h.parts.map(\.account).joined(separator: ", ")
        return crypto ? accounts : "\(Fmt.accountClass[h.assetClass] ?? h.assetClass) · \(accounts)"
    }

    private func profitPercent(_ h: PortfolioHolding) -> String? {
        let invested = dec(h.invested)
        guard invested != 0 else { return nil }
        let p = dec(h.profit) / invested * 100
        return (p >= 0 ? "+" : "") + Fmt.share(p)
    }

    /// Облигация — в % номинала (у текущей цены — без НКД), остальное — деньгами в валюте бумаги.
    private func unitPrice(_ h: PortfolioHolding, _ text: String, clean: Bool) -> String {
        let value = dec(text)
        if let nominal = h.nominal.map(dec), nominal > 0 {
            let price = clean ? value - dec(h.aci ?? "0") : value
            return Fmt.share(price / nominal * 100).replacingOccurrences(of: ",0 %", with: " %")
        }
        return Fmt.price(value, h.currency)
    }

    private func payoutKind(_ p: PayoutLine) -> String {
        switch p.kind { case "coupon": "купон"; case "dividend": "дивиденды"; default: "погашение" }
    }
}

/// «Обновить цены»: то же, что ежедневная автоматика. В снимках сейфа нет — кнопка просто рисуется.
private struct RefreshPricesButton: View {
    @Environment(Workspace.self) private var workspace: Workspace?

    var body: some View {
        Button(workspace?.marketBusy == true ? "Обновляю…" : "Обновить цены") {
            Task { await workspace?.updateMarket() }
        }
        .buttonStyle(.outline)
        .disabled(workspace?.marketBusy == true)
        .help(workspace?.marketStatus ?? "Цены и выплаты из T-Invest и CoinGecko")
    }
}

struct PortfolioScreen: View {
    let group: Portfolio.Group

    var body: some View {
        Loaded(load: PortfolioData.load(group)) { data in ScrollView { PortfolioContent(data: data) } }
            .id(group)
    }
}

/// Подписи выплат — одни на «Бумагах» и в «Прогнозе».
extension PayoutLine {
    var kindTitle: String {
        switch kind { case "coupon": "Купон"; case "dividend": "Дивиденды"; default: "Погашение" }
    }

    var statusChip: (text: String, color: Color) {
        switch status {
        case .credited: ("Зачислено", .pos)
        case .scheduled: (kind == "dividend" ? "Объявлено" : "По графику", kind == "dividend" ? .pos : .cobalt)
        case .estimate: ("По текущей ставке", .warn)
        case .unknown: ("Сумма неизвестна", .secondary)
        }
    }

    /// Сумма на руки: оценка — с ≈, неизвестная — прочерк.
    func amountText(_ currency: String) -> String {
        guard let amount else { return "—" }
        return (status == .estimate ? "≈ " : "") + Fmt.money(amount, currency)
    }
}

/// «Купоны и дивиденды» на «Бумагах»: на руки после налога, без возврата номинала.
struct PayoutsSection: View {
    let data: PortfolioData
    @State var kind: String?
    @State var range: Range = .year
    @State var bucket: Bucket = .month
    @State private var hoverKey: String?

    enum Range: Hashable { case received, month, year, threeYears }
    /// `day` — только для «1 мес.», в пикере его нет.
    enum Bucket: Hashable { case day, month, quarter, year }

    /// Детализация столбцов: за месяц — по дням, иначе по выбору в пикере.
    private var step: Bucket { range == .month ? .day : bucket }

    private struct Bar: Identifiable {
        let key: String, label: String, kind: String, exact: Bool, amount: Double
        var id: String { "\(key)\(kind)\(exact)" }
    }

    private var lines: [PayoutLine] {
        let t = data.today
        return data.payouts.filter { p in
            guard p.kind != "principal", kind == nil || p.kind == kind else { return false }
            switch range {
            case .received: return p.status == .credited && p.payDate >= t.monthStart(-11)
            case .month: return p.payDate >= t.monthStart() && p.payDate < t.monthStart(1)
            case .year: return p.payDate >= t.monthStart() && p.payDate < t.monthStart(12)
            case .threeYears: return p.payDate >= t.monthStart() && p.payDate < t.monthStart(36)
            }
        }
    }

    private var months: Int { switch range { case .month: 1; case .threeYears: 36; case .received, .year: 12 } }

    var body: some View {
        let cur = data.currency, items = lines
        let value = { (p: PayoutLine) in Fmt.plot(p.amount) }
        let total = items.map(value).reduce(0, +)
        let rough = items.filter { $0.status == .estimate }.map(value).reduce(0, +)
        let coupons = items.filter { $0.kind == "coupon" }.map(value).reduce(0, +)
        let dividends = items.filter { $0.kind == "dividend" }.map(value).reduce(0, +)
        let unknown = items.filter { $0.status == .unknown }.count
        Card {
            VStack(alignment: .leading, spacing: 2) {
                Text("Купоны и дивиденды").font(StashTypography.heading(15))
                Text(range == .received ? "на руки после НДФЛ · получено за 12 месяцев" : "на руки после НДФЛ · впереди: " + (months == 1 ? "текущий месяц" : "\(months) месяцев с текущего"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                PillPicker(items: [nil, "coupon", "dividend"], selection: $kind) { $0 == "coupon" ? "Купоны" : $0 == "dividend" ? "Дивиденды" : "Все" }
                PillPicker(items: [Range.received, .month, .year, .threeYears], selection: $range) {
                    switch $0 { case .received: "Получено"; case .month: "1 мес."; case .year: "12 мес."; case .threeYears: "3 года" }
                }
                if range != .month {
                    PillPicker(items: [Bucket.month, .quarter, .year], selection: $bucket) {
                        switch $0 { case .day: "Дни"; case .month: "Месяцы"; case .quarter: "Кварталы"; case .year: "Годы" }
                    }
                }
            }
            CardRow {
                tile(range == .received ? "Получено" : "Придёт", (rough > 0 ? "≈ " : "") + money(total),
                     "\(items.count) \(plural(items.count, "выплата", "выплаты", "выплат"))" + (rough > 0 ? " · ≈ \(money(rough)) неточно" : "")
                        + (unknown > 0 ? " · \(unknown) без суммы" : ""))
                tile("В среднем в месяц", money(total / Double(months)), "за \(months) \(plural(months, "месяц", "месяца", "месяцев"))")
                tile("Купоны в месяц", money(coupons / Double(months)), "всего \(money(coupons))")
                tile("Дивиденды в месяц", money(dividends / Double(months)), "всего \(money(dividends))")
            }
            chart(items, average: total / Double(months) * Double(bucketMonths))
            table(items, total: total)
        }
    }

    private var bucketMonths: Int { switch step { case .day, .month: 1; case .quarter: 3; case .year: 12 } }

    private func tile(_ label: String, _ value: String, _ note: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(StashTypography.heading(20)).lineLimit(1).minimumScaleFactor(0.7)
            Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.well, in: .rect(cornerRadius: 12))
    }

    private func chart(_ items: [PayoutLine], average: Double) -> some View {
        // Все корзины периода — и пустые, чтобы ось шла без пропусков.
        let t = data.today
        let start = range == .received ? t.monthStart(-11) : t.monthStart()
        var keys: [(String, String)] = []
        if step == .day {
            var d = start
            while d <= start.monthEnd { keys.append(key(d)); d = d.next }
        } else {
            for i in 0..<months {
                let k = key(start.monthStart(i))
                if keys.last?.0 != k.0 { keys.append(k) }
            }
        }
        var bars: [Bar] = []
        for (k, label) in keys {
            for kind in ["coupon", "dividend"] {
                for exact in [true, false] {
                    let sum = items.filter { key($0.payDate).0 == k && $0.kind == kind && ($0.status != .estimate) == exact }
                        .map { Fmt.plot($0.amount) }.reduce(0, +)
                    bars.append(Bar(key: k, label: label, kind: kind, exact: exact, amount: sum))
                }
            }
        }
        // X — ключ корзины, не подпись: подписи месяцев без года повторяются («февр.» каждый год).
        // Домен задан явно: иначе порядок категорий берётся из марок, и полоса наведения,
        // нарисованная раньше столбцов, переставляет месяцы.
        let labels = Dictionary(keys, uniquingKeysWith: { a, _ in a })
        // 36 месяцев не влезают подписями: подписаны начала кварталов.
        // По дням — 1, 5, 10 … 30.
        let axisKeys: [String] = switch step {
        case .day: keys.map(\.0).filter { let d = Int($0.suffix(2))!; return d == 1 || d % 5 == 0 }
        case .month where keys.count > 12: keys.map(\.0).filter { ["01", "04", "07", "10"].contains($0.suffix(2)) }
        default: keys.map(\.0)
        }
        // Один-два столбца на всю ширину смотрятся как заливка.
        let width: MarkDimension = keys.count < 6 ? .fixed(56) : .automatic
        let hovered = bars.filter { $0.key == hoverKey }
        return Chart {
            if let first = hovered.first {
                RectangleMark(x: .value("Период", first.key)).foregroundStyle(Color.well)
            }
            ForEach(bars) { b in
                BarMark(x: .value("Период", b.key), y: .value("Сумма", b.amount), width: width)
                    .foregroundStyle(Color.chart[b.kind == "coupon" ? 1 : 2].opacity(b.exact ? 1 : 0.45))
            }
            if average > 0 && keys.count > 1 && step != .day {
                RuleMark(y: .value("В среднем", average))
                    .foregroundStyle(Color.inkSecondary)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .annotation(position: .top, alignment: .trailing) {
                        Text("в среднем \(money(average))").font(.caption2).foregroundStyle(.secondary)
                    }
            }
            // Подсказка — последней: аннотация марки, объявленной раньше столбцов, оказывается под ними.
            if let first = hovered.first {
                let sum = { (kind: String?) in hovered.filter { kind == nil || $0.kind == kind }.map(\.amount).reduce(0, +) }
                let rough = hovered.contains { !$0.exact && $0.amount > 0 }
                PointMark(x: .value("Период", first.key), y: .value("Сумма", sum(nil)))
                    .opacity(0)
                    .annotation(position: .top, spacing: 6, overflowResolution: tipOverflow) {
                        ChartTip {
                            Text(first.label)
                            TipValue(text: (rough ? "≈ " : "") + money(sum(nil)))
                            if sum("coupon") > 0 { Text("купоны \(money(sum("coupon")))") }
                            if sum("dividend") > 0 { Text("дивиденды \(money(sum("dividend")))") }
                        }
                    }
            }
        }
        .chartHoverX($hoverKey)
        .chartXScale(domain: keys.map(\.0))
        .chartXAxis { AxisMarks(values: axisKeys) { v in AxisValueLabel { if let k = v.as(String.self) { Text(labels[k] ?? k).font(.caption2) } } } }
        .chartYAxis(.hidden)
        .frame(height: 200)
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 14) {
                legend(1, "Купоны"); legend(2, "Дивиденды")
                Text("светлее — ≈ по текущей ставке").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.top, 6)
        }
    }

    private func legend(_ color: Int, _ text: String) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(Color.chart[color]).frame(width: 9, height: 9)
            Text(text).font(.caption)
        }
    }

    private func table(_ items: [PayoutLine], total: Double) -> some View {
        let groups = Dictionary(grouping: items) { $0.instrumentId }.values.map { ps in
            (ps[0], ps.count, ps.first { $0.payDate > data.today }, ps.map { Fmt.plot($0.amount) }.reduce(0, +), ps.contains { $0.status == .estimate })
        }.sorted { $0.3 > $1.3 }
        return VStack(spacing: 0) {
            tableRow(Text("Бумага"), ["Выплат", "Следующая", "Сумма", "В среднем в месяц", "Доля"], header: true)
            ForEach(groups, id: \.0.instrumentId) { first, count, next, sum, rough in
                tableRow(VStack(alignment: .leading, spacing: 1) {
                    Text(first.name).font(StashTypography.instrumentName)
                    Text(first.kindTitle).font(.caption).foregroundStyle(.secondary)
                }, ["\(count)", next.map { Fmt.day($0.payDate, year: $0.payDate.y != data.today.y) } ?? "—",
                    (rough ? "≈ " : "") + money(sum), money(sum / Double(months)),
                    total > 0 ? Fmt.share(Decimal(sum / total * 100)) : "—"])
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.hair))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func tableRow(_ name: some View, _ cells: [String], header: Bool = false) -> some View {
        HStack(spacing: 12) {
            name.frame(maxWidth: .infinity, alignment: .leading)
            ForEach(Array(cells.enumerated()), id: \.offset) { index, cell in
                Text(cell).frame(width: index == 3 ? 140 : index == cells.count - 1 ? 64 : 112, alignment: .trailing)
                    .foregroundStyle(header ? Color.inkSecondary : Color.ink)
            }
        }
        .font(header ? StashTypography.text(13, weight: 600) : StashTypography.text(14))
        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
        .padding(.horizontal, 10).padding(.vertical, header ? 9 : 8)
        .background(header ? Color.well : .clear)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.hair).frame(height: 1) }
    }

    /// Ключ корзины и подпись оси.
    private func key(_ d: Day) -> (String, String) {
        switch step {
        case .day:
            let f = DateFormatter()
            f.locale = Locale(identifier: "ru_RU")
            f.dateFormat = "d MMM"
            return (d.text, f.string(from: d.date))
        case .month:
            let f = DateFormatter()
            f.locale = Locale(identifier: "ru_RU")
            f.dateFormat = d.m == 1 || d == data.today.monthStart() ? "LLL yyyy" : "LLL"
            return (d.month, f.string(from: d.date))
        case .quarter: return ("\(d.y)-Q\((d.m - 1) / 3 + 1)", "\((d.m - 1) / 3 + 1) кв. \(d.y)")
        case .year: return ("\(d.y)", "\(d.y)")
        }
    }

    private func money(_ v: Double) -> String { Fmt.money(String(format: "%.2f", v), data.currency) }

}

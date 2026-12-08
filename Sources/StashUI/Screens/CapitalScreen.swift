import Charts
import GRDB
import StashCore
import SwiftUI

/// «Капитал»: KPI, разбор Δ, графики капитала и доли валют, счета (прототип: `capP`, `bridge`, `nwChart`, `shareChart`).
struct CapitalData: Sendable {
    let isEmpty: Bool
    let from: Day
    let to: Day
    let today: Day
    let decomposition: Decomposition
    /// Месяцы выбранного периода и месяц перед ним (его конец — капитал на начало, как в разборе).
    let months: [MonthPoint]
    /// Доходы и расходы выбранного периода (месяцы расширены, как в разборе).
    let income: String
    let expenses: String
    let accounts: [AccountStatus]
    /// Сводки «Бумаги» и «Крипта» на конец периода — для карточки «Портфель»; пустые не попадают.
    let portfolio: [PortfolioSummary]
    let accountGroups: [String: Portfolio.Group]

    static func load(_ db: Database, _ ctx: ScreenContext) throws -> CapitalData {
        let ledger = Ledger(db)
        let decomposition = try ledger.decomposition(from: ctx.from, to: ctx.to, in: ctx.currency)
        let earliest = try DataBounds.earliest(db)
        let months = try earliest.map { try ledger.monthly(from: max($0, ctx.from.monthStart(-1)), to: ctx.to, in: ctx.currency) } ?? []
        let selected = try ledger.monthly(from: ctx.from, to: ctx.to, in: ctx.currency)
        let sum = { (keyPath: KeyPath<MonthPoint, String>) in
            selected.reduce(Decimal(0)) { $0 + (Decimal(string: $1[keyPath: keyPath]) ?? 0) }
        }
        return CapitalData(
            isEmpty: earliest == nil, from: ctx.from, to: ctx.to, today: ctx.today, decomposition: decomposition, months: months,
            income: "\(sum(\.income))", expenses: "\(sum(\.expenses))",
            accounts: try ledger.accountsStatus(on: ctx.today, in: ctx.currency),
            portfolio: try [Portfolio.Group.securities, .crypto]
                .map { try Portfolio.summary(db, group: $0, from: ctx.from, to: ctx.to, in: ctx.currency) }
                .filter { !$0.holdings.isEmpty },
            accountGroups: try Portfolio.accountGroups(db, on: ctx.today))
    }
}

struct CapitalContent: View {
    let data: CapitalData

    var body: some View {
        if data.isEmpty {
            EmptyVault()
        } else {
            VStack(alignment: .leading, spacing: 16) {
                SectionTitle(text: "Капитал", detail: Fmt.period(data.from, data.to))
                CapitalKpis(data: data)
                if !data.portfolio.isEmpty { CapitalPortfolio(summaries: data.portfolio) }
                CapitalBridge(data: data)
                Card(title: "Капитал по месяцам", subtitle: "на конец месяца · курс ЦБ на дату") {
                    CapitalLineChart(data: data)
                }
                Card(title: "Доля валют в капитале", subtitle: "$ и ₽ по месяцам") {
                    CurrencyShareChart(data: data)
                }
                CapitalAccounts(accounts: data.accounts, currency: data.decomposition.currency, positions: data.accountGroups)
            }
            .screenInsets()
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }
}

// MARK: KPI

private struct CapitalKpis: View {
    let data: CapitalData

    var body: some View {
        let t = data.decomposition.total
        let cur = data.decomposition.currency
        let start = Decimal(string: t.capitalStart) ?? 0
        let delta = (Decimal(string: t.capitalEnd) ?? 0) - start
        let percent = start == 0 ? nil : NSDecimalNumber(decimal: delta / start * 100).doubleValue
        let income = Decimal(string: data.income) ?? 0
        let savings = Decimal(string: t.savings) ?? 0
        let deltaText = Fmt.money("\(delta)", cur, sign: true)
            + (percent.map { " · " + Fmt.percent(String(format: "%+.1f", $0)) } ?? "")
        Card {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 24, alignment: .topLeading), count: 5), alignment: .leading, spacing: 12) {
                Kpi(label: "Капитал на начало", value: Fmt.money(t.capitalStart, cur))
                Kpi(label: "Капитал на конец", value: Fmt.money(t.capitalEnd, cur), note: deltaText,
                    noteColor: delta < 0 ? .neg : .pos)
                Kpi(label: "Доходы", value: Fmt.money(data.income, cur), note: "по курсу на дату записи")
                Kpi(label: "Расходы", value: Fmt.money(data.expenses, cur), note: "вместе с событиями")
                Kpi(label: "Сбережения", value: Fmt.money(t.savings, cur),
                    note: income > 0 ? Fmt.percent(String(format: "%.0f", NSDecimalNumber(decimal: savings / income * 100).doubleValue)) + " дохода" : "доходы − расходы")
            }
        }
    }
}

// MARK: разбор изменения

private struct CapitalBridge: View {
    let data: CapitalData

    var body: some View {
        let t = data.decomposition.total
        let cur = data.decomposition.currency
        let rows = [("Сбережения (доходы − расходы)", t.savings), ("Курс доллара", t.fxEffect), ("Необъяснённое", t.unexplained)]
        let scale = max(rows.map { abs(Fmt.plot($0.1)) }.max() ?? 1, 1)
        let endLabel = data.to >= data.today ? "сейчас · \(Fmt.day(data.today))" : "на конец · \(Fmt.day(data.to, year: true))"

        Card(title: "Разбор изменения", subtitle: Fmt.period(data.from, data.to)) {
            VStack(spacing: 0) {
                BridgeEnd(label: "на начало · \(Fmt.day(data.from, year: true))", value: Fmt.money(t.capitalStart, cur), divider: false)
                Grid(horizontalSpacing: 10, verticalSpacing: 0) {
                    ForEach(rows, id: \.0) { name, text in
                        let v = Fmt.plot(text)
                        let color = v >= 0 ? Color.pos : Color.neg
                        GridRow {
                            Text(name).gridColumnAlignment(.leading)
                            BridgeTrack(share: abs(v) / scale, positive: v >= 0)
                            Text(Fmt.money(text, cur, sign: true)).fontWeight(.bold).foregroundStyle(color)
                                .gridColumnAlignment(.trailing)
                        }
                        .padding(.vertical, 7)
                    }
                }
                .font(.callout)
                BridgeEnd(label: endLabel, value: Fmt.money(t.capitalEnd, cur))
            }
            Text("Δ капитала = сбережения + курс + необъяснённое. «Необъяснённое» — то, что не покрывают записи: переоценка бумаг и крипты или забытая трата. Если цифра большая, стоит поискать.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Строка «на начало / на конец» с итогом; пунктир сверху отделяет её от полос.
private struct BridgeEnd: View {
    let label: String
    let value: String
    var divider = true

    var body: some View {
        HStack {
            Text(label).font(.callout).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.system(size: 15, weight: .bold))
        }
        .padding(.vertical, 8)
        .overlay(alignment: .top) {
            if divider { line }
        }
    }

    private var line: some View {
        Line().stroke(Color.primary.opacity(0.16), style: StrokeStyle(lineWidth: 1, dash: [3, 3])).frame(height: 1)
    }

    private struct Line: Shape {
        func path(in rect: CGRect) -> Path { Path { $0.move(to: .zero); $0.addLine(to: CGPoint(x: rect.width, y: 0)) } }
    }
}

/// Дорожка с нулём посередине: плюс растёт вправо, минус влево (до 48% ширины).
private struct BridgeTrack: View {
    let share: Double
    let positive: Bool

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let bar = w * 0.48 * share
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.06))
                Capsule().fill(positive ? Color.pos : Color.neg)
                    .frame(width: bar)
                    .offset(x: positive ? w / 2 : w / 2 - bar)
                Rectangle().fill(Color.primary.opacity(0.16)).frame(width: 1, height: 18).offset(x: w / 2)
            }
            .frame(height: 10)
            .frame(maxHeight: .infinity)
        }
        .frame(height: 18)
    }
}

// MARK: графики по месяцам

private func monthDate(_ p: MonthPoint) -> Date { p.end.date }

private let monthLabel: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "ru_RU")
    f.dateFormat = "LLL ’yy"
    return f
}()

/// Подписи оси: около шести на любой длине периода.
private func monthAxis(_ count: Int) -> some AxisContent {
    AxisMarks(values: .stride(by: .month, count: max(1, (count + 5) / 6))) { v in
        AxisValueLabel { if let d = v.as(Date.self) { Text(monthLabel.string(from: d)).font(.caption).fixedSize() } }
    }
}

/// Месяц, ближайший к дате под курсором.
private func nearestMonth(_ months: [MonthPoint], _ date: Date?) -> MonthPoint? {
    guard let date else { return nil }
    return months.min { abs($0.end.date.timeIntervalSince(date)) < abs($1.end.date.timeIntervalSince(date)) }
}

private struct CapitalLineChart: View {
    let data: CapitalData
    @State private var hoverDate: Date?

    var body: some View {
        let cur = data.decomposition.currency
        let values = data.months.map { Fmt.plot($0.capital) }
        let (lo, hi) = (values.min() ?? 0, values.max() ?? 1)
        let pad = max((hi - lo) * 0.1, 1)
        let hovered = nearestMonth(data.months, hoverDate)
        Chart {
            ForEach(data.months, id: \.month) { p in
                AreaMark(x: .value("Месяц", monthDate(p)), yStart: .value("Низ", lo - pad), yEnd: .value("Капитал", Fmt.plot(p.capital)))
                    .foregroundStyle(Color.cobalt.opacity(0.12))
                LineMark(x: .value("Месяц", monthDate(p)), y: .value("Капитал", Fmt.plot(p.capital)))
                    .foregroundStyle(Color.cobalt)
                    .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                // На коротком периоде точек мало — показываем их.
                if data.months.count <= 4 {
                    PointMark(x: .value("Месяц", monthDate(p)), y: .value("Капитал", Fmt.plot(p.capital)))
                        .foregroundStyle(Color.cobalt)
                }
            }
            if let p = hovered {
                hoverRule("Месяц", monthDate(p))
                hoverPoint(.value("Месяц", monthDate(p)), .value("Капитал", Fmt.plot(p.capital)), .cobalt)
                    .annotation(position: .top, spacing: 8, overflowResolution: tipOverflow) {
                        ChartTip {
                            TipValue(text: Fmt.money(p.capital, cur))
                            Text("на конец \(Fmt.day(p.end, year: true))")
                        }
                    }
            }
        }
        .chartHoverX($hoverDate)
        .chartYScale(domain: (lo - pad)...(hi + pad))
        .chartXScale(range: .plotDimension(endPadding: 24))
        .chartXAxis { monthAxis(data.months.count) }
        .chartYAxis {
            AxisMarks(position: .leading) { v in
                AxisGridLine().foregroundStyle(Color.hair)
                AxisValueLabel { if let d = v.as(Double.self) { Text(Fmt.compact("\(d)", cur)).font(.caption) } }
            }
        }
        .frame(height: 230)
    }
}

private struct CurrencyShareChart: View {
    let data: CapitalData
    @State private var hoverDate: Date?

    private struct Share: Identifiable {
        let date: Date
        let currency: String
        let percent: Double
        var id: String { "\(date.timeIntervalSince1970)\(currency)" }
    }

    var body: some View {
        let shares = data.months.flatMap { p -> [Share] in
            let usd = Fmt.plot(p.usdShare)
            return [Share(date: monthDate(p), currency: "$", percent: usd),
                    Share(date: monthDate(p), currency: "₽", percent: 100 - usd)]
        }
        let cur = data.decomposition.currency
        let hovered = nearestMonth(data.months, hoverDate)
        Chart {
            ForEach(shares) { s in
                AreaMark(x: .value("Месяц", s.date), y: .value("Доля", s.percent), stacking: .standard)
                    .foregroundStyle(by: .value("Валюта", s.currency))
            }
            if let p = hovered {
                let usd = Fmt.plot(p.usdShare)
                let inUsd = (Decimal(string: p.capital) ?? 0) * (Decimal(string: p.usdShare ?? "0") ?? 0) / 100
                hoverRule("Месяц", monthDate(p))
                hoverPoint(.value("Месяц", monthDate(p)), .value("Доля", usd), .usd)
                    .annotation(position: .top, spacing: 8, overflowResolution: tipOverflow) {
                        ChartTip {
                            TipValue(text: "$ \(Fmt.percent(p.usdShare)) · ₽ \(Fmt.percent(String(format: "%.1f", 100 - usd)))")
                            Text("на конец \(Fmt.day(p.end, year: true)): в $ \(Fmt.compact("\(inUsd)", cur)) из \(Fmt.compact(p.capital, cur))")
                        }
                    }
            }
        }
        .chartHoverX($hoverDate)
        .chartForegroundStyleScale(["$": Color.usd, "₽": Color.rub])
        .chartYScale(domain: 0...100)
        .chartYAxis {
            AxisMarks(position: .leading, values: [0, 25, 50, 75, 100]) { v in
                AxisGridLine().foregroundStyle(Color.hair)
                AxisValueLabel { if let d = v.as(Double.self) { Text("\(Int(d)) %").font(.caption) } }
            }
        }
        .chartXScale(range: .plotDimension(endPadding: 24))
        .chartXAxis { monthAxis(data.months.count) }
        .chartLegend(position: .top, alignment: .trailing)
        .frame(height: 190)
    }
}

// MARK: портфель

/// Короткая сводка портфеля со ссылками на «Бумаги» и «Крипту».
private struct CapitalPortfolio: View {
    let summaries: [PortfolioSummary]
    @Environment(\.openSection) private var openSection

    var body: some View {
        Card {
            HStack(alignment: .firstTextBaseline) {
                Text("Портфель").font(StashTypography.heading(15))
                Spacer()
                Text("по позициям и рыночным ценам").font(.caption).foregroundStyle(.secondary)
            }
            VStack(spacing: 8) {
                ForEach(summaries, id: \.group) { row($0) }
            }
        }
    }

    private func row(_ s: PortfolioSummary) -> some View {
        let crypto = s.group == .crypto, n = s.holdings.count
        let profit = Decimal(string: s.profit) ?? 0
        return Button { openSection(crypto ? .crypto : .securities) } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(crypto ? "Криптопортфель" : "Ценные бумаги").fontWeight(.semibold)
                    Text("\(n) \(crypto ? plural(n, "монета", "монеты", "монет") : plural(n, "бумага", "бумаги", "бумаг"))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(Fmt.money(s.value, s.currency)).fontWeight(.semibold).monospacedDigit()
                    Text("\(Fmt.money(s.profit, s.currency, sign: true)) прибыль").font(.caption.weight(.semibold)).monospacedDigit()
                        .foregroundStyle(profit < 0 ? Color.neg : profit > 0 ? Color.pos : .secondary)
                }
                Image(systemName: "chevron.right").font(.caption.weight(.bold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(Color.well, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: счета

private struct CapitalAccounts: View {
    let accounts: [AccountStatus]
    let currency: String
    /// Счета с позициями и их экран портфеля.
    var positions: [String: Portfolio.Group] = [:]

    /// Нулевые счета (ни денег, ни позиций) в таблицу не попадают; обновить их можно из ⌘K → Баланс.
    private var groups: [(cls: String, items: [AccountStatus])] {
        let shown = accounts.filter { Decimal(string: $0.balance) != 0 || Decimal(string: $0.value) != 0 }
        return Schema.accountClasses.compactMap { cls in
            let items = shown.filter { $0.accountClass == cls }
            return items.isEmpty ? nil : (cls, items)
        }
    }

    var body: some View {
        let total = accounts.reduce(Decimal(0)) { $0 + (Decimal(string: $1.value) ?? 0) }
        Card(title: "Счета", subtitle: "сейчас · \(Fmt.money("\(total)", currency)) · курс ЦБ на дату") {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(groups, id: \.cls) { group in
                    HStack {
                        Text(Fmt.accountClass[group.cls] ?? group.cls)
                        Spacer()
                        Text(Fmt.money("\(group.items.reduce(Decimal(0)) { $0 + (Decimal(string: $1.value) ?? 0) })", currency))
                            .monospacedDigit()
                    }
                    .font(StashTypography.text(12.5, weight: 600))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4).padding(.top, 12).padding(.bottom, 4)
                    ForEach(group.items, id: \.account) { AccountRow(account: $0, currency: currency, positions: positions[$0.account]) }
                }
            }
        }
    }
}

private struct AccountRow: View {
    @Environment(\.openEntry) private var openEntry
    @Environment(\.openSection) private var openSection
    let account: AccountStatus
    let currency: String
    var positions: Portfolio.Group?
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(account.account).font(StashTypography.text(13.5, weight: 600)).lineLimit(1)
                Text(account.usdt.map { "\(account.currency) · \(Fmt.quantity($0)) USDT" } ?? account.currency)
                    .font(StashTypography.text(11.5)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if positions != nil {
                Chip(text: "по позициям", color: .cobalt)
            } else {
                Chip(text: checked, color: chipColor)
            }
            VStack(alignment: .trailing, spacing: 1) {
                Text(Fmt.money(account.value, currency)).font(StashTypography.heading(15)).monospacedDigit()
                if account.currency != currency {
                    Text(Fmt.money(account.balance, account.currency))
                        .font(StashTypography.text(11.5, weight: 500)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .frame(width: 150, alignment: .trailing)
            Group {
                if let positions {
                    Button("Позиции") { openSection(positions == .crypto ? .crypto : .securities) }
                } else {
                    Button("Обновить") { openEntry(EntryRequest(kind: .balance, account: account.account)) }
                }
            }
            .buttonStyle(.rowLink)
            .frame(width: 74, alignment: .trailing)
        }
        .padding(.horizontal, 8).padding(.vertical, 9)
        .background(hovering ? Color.well : .clear, in: .rect(cornerRadius: 10))
        .onHover { hovering = $0 }
    }

    private var stale: Bool { account.daysSinceSnapshot.map { $0 > 30 } ?? true }

    /// Сегодня — зелёный, старше месяца или без сверки — жёлтый, иначе нейтральный (`.chip.ok/.warn`).
    private var chipColor: Color {
        if stale { return .warn }
        return account.daysSinceSnapshot == 0 ? .pos : .inkSecondary
    }

    private var checked: String {
        let plus = account.opsAfterSnapshot > 0
            ? " · +\(account.opsAfterSnapshot) \(plural(account.opsAfterSnapshot, "запись", "записи", "записей"))" : ""
        guard let days = account.daysSinceSnapshot else { return "сверки не было" + plus }
        return (days == 0 ? "сверка сегодня" : "сверка \(days) \(plural(days, "день", "дня", "дней")) назад") + plus
    }

}

struct CapitalScreen: View {
    var body: some View {
        Loaded(load: CapitalData.load) { data in ScrollView { CapitalContent(data: data) } }
    }
}

import Charts
import Foundation
import GRDB
import StashCore
import SwiftUI

/// «Обзор»: Состояние → Динамика → Требует внимания (прототип: `ovData`, `donut`, `paceChart`, `attention`).
struct OverviewData: Sendable {
    let today: Day
    let report: Report
    let classes: CapitalByClass
    let currencies: CurrencySplit
    /// Капитал в другой валюте (₽ ↔ $).
    let otherTotal: String
    let otherCurrency: String
    let months: [MonthPoint]
    let pace: Pace
    let comparison: Comparison
    let attention: [AttentionItem]

    var isEmpty: Bool { classes.classes.isEmpty && report.income.isEmpty && report.expenses.isEmpty }

    static func load(_ db: Database, _ ctx: ScreenContext) throws -> OverviewData {
        let ledger = Ledger(db)
        let other = ctx.currency == "RUB" ? "USD" : "RUB"
        return OverviewData(
            today: ctx.today,
            report: try ledger.report(from: ctx.from, to: ctx.to, in: ctx.currency),
            classes: try ledger.capitalByClass(on: ctx.today, in: ctx.currency),
            currencies: try ledger.currencySplit(on: ctx.today, in: ctx.currency),
            otherTotal: try ledger.capitalByClass(on: ctx.today, in: other).total,
            otherCurrency: other,
            months: try ledger.monthly(from: ctx.today.monthStart(-11), to: ctx.today, in: ctx.currency),
            pace: try ledger.pace(today: ctx.today, in: ctx.currency),
            comparison: try ledger.comparison(from: ctx.from, to: ctx.to, in: ctx.currency),
            attention: try ledger.attention(today: ctx.today))
    }
}

struct OverviewContent: View {
    let data: OverviewData

    var body: some View {
        if data.isEmpty {
            EmptyVault()
        } else {
            VStack(alignment: .leading, spacing: 20) {
                OverviewState(data: data)
                OverviewDynamics(data: data)
                OverviewAttention(items: data.attention)
            }
            .screenInsets()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct OverviewScreen: View {
    var body: some View {
        Loaded(load: OverviewData.load) { data in ScrollView { OverviewContent(data: data) } }
    }
}

// MARK: - Состояние

private struct Slice: Identifiable {
    let name: String
    let value: Double
    let share: String?
    let text: String
    let color: Color
    var id: String { name }
}

private struct OverviewState: View {
    let data: OverviewData

    /// Первые пять классов — своими цветами, хвост — одним сектором «Прочее» (в палитре шесть цветов).
    private var classSlices: [Slice] {
        let all = data.classes.classes
        let head = all.prefix(all.count > Color.chart.count ? Color.chart.count - 1 : all.count)
        var slices = head.enumerated().map { i, c in
            Slice(name: Fmt.accountClass[c.accountClass] ?? c.accountClass, value: Fmt.plot(c.value), share: c.share,
                  text: Fmt.money(c.value, data.classes.currency), color: Color.chart[i])
        }
        let tail = all.dropFirst(head.count)
        if !tail.isEmpty {
            let value = tail.reduce(Decimal(0)) { $0 + decimal($1.value) }
            let share = tail.reduce(Decimal(0)) { $0 + decimal($1.share ?? "0") }
            slices.append(Slice(name: "Прочее", value: Fmt.plot("\(value)"), share: "\(share)",
                                text: Fmt.money("\(value)", data.classes.currency), color: Color.chart[Color.chart.count - 1]))
        }
        return slices
    }

    private var currencySlices: [Slice] {
        data.currencies.parts.map { p in
            Slice(name: p.currency == "RUB" ? "Рубли" : p.currency == "USD" ? "Доллары" : p.currency, value: Fmt.plot(p.value),
                  share: p.share, text: Fmt.money(p.value, data.currencies.currency),
                  color: p.currency == "USD" ? .usd : .rub)
        }
    }

    private var usdNow: String? { data.months.last?.usdShare }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(text: "Состояние", detail: "на \(Fmt.day(data.today))")
            CardPair {
                Card(title: "Капитал по классам") {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(Fmt.money(data.classes.total, data.classes.currency))
                                .font(StashTypography.heading(34)).tracking(-1).monospacedDigit()
                                .lineLimit(1).minimumScaleFactor(0.65)
                            Text("≈ " + Fmt.money(data.otherTotal, data.otherCurrency)).font(.callout).foregroundStyle(.secondary)
                        }
                        Donut(slices: classSlices, total: data.classes.total, currency: data.classes.currency)
                    }
                }
                Card(title: "Валюты") {
                    VStack(alignment: .leading, spacing: 12) {
                        Donut(slices: currencySlices, total: data.classes.total, currency: data.classes.currency, size: 106)
                        Divider()
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Доля $ за 12 месяцев · сейчас \(Fmt.percent(usdNow))").font(.caption).foregroundStyle(.secondary)
                            UsdShareSpark(months: data.months)
                        }
                    }
                }
            }
        }
    }
}

private struct Donut: View {
    let slices: [Slice]
    let total: String
    let currency: String
    var size: CGFloat = 150

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) { chart; legend.fixedSize(horizontal: true, vertical: false) }
            VStack(alignment: .leading, spacing: 12) { chart; legend }
        }
    }

    private var chart: some View {
        Chart(slices) { s in
                SectorMark(angle: .value("Сумма", s.value), innerRadius: .ratio(0.62), angularInset: 1.5)
                    .cornerRadius(2)
                    .foregroundStyle(s.color)
                    .opacity(hovered == nil || hovered?.id == s.id ? 1 : 0.35)
            }
            .chartLegend(.hidden)
            .chartOverlay { proxy in
                GeometryReader { g in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in hover(phase, proxy, g) }
                }
            }
            .frame(width: size, height: size)
            .overlay {
                VStack(spacing: 1) {
                    if let s = hovered {
                        Text(s.text).font(.callout.weight(.semibold)).monospacedDigit()
                        Text("\(s.name) · \(Fmt.percent(s.share))").font(.caption2).foregroundStyle(.secondary)
                            .lineLimit(1).frame(maxWidth: size * 0.6)
                    } else {
                        Text(Fmt.compact(total, currency)).font(.callout.weight(.semibold)).monospacedDigit()
                        Text("всего").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .allowsHitTesting(false)
            }
    }

    @State private var hoveredId: String?
    private var hovered: Slice? { slices.first { $0.id == hoveredId } }

    /// Сектор под курсором: только на кольце, не в его дырке и не за краем.
    private func hover(_ phase: HoverPhase, _ proxy: ChartProxy, _ g: GeometryProxy) {
        guard case .active(let point) = phase, let frame = proxy.plotFrame else { hoveredId = nil; return }
        let plot = g[frame]
        let radius = min(plot.width, plot.height) / 2
        let distance = hypot(point.x - plot.midX, point.y - plot.midY)
        guard distance >= radius * 0.62, distance <= radius,
              let value = proxy.value(atAngle: proxy.angle(at: CGPoint(x: point.x - plot.minX, y: point.y - plot.minY)), as: Double.self)
        else { hoveredId = nil; return }
        var sum = 0.0
        hoveredId = slices.first { sum += $0.value; return value <= sum }?.id ?? slices.last?.id
    }

    private var legend: some View {
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                ForEach(slices) { s in
                    GridRow {
                        HStack(spacing: 6) {
                            Circle().fill(s.color).frame(width: 8, height: 8)
                            Text(s.name).lineLimit(1)
                        }
                        Text(s.text).monospacedDigit().gridColumnAlignment(.trailing)
                        Text(Fmt.percent(s.share)).monospacedDigit().foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                    }
                    .font(StashTypography.text(13))
                }
            }
    }
}

private struct UsdShareSpark: View {
    let months: [MonthPoint]

    var body: some View {
        Chart(months, id: \.month) { m in
            let share = Fmt.plot(m.usdShare)
            AreaMark(x: .value("Месяц", m.month), y: .value("Доля $", share))
                .foregroundStyle(Color.usd.opacity(0.25))
            LineMark(x: .value("Месяц", m.month), y: .value("Доля $", share))
                .foregroundStyle(Color.usd)
                .lineStyle(StrokeStyle(lineWidth: 2, lineJoin: .round))
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartYScale(domain: 0...max(1, (months.map { Fmt.plot($0.usdShare) }.max() ?? 1) * 1.15))
        .frame(height: 56)
    }
}

// MARK: - Динамика

private struct OverviewDynamics: View {
    let data: OverviewData

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(text: "Динамика", detail: Fmt.period(data.report.from, data.report.to))
            OverviewKpis(data: data)
            CardPair {
                OverviewPace(pace: data.pace, today: data.today, currency: data.report.currency)
                OverviewDrivers(comparison: data.comparison, currency: data.report.currency)
            }
        }
    }
}

private func decimal(_ text: String) -> Decimal { Decimal(string: text) ?? 0 }

/// `+12 тыс ₽` / `−3 400 ₽` для разницы.
private func signedCompact(_ value: Decimal, _ currency: String) -> String {
    (value > 0 ? "+" : "") + Fmt.compact("\(value)", currency)
}

private struct OverviewKpis: View {
    let data: OverviewData

    var body: some View {
        let c = data.comparison, cur = data.report.currency
        let prevSpent = c.expenses.reduce(Decimal(0)) { $0 + decimal($1.previous) }
        let prevEarned = c.income.reduce(Decimal(0)) { $0 + decimal($1.previous) }
        let spent = decimal(data.report.expensesTotal), earned = decimal(data.report.incomeTotal)
        let saved = decimal(data.report.net)
        let against = "к \(Fmt.period(c.previousFrom, c.previousTo))"
        CardRow {
            Card {
                Kpi(label: "Потрачено", value: Fmt.money(data.report.expensesTotal, cur),
                    note: "\(signedCompact(spent - prevSpent, cur)) \(against)",
                    noteColor: spent > prevSpent ? .neg : .pos)
            }
            Card {
                Kpi(label: "Заработано", value: Fmt.money(data.report.incomeTotal, cur),
                    note: "\(signedCompact(earned - prevEarned, cur)) \(against)",
                    noteColor: earned < prevEarned ? .neg : .pos)
            }
            Card {
                Kpi(label: "Сохранено", value: Fmt.money(data.report.net, cur),
                    note: data.report.savingsRate.map { "\(Fmt.percent($0)) дохода" } ?? "доходов за период нет",
                    noteColor: saved < 0 ? .neg : .secondary)
            }
        }
    }
}

private struct OverviewPace: View {
    let pace: Pace
    let today: Day
    let currency: String
    @State private var hoverDay: Double?

    private var delta: Decimal { decimal(pace.delta) }

    /// День месяца под курсором.
    private var hovered: Pace.Point? {
        guard let hoverDay else { return nil }
        let day = min(max(Int(hoverDay.rounded()), 1), pace.days.count)
        return pace.days.first { $0.day == day }
    }

    /// Дата дня в этом месяце (`offset` 0) или прошлом (−1); в коротком прошлом месяце — его последний день.
    private func date(_ day: Int, _ offset: Int) -> String {
        let start = today.monthStart(offset)
        return Fmt.day(Day(y: start.y, m: start.m, d: min(day, start.monthEnd.d)))
    }

    private var verdict: (text: String, color: Color, icon: String?) {
        let percent = pace.deltaPercent.map { Fmt.percent($0.replacingOccurrences(of: "-", with: "")) }
        if pace.deltaPercent == nil && decimal(pace.currentToDate) == 0 {
            return ("трат пока нет, как и в прошлом месяце к этому дню", .secondary, nil)
        }
        guard let percent else { return ("в прошлом месяце к этому дню трат не было", .secondary, nil) }
        if delta > 0 { return ("на \(percent) больше, чем в прошлом месяце к этому дню", .neg, "arrow.up.right") }
        if delta < 0 { return ("на \(percent) меньше, чем в прошлом месяце к этому дню", .pos, "arrow.down.right") }
        return ("вровень с прошлым месяцем к этому дню", .secondary, nil)
    }

    private struct Point: Identifiable {
        let series: String, day: Int, value: Double
        var id: String { "\(series)\(day)" }
    }

    private var points: [Point] {
        pace.days.flatMap { p in
            [p.current.map { Point(series: "Этот месяц", day: p.day, value: Fmt.plot($0)) },
             p.previous.map { Point(series: "Прошлый месяц", day: p.day, value: Fmt.plot($0)) }].compactMap { $0 }
        }
    }

    var body: some View {
        Card(title: "Темп трат", subtitle: "накопленные траты по дням месяца") {
            HStack(spacing: 6) {
                if let icon = verdict.icon { Image(systemName: icon) }
                Text(verdict.text)
            }
            .font(.callout.weight(.medium))
            .foregroundStyle(verdict.color)
            Chart {
                ForEach(points) { p in
                    LineMark(x: .value("День", p.day), y: .value("Траты", p.value), series: .value("Ряд", p.series))
                        .foregroundStyle(by: .value("Ряд", p.series))
                        .lineStyle(StrokeStyle(lineWidth: p.series == "Этот месяц" ? 2.75 : 2, lineJoin: .round))
                }
                if let h = hovered {
                    let current = h.current.map(Fmt.plot), previous = h.previous.map(Fmt.plot)
                    hoverRule("День", h.day)
                    if let previous { hoverPoint(.value("День", h.day), .value("Траты", previous), .secondary) }
                    if let current { hoverPoint(.value("День", h.day), .value("Траты", current), .cobalt) }
                    PointMark(x: .value("День", h.day), y: .value("Траты", max(current ?? 0, previous ?? 0)))
                        .opacity(0)
                        .annotation(position: .top, spacing: 10, overflowResolution: tipOverflow) {
                            ChartTip {
                                Text("День \(h.day)")
                                if let c = h.current {
                                    TipValue(text: Fmt.money(c, currency))
                                    Text("этот месяц · \(date(h.day, 0))")
                                }
                                if let p = h.previous {
                                    TipValue(text: Fmt.money(p, currency), color: .inkSecondary)
                                    Text("прошлый · \(date(h.day, -1))")
                                }
                            }
                        }
                }
            }
            .chartHoverX($hoverDay)
            .chartForegroundStyleScale(["Этот месяц": Color.cobalt, "Прошлый месяц": Color.secondary])
            .chartLegend(position: .bottom, alignment: .leading)
            .chartXScale(domain: 1...max(2, pace.days.count))
            .chartXAxis { AxisMarks(values: .automatic(desiredCount: 7)) { AxisValueLabel() } }
            .chartYAxis {
                AxisMarks(position: .leading) { v in
                    AxisGridLine()
                    AxisValueLabel { if let d = v.as(Double.self) { Text(Fmt.compact("\(d)", currency)) } }
                }
            }
            .frame(height: 210)
        }
    }
}

private struct OverviewDrivers: View {
    let comparison: Comparison
    let currency: String

    var body: some View {
        let rows = Array(comparison.expenses.filter { decimal($0.delta) != 0 }.prefix(5))
        let biggest = rows.map { abs(Fmt.plot($0.delta)) }.max() ?? 1
        Card(title: "Что отличается",
             subtitle: "расходы по категориям, \(Fmt.period(comparison.previousFrom, comparison.previousTo)) → сейчас") {
            if rows.isEmpty {
                Text("Нет данных для сравнения").font(.callout).foregroundStyle(.secondary)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                    ForEach(rows, id: \.category) { r in
                        let d = decimal(r.delta)
                        GridRow {
                            Text(r.category).lineLimit(1).frame(width: 130, alignment: .leading)
                            GeometryReader { g in
                                Capsule().fill(d > 0 ? Color.neg : Color.pos)
                                    .frame(width: max(4, g.size.width * abs(Fmt.plot(r.delta)) / biggest), height: 8)
                                    .frame(maxHeight: .infinity)
                            }
                            .frame(height: 16)
                            Text(signedCompact(d, currency)).monospacedDigit()
                                .foregroundStyle(d > 0 ? Color.neg : Color.pos)
                                .gridColumnAlignment(.trailing)
                        }
                        .font(.callout)
                    }
                }
                Text("Красное: потратили больше, зелёное: меньше.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Требует внимания

private struct OverviewAttention: View {
    let items: [AttentionItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(text: "Требует внимания")
            Card {
                if items.isEmpty {
                    Label("Всё в порядке", systemImage: "checkmark.circle")
                        .font(.callout).foregroundStyle(Color.pos)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 345), spacing: 8)], spacing: 8) {
                        ForEach(items.indices, id: \.self) { index in
                            AttentionRow(item: items[index])
                        }
                    }
                }
            }
        }
    }
}

private struct AttentionRow: View {
    @Environment(\.openEntry) private var openEntry
    @Environment(\.openSection) private var openSection
    @Environment(\.openSettings) private var openSettings
    let item: AttentionItem

    private var style: (icon: String, color: Color, caption: String) {
        switch item.rule {
        case .staleBalance: ("clock", .warn, "давняя сверка")
        case .oldDebt: ("person.crop.circle.badge.exclamationmark", .neg, "долг старше 30 дней")
        case .incomeLate: ("calendar.badge.exclamationmark", .cobalt, "непришедший доход")
        case .paceHigh: ("arrow.up.right", .neg, "превышение темпа")
        case .unexplainedHigh: ("questionmark.circle", .warn, "большое необъяснённое")
        case .sourceError: ("antenna.radiowaves.left.and.right.slash", .warn, "источник цен")
        }
    }

    private var button: String {
        switch item.action.kind {
        case .balance: "Обновить"
        case .debt: "Записать"
        case .capital: "Разбор"
        case .expenses: "Расходы"
        case .income: "Доходы"
        case .sources: "Настройки"
        }
    }

    private func act() {
        switch item.action.kind {
        case .balance: openEntry(EntryRequest(kind: .balance, account: item.action.account))
        case .debt: openEntry(EntryRequest(kind: .debt, account: item.action.account))
        case .capital: openSection(.capital)
        case .expenses: openSection(.expenses)
        case .income: openSection(.income)
        case .sources: openSettings()
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: style.icon)
                .font(.callout.weight(.semibold))
                .foregroundStyle(style.color)
                .frame(width: 28, height: 28)
                .background(style.color.opacity(0.14), in: .rect(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.callout.weight(.semibold))
                Text(item.detail).font(.caption).foregroundStyle(.secondary)
                Text("авто · \(style.caption)").font(.caption2).italic().foregroundStyle(.tertiary)
            }
            Spacer(minLength: 8)
            Button(button, action: act).buttonStyle(.action)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(10)
        .background(Color.well, in: .rect(cornerRadius: 12))
    }
}

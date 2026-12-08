import Foundation
import GRDB
import StashCore
import SwiftUI

/// «Расходы» и «Доходы»: таблица категорий за период (прототип: `xtable`).
enum FlowKind: Sendable { case expenses, income }

struct FlowsData: Sendable {
    /// Запись «точность: месяц» (`PeriodEntry`): без операций; тег — первый по id, как в отчёте.
    struct MonthEntry: Sendable {
        let category: String
        let tag: String?
    }

    let kind: FlowKind
    let isEmpty: Bool
    let currency: String
    let from: Day
    let to: Day
    let previousFrom: Day
    let previousTo: Day
    /// Отчёты: «всё по категориям» и «события отдельно» за период и за предыдущий отрезок (Е2).
    let report: Report
    let separate: Report
    let previous: Report
    let previousSeparate: Report
    /// Операции периода (расходы и возвраты либо доходы) по имени категории.
    let ops: [String: [OperationRow]]
    let monthEntries: [MonthEntry]
    /// Доходы: строки «Инвестиций» по бумагам — результат за период из сводок портфеля, по строке класса.
    var investments: [String: [(category: String, amount: Decimal)]] = [:]

    static func load(_ kind: FlowKind) -> @Sendable (Database, ScreenContext) throws -> FlowsData {
        { db, ctx in
            let ledger = Ledger(db)
            let comparison = try ledger.comparison(from: ctx.from, to: ctx.to, in: ctx.currency)
            let (pf, pt) = (comparison.previousFrom, comparison.previousTo)
            let kinds: Set<String> = kind == .expenses ? ["expense", "refund"] : ["income"]
            let ops = try Queries.ops(db, from: ctx.from, to: ctx.to).filter { kinds.contains($0.kind) }
            let entries = try Row.fetchAll(db, sql: """
                SELECT c.name AS category,
                       (SELECT t.name FROM period_entry_tag x JOIN tag t ON t.id = x.tag_id
                         WHERE x.period_entry_id = p.id ORDER BY t.id LIMIT 1) AS tag
                FROM period_entry p JOIN category c ON c.id = p.category_id
                WHERE c.kind = ? AND p.to_date >= ? AND p.to_date <= ?
                """, arguments: [kind == .expenses ? "expense" : "income", ctx.from.text, ctx.to.text])
            return FlowsData(
                kind: kind, isEmpty: try DataBounds.earliest(db) == nil, currency: ctx.currency,
                from: ctx.from, to: ctx.to, previousFrom: pf, previousTo: pt,
                report: try ledger.report(from: ctx.from, to: ctx.to, in: ctx.currency),
                separate: try ledger.report(from: ctx.from, to: ctx.to, in: ctx.currency, eventsSeparate: true),
                previous: try ledger.report(from: pf, to: pt, in: ctx.currency),
                previousSeparate: try ledger.report(from: pf, to: pt, in: ctx.currency, eventsSeparate: true),
                ops: Dictionary(grouping: ops) { $0.category ?? "Без категории" },
                monthEntries: entries.map { MonthEntry(category: $0["category"], tag: $0["tag"]) },
                investments: kind == .expenses ? [:] : try investments(db, ctx))
        }
    }
}

extension FlowsData {
    fileprivate static func investments(_ db: Database, _ ctx: ScreenContext) throws -> [String: [(category: String, amount: Decimal)]] {
        var out: [String: [(category: String, amount: Decimal)]] = [:]
        for group in [Portfolio.Group.securities, .crypto] {
            for h in try Portfolio.summary(db, group: group, from: ctx.from, to: ctx.to, in: ctx.currency).holdings {
                let amount = dec(h.periodResult)
                guard amount != 0, let line = Ledger.classLines[h.assetClass] else { continue }
                out[line, default: []].append((h.name, amount))
            }
        }
        return out.mapValues { $0.sorted { abs($0.amount) > abs($1.amount) } }
    }
}

// MARK: модель таблицы

private struct FlowRow: Identifiable {
    let id: String
    let title: String
    let amount: Decimal
    let previous: Decimal
    let monthEntries: Int
    let ops: [OperationRow]
    /// Для события: траты по категориям.
    let breakdown: [(category: String, amount: Decimal)]
    var isEvent: Bool { id.hasPrefix("e:") }
}

private struct FlowGroup: Identifiable {
    let title: String
    let rows: [FlowRow]
    var foldable = false
    var id: String { title }
    var sum: Decimal { rows.reduce(0) { $0 + $1.amount } }
}

private func dec(_ text: String) -> Decimal { Decimal(string: text) ?? 0 }

extension FlowsData {
    /// По бумагам; разница со строкой — бумаги, проданные к концу периода (их нет в сводке).
    private func investmentBreakdown(_ name: String, group: String, amount: Decimal) -> [(category: String, amount: Decimal)] {
        guard group == Ledger.investmentGroup, var parts = investments[name], !parts.isEmpty else { return [] }
        let rest = amount - parts.reduce(Decimal(0)) { $0 + $1.amount }
        if abs(rest) >= 1 { parts.append(("проданные за период", rest)) }
        return parts
    }

    fileprivate func groups(eventsSeparate: Bool) -> [FlowGroup] {
        let separate = eventsSeparate && kind == .expenses
        let (cur, prev) = separate ? (self.separate, previousSeparate) : (report, previous)
        let lines = kind == .expenses ? cur.expenses : cur.income
        let prevLines = kind == .expenses ? prev.expenses : prev.income
        let eventTags = Set(cur.events.map(\.tag))

        let prevAmount = Dictionary(prevLines.map { ($0.category, dec($0.amount)) }, uniquingKeysWith: +)
        let amounts = Dictionary(lines.map { ($0.category, dec($0.amount)) }, uniquingKeysWith: +)
        var groupOf: [String: String] = [:]
        for l in prevLines + lines { groupOf[l.category] = l.group }

        var rows: [String: [FlowRow]] = [:]
        for name in Set(amounts.keys).union(prevAmount.keys) {
            let (amount, previous) = (amounts[name] ?? 0, prevAmount[name] ?? 0)
            guard amount != 0 || previous != 0 else { continue }
            let ops = (self.ops[name] ?? []).filter { !separate || $0.tags.isEmpty }.sorted { $0.date > $1.date }
            let months = monthEntries.filter { $0.category == name && (!separate || $0.tag == nil) }.count
            rows[groupOf[name]!, default: []].append(
                FlowRow(id: "c:\(name)", title: name, amount: amount, previous: previous, monthEntries: months, ops: ops,
                        breakdown: investmentBreakdown(name, group: groupOf[name]!, amount: amount)))
        }
        let order = Dictionary(uniqueKeysWithValues: Ledger.investmentLineOrder.enumerated().map { ($1, $0) })
        var groups = rows.map { group, rows in
            FlowGroup(title: group, rows: group == Ledger.investmentGroup
                ? rows.sorted { (order[$0.title] ?? order.count, $0.title) < (order[$1.title] ?? order.count, $1.title) }
                : rows.sorted { ($0.amount, $1.title) > ($1.amount, $0.title) })
        }
            .sorted { ($0.sum, $1.title) > ($1.sum, $0.title) }

        if separate {
            let prevEvents = Dictionary(prev.events.map { ($0.tag, dec($0.amount)) }, uniquingKeysWith: +)
            let allOps = ops.values.joined()
            let events = Set(eventTags).union(prevEvents.keys).compactMap { tag -> FlowRow? in
                let event = cur.events.first { $0.tag == tag }
                let (amount, previous) = (event.map { dec($0.amount) } ?? 0, prevEvents[tag] ?? 0)
                guard amount != 0 || previous != 0 else { return nil }
                let tagged = allOps.filter { op in op.tags.first { eventTags.contains($0) } == tag }
                    .sorted { $0.date > $1.date }
                return FlowRow(id: "e:\(tag)", title: tag, amount: amount, previous: previous,
                               monthEntries: monthEntries.filter { $0.tag == tag }.count, ops: tagged,
                               breakdown: (event?.categories ?? []).map { ($0.category, dec($0.amount)) })
            }
            if !events.isEmpty {
                groups.append(FlowGroup(title: "Разовые · события",
                                        rows: events.sorted { ($0.amount, $1.title) > ($1.amount, $0.title) }, foldable: true))
            }
        }
        return groups
    }
}

// MARK: отображение

struct FlowsContent: View {
    let data: FlowsData
    @Environment(\.displayScale) private var displayScale
    @State private var eventsSeparate = true
    @State private var eventsFolded = false
    @State private var open: Set<String>

    private static let amountWidth: CGFloat = 120
    private static let shareWidth: CGFloat = 130
    private static let deltaWidth: CGFloat = 130

    /// `open` — раскрытые строки (`"c:<категория>"`); по умолчанию первая.
    init(data: FlowsData, open: Set<String>? = nil) {
        self.data = data
        let first = data.groups(eventsSeparate: true).first?.rows.first?.id
        _open = State(initialValue: open ?? first.map { [$0] } ?? [])
    }

    private var isExpenses: Bool { data.kind == .expenses }
    private var report: Report { data.report }

    var body: some View {
        if data.isEmpty {
            EmptyVault()
        } else {
            let groups = data.groups(eventsSeparate: eventsSeparate)
            VStack(alignment: .leading, spacing: 16) {
                header
                if groups.isEmpty {
                    Text("За период записей нет").foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 200)
                } else {
                    kpis(groups)
                    table(groups)
                    footnote
                }
            }
            .screenInsets()
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    // MARK: шапка

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(isExpenses ? "Расходы" : "Доходы").font(.title2.weight(.semibold))
            Text(Fmt.period(data.from, data.to)).font(.callout).foregroundStyle(.secondary)
            if report.monthPrecision {
                chip("точность: месяц")
            }
            Spacer()
            if isExpenses { modeToggle }
        }
    }

    private var modeToggle: some View {
        HStack(spacing: 2) {
            ForEach([(true, "События отдельно"), (false, "Всё по категориям")], id: \.0) { value, title in
                Button { eventsSeparate = value } label: {
                    Text(title).font(.callout)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(eventsSeparate == value ? Color.cobalt : .clear, in: RoundedRectangle(cornerRadius: 6))
                        .foregroundStyle(eventsSeparate == value ? Color.white : Color.primary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }

    private func chip(_ text: String, color: Color = .warn) -> some View {
        Text(text).font(.caption2.weight(.medium)).foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule())
    }

    // MARK: плитки

    private func kpis(_ groups: [FlowGroup]) -> some View {
        let all = groups.flatMap(\.rows)
        let total = dec(isExpenses ? report.expensesTotal : report.incomeTotal)
        let previousTotal = dec(isExpenses ? data.previous.expensesTotal : data.previous.incomeTotal)
        let top = all.max { $0.amount < $1.amount }
        let events = data.separate.events.reduce(Decimal(0)) { $0 + dec($1.amount) }
        let diff = total - previousTotal
        return CardRow {
            Card {
                Kpi(label: isExpenses ? "Потрачено" : "Получено", value: money(total),
                    note: "\(signed(diff, compact: true)) \(previousLabel)",
                    noteColor: color(for: diff))
            }
            if isExpenses {
                Card {
                    Kpi(label: "Из них события", value: money(events),
                        note: "в отдельной группе" + (total > 0 ? " · \(share(events, of: total))" : ""))
                }
            } else if let invest = groups.first(where: { $0.title == Ledger.investmentGroup }) {
                // Макет v4: результат инвестиций — отдельной плиткой, классы перечислены по порядку строк.
                let classes = invest.rows.filter { $0.amount != 0 && $0.title != Ledger.investmentRemainderTitle }.map { $0.title.lowercased() }
                Card {
                    Kpi(label: "Инвестиции", value: money(invest.sum),
                        note: classes.joined(separator: ", ") + (total != 0 ? " · \(share(invest.sum, of: total))" : ""),
                        valueColor: invest.sum < 0 ? .neg : .ink)
                }
            } else {
                Card {
                    Kpi(label: "Норма сбережений", value: Fmt.percent(report.savingsRate),
                        note: "сбережения \(Fmt.money(report.net, data.currency))")
                }
            }
            Card {
                Kpi(label: isExpenses ? "Крупнейшая строка" : "Главный источник", value: top?.title ?? "—",
                    note: top.map { money($0.amount) + (total > 0 ? " · \(share($0.amount, of: total))" : "") })
            }
        }
    }

    /// Е2: «к октябрю» для целого месяца, «к 1–3 октября» для отрезка внутри месяца, иначе даты.
    private var previousLabel: String {
        let (f, t) = (data.previousFrom, data.previousTo)
        let dative = ["январю", "февралю", "марту", "апрелю", "маю", "июню", "июлю", "августу", "сентябрю", "октябрю", "ноябрю", "декабрю"]
        let genitive = ["января", "февраля", "марта", "апреля", "мая", "июня", "июля", "августа", "сентября", "октября", "ноября", "декабря"]
        if f.d == 1, t == t.monthEnd, f.month == t.month { return "к \(dative[f.m - 1])" }
        if f.month == t.month { return "к \(f.d)–\(t.d) \(genitive[f.m - 1])" }
        return "к \(Fmt.period(f, t))"
    }

    // MARK: таблица

    private func table(_ groups: [FlowGroup]) -> some View {
        let total = groups.reduce(Decimal(0)) { $0 + $1.sum }
        let zero = money(0)
        return VStack(spacing: 0) {
            columnHeader
            ForEach(groups) { group in
                let visibleRows = group.rows.filter { row in
                    group.title != Ledger.investmentGroup || row.title != Ledger.investmentRemainderTitle
                        || money(abs(row.amount)) != zero || money(abs(row.previous)) != zero
                }
                if !visibleRows.isEmpty {
                    groupHeader(group)
                    if !(group.foldable && eventsFolded) {
                        ForEach(visibleRows) { row in
                            rowView(row, total: total)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .background(Color.surface, in: RoundedRectangle(cornerRadius: 16))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.hair).allowsHitTesting(false))
    }

    private var tableRule: some View {
        Rectangle().fill(Color.hair).frame(height: 1 / displayScale).allowsHitTesting(false)
    }

    private var columnHeader: some View {
        HStack(spacing: 12) {
            Text("Категория").frame(maxWidth: .infinity, alignment: .leading)
            Text("Сумма").frame(width: Self.amountWidth, alignment: .trailing)
            Text("Доля").frame(width: Self.shareWidth, alignment: .leading)
            Text("К пред. периоду").frame(width: Self.deltaWidth, alignment: .trailing)
        }
        .font(StashTypography.text(12, weight: 600)).foregroundStyle(Color.inkSecondary)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background { Rectangle().fill(Color.well) }
    }

    @ViewBuilder
    private func groupHeader(_ group: FlowGroup) -> some View {
        let content = HStack(spacing: 8) {
            if group.foldable { chevron(open: !eventsFolded) }
            Text(group.title)
            if group.foldable && eventsFolded {
                Text("· \(group.rows.count) свёрнуто").font(StashTypography.text(12)).foregroundStyle(.secondary)
            }
            Spacer()
            Text(money(group.sum)).monospacedDigit()
        }
        .font(StashTypography.text(12.5, weight: 700)).foregroundStyle(Color.inkSecondary)
        .padding(.horizontal, 16).padding(.vertical, 9)
        .background { Rectangle().fill(Color.well) }
        .overlay(alignment: .top) { tableRule }
        if group.foldable {
            Button { eventsFolded.toggle() } label: { content.contentShape(Rectangle()) }.buttonStyle(.plain)
        } else {
            content
        }
    }

    private func chevron(open: Bool) -> some View {
        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 12)
    }

    private func rowView(_ row: FlowRow, total: Decimal) -> some View {
        let isOpen = open.contains(row.id)
        return VStack(spacing: 0) {
            Button {
                if isOpen { open.remove(row.id) } else { open.insert(row.id) }
            } label: {
                HStack(spacing: 12) {
                    HStack(spacing: 8) {
                        chevron(open: isOpen)
                        Text(row.title).font(StashTypography.text(13.5, weight: 600)).lineLimit(1)
                        if row.monthEntries > 0 { chip("точность: месяц") }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text(money(row.amount)).font(StashTypography.heading(14.5)).tracking(-0.15)
                        .monospacedDigit().foregroundStyle(row.amount < 0 ? Color.neg : .ink)
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .frame(width: Self.amountWidth, alignment: .trailing)
                    shareBar(row.amount, total: total).frame(width: Self.shareWidth, alignment: .leading)
                    deltaView(row).frame(width: Self.deltaWidth, alignment: .trailing)
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if isOpen { drilldown(row) }
        }
        .overlay(alignment: .top) { tableRule }
    }

    private func shareBar(_ amount: Decimal, total: Decimal) -> some View {
        let fraction = total > 0 && amount > 0 ? min(1, NSDecimalNumber(decimal: amount / total).doubleValue) : 0
        return HStack(spacing: 8) {
            GeometryReader { proxy in
                Capsule().fill(Color.well)
                    .overlay(alignment: .leading) {
                        Capsule().fill(data.currency == "USD" ? Color.usd : Color.rub)
                            .frame(width: proxy.size.width * fraction)
                    }
            }
            .frame(height: 7)
            Text(fraction > 0 ? share(amount, of: total) : "—")
                .font(StashTypography.text(12.5)).foregroundStyle(Color.inkSecondary).monospacedDigit()
                .frame(width: 50, alignment: .trailing)
        }
    }

    private func deltaView(_ row: FlowRow) -> some View {
        let diff = row.amount - row.previous
        return VStack(alignment: .trailing, spacing: 1) {
            if row.amount == 0 && row.previous == 0 {
                Text("—").foregroundStyle(.secondary)
            } else {
                Text(row.previous == 0 ? "новое" : (diff < 0 ? "−" : "+") + share(abs(diff), of: abs(row.previous)))
                    .font(StashTypography.text(13, weight: 600)).foregroundStyle(color(for: diff))
                Text(signed(diff, compact: true)).font(StashTypography.text(11.5)).foregroundStyle(Color.inkSecondary)
            }
        }
        .font(StashTypography.text(13)).monospacedDigit()
    }

    // MARK: раскрытие строки

    private func drilldown(_ row: FlowRow) -> some View {
        let shown = row.ops.prefix(6)
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(row.breakdown, id: \.category) { part in
                HStack {
                    Text(part.category).font(StashTypography.instrumentName).foregroundStyle(Color.inkSecondary)
                    Spacer()
                    Text(money(part.amount)).font(StashTypography.text(12.5, weight: 700)).monospacedDigit()
                }
                .padding(.vertical, 7)
            }
            ForEach(Array(shown), id: \.id) { op in
                opView(op, in: row)
                    .overlay(alignment: .top) {
                        if !row.breakdown.isEmpty || op.id != shown.first?.id { tableRule }
                    }
            }
            if row.ops.count > 6 {
                Text("…и ещё \(row.ops.count - 6) \(plural(row.ops.count - 6, "операция", "операции", "операций"))")
                    .padding(.vertical, 7).overlay(alignment: .top) { tableRule }
            }
            if row.monthEntries > 0 {
                Label("из таблицы, без операций · \(row.monthEntries) \(plural(row.monthEntries, "запись", "записи", "записей"))",
                      systemImage: "clock")
                    .padding(.vertical, 7)
            }
            if row.ops.isEmpty && row.monthEntries == 0 && row.breakdown.isEmpty {
                Text("операций нет").padding(.vertical, 7)
            }
        }
        .font(StashTypography.text(12)).foregroundStyle(Color.inkSecondary)
        .padding(.leading, 42).padding(.trailing, 16).padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { Rectangle().fill(Color.well) }
        .overlay(alignment: .top) { tableRule }
    }

    private func opView(_ op: OperationRow, in row: FlowRow) -> some View {
        let date = (try? Day(op.date)).map { Fmt.day($0) } ?? op.date
        let title = op.merchant ?? op.note ?? op.bankCategory ?? "—"
        let amount = isExpenses ? (op.amount.hasPrefix("-") ? String(op.amount.dropFirst()) : "-" + op.amount) : op.amount
        return HStack(spacing: 10) {
            Text(date).foregroundStyle(Color.inkSecondary).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.85)
                .frame(width: 58, alignment: .leading)
            HStack(spacing: 6) {
                Text(title).font(StashTypography.text(12.5, weight: 600)).foregroundStyle(Color.ink).lineLimit(1)
                if !row.isEvent { ForEach(op.tags, id: \.self) { chip("#\($0)") } }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(row.isEvent ? "\(op.account) → \(op.category ?? "Без категории")" : op.account)
                .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            Text(Fmt.money(amount, op.currency, cents: hasCents(amount))).monospacedDigit()
                .font(StashTypography.text(12.5, weight: 700)).foregroundStyle(Color.ink)
                .lineLimit(1).minimumScaleFactor(0.8)
                .frame(width: Self.amountWidth, alignment: .trailing)
        }
        .font(StashTypography.text(12.5)).padding(.vertical, 7)
    }

    private var footnote: some View {
        Text(isExpenses
             ? "Переводы между своими счетами в расходы не входят, возвраты уменьшают исходную трату. "
                 + (eventsSeparate ? "Траты с тегом собраны в событиях, категории показывают обычные траты. Группу событий можно свернуть."
                                   : "Траты событий лежат в своих категориях и помечены тегом.")
             : "Доход с тегом остаётся в своей категории. Отрицательный результат брокера уменьшает доход группы.")
            .font(.caption).foregroundStyle(.secondary)
    }

    // MARK: числа

    private func money(_ value: Decimal) -> String {
        Fmt.money(value.description, data.currency, cents: data.currency == "USD")
    }

    private func signed(_ value: Decimal, compact: Bool) -> String {
        value == 0 ? "0" : (value < 0 ? "−" : "+") + Fmt.compact(abs(value).description, data.currency)
    }

    private func share(_ part: Decimal, of whole: Decimal) -> String {
        guard whole != 0 else { return "—" }
        var (value, rounded) = (part / whole * 100, Decimal())
        NSDecimalRound(&rounded, &value, 0, .plain)
        return Fmt.percent(rounded.description)
    }

    /// Рост расходов — плохо, рост доходов — хорошо.
    private func color(for diff: Decimal) -> Color {
        guard diff != 0 else { return .secondary }
        return (diff > 0) == !isExpenses ? .pos : .neg
    }

    private func hasCents(_ text: String) -> Bool {
        guard let value = Decimal(string: text) else { return false }
        var (v, rounded) = (value, Decimal())
        NSDecimalRound(&rounded, &v, 0, .plain)
        return rounded != value
    }

}

struct FlowsScreen: View {
    let kind: FlowKind
    var body: some View {
        Loaded(load: FlowsData.load(kind)) { data in ScrollView { FlowsContent(data: data) } }
    }
}

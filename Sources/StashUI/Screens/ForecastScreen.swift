import GRDB
import StashCore
import SwiftUI

/// «Прогноз»: 4 месяца, запас на непредвиденное, детали по месяцам, запланированное (прототип: `VR.forecast`).
struct ForecastData: Sendable {
    let months: [ForecastMonth]
    /// Планы, заведённые вручную (`source == plan`); купоны брокера в список не попадают.
    let plans: [PlannedInfo]
    /// Выплаты по бумагам на 12 месяцев с текущего, с возвратом номинала (карточка «Выплаты по активам»).
    var payouts: [PayoutLine] = []
    let currency: String
    let today: Day

    var hasMonthlyData: Bool {
        months.contains {
            !$0.income.isEmpty || !$0.payouts.isEmpty || !$0.regular.isEmpty || !$0.planned.isEmpty
                || !$0.baseline.isEmpty || (Decimal(string: $0.eventsAverage) ?? 0) != 0
                || ($0.spentToDate.flatMap { Decimal(string: $0) } ?? 0) != 0
        }
    }

    /// Период экрана не влияет: прогноз всегда от сегодня.
    static func load(_ db: Database, _ ctx: ScreenContext) throws -> ForecastData {
        ForecastData(months: try Forecast.months(db, today: ctx.today, in: ctx.currency),
                     plans: try Planned.list(db).filter { $0.source == "plan" }.sorted { ($0.date ?? "", $0.id) < ($1.date ?? "", $1.id) },
                     payouts: try Portfolio.payouts(db, from: ctx.today.monthStart(), to: ctx.today.monthStart(12).previous, today: ctx.today, in: ctx.currency),
                     currency: ctx.currency, today: ctx.today)
    }
}

private let ru = Locale(identifier: "ru_RU")

/// Дата `YYYY-MM-…` → текст по маске (`LLLL yyyy`, `LLL`).
private func format(_ text: String, _ mask: String) -> String {
    let f = DateFormatter()
    f.locale = ru
    f.dateFormat = mask
    return (try? Day(String(text.prefix(7)) + "-01")).map { f.string(from: $0.date) } ?? text
}

private func sum(_ lines: [ForecastLine]) -> String {
    "\(lines.reduce(Decimal(0)) { $0 + (Decimal(string: $1.amount) ?? 0) })"
}

// MARK: экран

struct ForecastContent: View {
    let data: ForecastData
    /// Нет в снимках: там удаление не нужно.
    var workspace: Workspace?
    @Environment(\.openEntry) private var openEntry
    @State private var expanded: Set<String>
    @State private var deleting: PlannedInfo?
    @State private var payoutMonths = 4
    @State private var payoutKind: String?

    init(data: ForecastData, workspace: Workspace? = nil, expanded: Set<String> = [], payoutMonths: Int = 4) {
        self.data = data
        self.workspace = workspace
        _expanded = State(initialValue: expanded)
        _payoutMonths = State(initialValue: payoutMonths)
    }

    var body: some View {
        Group {
            if !data.hasMonthlyData && data.plans.isEmpty && data.payouts.isEmpty {
                ScreenEmpty(title: "Данных для прогноза пока нет", symbol: "binoculars",
                            message: "Добавьте план дохода или расхода. Обычные траты появятся в прогнозе по мере накопления истории.") {
                    addPlan
                }
            } else {
                dashboard
            }
        }
        .confirmationDialog("Удалить план «\(deleting?.name ?? "")»?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Удалить", role: .destructive) { if let plan = deleting { Task { await delete(plan) } } }
            Button("Отменить", role: .cancel) {}
        } message: {
            Text("Он исчезнет из прогноза, запас на непредвиденное в этом месяце вернётся.")
        }
    }

    private var dashboard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if data.hasMonthlyData {
                Text("Прогноз на ближайшие месяцы: ожидаемые доходы минус ожидаемые расходы. Расходы — регулярные по расписанию, обычные траты по истории 6 месяцев (без событий), то, что ты запланировал, и запас на непредвиденное.")
                    .font(StashTypography.text(13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                summaries
                reserveCard
                ForEach(data.months, id: \.month) { m in
                    MonthCard(month: m, currency: data.currency, today: data.today, open: expanded.contains(m.month)) {
                        if !expanded.insert(m.month).inserted { expanded.remove(m.month) }
                    }
                }
            }
            if !data.payouts.isEmpty { payoutsCard }
            plannedCard
        }
        .screenInsets()
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var summaries: some View {
        ViewThatFits(in: .horizontal) {
            CardRow {
                ForEach(data.months, id: \.month) { month in
                    SummaryCard(month: month, currency: data.currency, today: data.today).frame(minWidth: 190)
                }
            }
            VStack(spacing: 12) {
                ForEach(data.months.indices.filter { $0.isMultiple(of: 2) }, id: \.self) { index in
                    CardRow {
                        ForEach(data.months[index..<min(index + 2, data.months.count)], id: \.month) { month in
                            SummaryCard(month: month, currency: data.currency, today: data.today)
                        }
                    }
                }
            }
        }
    }

    private func delete(_ plan: PlannedInfo) async {
        guard let workspace else { return }
        do {
            try await workspace.write { try Planned.delete($0, id: plan.id) }
            EntryToasts.shared.show("План «\(plan.name)» удалён", seconds: 4)
        } catch {
            EntryToasts.shared.show("Не удалилось: \(error.localizedDescription)", seconds: 6)
        }
    }

    /// Среднее событий за 12 мес. = запас + запланированное в месяце, где запас не обнулился.
    private var reserveCard: some View {
        let full = data.months.first?.eventsAverage ?? "0"
        return Card {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Запас на непредвиденное").font(StashTypography.heading(15))
                    Spacer()
                    Text("≈ \(Fmt.compact(full, data.currency))/мес").font(StashTypography.text(12)).foregroundStyle(.secondary)
                }
                Text("Столько в среднем за 12 месяцев уходило на события: поездки, дни рождения, ремонт, крупные покупки. Заранее про них не знаешь, но они случаются почти каждый месяц. Если на месяц уже есть запланированное, запас уменьшается на его сумму, чтобы не считать дважды.")
                    .font(StashTypography.text(13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// «Выплаты по активам»: купоны, дивиденды и возврат номинала по месяцам.
    private var payoutsCard: some View {
        let end = data.today.monthStart(payoutMonths)
        let lines = data.payouts.filter { $0.payDate < end && (payoutKind == nil || $0.kind == payoutKind) }
        let total = lines.filter { $0.kind != "principal" && $0.status != .unknown }
            .compactMap { $0.amount.flatMap { Decimal(string: $0) } }.reduce(Decimal(0), +)
        let months = Dictionary(grouping: lines) { $0.payDate.month }.sorted { $0.key < $1.key }
        return Card {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Выплаты по активам").font(StashTypography.heading(15))
                    Text("Дивиденды, купоны и возврат номинала · все счета вместе").font(StashTypography.text(12.5)).foregroundStyle(.secondary)
                }
                Spacer()
                PillPicker(items: [4, 12], selection: $payoutMonths) { "\($0) мес." }
            }
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(Fmt.money("\(total)", data.currency)).font(StashTypography.heading(26)).tracking(-0.6)
                Text("на руки после НДФЛ · объявленные и по графику, ≈ — по текущей ставке").font(StashTypography.text(12.5)).foregroundStyle(.secondary)
            }
            PillPicker(items: [nil, "coupon", "dividend", "principal"], selection: $payoutKind) {
                switch $0 { case "coupon": "Купоны"; case "dividend": "Дивиденды"; case "principal": "Погашения"; default: "Все" }
            }
            VStack(spacing: 0) {
                ForEach(months, id: \.key) { month, items in
                    Text(format(month, "LLLL yyyy").capitalized).font(StashTypography.text(13.5, weight: 600))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .background(Color.well, in: .rect(cornerRadius: 8))
                        .padding(.top, 6)
                    ForEach(Array(items.enumerated()), id: \.offset) { _, p in
                        HStack(spacing: 12) {
                            Text(Fmt.day(p.payDate)).foregroundStyle(.secondary).frame(width: 64, alignment: .leading)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(p.kindTitle) · \(p.name)").font(StashTypography.text(13.5, weight: 600)).lineLimit(1)
                                Text(p.accounts.joined(separator: ", ") + (p.kind == "principal" ? " · возврат капитала" : ""))
                                    .font(StashTypography.text(11.5)).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Text(p.amountText(data.currency)).font(StashTypography.heading(15)).monospacedDigit()
                            Chip(text: p.statusChip.text, color: p.statusChip.color).frame(width: 140, alignment: .trailing)
                        }
                        .font(StashTypography.text(13.5)).padding(.vertical, 8).padding(.horizontal, 4)
                        .overlay(alignment: .bottom) { Rectangle().fill(Color.hair).frame(height: 1) }
                    }
                }
            }
        }
    }

    private var plannedCard: some View {
        Card(title: "Запланированное", subtitle: "Крупные покупки и события, которые ты добавил заранее: бюджет и месяц.") {
            VStack(spacing: 0) {
                ForEach(data.plans, id: \.id) { plan in
                    HStack(spacing: 10) {
                        Text("\(plan.name) · \(format(plan.date ?? plan.fromMonth ?? "", "LLLL yyyy"))").lineLimit(1)
                        Spacer(minLength: 0)
                        Text(Fmt.money(plan.amount, plan.currency, cents: plan.amount.contains(".") && !plan.amount.hasSuffix(".00")))
                            .font(StashTypography.heading(16)).monospacedDigit()
                        Button { deleting = plan } label: { Image(systemName: "trash") }
                            .buttonStyle(.plain).foregroundStyle(Color.neg).padding(.leading, 4).help("Удалить план")
                    }
                    .font(StashTypography.text(13)).padding(.vertical, 7)
                    .overlay(alignment: .top) { Rectangle().fill(Color.hair).frame(height: 1) }
                }
            }
            addPlan
        }
    }

    private var addPlan: some View {
        Button("+ План") { openEntry(EntryRequest(kind: .planned)) }.buttonStyle(.action)
    }
}

// MARK: карточка месяца

private struct SummaryCard: View {
    let month: ForecastMonth
    let currency: String
    let today: Day

    var body: some View {
        let savings = Fmt.plot(month.savings)
        Card {
            VStack(alignment: .leading, spacing: 8) {
                Text(format(month.month, "LLLL yyyy").capitalized + (month.isCurrent ? " · идёт" : ""))
                    .font(StashTypography.heading(15))
                row("Доходы", month.incomeTotal, .pos)
                row("Расходы", month.expenseTotal, .primary)
                VStack(spacing: 4) {
                    legend(0, "Регулярные", sum(month.regular))
                    legend(1, "Обычные по истории", month.baselineTotal)
                    legend(3, "Запланированное", sum(month.planned))
                    legend(nil, "Непредвиденное", month.reserve)
                }
                .font(StashTypography.text(12)).foregroundStyle(.secondary)
                row("Сбережения", month.savings, savings < 0 ? .neg : .pos)
                if let spent = month.spentToDate {
                    Text("к \(Fmt.day(today)) потрачено \(Fmt.money(spent, currency))")
                        .font(StashTypography.text(12)).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func row(_ label: String, _ value: String, _ color: Color) -> some View {
        HStack {
            Text(label).font(StashTypography.text(13)).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(Fmt.money(value, currency)).font(StashTypography.text(14, weight: 700))
                .foregroundStyle(color).monospacedDigit().lineLimit(1)
        }
    }

    private func legend(_ color: Int?, _ label: String, _ value: String) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color.map { Color.chart[$0] } ?? Color.secondary).frame(width: 7, height: 7)
            Text(label).lineLimit(1)
            Spacer(minLength: 4)
            Text(Fmt.compact(value, currency)).lineLimit(1)
        }
    }
}

private struct MonthCard: View {
    let month: ForecastMonth
    let currency: String
    let today: Day
    let open: Bool
    let toggle: () -> Void

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(format(month.month, "LLLL yyyy").capitalized).font(StashTypography.heading(15))
                    Spacer()
                    Text("\(Fmt.money(month.savings, currency)) сбережений").font(StashTypography.text(12.5)).foregroundStyle(.secondary)
                }
                .padding(.bottom, 8)
                header("Доходы", month.incomeTotal)
                rows(month.income, income: true)
                if !month.payouts.isEmpty {
                    Text("Купоны и дивиденды · портфель").font(StashTypography.text(12, weight: 600)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8).padding(.bottom, 2)
                }
                ForEach(Array(month.payouts.enumerated()), id: \.offset) { _, p in
                    row(nil, day: "\(p.payDate.d)", month: format(p.payDate.text, "LLL"), name: "\(p.kindTitle) · \(p.name)", sub: p.accounts.joined(separator: ", "),
                        chip: nil, amount: p.amountText(currency), status: (p.statusChip.text, p.statusChip.color))
                }
                header("Расходы", month.expenseTotal)
                rows(month.regular, income: false)
                ForEach(month.planned, id: \.plannedId) { line in
                    row(line, sub: "Запланированное", chip: ("план", .warn), amount: Fmt.money(line.amount, currency), status: nil)
                }
                if Fmt.plot(month.reserve) > 0 {
                    row(nil, day: "—", name: "Запас на непредвиденное", sub: "среднее событий за 12 мес." + (month.planned.isEmpty ? "" : " − запланированное"),
                        chip: nil, amount: "≈ " + Fmt.money(month.reserve, currency), status: nil)
                }
                if !month.baseline.isEmpty {
                    baselineToggle
                    if open { baseline }
                }
            }
        }
    }

    private func header(_ title: String, _ total: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(Fmt.money(total, currency))
        }
        .font(StashTypography.text(12, weight: 700)).foregroundStyle(.secondary).padding(.top, 12).padding(.bottom, 4)
        .overlay(alignment: .top) { Rectangle().fill(Color.hair).frame(height: 1) }
    }

    /// Строки с линией «сегодня» перед первой будущей (только в идущем месяце).
    @ViewBuilder private func rows(_ lines: [ForecastLine], income: Bool) -> some View {
        let firstFuture = month.isCurrent ? lines.firstIndex { $0.date > today.text } : nil
        ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
            if index == firstFuture {
                HStack(spacing: 10) {
                    Rectangle().fill(Color.cobalt.opacity(0.4)).frame(width: 14, height: 1)
                    Text("сегодня · \(Fmt.day(today))").font(StashTypography.text(12, weight: 600)).foregroundStyle(Color.cobalt)
                    Rectangle().fill(Color.cobalt.opacity(0.4)).frame(height: 1)
                }
                .padding(.vertical, 6)
            }
            row(line, sub: income ? (line.category ?? "Доход") : "Регулярное",
                chip: (Self.source[line.source] ?? line.source, line.source == "plan" ? .warn : .cobalt),
                amount: Fmt.money(line.amount, currency), status: status(line, income: income))
        }
    }

    private static let source = ["schedule": "по расписанию", "broker": "брокер", "plan": "план"]

    private func status(_ line: ForecastLine, income: Bool) -> (String, Color?)? {
        switch line.status {
        case .received: (income ? "получено" : "списано", .pos)
        case .missing: (income ? "ещё не пришло" : "не списано", .warn)
        case .upcoming:
            switch line.daysLeft ?? 0 {
            case ..<0: ("ждём", nil)
            case 0: ("сегодня", nil)
            case let n: ("через \(n) \(plural(n, ["день", "дня", "дней"]))", nil)
            }
        case nil: nil
        }
    }

    private func row(_ line: ForecastLine, sub: String, chip: (String, Color)?, amount: String, status: (String, Color?)?) -> some View {
        let day = (try? Day(line.date)).map { "\($0.d)" } ?? "—"
        return row(line, day: day, name: line.name, sub: sub, chip: chip, amount: amount, status: status)
    }

    private func row(_ line: ForecastLine?, day: String, month: String? = nil, name: String, sub: String, chip: (String, Color)?, amount: String,
                     status: (String, Color?)?) -> some View {
        HStack(spacing: 10) {
            VStack(spacing: 0) {
                Text(day).font(StashTypography.heading(15))
                Text(line.map { format($0.date, "LLL") } ?? month ?? "месяц").font(StashTypography.text(11, weight: 500)).foregroundStyle(.secondary)
            }
            .frame(width: 44)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(StashTypography.text(13.5, weight: 600)).lineLimit(1)
                Text(sub).font(StashTypography.text(11.5)).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Group { if let chip { Chip(text: chip.0, color: chip.1) } }.frame(width: 110, alignment: .leading)
            VStack(alignment: .trailing, spacing: 1) {
                Text(amount).font(StashTypography.heading(15)).monospacedDigit()
                if let line, line.originalCurrency != currency {
                    Text(Fmt.money(line.originalAmount, line.originalCurrency)).font(StashTypography.text(11.5, weight: 500)).foregroundStyle(.secondary)
                }
            }
            .frame(width: 130, alignment: .trailing)
            Group {
                if let status { Chip(text: status.0, color: status.1 ?? .secondary) }
            }
            .frame(width: 120, alignment: .trailing)
        }
        .font(StashTypography.text(13.5)).padding(.vertical, 8)
        .overlay(alignment: .top) { Rectangle().fill(Color.hair).frame(height: 1) }
    }

    // MARK: обычные траты

    private var baselineToggle: some View {
        Button(action: toggle) {
            HStack(spacing: 8) {
                Image(systemName: "chevron.right").font(.caption.weight(.bold)).rotationEffect(.degrees(open ? 90 : 0)).frame(width: 12)
                Text("Обычные траты по категориям · по истории 6 мес.")
                Spacer()
                Text("≈ " + Fmt.money(month.baselineTotal, currency))
            }
            .font(StashTypography.text(13.5, weight: 600)).padding(.top, 10).padding(.bottom, 6).contentShape(Rectangle())
            .overlay(alignment: .top) { Rectangle().fill(Color.hair).frame(height: 1) }
        }
        .buttonStyle(.plain)
    }

    private var baseline: some View {
        let top = max(month.baseline.map { Fmt.plot($0.max) }.max() ?? 1, 1)
        return VStack(spacing: 6) {
            ForEach(month.baseline, id: \.category) { b in
                HStack(spacing: 10) {
                    Text(b.category).lineLimit(1).frame(width: 190, alignment: .leading)
                    RangeBar(low: Fmt.plot(b.min) / top, high: Fmt.plot(b.max) / top, median: Fmt.plot(b.median) / top)
                    VStack(alignment: .trailing, spacing: 1) {
                        Text("≈ " + Fmt.compact(b.median, currency)).font(StashTypography.text(13, weight: 700))
                        Text("\(Fmt.compact(b.min, currency)) – \(Fmt.compact(b.max, currency))").font(StashTypography.text(11.5, weight: 500)).foregroundStyle(.secondary)
                    }
                    .lineLimit(1).frame(width: 140, alignment: .trailing)
                }
                .font(StashTypography.text(13))
            }
        }
        .padding(.top, 4).padding(.bottom, 4)
    }
}

/// Диапазон мин–макс полосой и медиана риской.
private struct RangeBar: View {
    let low: Double
    let high: Double
    let median: Double

    var body: some View {
        Capsule().fill(Color.primary.opacity(0.06)).frame(height: 9)
            .overlay {
                GeometryReader { g in
                    let w = g.size.width
                    Capsule().fill(Color.chart[1].opacity(0.4)).frame(width: max(w * (high - low), 4), height: 9).offset(x: w * low)
                    Capsule().fill(Color.chart[1]).frame(width: 3, height: 13).offset(x: w * median - 1.5, y: -2)
                }
            }
    }
}


struct ForecastScreen: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        Loaded(load: ForecastData.load) { data in ScrollView { ForecastContent(data: data, workspace: workspace) } }
    }
}

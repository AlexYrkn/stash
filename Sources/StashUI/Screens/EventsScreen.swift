import GRDB
import Observation
import StashCore
import SwiftUI

/// «События»: слева список, справа карточка события или форма (прототип: `evData`, `evCard`, `evForm`, `VR.events`).
struct EventsData: Sendable {
    struct Item: Sendable {
        let summary: EventSummary
        let detail: EventDetail
    }

    let items: [Item]
    let currency: String
    let today: Day

    /// Период экрана не влияет: итог события — за всё время (Ж2).
    static func load(_ db: Database, _ ctx: ScreenContext) throws -> EventsData {
        let items = try Events.list(db, in: ctx.currency).map { Item(summary: $0, detail: try Events.detail(db, tag: $0.name, in: ctx.currency)) }
        return EventsData(items: items, currency: ctx.currency, today: ctx.today)
    }
}

// MARK: форма

/// Состояние формы: новое событие (`target == nil`) или отметка операций у существующего.
@MainActor @Observable
final class EventForm {
    let target: String?
    var name = ""
    var note = ""
    var from: Day?
    var to: Day?
    private(set) var candidates: [EventCandidate] = []
    var selected: Set<Int64> = []
    var error: String?
    var saving = false

    init() { target = nil }

    /// Отметка: даты — первая и последняя трата события, иначе даты тега, иначе текущий месяц; выбраны текущие траты события.
    init(marking item: EventsData.Item, today: Day) {
        target = item.summary.name
        let spends = item.detail.ops.filter { $0.kind == "expense" }
        selected = Set(spends.map(\.id))
        let dates = spends.map(\.date).sorted()
        if let first = dates.first, let last = dates.last {
            (from, to) = (try? Day(first), try? Day(last))
        } else if let f = item.summary.from, let t = item.summary.to {
            (from, to) = (try? Day(f), try? Day(t))
        } else {
            (from, to) = (today.monthStart(), today)
        }
    }

    /// Новый список трат за даты; выбор остаётся только среди них.
    func setCandidates(_ list: [EventCandidate]) {
        candidates = list
        selected.formIntersection(list.map(\.id))
    }

    func isOther(_ c: EventCandidate) -> Bool { c.event != nil && c.event != target }

    var selectedSum: Decimal {
        candidates.filter { selected.contains($0.id) }.reduce(0) { $0 + (Decimal(string: $1.amount) ?? 0) }
    }

    func toggleAll() {
        let free = Set(candidates.filter { !isOther($0) }.map(\.id))
        if free.isSubset(of: selected) { selected.subtract(free) } else { selected.formUnion(free) }
    }

    /// Один `write`: создать событие (если новое) и отметить операции (если заданы даты). Дальше — тост с отменой.
    func save(_ workspace: Workspace, onDone: @escaping (String) -> Void) {
        let isNew = target == nil
        let tag = target ?? name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tag.isEmpty else { error = "Введите название события"; return }
        guard !saving else { return }
        let (from, to, selected) = (from, to ?? from, selected)
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                let receipt = try await workspace.write { db -> MarkReceipt? in
                    if isNew { try Events.create(db, name: tag, from: from, to: to, note: note.isEmpty ? nil : note) }
                    guard let from, let to else { return nil }
                    return try Events.mark(db, tag: tag, from: from, to: to, selected: selected)
                }
                let message = isNew ? "Событие «\(tag)» создано"
                    : "Отмечено: +\(receipt?.added.count ?? 0) −\(receipt?.removed.count ?? 0)"
                EntryToasts.shared.show(message, undo: { [workspace] in
                    try await workspace.write { db in
                        if let receipt { try Events.undo(db, receipt) }
                        if isNew { try Events.delete(db, name: tag) }
                    }
                })
                onDone(tag)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

// MARK: экран

struct EventsContent: View {
    let data: EventsData
    /// Нет в снимках: там поля статичны, а кандидатов подставляет сам снимок.
    var workspace: Workspace?
    @State private var selection: String?
    @State private var form: EventForm?
    @State private var deleting: String?

    init(data: EventsData, workspace: Workspace? = nil, form: EventForm? = nil) {
        self.data = data
        self.workspace = workspace
        _form = State(initialValue: form)
    }

    private var current: EventsData.Item? { data.items.first { $0.summary.name == selection } ?? data.items.first }

    var body: some View {
        Group {
            if data.items.isEmpty && form == nil {
                ScreenEmpty(title: "Событий пока нет", symbol: "flag",
                            message: "Создайте событие и отметьте связанные с ним траты.") {
                    Button("+ Событие") { form = EventForm() }.buttonStyle(.outline)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        list.frame(width: 240)
                        detail.frame(minWidth: 440)
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        list
                        detail
                    }
                }
                .screenInsets()
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .confirmationDialog("Удалить событие «\(deleting ?? "")»?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Удалить", role: .destructive) { if let name = deleting { Task { await delete(name) } } }
            Button("Отменить", role: .cancel) {}
        } message: {
            Text("Траты останутся в своих категориях, исчезнет только группировка. Правила с этим событием перестанут ставить тег.")
        }
    }

    @ViewBuilder private var detail: some View {
        if let form {
            EventFormView(form: form, data: data, workspace: workspace, onCancel: { self.form = nil }) {
                selection = $0
                self.form = nil
            }
        } else if let item = current {
            EventCard(item: item, onMark: { self.form = EventForm(marking: item, today: data.today) },
                      onDelete: { deleting = item.summary.name })
        }
    }

    private func delete(_ name: String) async {
        guard let workspace else { return }
        do {
            try await workspace.write { try Events.delete($0, name: name) }
            if selection == name { selection = nil }
            EntryToasts.shared.show("Событие «\(name)» удалено", seconds: 4)
        } catch {
            EntryToasts.shared.show("Не удалилось: \(error.localizedDescription)", seconds: 6)
        }
    }

    private var list: some View {
        VStack(spacing: 6) {
            Button { form = EventForm() } label: {
                EventListRow(title: "+ Событие", subtitle: "поездка, ремонт, праздник", total: nil,
                             selected: form != nil && form?.target == nil, dashed: true)
            }
            .buttonStyle(.plain)
            ForEach(data.items, id: \.summary.name) { item in
                let name = item.summary.name
                Button { selection = name; form = nil } label: {
                    EventListRow(title: name, subtitle: EventCard.span(item.summary), total: Fmt.money(item.summary.total, item.summary.currency),
                                 selected: form.map { $0.target == name } ?? (name == current?.summary.name))
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct EventListRow: View {
    let title: String
    let subtitle: String
    let total: String?
    let selected: Bool
    var dashed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(title).font(StashTypography.text(13, weight: 600))
                    .foregroundStyle(dashed ? Color.cobalt : .primary).lineLimit(2)
                Spacer(minLength: 0)
                if let total { Text(total).font(StashTypography.text(14, weight: 700)).monospacedDigit().fixedSize() }
            }
            Text(subtitle).font(StashTypography.text(12)).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(dashed ? Color.clear : Color.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(selected ? Color.cobalt : Color.hair,
                                                                 style: StrokeStyle(lineWidth: 1.5, dash: dashed && !selected ? [4] : [])))
        .contentShape(RoundedRectangle(cornerRadius: 14))
    }
}

// MARK: карточка события

/// Деньги операций: копейки, только если они есть.
private func money(_ text: String, _ currency: String) -> String {
    Fmt.money(text, currency, cents: text.contains(".") && !text.hasSuffix(".00"))
}

private struct EventCard: View {
    let item: EventsData.Item
    let onMark: () -> Void
    let onDelete: () -> Void

    private var s: EventSummary { item.summary }

    /// Даты активности; без операций — «точность: месяц» или «без операций».
    static func span(_ s: EventSummary) -> String {
        if s.monthOnly { return "точность: месяц" }
        guard let f = s.firstDate.flatMap({ try? Day($0) }), let l = s.lastDate.flatMap({ try? Day($0) }) else { return "пока без операций" }
        return Fmt.period(f, l) + (s.opCount == 0 ? " · без операций" : "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Card { header }
            if !item.detail.byCategory.isEmpty || !item.detail.byMonth.isEmpty {
                CardRow {
                    Card(title: "По категориям") { bars(item.detail.byCategory.map { ($0.name, $0.total) }, color: Color.chart[0]) }
                    Card(title: "По месяцам") { bars(item.detail.byMonth.map { (Self.month($0.name), $0.total) }, color: Color.chart[1]) }
                }
            }
            Card(title: "Операции события") { ops }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(s.name).font(StashTypography.heading(24))
                    Text(Self.span(s) + (s.note.map { " · \($0)" } ?? "")).font(StashTypography.text(13)).foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 6) {
                    if s.opCount > 0 { chip("\(s.opCount) \(plural(s.opCount, ["операция", "операции", "операций"]))", .pos) }
                    else if s.monthOnly { chip("точность: месяц", .warn) }
                    else { chip("без операций", .secondary) }
                    if !s.monthOnly { Button("Отметить операции", action: onMark).buttonStyle(.action) }
                    Button(action: onDelete) { Image(systemName: "trash") }
                        .buttonStyle(.plain).foregroundStyle(Color.neg).padding(.leading, 4)
                        .help("Удалить событие")
                }
            }
            Text(Fmt.money(s.total, s.currency)).font(StashTypography.heading(32)).tracking(-0.6).padding(.top, 8)
            let months = item.detail.byMonth.count
            Text("за всё время события" + (months > 1 ? ", \(months) \(plural(months, ["месяц", "месяца", "месяцев"]))" : ""))
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func chip(_ text: String, _ color: Color) -> some View {
        Text(text).font(.caption.weight(.medium)).foregroundStyle(color)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(color.opacity(0.12), in: Capsule())
    }

    /// `2026-01` → «янв. 2026».
    private static func month(_ key: String) -> String {
        guard let d = try? Day(key + "-01") else { return key }
        return d.date.formatted(.dateTime.month(.abbreviated).year().locale(Locale(identifier: "ru_RU")))
    }

    private func bars(_ lines: [(name: String, total: String)], color: Color) -> some View {
        let top = max(lines.map { abs(Fmt.plot($0.total)) }.max() ?? 1, 1)
        return Grid(horizontalSpacing: 10, verticalSpacing: 8) {
            ForEach(lines, id: \.name) { line in
                GridRow {
                    Text(line.name).lineLimit(1).gridColumnAlignment(.leading)
                    Capsule().fill(Color.primary.opacity(0.06)).frame(height: 9)
                        .overlay(alignment: .leading) {
                            GeometryReader { Capsule().fill(color).frame(width: $0.size.width * abs(Fmt.plot(line.total)) / top) }
                        }
                    Text(Fmt.compact(line.total, s.currency)).fontWeight(.semibold).lineLimit(1).gridColumnAlignment(.trailing)
                }
            }
        }
        .font(.callout)
    }

    @ViewBuilder private var ops: some View {
        if item.detail.ops.isEmpty {
            Text(s.monthOnly ? "Из таблицы, без операций: история хранится суммами по категориям за месяц."
                 : "Пока без операций. Отметь траты кнопкой «Отметить операции», выбери событие в форме траты ⌘K, заведи правило в Настройках или попроси агента.")
                .font(.callout).foregroundStyle(.secondary)
        } else {
            VStack(spacing: 0) {
                ForEach(item.detail.ops, id: \.id) { op in
                    HStack(spacing: 10) {
                        Text((try? Day(op.date)).map { Fmt.day($0) } ?? op.date).foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
                        Text(op.merchant ?? op.note ?? "—").fontWeight(.medium).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        Text("\(op.account) · \(op.category ?? "Без категории")").foregroundStyle(.secondary).lineLimit(1)
                        Text(money(op.amount, s.currency)).fontWeight(.bold).monospacedDigit().frame(width: 110, alignment: .trailing)
                    }
                    .font(.callout).padding(.vertical, 7)
                    .overlay(alignment: .top) { Rectangle().fill(Color.hair).frame(height: 1) }
                }
            }
        }
    }
}

// MARK: форма

private struct EventFormView: View {
    @Bindable var form: EventForm
    let data: EventsData
    let workspace: Workspace?
    let onCancel: () -> Void
    let onDone: (String) -> Void

    private var snapshot: Bool { workspace == nil }

    private struct LoadKey: Hashable { let from: Day?, to: Day?, currency: String }

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(form.target == nil ? "Новое событие" : "Отметить операции").font(.system(size: 24, weight: .semibold))
                    Text(form.target ?? "Событие — тег поверх категорий: траты остаются в своих категориях, карточка собирает полную стоимость.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                fields
                if form.from != nil { picker } else {
                    Text("Укажи даты, чтобы сразу отметить траты за них. Можно и позже: «Отметить операции» в карточке события, событие в форме траты ⌘K, правило в Настройках или агент.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let error = form.error { Label(error, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(Color.neg) }
                HStack(spacing: 8) {
                    Button(form.target == nil ? "Создать событие" : "Сохранить") {
                        if let workspace { form.save(workspace, onDone: onDone) }
                    }
                    .buttonStyle(.action).disabled(form.saving)
                    Button("Отмена", action: onCancel).buttonStyle(.plain).foregroundStyle(.secondary).padding(.horizontal, 6)
                }
            }
        }
        .task(id: LoadKey(from: form.from, to: form.to, currency: data.currency)) { await reload() }
    }

    private func reload() async {
        guard let workspace else { return }
        guard let from = form.from, let to = form.to else { return form.setCandidates([]) }
        let (tag, currency) = (form.target, data.currency)
        do {
            form.setCandidates(try await workspace.read { try Events.candidates($0, from: from, to: to, tag: tag, in: currency) })
        } catch {
            form.error = error.localizedDescription
        }
    }

    // MARK: поля

    private var fields: some View {
        VStack(spacing: 0) {
            if form.target == nil { row("Название") { input($form.name, "поездка, ремонт ванной, свадьба друга…") } }
            row("Даты") { dates }
            if form.target == nil { row("Заметка") { input($form.note, "необязательно") } }
        }
        .background(Color.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.hair))
    }

    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(title).foregroundStyle(.secondary).frame(width: 100, alignment: .leading)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14).frame(minHeight: 38)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.hair).frame(height: 1) }
    }

    /// Снимки (`ImageRenderer`) не рисуют `TextField` и `DatePicker`: там — текст с подсказкой.
    @ViewBuilder private func input(_ text: Binding<String>, _ prompt: String) -> some View {
        if snapshot {
            if text.wrappedValue.isEmpty { Text(prompt).foregroundStyle(.tertiary) } else { Text(text.wrappedValue) }
        } else {
            TextField("", text: text, prompt: Text(prompt)).textFieldStyle(.plain)
        }
    }

    @ViewBuilder private var dates: some View {
        if let from = form.from, let to = form.to ?? form.from {
            if snapshot {
                Text(Fmt.period(from, to))
            } else {
                HStack {
                    DatePicker("С", selection: Binding(get: { from.date }, set: { setFrom(Day($0)) }), displayedComponents: .date).labelsHidden()
                    Text("—").foregroundStyle(.secondary)
                    DatePicker("По", selection: Binding(get: { to.date }, set: { setTo(Day($0)) }), displayedComponents: .date).labelsHidden()
                    if form.target == nil {
                        Button("Без дат") { (form.from, form.to) = (nil, nil) }.buttonStyle(.action)
                    }
                }
            }
        } else if snapshot {
            Text("необязательно").foregroundStyle(.tertiary)
        } else {
            Button("Указать даты") { (form.from, form.to) = (data.today.monthStart(), data.today) }.buttonStyle(.action)
        }
    }

    private func setFrom(_ day: Day) {
        form.from = day
        if let to = form.to, to < day { form.to = day }
    }

    private func setTo(_ day: Day) {
        form.to = day
        if let from = form.from, day < from { form.from = day }
    }

    // MARK: траты за даты

    private var picker: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text("Траты за эти даты — отметь, что относится к событию").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Text("выбрано \(form.selected.count) · " + Fmt.money("\(form.selectedSum)", data.currency)).font(.callout).foregroundStyle(.secondary)
                Button("Выбрать все") { form.toggleAll() }.buttonStyle(.action)
            }
            if form.candidates.isEmpty {
                Text("За эти даты трат нет.").font(.callout).foregroundStyle(.secondary).padding(.vertical, 6)
            } else {
                VStack(spacing: 0) { ForEach(form.candidates, id: \.id) { candidate($0) } }
            }
        }
    }

    private func candidate(_ c: EventCandidate) -> some View {
        let other = form.isOther(c), on = form.selected.contains(c.id)
        return Button {
            if on { form.selected.remove(c.id) } else { form.selected.insert(c.id) }
        } label: {
            HStack(spacing: 10) {
                Checkbox(on: on)
                Text((try? Day(c.date)).map { Fmt.day($0) } ?? c.date).foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
                Text(c.merchant ?? c.note ?? "—").fontWeight(.medium).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                Text("\(c.account) · \(c.category ?? "Без категории")" + (other ? " · уже в «\(c.event ?? "")»" : ""))
                    .foregroundStyle(.secondary).lineLimit(1)
                Text(money(c.amount, c.currency)).fontWeight(.bold).monospacedDigit().frame(width: 110, alignment: .trailing)
            }
            .font(.callout).padding(.vertical, 6)
            .overlay(alignment: .top) { Rectangle().fill(Color.hair).frame(height: 1) }
            .opacity(other ? 0.45 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(other)
    }
}

/// Галочка своей отрисовки: системный чекбокс не попадает в снимки.
private struct Checkbox: View {
    let on: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 4).fill(on ? Color.cobalt : .clear)
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(on ? Color.cobalt : Color.primary.opacity(0.3), lineWidth: 1.5))
            .overlay { if on { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white) } }
            .frame(width: 16, height: 16)
    }
}

struct EventsScreen: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        Loaded(load: EventsData.load) { data in ScrollView { EventsContent(data: data, workspace: workspace) } }
    }
}

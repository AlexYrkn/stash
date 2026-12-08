import StashCore
import SwiftUI

/// Чистое отображение формы ⌘K (прототип: `palDraw` + `palPrev`): тип → поля → «что изменится».
/// Состояние и превью приходят снаружи — лист считает превью через ядро, снимки подставляют готовое.
struct EntryFormView: View {
    @Bindable var form: EntryForm
    let preview: EntryPreview
    var saving = false
    var error: String?
    var onSave: () -> Void = {}
    var onCancel: () -> Void = {}
    /// Для снимков: нативные поля без `TextField`/`DatePicker`, которые `ImageRenderer` не умеет.
    var snapshot = false

    private enum Field { case amount, name }
    @FocusState private var focus: Field?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            typePicker
            fields
            previewBlock
            footer
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { focus = firstField }
        .onChange(of: form.kind) { focus = firstField }
    }

    private var firstField: Field { form.kind == .planned || form.kind == .balance && form.creatingAccount ? .name : .amount }

    // MARK: Тип

    private var typePicker: some View {
        Segmented(items: EntryRequest.Kind.allCases, selection: $form.kind, title: \.rawValue, shortcuts: true)
    }

    // MARK: Поля

    private var dictionaries: EntryDictionaries { form.dictionaries }

    private var fields: some View {
        VStack(spacing: 0) {
            switch form.kind {
            case .expense:
                amountRow("Сумма", $form.amount, form.accountCurrency, field: .amount)
                accountPicker("Счёт", $form.account)
                categoryPicker
                row("Событие") {
                    Picker("Событие", selection: $form.tag) {
                        Text("— нет").tag("")
                        ForEach(dictionaries.tags, id: \.name) { Text($0.name).tag($0.name) }
                    }
                }
                dateRow
                textRow("Где", $form.merchant, "необязательно")
                textRow("Заметка", $form.note, "необязательно")
            case .income:
                amountRow("Сумма", $form.amount, form.accountCurrency, field: .amount)
                accountPicker("На счёт", $form.account)
                categoryPicker
                dateRow
                textRow("Откуда", $form.merchant, "необязательно")
                textRow("Заметка", $form.note, "необязательно")
            case .balance:
                row("Счёт") {
                    Picker("Счёт", selection: $form.balanceAccount) {
                        ForEach(dictionaries.own, id: \.name) { Text($0.name).tag(String?.some($0.name)) }
                        Text("Новый счёт…").tag(String?.none)
                    }
                }
                if form.creatingAccount {
                    textRow("Название", $form.newAccountName, "как подписать счёт", field: .name)
                    row("Класс") {
                        Picker("Класс", selection: $form.newAccountClass) {
                            ForEach(EntryForm.newAccountClasses, id: \.self) { Text(Fmt.accountClass[$0] ?? $0).tag($0) }
                        }
                    }
                    row("Валюта") {
                        Picker("Валюта", selection: $form.newAccountCurrency) {
                            ForEach(dictionaries.allCurrencies, id: \.self) { Text($0).tag($0) }
                        }
                    }
                }
                amountRow("Сейчас на счёте", $form.amount, form.accountCurrency, field: .amount)
                dateRow
            case .debt:
                row("Кто") {
                    Picker("Кто", selection: $form.person) {
                        ForEach(dictionaries.people, id: \.name) { Text($0.name).tag(String?.some($0.name)) }
                        Text("Новый человек…").tag(String?.none)
                    }
                }
                if form.person == nil { textRow("Имя", $form.newPerson, "как подписать") }
                row("Что") {
                    Segmented(items: [false, true], selection: $form.returned) { $0 ? "Вернули долг" : "Дал в долг" }
                }
                amountRow("Сумма", $form.amount, form.accountCurrency, field: .amount)
                accountPicker(form.returned ? "На счёт" : "Со счёта", $form.account)
                dateRow
                textRow("Заметка", $form.note, "необязательно")
            case .transfer:
                accountPicker("Откуда", $form.account)
                accountPicker("Куда", $form.toAccount)
                amountRow(form.needsSecondAmount ? "Списано" : "Сумма", $form.amount, form.accountCurrency, field: .amount)
                if form.needsSecondAmount { amountRow("Получено", $form.amountTo, form.toCurrency) }
                dateRow
                textRow("Заметка", $form.note, "необязательно")
            case .planned:
                textRow("Что", $form.planName, "поездка, ноутбук…", field: .name)
                row("Вид") { Segmented(items: EntryForm.PlanKind.allCases, selection: $form.planKind, title: \.rawValue) }
                categoryPicker
                amountRow("Сумма", $form.amount, form.planCurrency, field: .amount)
                row("Валюта") {
                    Picker("Валюта", selection: $form.planCurrency) {
                        ForEach(dictionaries.currencies, id: \.self) { Text($0).tag($0) }
                    }
                }
                row("Когда") { Segmented(items: EntryForm.Schedule.allCases, selection: $form.schedule, title: \.rawValue) }
                if form.schedule == .once {
                    dateRow
                } else {
                    row("День месяца") {
                        if snapshot { Text("\(form.dayOfMonth)") } else { Stepper("\(form.dayOfMonth)", value: $form.dayOfMonth, in: 1...31) }
                    }
                }
            }
        }
        .background(Color.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.hair))
    }

    /// Строка формы: подпись слева, значение справа от неё; тонкая линия снизу.
    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(title).foregroundStyle(.secondary).frame(width: 120, alignment: .leading)
            content().labelsHidden().frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 38)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.hair).frame(height: 1) }
    }

    private func amountRow(_ title: String, _ text: Binding<String>, _ currency: String, field: Field? = nil) -> some View {
        row(title) {
            HStack(spacing: 4) {
                inputField(text, "0", field: field).monospacedDigit().fontWeight(.medium)
                Text(Fmt.symbol(currency)).foregroundStyle(.secondary)
            }
        }
    }

    private func textRow(_ title: String, _ text: Binding<String>, _ prompt: String, field: Field? = nil) -> some View {
        row(title) { inputField(text, prompt, field: field) }
    }

    /// Снимки (`ImageRenderer`) не рисуют `TextField`, поэтому там — текст с подсказкой.
    @ViewBuilder private func inputField(_ text: Binding<String>, _ prompt: String, field: Field?) -> some View {
        if snapshot {
            if text.wrappedValue.isEmpty { Text(prompt).foregroundStyle(.tertiary) } else { Text(text.wrappedValue) }
        } else {
            TextField("", text: text, prompt: Text(prompt)).textFieldStyle(.plain).focused($focus, equals: field)
        }
    }

    private func accountPicker(_ title: String, _ selection: Binding<String>) -> some View {
        row(title) {
            Picker(title, selection: selection) {
                ForEach(dictionaries.own, id: \.name) { Text($0.name).tag($0.name) }
            }
        }
    }

    private var categoryPicker: some View {
        row("Категория") {
            Picker("Категория", selection: $form.category) {
                if form.kind == .planned { Text("— нет").tag("") }
                ForEach(form.categoryChoices, id: \.name) { Text($0.name).tag($0.name) }
            }
        }
    }

    private var dateRow: some View {
        row("Дата") {
            if snapshot {
                Text(form.date.formatted(date: .long, time: .omitted))
            } else {
                DatePicker("Дата", selection: $form.date, displayedComponents: .date)
            }
        }
    }

    // MARK: Превью

    private var previewBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Что изменится").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            switch preview {
            case .idle:
                Text("Заполните форму — покажу, что изменится").foregroundStyle(.secondary)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.neg)
            case .ready(let p):
                ForEach(p.accounts, id: \.account) {
                    row($0.account, $0.before == $0.after ? "не меняется: запись не позже сверки" : change($0.before, $0.after, $0.currency))
                }
                if p.accounts.isEmpty { Text("Балансы счетов не меняются").foregroundStyle(.secondary) }
                row("Капитал", p.capitalBefore == p.capitalAfter ? "не меняется" : change(p.capitalBefore, p.capitalAfter, "RUB"))
                ForEach(p.notes, id: \.self) { Label($0, systemImage: "info.circle").foregroundStyle(Color.warn) }
            }
            if let error { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.neg) }
        }
        .font(.callout)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.hair))
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).fontWeight(.semibold).monospacedDigit()
        }
    }

    /// `120 000 → 117 500 ₽`: копейки показываем, только если они есть хоть в одном числе.
    private func change(_ before: String, _ after: String, _ currency: String) -> String {
        let cents = [before, after].contains { $0.contains(".") && !$0.hasSuffix(".00") }
        let b = Fmt.money(before, currency, cents: cents), a = Fmt.money(after, currency, cents: cents)
        return "\(b.dropLast(Fmt.symbol(currency).count + 1)) → \(a)"
    }

    private var footer: some View {
        HStack {
            Spacer()
            Button("Отмена", action: onCancel).keyboardShortcut(.cancelAction)
            Button(action: onSave) {
                Text("Записать")
            }
            .keyboardShortcut(.return, modifiers: .command)
            .buttonStyle(.borderedProminent)
            .disabled(saving || { if case .ready = preview { false } else { true } }())
        }
    }
}

/// Сегментный выбор своей отрисовки: нативный `.segmented` не попадает в снимки.
/// С `shortcuts` у сегментов подсказки и горячие клавиши ⌘1…⌘n (как `PT` в прототипе).
private struct Segmented<Value: Hashable>: View {
    let items: [Value]
    @Binding var selection: Value
    let title: (Value) -> String
    var shortcuts = false

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                let selected = item == selection
                let button = Button { selection = item } label: {
                    HStack(spacing: 4) {
                        Text(title(item)).fontWeight(selected ? .semibold : .regular)
                        if shortcuts { Text("⌘\(index + 1)").font(.caption2).foregroundStyle(selected ? Color.white.opacity(0.7) : .secondary.opacity(0.7)) }
                    }
                    .foregroundStyle(selected ? Color.white : .primary)
                    .lineLimit(1).minimumScaleFactor(0.85)
                    .padding(.vertical, 5).padding(.horizontal, 2)
                    .frame(maxWidth: .infinity)
                    .background(selected ? Color.cobalt : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if shortcuts, index < 9 {
                    button.keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                } else {
                    button
                }
            }
        }
        .padding(2)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }
}

import GRDB
import StashCore
import SwiftUI

/// «+ Позиция» на «Бумагах» и «Крипте» (И21): счёт × бумага × количество × средняя.
struct PositionRequest: Identifiable {
    let id = UUID()
    let group: Portfolio.Group
    var account: String?
}

@MainActor @Observable
final class PositionForm {
    let group: Portfolio.Group
    let choices: PositionChoices
    var account: String
    var instrument: Int64
    var quantity = ""
    var average = ""

    init(request: PositionRequest, choices: PositionChoices) {
        group = request.group
        self.choices = choices
        account = request.account.flatMap { a in choices.accounts.contains(a) ? a : nil } ?? choices.accounts.first ?? ""
        instrument = choices.instruments.first?.id ?? 0
    }

    var info: InstrumentInfo? { choices.instruments.first { $0.id == instrument } }
    var isUSDT: Bool { info?.isUSDT == true }
    /// Облигация с номиналом — средняя в % номинала, как в приложении брокера.
    var nominal: Decimal? { info?.nominal.flatMap(Self.number).flatMap { $0 > 0 ? $0 : nil } }

    /// Правка для ядра; `nil` — форма не заполнена. Количество 0 — позиции больше нет, средняя тогда не нужна.
    var edit: PositionEdit? {
        guard !account.isEmpty, info != nil, let q = Self.number(quantity) else { return nil }
        if q == 0 { return PositionEdit(account: account, instrument: instrument, quantity: "0", averagePrice: "") }
        if isUSDT { return PositionEdit(account: account, instrument: instrument, quantity: "\(q)", averagePrice: "1") }
        guard var avg = Self.number(average) else { return nil }
        if let nominal { avg = avg * nominal / 100 }
        var rounded = Decimal()
        NSDecimalRound(&rounded, &avg, Schema.priceScale, .plain)
        return PositionEdit(account: account, instrument: instrument, quantity: "\(q)", averagePrice: "\(rounded)")
    }

    static func number(_ text: String) -> Decimal? {
        let t = text.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\u{00A0}", with: "").replacingOccurrences(of: ",", with: ".")
        return t.isEmpty ? nil : Decimal(string: t, locale: Locale(identifier: "en_US_POSIX"))
    }
}

enum PositionPreviewState {
    case idle, loading, ready(PositionEdit, PositionPreview), failed(String)

    func isReady(for edit: PositionEdit?) -> Bool {
        guard case .ready(let previewed, _) = self else { return false }
        return previewed == edit
    }
}

struct PositionSheet: View {
    let request: PositionRequest
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @State private var form: PositionForm?
    @State private var preview = PositionPreviewState.idle
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        Group {
            if let form {
                PositionFormView(form: form, preview: preview, saving: saving, error: error, onSave: { save(form) }, onCancel: { dismiss() })
                    .task(id: form.edit) { await refresh(form.edit) }
            } else if let error {
                ContentUnavailableView("Не открыть форму", systemImage: "exclamationmark.triangle", description: Text(error))
                    .frame(width: 520, height: 260)
            } else {
                ProgressView().frame(width: 520, height: 260)
            }
        }
        .task {
            let (group, today) = (request.group, workspace.today)
            do { form = PositionForm(request: request, choices: try await workspace.read { try Holdings.choices($0, group: group, today: today) }) } catch {
                self.error = error.localizedDescription
            }
        }
    }

    /// Форма с готовым превью для снимков: `fill` заполняет поля, ядро считает превью синхронно.
    @MainActor
    static func rendered(_ db: Database, today: Day, request: PositionRequest, fill: (PositionForm) -> Void) throws -> PositionFormView {
        let form = PositionForm(request: request, choices: try Holdings.choices(db, group: request.group, today: today))
        fill(form)
        let preview: PositionPreviewState
        if let edit = form.edit {
            do { preview = .ready(edit, try Holdings.preview(db, edit, today: today)) } catch { preview = .failed(error.localizedDescription) }
        } else {
            preview = .idle
        }
        return PositionFormView(form: form, preview: preview, snapshot: true)
    }

    private func refresh(_ edit: PositionEdit?) async {
        error = nil
        guard let edit else { preview = .idle; return }
        preview = .loading
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        let today = workspace.today
        let result: PositionPreviewState
        do { result = .ready(edit, try await workspace.read { try Holdings.preview($0, edit, today: today) }) } catch {
            result = .failed(error.localizedDescription)
        }
        if !Task.isCancelled { preview = result }
    }

    private func save(_ form: PositionForm) {
        guard let edit = form.edit, preview.isReady(for: edit), !saving else { return }
        let (today, name) = (workspace.today, form.info?.name ?? "")
        saving = true
        Task {
            defer { saving = false }
            do {
                let receipt = try await workspace.write { try Holdings.setPosition($0, edit, today: today) }
                EntryToasts.shared.show("Позиция сохранена · \(name)", undo: { [workspace] in
                    try await workspace.write { try Holdings.undo($0, receipt) }
                })
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// Чистое отображение формы: поля → «что изменится». Для снимков — `snapshot` (без `TextField`).
struct PositionFormView: View {
    @Bindable var form: PositionForm
    let preview: PositionPreviewState
    var saving = false
    var error: String?
    var onSave: () -> Void = {}
    var onCancel: () -> Void = {}
    var snapshot = false

    private var crypto: Bool { form.group == .crypto }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Позиция").font(StashTypography.heading(17))
                Text("Количество и средняя цена покупки — как в приложении \(crypto ? "биржи или кошелька" : "брокера"). Одна \(crypto ? "монета" : "бумага") на разных \(crypto ? "площадках" : "счетах") — отдельные позиции, итоговую среднюю stash посчитает сам. Через агента: пришли скриншот или выгрузку страницы «Активы».")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if form.choices.instruments.isEmpty || form.choices.accounts.isEmpty {
                Label(form.choices.accounts.isEmpty
                      ? "Нет \(crypto ? "площадок" : "брокерских счетов"): заведи счёт класса «\(crypto ? "Крипта" : "Акции") или похожего» в Настройках."
                      : "В справочнике нет \(crypto ? "монет" : "бумаг"). Попроси агента: «добавь инструмент» (instruments add).",
                      systemImage: "info.circle")
                    .foregroundStyle(Color.warn)
            } else {
                fields
                previewBlock
            }
            footer
        }
        .padding(20)
        .frame(width: 520)
    }

    private var fields: some View {
        VStack(spacing: 0) {
            row(crypto ? "Площадка" : "Счёт") {
                Picker("Счёт", selection: $form.account) { ForEach(form.choices.accounts, id: \.self) { Text($0).tag($0) } }
            }
            row(crypto ? "Монета" : "Бумага") {
                Picker("Бумага", selection: $form.instrument) {
                    ForEach(form.choices.instruments, id: \.id) { i in Text(i.ticker.map { "\(i.name) · \($0)" } ?? i.name).tag(i.id) }
                }
            }
            row("Количество") { input($form.quantity, "0 — позиции больше нет") }
            if form.isUSDT {
                row("Учёт") { Text("1 USDT = $1 · в капитале").foregroundStyle(.secondary) }
            } else {
                row("Средняя цена") {
                    HStack(spacing: 4) {
                        input($form.average, "обязательна")
                        Text(form.nominal != nil ? "% номинала" : Fmt.symbol(form.info?.currency ?? "RUB")).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .background(Color.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.hair))
    }

    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(title).foregroundStyle(.secondary).frame(width: 120, alignment: .leading)
            content().labelsHidden().frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 38)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.hair).frame(height: 1) }
    }

    @ViewBuilder private func input(_ text: Binding<String>, _ prompt: String) -> some View {
        if snapshot {
            if text.wrappedValue.isEmpty { Text(prompt).foregroundStyle(.tertiary) } else { Text(text.wrappedValue).monospacedDigit() }
        } else {
            TextField("", text: text, prompt: Text(prompt)).textFieldStyle(.plain).monospacedDigit()
        }
    }

    private var previewBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Что изменится").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            switch preview {
            case .idle:
                Text(form.isUSDT ? "Укажи количество USDT" : "Укажи количество и среднюю цену — обе обязательны")
                    .foregroundStyle(.secondary)
            case .loading:
                Text("Считаем…").foregroundStyle(.secondary)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.neg)
            case .ready(let edit, let p):
                let removed = edit.quantity == "0"
                Text("\(removed ? "Позиции больше не будет" : p.exists ? "Позиция обновится" : "Новая позиция") · \(p.name)").fontWeight(.semibold)
                if p.accounts > 0 {
                    line("Всего", "\(Fmt.quantity(p.quantityAfter)) на \(p.accounts) \(places(p.accounts))")
                }
                if !form.isUSDT {
                    line("Средняя", "\(price(p.averageBefore, p.currency)) → \(price(p.averageAfter, p.currency))")
                }
                line("Счёт «\(edit.account)»", p.valueBefore == p.valueAfter ? "не меняется"
                     : "\(Fmt.money(p.valueBefore, "RUB").dropLast(2)) → \(Fmt.money(p.valueAfter, "RUB"))")
            }
            if let error { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.neg) }
        }
        .font(.callout)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.hair))
    }

    private func line(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).fontWeight(.semibold).monospacedDigit()
        }
    }

    private func places(_ n: Int) -> String {
        crypto ? plural(n, "площадке", "площадках", "площадках") : plural(n, "счёте", "счетах", "счетах")
    }

    /// Средняя: у облигации — в % номинала, у остального — деньгами.
    private func price(_ text: String?, _ currency: String) -> String {
        guard let text, let value = Decimal(string: text) else { return "—" }
        if let nominal = form.nominal { return Fmt.share(value / nominal * 100).replacingOccurrences(of: ",0 %", with: " %") }
        return Fmt.price(value, currency)
    }

    private var footer: some View {
        HStack {
            Spacer()
            Button("Отмена", action: onCancel).keyboardShortcut(.cancelAction)
            Button("Сохранить", action: onSave)
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(saving || !preview.isReady(for: form.edit))
        }
    }
}

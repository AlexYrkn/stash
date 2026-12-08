import GRDB
import StashCore
import SwiftUI

/// Запрос на форму ⌘K: тип и, если известно, счёт (кнопка «Обновить» у счёта открывает баланс на нём).
struct EntryRequest: Identifiable, Equatable {
    enum Kind: String, CaseIterable, Identifiable {
        case expense = "Трата", income = "Доход", balance = "Баланс", debt = "Долг", transfer = "Перевод", planned = "План"
        var id: Self { self }
    }

    let id = UUID()
    var kind: Kind = .expense
    var account: String?
}

/// Открыть форму ⌘K из любого экрана: `@Environment(\.openEntry) var openEntry; openEntry(.init(kind: .balance, account: "…"))`.
struct OpenEntry {
    let action: (EntryRequest) -> Void
    init(_ action: @escaping (EntryRequest) -> Void) { self.action = action }
    func callAsFunction(_ request: EntryRequest) { action(request) }
}

extension EnvironmentValues {
    @Entry var openEntry = OpenEntry { _ in }
}

/// Лист ⌘K (прототип: `pal*`). Грузит справочники, считает превью через ядро (с задержкой, не на main),
/// пишет по «Записать» и отдаёт тост «Записано · Отменить» (`EntryToasts`) — лист при этом закрывается.
struct EntrySheet: View {
    let request: EntryRequest
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @State private var form: EntryForm?
    @State private var preview = EntryPreview.idle
    @State private var saving = false
    @State private var saveError: String?
    @State private var loadError: String?

    var body: some View {
        Group {
            if let form {
                EntryFormView(form: form, preview: preview, saving: saving, error: saveError, onSave: { save(form) }, onCancel: { dismiss() })
                    .task(id: form.entry) { await refreshPreview(form.entry) }
            } else if let loadError {
                ContentUnavailableView("Не открыть форму", systemImage: "exclamationmark.triangle", description: Text(loadError))
                    .frame(width: 520, height: 260)
            } else {
                ProgressView().frame(width: 520, height: 260)
            }
        }
        .task {
            do {
                let dictionaries = try await workspace.read { try EntryDictionaries.load($0) }
                form = EntryForm(request: request, dictionaries: dictionaries, today: workspace.today)
            } catch {
                loadError = error.localizedDescription
            }
        }
    }

    private func refreshPreview(_ entry: ManualEntry?) async {
        saveError = nil
        guard let entry else { preview = .idle; return }
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        let today = workspace.today
        let result: EntryPreview
        do { result = .ready(try await workspace.read { try Manual.preview($0, entry, today: today) }) } catch {
            result = .failed(error.localizedDescription)
        }
        if !Task.isCancelled { preview = result }
    }

    private func save(_ form: EntryForm) {
        guard let entry = form.entry, !saving else { return }
        saving = true
        saveError = nil
        Task {
            defer { saving = false }
            do {
                let receipt = try await workspace.write { try Manual.add($0, entry) }
                EntryToasts.shared.show(Self.message(preview), undo: { [workspace] in
                    try await workspace.write { try Manual.undo($0, receipt) }
                })
                dismiss()
            } catch {
                saveError = error.localizedDescription
            }
        }
    }

    /// «Записано · Карта: 117 500 ₽» — первый затронутый счёт после записи.
    private static func message(_ preview: EntryPreview) -> String {
        guard case .ready(let p) = preview, let a = p.accounts.first else { return "Записано" }
        let cents = !a.after.hasSuffix(".00") && a.after.contains(".")
        return "Записано · \(a.account): \(Fmt.money(a.after, a.currency, cents: cents))"
    }

    /// Форма с готовым превью, без `.task` и контейнера — для снимков (`ImageRenderer` не ждёт асинхронности).
    /// `fill` заполняет поля; превью считается ядром синхронно.
    @MainActor
    static func rendered(_ db: Database, today: Day, request: EntryRequest, fill: (EntryForm) -> Void) throws -> EntryFormView {
        let form = EntryForm(request: request, dictionaries: try EntryDictionaries.load(db), today: today)
        fill(form)
        let preview: EntryPreview
        if let entry = form.entry {
            do { preview = .ready(try Manual.preview(db, entry, today: today)) } catch { preview = .failed(error.localizedDescription) }
        } else {
            preview = .idle
        }
        return EntryFormView(form: form, preview: preview, snapshot: true)
    }
}

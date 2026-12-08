import Foundation
import GRDB
import Observation
import StashCore

/// Справочники для выбора в форме ⌘K: счета, категории, события (теги).
struct EntryDictionaries: Sendable {
    var accounts: [AccountInfo]
    var categories: [CategoryInfo]
    var tags: [TagInfo]
    /// Все валюты сейфа — для нового счёта (в пустом сейфе счетов, а с ними и валют, ещё нет).
    var allCurrencies: [String]

    static func load(_ db: Database) throws -> EntryDictionaries {
        EntryDictionaries(
            accounts: try Dictionaries.accounts(db).filter { !$0.archived },
            categories: try Dictionaries.categories(db), tags: try Dictionaries.tags(db),
            allCurrencies: try Currencies.codes(db))
    }

    /// Свои счета: всё, кроме «мне должны» (долги — отдельный выбор).
    var own: [AccountInfo] { accounts.filter { $0.accountClass != "receivable" } }
    var people: [AccountInfo] { accounts.filter { $0.accountClass == "receivable" } }
    var currencies: [String] { accounts.map(\.currency).reduce(into: []) { if !$0.contains($1) { $0.append($1) } } }

    func currency(of account: String) -> String { accounts.first { $0.name == account }?.currency ?? "RUB" }
    func categories(of kind: String) -> [CategoryInfo] { categories.filter { $0.kind == kind } }
}

/// Состояние формы ⌘K. Из него собирается `ManualEntry` — единственное, что уходит в ядро;
/// пока записи собрать нельзя (пустая сумма, имя), `entry == nil`.
@MainActor @Observable
final class EntryForm {
    enum Schedule: String, CaseIterable, Identifiable {
        case once = "Разово", monthly = "Каждый месяц"
        var id: Self { self }
    }

    enum PlanKind: String, CaseIterable, Identifiable {
        case expense = "Расход", income = "Доход"
        var id: Self { self }
        var key: String { self == .expense ? "expense" : "income" }
    }

    let dictionaries: EntryDictionaries

    var kind: EntryRequest.Kind { didSet { if kind != oldValue { resetCategory() } } }
    var date: Date
    /// Счёт трат, дохода, баланса; «откуда» у долга и перевода.
    var account: String
    var toAccount: String
    var amount = ""
    var amountTo = ""
    var category = ""
    var merchant = ""
    var note = ""
    var tag = ""

    /// Долг: существующий человек или `nil` — новый (имя в `newPerson`).
    var person: String?
    var newPerson = ""
    var returned = false

    /// Баланс: новый счёт вместо выбранного (`account` тогда не используется).
    var creatingAccount: Bool
    var newAccountName = ""
    var newAccountClass = "bank"
    var newAccountCurrency = "RUB"
    /// Классы нового счёта: «мне должны» заводит Долг.
    static let newAccountClasses = Schema.accountClasses.filter { $0 != "receivable" }

    var planName = ""
    var planKind = PlanKind.expense { didSet { if planKind != oldValue { resetCategory() } } }
    var schedule = Schedule.once
    var dayOfMonth: Int
    var planCurrency: String

    init(request: EntryRequest, dictionaries: EntryDictionaries, today: Day) {
        self.dictionaries = dictionaries
        kind = request.kind
        date = today.date
        dayOfMonth = today.d
        let own = dictionaries.own
        let from = own.first { $0.name == request.account }?.name ?? own.first?.name ?? ""
        account = from
        toAccount = own.first { $0.name != from }?.name ?? from
        person = dictionaries.people.first { $0.name == request.account }?.name ?? dictionaries.people.first?.name
        planCurrency = dictionaries.currencies.first ?? "RUB"
        creatingAccount = own.isEmpty
        resetCategory()
    }

    // MARK: Производные

    var accountCurrency: String {
        kind == .balance && creatingAccount ? newAccountCurrency : dictionaries.currency(of: account)
    }

    /// Выбор счёта у баланса: `nil` — «Новый счёт…».
    var balanceAccount: String? {
        get { creatingAccount ? nil : account }
        set {
            creatingAccount = newValue == nil
            if let newValue { account = newValue }
        }
    }
    var toCurrency: String { dictionaries.currency(of: toAccount) }
    /// Второе поле суммы у перевода нужно, только если валюты счетов разные.
    var needsSecondAmount: Bool { kind == .transfer && accountCurrency != toCurrency }

    /// Категории по виду: у траты расходные, у дохода доходные, у плана — по его виду.
    var categoryChoices: [CategoryInfo] {
        switch kind {
        case .expense: dictionaries.categories(of: "expense")
        case .income: dictionaries.categories(of: "income")
        case .planned: dictionaries.categories(of: planKind.key)
        default: []
        }
    }

    private func resetCategory() {
        // План: категория необязательна, пусто = без категории; остальные типы берут первую.
        category = kind == .planned ? "" : categoryChoices.first?.name ?? ""
    }

    // MARK: Запись для ядра

    /// Сумма как её ждёт ядро: без пробелов, точка вместо запятой, минус ASCII. Пусто → `nil`.
    private static func decimal(_ text: String) -> String? {
        var s = text.filter { !$0.isWhitespace }.replacingOccurrences(of: ",", with: ".").replacingOccurrences(of: "−", with: "-")
        if s.hasSuffix(".") { s.removeLast() }
        return s.isEmpty ? nil : s
    }

    private static func text(_ text: String) -> String? {
        let s = text.trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? nil : s
    }

    var entry: ManualEntry? {
        guard let amount = Self.decimal(amount) else { return nil }
        let day = Day(date)
        switch kind {
        case .expense:
            return .expense(date: day, account: account, amount: amount, category: category, merchant: Self.text(merchant),
                            note: Self.text(note), tag: Self.text(tag))
        case .income:
            return .income(date: day, account: account, amount: amount, category: category, merchant: Self.text(merchant),
                           note: Self.text(note))
        case .balance:
            guard creatingAccount else { return .balance(date: day, account: account, amount: amount) }
            guard let name = Self.text(newAccountName) else { return nil }
            return .balance(date: day, account: name, amount: amount,
                            newAccount: NewAccount(accountClass: newAccountClass, currency: newAccountCurrency))
        case .debt:
            guard let name = person ?? Self.text(newPerson) else { return nil }
            return .debt(date: day, from: account, person: name, amount: amount, returned: returned, note: Self.text(note))
        case .transfer:
            let second = Self.decimal(amountTo)
            guard !needsSecondAmount || second != nil else { return nil }
            return .transfer(date: day, from: account, to: toAccount, amount: amount, amountTo: needsSecondAmount ? second : nil,
                             note: Self.text(note))
        case .planned:
            guard let name = Self.text(planName) else { return nil }
            let once = schedule == .once
            return .planned(name: name, kind: planKind.key, category: Self.text(category), amount: amount, currency: planCurrency,
                            schedule: once ? "once" : "monthly", date: once ? day : nil, dayOfMonth: once ? nil : dayOfMonth, tag: nil)
        }
    }
}

/// Что показывать под полями: пусто, «что изменится» или ошибка ядра.
enum EntryPreview: Equatable {
    case idle
    case ready(ManualPreview)
    case failed(String)
}

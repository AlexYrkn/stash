import Foundation
import GRDB

/// Строка разницы снимка состава с прежним.
public struct HoldingsChange: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case added, removed, changed, same }

    public var instrumentId: Int64
    public var name: String
    public var change: Kind
    public var quantityBefore: String?
    public var quantityAfter: String?
    public var averagePriceBefore: String?
    public var averagePriceAfter: String?
}

public struct HoldingsSetResult: Codable, Sendable, Equatable {
    public var account: String
    public var date: Day
    public var dryRun: Bool
    /// Деньги счёта на дату, в валюте счёта.
    public var cashBefore: String
    public var cashAfter: String
    /// Стоимость счёта (деньги + позиции) на дату в рублях.
    public var valueBefore: String
    public var valueAfter: String
    public var changes: [HoldingsChange]
}

public struct HoldingsDeleteResult: Codable, Sendable, Equatable {
    public var account: String
    public var date: Day
    /// Позиции удалённого снимка — разница с пустым составом.
    public var removed: [HoldingsChange]
}

/// Снимок состава счёта (И10, И19, И21): позиции и денежная сверка на дату — одной транзакцией.
public enum Holdings {
    struct Input: Decodable {
        struct Position: Decodable {
            let instrument: Int64
            let quantity: String
            let averagePrice: String?
        }
        let positions: [Position]
    }

    /// `file` — `{"positions": [{"instrument": id, "quantity": "10", "average_price": "101.5"}]}`: количество в штуках
    /// или монетах (до 8 знаков), средняя цена покупки за единицу в валюте инструмента (до 9 знаков; у облигации —
    /// в деньгах, не в процентах). Для USDT достаточно количества. Бумаги, которой нет в файле, на счёте больше нет.
    /// Снимок на ту же дату заменяется.
    /// `dryRun` — та же запись в savepoint с откатом: разница и оценка до и после без изменений в сейфе.
    public static func set(_ db: Database, account name: String, date: Day, cash: String, file: Data, dryRun: Bool) throws -> HoldingsSetResult {
        guard let account = try Row.fetchOne(db, sql: "SELECT id, currency FROM account WHERE name = ?", arguments: [name]) else {
            throw APIError(.notFound, "Нет счёта «\(name)»")
        }
        let (accountID, currency): (Int64, String) = (account["id"], account["currency"])
        let cashMinor = try Money.parse(cash, scale: Currencies.scale(db, currency))

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let input: Input
        do { input = try decoder.decode(Input.self, from: file) } catch {
            throw APIError(.badInput, #"Файл — {"positions": [{"instrument": id, "quantity": "10", "average_price": "101.5"}]}"#)
        }
        var after: [Int64: (quantity: Int64, average: Int64)] = [:]
        for (i, p) in input.positions.enumerated() {
            guard let instrument = try Row.fetchOne(db, sql: """
                SELECT kind, currency, source, source_key, ticker FROM instrument WHERE id = ?
                """, arguments: [p.instrument]) else {
                throw APIError(.notFound, "positions[\(i)]: нет инструмента \(p.instrument) (instruments add)")
            }
            guard after[p.instrument] == nil else { throw APIError(.badInput, "positions[\(i)]: инструмент \(p.instrument) повторяется") }
            let quantity = try Money.parse(p.quantity, scale: Schema.quantityScale)
            let average = try USDT.matches(instrument) ? USDT.unitNano : Money.parse(p.averagePrice ?? "", scale: Schema.priceScale)
            guard quantity > 0, average > 0 else { throw APIError(.badInput, "positions[\(i)]: количество и средняя цена — больше нуля") }
            after[p.instrument] = (quantity, average)
        }

        let ledger = Ledger(db), rub = try Ledger.Reporting(db, "RUB")
        let worth = { try ledger.value(ledger.balance(accountID: accountID, on: date), currency, on: date, rub)
            + ledger.holdingsValue(accountID: accountID, on: date, rub) }
        let before = try averages(db, accountID: accountID, on: date)
        let (cashBefore, valueBefore) = (try ledger.balance(accountID: accountID, on: date), try worth())

        var result: HoldingsSetResult?
        try db.inSavepoint {
            try db.execute(sql: "DELETE FROM holdings_snapshot WHERE account_id = ? AND date = ?", arguments: [accountID, date.text])
            try db.execute(sql: "INSERT INTO holdings_snapshot (account_id, date) VALUES (?, ?)", arguments: [accountID, date.text])
            let snapshot = db.lastInsertedRowID
            for (id, p) in after {
                try db.execute(sql: "INSERT INTO position (snapshot_id, instrument_id, quantity, avg_price_nano) VALUES (?, ?, ?, ?)",
                               arguments: [snapshot, id, p.quantity, p.average])
            }
            try db.execute(sql: "INSERT OR REPLACE INTO balance_snapshot (account_id, date, amount_minor) VALUES (?, ?, ?)",
                           arguments: [accountID, date.text, cashMinor])
            let scale = try Currencies.scale(db, currency)
            result = HoldingsSetResult(
                account: name, date: date, dryRun: dryRun,
                cashBefore: Money.format(cashBefore, scale: scale), cashAfter: Money.format(cashMinor, scale: scale),
                valueBefore: Money.format(Ledger.round(valueBefore), scale: rub.scale),
                valueAfter: Money.format(Ledger.round(try worth()), scale: rub.scale),
                changes: try changes(db, before: before, after: after))
            return dryRun ? .rollback : .commit
        }
        return result!
    }

    /// Удалить снимок состава счёта на дату (позиции уходят с ним). Сверка денег на ту же дату остаётся — её удаляет `balances delete`.
    public static func delete(_ db: Database, account name: String, date: Day) throws -> HoldingsDeleteResult {
        guard let accountID = try Int64.fetchOne(db, sql: "SELECT id FROM account WHERE name = ?", arguments: [name]) else {
            throw APIError(.notFound, "Нет счёта «\(name)»")
        }
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM holdings_snapshot WHERE account_id = ? AND date = ?)",
                                arguments: [accountID, date.text]) == true else {
            throw APIError(.notFound, "У счёта «\(name)» нет снимка состава на \(date.text)")
        }
        let removed = try changes(db, before: averages(db, accountID: accountID, on: date), after: [:])
        try db.execute(sql: "DELETE FROM holdings_snapshot WHERE account_id = ? AND date = ?", arguments: [accountID, date.text])
        return HoldingsDeleteResult(account: name, date: date, removed: removed)
    }

    /// Количество и средняя из последнего снимка счёта на дату или раньше.
    static func averages(_ db: Database, accountID: Int64, on day: Day) throws -> [Int64: (quantity: Int64, average: Int64)] {
        var out: [Int64: (quantity: Int64, average: Int64)] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT p.instrument_id, p.quantity, p.avg_price_nano FROM position p
            WHERE p.snapshot_id = (SELECT id FROM holdings_snapshot WHERE account_id = ? AND date <= ? ORDER BY date DESC LIMIT 1)
            """, arguments: [accountID, day.text]) {
            out[row["instrument_id"]] = (row["quantity"], row["avg_price_nano"])
        }
        return out
    }

    static func changes(_ db: Database, before: [Int64: (quantity: Int64, average: Int64)],
                        after: [Int64: (quantity: Int64, average: Int64)]) throws -> [HoldingsChange] {
        let q = { (v: Int64?) in v.map { Portfolio.text($0, Schema.quantityScale) } }
        let a = { (v: Int64?) in v.map { Portfolio.text($0, Schema.priceScale) } }
        return try Set(before.keys).union(after.keys).map { id in
            let (b, n) = (before[id], after[id])
            let instrument = try Portfolio.instrument(db, id)
            let beforeAverage = instrument.isUSDT ? nil : a(b?.average)
            let afterAverage = instrument.isUSDT ? nil : a(n?.average)
            let unchanged = b?.quantity == n?.quantity && beforeAverage == afterAverage
            let kind: HoldingsChange.Kind = b == nil ? .added : n == nil ? .removed : unchanged ? .same : .changed
            return HoldingsChange(instrumentId: id, name: instrument.name, change: kind,
                                  quantityBefore: q(b?.quantity), quantityAfter: q(n?.quantity),
                                  averagePriceBefore: beforeAverage, averagePriceAfter: afterAverage)
        }.sorted { ($0.name, $0.instrumentId) < ($1.name, $1.instrumentId) }
    }
}

// MARK: одна позиция — форма «+ Позиция» (И21)

/// Правка одной позиции счёта на сегодня: количество (0 — позиции больше нет) и средняя цена покупки
/// за единицу в валюте инструмента (у облигации — в деньгах; проценты номинала переводит форма).
public struct PositionEdit: Sendable, Equatable {
    public var account: String
    public var instrument: Int64
    public var quantity: String
    public var averagePrice: String

    public init(account: String, instrument: Int64, quantity: String, averagePrice: String) {
        (self.account, self.instrument, self.quantity, self.averagePrice) = (account, instrument, quantity, averagePrice)
    }
}

/// Что станет с бумагой по всем счетам: сколько всего и средняя до → после.
public struct PositionPreview: Sendable, Equatable {
    public var name: String
    public var currency: String
    /// Позиция на этом счёте уже была.
    public var exists: Bool
    /// Счетов с бумагой после записи.
    public var accounts: Int
    public var quantityAfter: String
    public var averageBefore: String?
    public var averageAfter: String?
    /// Стоимость счёта (деньги + позиции) в рублях до и после.
    public var valueBefore: String
    public var valueAfter: String
}

/// Что было на сегодня до записи — для «Отменить».
public struct PositionReceipt: Sendable {
    let accountID: Int64
    let date: Day
    let before: Snapshot
    let after: Snapshot

    struct Snapshot: Sendable, Equatable {
        let positions: [Int64: Position]?
        let cash: Int64?
    }

    struct Position: Sendable, Equatable { let quantity: Int64, average: Int64 }
}

/// Выбор для формы: счета и инструменты группы.
public struct PositionChoices: Sendable {
    public var accounts: [String]
    public var instruments: [InstrumentInfo]
}

extension Holdings {
    /// Счета группы: по классу счёта или с позициями группы; инструменты группы из справочника.
    public static func choices(_ db: Database, group: Portfolio.Group, today: Day) throws -> PositionChoices {
        let classes: Set<String> = group == .crypto ? ["crypto"] : ["bonds", "fx_bonds", "stocks", "fund", "money_market"]
        let l = Ledger(db)
        let accounts = try l.accounts().filter { a in
            guard !a.archived else { return false }
            return try classes.contains(a.accountClass)
                || l.quantities(accountID: a.id, on: today).keys.contains { group.contains(kind: try Portfolio.instrument(db, $0).kind) }
        }
        return PositionChoices(accounts: accounts.map(\.name),
                               instruments: try Instruments.list(db).filter { group.contains(kind: $0.kind) })
    }

    public static func preview(_ db: Database, _ edit: PositionEdit, today: Day) throws -> PositionPreview {
        let (accountID, quantity, average) = try parse(db, edit)
        let info = try Instruments.info(db, edit.instrument)
        var others: [(quantity: Int64, average: Int64)] = [], current: (quantity: Int64, average: Int64)?
        for a in try Ledger(db).accounts() {
            guard let p = try averages(db, accountID: a.id, on: today)[edit.instrument] else { continue }
            if a.id == accountID { current = p } else { others.append(p) }
        }
        let mean = { (list: [(quantity: Int64, average: Int64)]) -> String? in
            let q = list.reduce(Decimal(0)) { $0 + Decimal($1.quantity) }
            guard q > 0 else { return nil }
            let cost = list.reduce(Decimal(0)) { $0 + Decimal($1.quantity) * Decimal($1.average) }
            return Portfolio.text(Ledger.round(cost / q), Schema.priceScale)
        }
        let list = quantity > 0 ? others + [(quantity, average)] : others
        // Без записи: экран читает сейф только на чтение. Деньги не меняются, позиция — по цене на сегодня.
        let l = Ledger(db), rub = try Ledger.Reporting(db, "RUB")
        let currency = try String.fetchOne(db, sql: "SELECT currency FROM account WHERE id = ?", arguments: [accountID])!
        let before = try l.value(l.balance(accountID: accountID, on: today), currency, on: today, rub)
            + l.holdingsValue(accountID: accountID, on: today, rub)
        let unit = try l.unitPrice(instrumentID: edit.instrument, on: today), scale = try Currencies.scale(db, info.currency)
        let delta = Ledger.minor(quantity: quantity, unitNano: unit, scale: scale)
            - Ledger.minor(quantity: current?.quantity ?? 0, unitNano: unit, scale: scale)
        let after = before + (try l.exactValue(delta, info.currency, on: today, rub))
        return PositionPreview(
            name: info.name, currency: info.currency, exists: current != nil, accounts: list.count,
            quantityAfter: Portfolio.text(list.reduce(0) { $0 + $1.quantity }, Schema.quantityScale),
            averageBefore: mean(others + (current.map { [$0] } ?? [])), averageAfter: mean(list),
            valueBefore: Money.format(Ledger.round(before), scale: rub.scale), valueAfter: Money.format(Ledger.round(after), scale: rub.scale))
    }

    /// Снимок состава на сегодня: прежние позиции счёта с этой правкой, деньги — как есть.
    public static func setPosition(_ db: Database, _ edit: PositionEdit, today: Day) throws -> PositionReceipt {
        let (accountID, quantity, average) = try parse(db, edit)
        let before = try snapshot(db, accountID: accountID, on: today)
        var positions = try averages(db, accountID: accountID, on: today)
        positions[edit.instrument] = quantity > 0 ? (quantity, average) : nil
        let currency = try String.fetchOne(db, sql: "SELECT currency FROM account WHERE id = ?", arguments: [accountID])!
        let file = try JSONSerialization.data(withJSONObject: ["positions": positions.map { id, p in
            ["instrument": id, "quantity": Portfolio.text(p.quantity, Schema.quantityScale),
             "average_price": Portfolio.text(p.average, Schema.priceScale)] as [String: Any]
        }])
        let cash = Money.format(try Ledger(db).balance(accountID: accountID, on: today), scale: try Currencies.scale(db, currency))
        _ = try set(db, account: edit.account, date: today, cash: cash, file: file, dryRun: false)
        return PositionReceipt(accountID: accountID, date: today, before: before,
                               after: try snapshot(db, accountID: accountID, on: today))
    }

    /// Вернуть снимок и сверку денег на эту дату, как были до `setPosition`.
    public static func undo(_ db: Database, _ receipt: PositionReceipt) throws {
        let (a, d) = (receipt.accountID, receipt.date.text)
        guard try snapshot(db, accountID: a, on: receipt.date) == receipt.after else {
            throw APIError(.conflict, "Состав или деньги счёта уже изменились. Отмена недоступна.")
        }
        try db.execute(sql: "DELETE FROM holdings_snapshot WHERE account_id = ? AND date = ?", arguments: [a, d])
        try db.execute(sql: "DELETE FROM balance_snapshot WHERE account_id = ? AND date = ?", arguments: [a, d])
        if let positions = receipt.before.positions {
            try db.execute(sql: "INSERT INTO holdings_snapshot (account_id, date) VALUES (?, ?)", arguments: [a, d])
            let snapshot = db.lastInsertedRowID
            for (id, p) in positions {
                try db.execute(sql: "INSERT INTO position (snapshot_id, instrument_id, quantity, avg_price_nano) VALUES (?, ?, ?, ?)",
                               arguments: [snapshot, id, p.quantity, p.average])
            }
        }
        if let cash = receipt.before.cash {
            try db.execute(sql: "INSERT INTO balance_snapshot (account_id, date, amount_minor) VALUES (?, ?, ?)", arguments: [a, d, cash])
        }
    }

    private static func snapshot(_ db: Database, accountID: Int64, on day: Day) throws -> PositionReceipt.Snapshot {
        let arguments: StatementArguments = [accountID, day.text]
        let exists = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM holdings_snapshot WHERE account_id = ? AND date = ?)",
                                       arguments: arguments) == true
        let positions = try exists ? averages(db, accountID: accountID, on: day).mapValues {
            PositionReceipt.Position(quantity: $0.quantity, average: $0.average)
        } : nil
        let cash = try Int64.fetchOne(db, sql: "SELECT amount_minor FROM balance_snapshot WHERE account_id = ? AND date = ?",
                                     arguments: arguments)
        return PositionReceipt.Snapshot(positions: positions, cash: cash)
    }

    private static func parse(_ db: Database, _ edit: PositionEdit) throws -> (account: Int64, quantity: Int64, average: Int64) {
        guard let account = try Int64.fetchOne(db, sql: "SELECT id FROM account WHERE name = ?", arguments: [edit.account]) else {
            throw APIError(.notFound, "Нет счёта «\(edit.account)»")
        }
        let instrument = try Instruments.info(db, edit.instrument)
        let quantity = try Money.parse(edit.quantity, scale: Schema.quantityScale)
        guard quantity >= 0 else { throw APIError(.badInput, "Количество — не меньше нуля") }
        guard quantity > 0 else { return (account, 0, 0) }
        if instrument.isUSDT { return (account, quantity, USDT.unitNano) }
        let average = try Money.parse(edit.averagePrice, scale: Schema.priceScale)
        guard average > 0 else { throw APIError(.badInput, "Средняя цена покупки обязательна") }
        return (account, quantity, average)
    }
}

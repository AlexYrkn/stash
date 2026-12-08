import Foundation
import GRDB

/// Генератор демо-сейфа (решение Р8): выдуманные данные, детерминированные по сиду.
///
/// Крипта-счета ведутся в USD (как в прототипе), поэтому отдельных курсов BTC/ETH/USDT нет: курс один, USD → ₽.
/// Всё пишется с `batch_id = NULL` одной транзакцией.
public enum DemoGenerator {
    public static let vaultName = "Демо"
    public static let defaultSeed: UInt64 = 20_261_204

    /// Пишет демо-данные в пустой сейф. Один сид + одно `today` → одинаковые данные.
    /// `today` — `YYYY-MM-DD`; генерируются `months` закрытых месяцев до него плюс текущий неполный.
    public static func populate(_ vault: Vault, seed: UInt64 = defaultSeed, months: Int = 24, today: String) throws {
        let end = try Day(today)
        try vault.db.write { db in
            var generator = Generator(db: db, rng: SplitMix64(state: seed), months: months, today: end)
            try generator.run()
        }
    }

    /// «Пересоздать демо»: удалить сейф `vaultName`, если есть, создать без пароля, заполнить. Возвращает открытый сейф.
    public static func recreate(in store: VaultStore, seed: UInt64 = defaultSeed, today: String) throws -> Vault {
        if store.exists(vaultName) { try store.delete(name: vaultName) }
        let (vault, _) = try store.create(name: vaultName, password: nil)
        do {
            try populate(vault, seed: seed, today: today)
        } catch {
            // пустой «Демо» на диске спрятал бы ошибку при следующем запуске
            try vault.close()
            try store.delete(name: vaultName)
            throw error
        }
        return vault
    }
}

// MARK: - Вспомогательные типы


private struct SplitMix64 {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func double() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func chance(_ p: Double) -> Bool { double() < p }
    mutating func int(_ range: ClosedRange<Int>) -> Int { range.lowerBound + Int(next() % UInt64(range.count)) }
    mutating func pick<T>(_ items: [T]) -> T { items[int(0...items.count - 1)] }
}

// MARK: - Данные демо

private struct AccountSpec {
    let name: String
    let kind: String
    let currency: String
    let opening: Int          // в единицах валюты
    var drift: (mean: Double, spread: Double)?   // месячный рынок/проценты: mean ± spread, равномерно
    var archived = false
}

private struct SpendingSpec {
    let category: String
    let bank: String
    let merchants: [String]
    let count: Int            // операций в полном месяце
    let range: ClosedRange<Int>   // сумма операции, ₽
    var account = "Основная карта"
}

private struct EventSpec {
    struct Line {
        let category: String
        let merchant: String
        let count: Int
        let range: ClosedRange<Int>   // в единицах валюты счёта
    }
    let name: String
    let note: String
    let offset: Int           // месяц события относительно текущего
    let days: ClosedRange<Int>
    let account: String
    let lines: [Line]
}

private enum Demo {
    static let card = "Основная карта"
    static let cashRub = "Наличные ₽"
    static let cashUsd = "Наличные $"
    static let savings = "Накопительный счёт"
    static let bonds = "Брокер «Север»"

    static let accounts = [
        AccountSpec(name: cashRub, kind: "cash", currency: "RUB", opening: 25_000),
        AccountSpec(name: cashUsd, kind: "cash", currency: "USD", opening: 3_200),
        AccountSpec(name: card, kind: "bank", currency: "RUB", opening: 120_000),
        AccountSpec(name: savings, kind: "deposit", currency: "RUB", opening: 300_000, drift: (0.007, 0)),
        AccountSpec(name: "Вклад 6 мес.", kind: "deposit", currency: "RUB", opening: 400_000, drift: (0.008, 0)),
        AccountSpec(name: bonds, kind: "bonds", currency: "RUB", opening: 600_000, drift: (0.002, 0.006)),
        AccountSpec(name: "Брокер «Восток» $", kind: "fx_bonds", currency: "USD", opening: 2_400, drift: (0.003, 0.005)),
        AccountSpec(name: "ИИС «Север»", kind: "stocks", currency: "RUB", opening: 450_000, drift: (0.008, 0.05)),
        AccountSpec(name: "Брокер «Восток»", kind: "fund", currency: "RUB", opening: 200_000, drift: (0.005, 0.02)),
        AccountSpec(name: "Биржа A", kind: "crypto", currency: "USD", opening: 3_000, drift: (0.01, 0.07)),
        AccountSpec(name: "Аппаратный кошелёк", kind: "crypto", currency: "USD", opening: 1_800, drift: (0.01, 0.07)),
        AccountSpec(name: "Дима", kind: "receivable", currency: "RUB", opening: 15_000),
        AccountSpec(name: "Олег", kind: "receivable", currency: "RUB", opening: 55_000),
        AccountSpec(name: "Старая карта", kind: "bank", currency: "RUB", opening: 0, archived: true),
    ]

    /// (категория, группа)
    static let expenseCategories = [
        ("Квартира", "Постоянные"), ("КУ", "Постоянные"), ("Подписки и хостинг", "Постоянные"),
        ("Супермаркеты", "Переменные"), ("Кафе и рестораны", "Переменные"), ("Транспорт", "Переменные"),
        ("Маркетплейсы", "Переменные"), ("Здоровье", "Переменные"), ("Спорт", "Переменные"), ("Прочее", "Переменные"),
        ("Жильё", "Разовые"),
    ]
    static let incomeCategories = [
        ("Зарплата", "Работа"), ("Второй проект", "Работа"),
        ("P&L брокеров", "Инвестиции"), ("Купоны и дивиденды", "Инвестиции"),
        ("Продажи", "Прочее"), ("Подарки", "Прочее"), ("Семья", "Прочее"),
    ]

    static let spending = [
        SpendingSpec(category: "Супермаркеты", bank: "Продукты", merchants: ["Пятёрочка", "Перекрёсток", "ВкусМаркет", "Магнит"], count: 14, range: 500...3_500),
        SpendingSpec(category: "Кафе и рестораны", bank: "Рестораны и кафе", merchants: ["Кафе «Хачапури»", "Кофейня «Зерно»", "Пекарня «Хлеб и соль»", "Бистро «Ложка»"], count: 9, range: 400...2_000),
        SpendingSpec(category: "Транспорт", bank: "Такси и транспорт", merchants: ["Яндекс Go", "Метро", "Каршеринг «Колесо»"], count: 10, range: 60...900),
        SpendingSpec(category: "Маркетплейсы", bank: "Онлайн-покупки", merchants: ["Ozon", "Маркетплейс «Лавка»"], count: 4, range: 800...4_500),
        SpendingSpec(category: "Здоровье", bank: "Аптеки", merchants: ["Аптека «Ромашка»", "Клиника «Доктор рядом»"], count: 3, range: 400...3_500),
        SpendingSpec(category: "Спорт", bank: "Спорт и фитнес", merchants: ["Фитнес «Форма»", "Скалодром «Вертикаль»"], count: 2, range: 1_500...3_500),
        SpendingSpec(category: "Подписки и хостинг", bank: "Сервисы и подписки", merchants: ["VPN", "Хостинг", "Облачное хранилище"], count: 3, range: 300...900),
        SpendingSpec(category: "Прочее", bank: "Разное", merchants: ["Парикмахерская", "Почта", "Химчистка", "Подарок коллеге"], count: 4, range: 500...2_500, account: cashRub),
    ]

    static let events = [
        EventSpec(name: "Лаймар", note: "Поездка: билеты, жильё, траты на месте", offset: -5, days: 3...11, account: cashUsd, lines: [
            .init(category: "Транспорт", merchant: "Такси Лаймара", count: 4, range: 8...40),
            .init(category: "Жильё", merchant: "Апарт-отель «Лаймар Бэй»", count: 3, range: 150...300),
            .init(category: "Кафе и рестораны", merchant: "Таверна «Причал»", count: 5, range: 10...45),
            .init(category: "Прочее", merchant: "Сувенирная лавка", count: 3, range: 20...120),
        ]),
        EventSpec(name: "Ремонт кухни", note: "Материалы и фурнитура", offset: -11, days: 8...20, account: card, lines: [
            .init(category: "Прочее", merchant: "Строймаркет «Основа»", count: 4, range: 2_000...15_000),
            .init(category: "Маркетплейсы", merchant: "Ozon", count: 3, range: 1_500...9_000),
        ]),
        EventSpec(name: "Новогодние подарки", note: "Подарки к празднику", offset: 0, days: 1...31, account: card, lines: [
            .init(category: "Прочее", merchant: "Магазин подарков «Бант»", count: 3, range: 1_000...4_000),
            .init(category: "Маркетплейсы", merchant: "Ozon", count: 2, range: 1_500...5_000),
        ]),
    ]

    /// Месяцы (назад от текущего), в которых случается возврат покупки на маркетплейсе.
    static let refundOffsets: Set<Int> = [-8, -3]
}

// MARK: - Генератор

private struct Generator {
    let db: Database
    var rng: SplitMix64
    let months: Int
    let today: Day

    var fx: [Day: Double] = [:]
    var accountID: [String: Int64] = [:]
    var currencyOf: [String: String] = [:]
    var categoryID: [String: Int64] = [:]
    var tagID: [String: Int64] = [:]
    var balance: [String: Int64] = [:]
    var nextOperationID: Int64 = 1

    init(db: Database, rng: SplitMix64, months: Int, today: Day) {
        self.db = db
        self.rng = rng
        self.months = months
        self.today = today
    }

    mutating func run() throws {
        let opening = today.monthStart(-months - 1).monthEnd
        try insertFX(from: opening)
        try insertAccounts()
        try insertCategories()
        try insertTags()
        try insertRules()
        try snapshot(opening)
        for offset in -months...0 { try generateMonth(offset) }
        try insertPlanned()
    }

    // MARK: справочники

    mutating func insertFX(from first: Day) throws {
        var noise = 0.0
        var day = first
        var t = 0.0
        while day <= today {
            noise = 0.92 * noise + (rng.double() - 0.5) * 1.2
            let rate = 80 + 9 * sin(t / 80) + 3 * sin(t / 19) + noise
            fx[day] = (rate * 100).rounded() / 100
            try db.execute(sql: "INSERT INTO fx_rate (date, currency, rate) VALUES (?, 'USD', ?)",
                           arguments: [day.text, fx[day]])
            day = day.next
            t += 1
        }
    }

    mutating func insertAccounts() throws {
        for (sort, a) in Demo.accounts.enumerated() {
            try db.execute(sql: "INSERT INTO account (name, class, currency, archived, sort) VALUES (?, ?, ?, ?, ?)",
                           arguments: [a.name, a.kind, a.currency, a.archived, sort])
            accountID[a.name] = db.lastInsertedRowID
            currencyOf[a.name] = a.currency
            balance[a.name] = Int64(a.opening) * 100
        }
    }

    mutating func insertCategories() throws {
        for (kind, list) in [("expense", Demo.expenseCategories), ("income", Demo.incomeCategories)] {
            for (sort, (name, group)) in list.enumerated() {
                try db.execute(sql: "INSERT INTO category (name, kind, group_name, sort) VALUES (?, ?, ?, ?)",
                               arguments: [name, kind, group, sort])
                categoryID[name] = db.lastInsertedRowID
            }
        }
    }

    mutating func insertTags() throws {
        for e in Demo.events {
            let start = today.monthStart(e.offset)
            let from = Day(y: start.y, m: start.m, d: e.days.lowerBound)
            let to = Day(y: start.y, m: start.m, d: min(e.days.upperBound, start.daysInMonth))
            try db.execute(sql: "INSERT INTO tag (name, from_date, to_date, note) VALUES (?, ?, ?, ?)",
                           arguments: [e.name, from.text, to.text, e.note])
            tagID[e.name] = db.lastInsertedRowID
        }
    }

    /// Правила раскладки: часть от пользователя, часть от агента. Ядро их не применяет — это условия для агента при импорте.
    mutating func insertRules() throws {
        let created = "\(today.text)T09:00:00Z"
        let rows: [(merchant: String?, bank: String?, text: String?, category: String, tag: String?, origin: String)] = [
            ("Пятёрочка", nil, nil, "Супермаркеты", nil, "user"),
            (nil, "Аптеки", nil, "Здоровье", nil, "user"),
            ("Магазин подарков «Бант»", nil, nil, "Прочее", "Новогодние подарки", "user"),
            ("Яндекс Go", nil, nil, "Транспорт", nil, "agent"),
            (nil, nil, "ЖКУ", "КУ", nil, "agent"),
        ]
        for r in rows {
            try db.execute(sql: """
                INSERT INTO rule (match_merchant, match_bank_category, match_text, category_id, tag_id, origin, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, arguments: [r.merchant, r.bank, r.text, categoryID[r.category], r.tag.flatMap { tagID[$0] }, r.origin, created])
        }
    }

    // MARK: операции

    /// Знак суммы — уже изменение баланса счёта. Возвращает id операции.
    @discardableResult
    mutating func addOperation(
        _ day: Day, _ minor: Int64, account: String, kind: String, category: String? = nil,
        merchant: String? = nil, bank: String? = nil, note: String? = nil, link: Int64? = nil, tag: String? = nil
    ) throws -> Int64 {
        let id = nextOperationID
        nextOperationID += 1
        try db.execute(sql: """
            INSERT INTO operation (id, date, amount_minor, currency, account_id, category_id, kind, merchant, bank_category, note, link_id)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [id, day.text, minor, currencyOf[account], accountID[account], category.flatMap { categoryID[$0] },
                             kind, merchant, bank, note, link])
        if let tag {
            try db.execute(sql: "INSERT INTO operation_tag (operation_id, tag_id) VALUES (?, ?)", arguments: [id, tagID[tag]])
        }
        balance[account, default: 0] += minor
        return id
    }

    mutating func addTransfer(_ day: Day, from: String, to: String, out: Int64, into: Int64) throws {
        let first = nextOperationID
        try addOperation(day, -out, account: from, kind: "transfer", note: "Перевод между своими", link: first)
        try addOperation(day, into, account: to, kind: "transfer", note: "Перевод между своими", link: first)
    }

    mutating func generateMonth(_ offset: Int) throws {
        let start = today.monthStart(offset)
        let last = offset == 0 ? today.d : start.daysInMonth
        let day = { (d: Int) in Day(y: start.y, m: start.m, d: d) }
        let index = offset + months

        // доходы
        if last >= 5 {
            let salary = Int64((160_000 + 1_500 * index) / 500 * 500) * 100
            try addOperation(day(5), salary, account: Demo.card, kind: "income", category: "Зарплата", merchant: "Работодатель")
        }
        if last >= 18, rng.chance(0.6) {
            try addOperation(day(18), Int64(rng.int(15...45) * 1_000) * 100, account: Demo.card, kind: "income",
                             category: "Второй проект", merchant: "Заказчик")
        }
        if last >= 20, offset <= DemoPortfolio.startOffset {
            try addOperation(day(20), Int64(rng.int(25...85) * 100) * 100, account: Demo.bonds, kind: "income",
                             category: "Купоны и дивиденды", merchant: "Брокер")
        }
        if rng.chance(0.3) {
            try addOperation(day(rng.int(1...last)), Int64(rng.int(30...120) * 100) * 100, account: Demo.card,
                             kind: "income", category: rng.pick(["Продажи", "Подарки", "Семья"]))
        }

        // постоянные расходы
        if last >= 10 {
            try addOperation(day(10), -4_200_000, account: Demo.card, kind: "expense", category: "Квартира",
                             merchant: "Аренда квартиры", bank: "Переводы")
        }
        if last >= 12 {
            try addOperation(day(12), -Int64(5_200 + rng.int(0...5) * 220) * 100, account: Demo.card, kind: "expense",
                             category: "КУ", merchant: "ЖКУ · управляющая компания", bank: "ЖКХ")
        }

        // переменные расходы
        var marketplace: (id: Int64, day: Int, minor: Int64, merchant: String)?
        for s in Demo.spending {
            for _ in 0..<(s.count * last + start.daysInMonth / 2) / start.daysInMonth {
                let d = rng.int(1...last)
                let merchant = rng.pick(s.merchants)
                let minor = Int64(rng.int(s.range) / 10 * 10) * 100
                let id = try addOperation(day(d), -minor, account: s.account, kind: "expense", category: s.category,
                                          merchant: merchant, bank: s.bank)
                if s.category == "Маркетплейсы" { marketplace = (id, d, minor, merchant) }
            }
        }
        if Demo.refundOffsets.contains(offset), let m = marketplace {
            try addOperation(day(min(m.day + 4, last)), m.minor, account: Demo.card, kind: "refund",
                             category: "Маркетплейсы", merchant: m.merchant, bank: "Онлайн-покупки",
                             note: "Возврат товара", link: m.id)
        }

        // события
        for e in Demo.events where e.offset == offset {
            for line in e.lines {
                for _ in 0..<line.count {
                    let d = rng.int(e.days.lowerBound...min(e.days.upperBound, last))
                    try addOperation(day(d), -Int64(rng.int(line.range)) * 100, account: e.account, kind: "expense",
                                     category: line.category, merchant: line.merchant, tag: e.name)
                }
            }
        }

        // переводы между своими
        if last >= 6 { try addTransfer(day(6), from: Demo.card, to: Demo.savings, out: 4_000_000, into: 4_000_000) }
        if last >= 7 {
            try addTransfer(day(7), from: Demo.card, to: Demo.bonds, out: 2_000_000, into: 2_000_000)
            if offset > DemoPortfolio.startOffset { try rewriteHoldings(Demo.bonds, day(7), sweep: true) }
        }
        if last >= 8 { try addTransfer(day(8), from: Demo.card, to: Demo.cashRub, out: 1_000_000, into: 1_000_000) }
        if last >= 9 {
            let out: Int64 = 1_600_000
            try addTransfer(day(9), from: Demo.card, to: Demo.cashUsd, out: out, into: Int64((Double(out) / fx[day(9)]!).rounded()))
        }

        // рынок и проценты, сверка на конец месяца. В текущем месяце сверки нет: баланс = сверка прошлого
        // месяца + операции, поэтому запись ⌘K на сегодня сразу меняет баланс.
        guard offset != 0 else { return }
        for a in Demo.accounts where offset <= DemoPortfolio.startOffset || !DemoPortfolio.accounts.contains(a.name) {
            guard let drift = a.drift else { continue }
            let rate = drift.mean + drift.spread * (2 * rng.double() - 1)
            balance[a.name] = Int64((Double(balance[a.name]!) * (1 + rate)).rounded())
        }
        try snapshot(start.monthEnd, skipPortfolio: offset > DemoPortfolio.startOffset)
        if offset == DemoPortfolio.startOffset { try startPortfolio(start.monthEnd) }
        if offset > DemoPortfolio.startOffset {
            for account in DemoPortfolio.ordered { try rewriteHoldings(account, start.monthEnd, sweep: false) }
        }
    }

    /// Сверка балансов. У счетов с позициями после начала портфеля деньги считаются сами: снимок состава + операции + выплаты.
    mutating func snapshot(_ day: Day, skipPortfolio: Bool = false) throws {
        for a in Demo.accounts where !a.archived && !(skipPortfolio && DemoPortfolio.accounts.contains(a.name)) {
            try db.execute(sql: "INSERT INTO balance_snapshot (account_id, date, amount_minor) VALUES (?, ?, ?)",
                           arguments: [accountID[a.name], day.text, balance[a.name]])
        }
    }

    // MARK: план

    mutating func insertPlanned() throws {
        let month = today.month
        let purchase = today.monthStart(2), trip = today.monthStart(1)
        let rows: [(name: String, kind: String, category: String?, minor: Int64, currency: String, schedule: String,
                    date: String?, day: Int?, security: String?, source: String)] = [
            ("Зарплата", "income", "Зарплата", Int64((160_000 + 1_500 * months) / 500 * 500) * 100, "RUB", "monthly", nil, 5, nil, "schedule"),
            ("Аренда квартиры", "expense", "Квартира", 4_200_000, "RUB", "monthly", nil, 10, nil, "schedule"),
            ("ЖКУ", "expense", "КУ", 560_000, "RUB", "monthly", nil, 12, nil, "schedule"),
            ("Подписки и хостинг", "expense", "Подписки и хостинг", 199_000, "RUB", "monthly", nil, 5, nil, "schedule"),
            ("Новый ноутбук", "expense", "Маркетплейсы", 12_000_000, "RUB", "once",
             Day(y: purchase.y, m: purchase.m, d: 14).text, nil, nil, "plan"),
            ("Поездка", "expense", nil, 12_000_000, "RUB", "once", Day(y: trip.y, m: trip.m, d: 20).text, nil, nil, "plan"),
        ]
        for r in rows {
            try db.execute(sql: """
                INSERT INTO planned (name, kind, category_id, amount_minor, currency, schedule, date, day_of_month, from_month, security, source)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [r.name, r.kind, r.category.flatMap { categoryID[$0] }, r.minor, r.currency, r.schedule, r.date, r.day,
                                 r.schedule == "monthly" ? month : nil, r.security, r.source])
        }
    }
}

// MARK: - Портфель

/// Бумаги и монеты демо. Инструменты ручные (`manual`): автоматика демо-сейфа не ходит в T-Invest с выдуманными ключами.
private enum DemoPortfolio {
    /// Снимок состава — на конец этого месяца (относительно текущего); раньше инвестсчета — суммы, как у пользователя до ввода позиций.
    static let startOffset = -12

    struct Bond {
        let months: [Int]
        let day: Int
        /// Купон на облигацию, в валюте бумаги.
        let coupon: Double
        /// Погашение: через столько месяцев от текущего, день.
        let maturity: (months: Int, day: Int)
        var floating = false
    }

    struct Spec {
        let name: String
        let ticker: String
        let kind: String
        let cls: String
        let currency: String
        /// Цена сегодня: у облигаций — % номинала 1000.
        let price: Double
        /// Месячный тренд и разброс цены.
        let move: Double
        let spread: Double
        var bond: Bond?
        var market: (source: String, key: String, isin: String?, maturity: String?)?
    }

    static let instruments: [Spec] = [
        Spec(name: "ОФЗ · выпуск 12", ticker: "SU-DEMO12", kind: "bond", cls: "bonds", currency: "RUB", price: 98.5, move: 0.001, spread: 0.003,
             bond: Bond(months: [6, 12], day: 15, coupon: 38.9, maturity: (12, 15))),
        Spec(name: "ОФЗ 26238", ticker: "SU26238RMFS4", kind: "bond", cls: "bonds", currency: "RUB", price: 50.3, move: 0.0005, spread: 0.002,
             market: ("tinvest", "92b9e913-d7df-4164-bd83-1013c819bf44", "RU000A1038V6", "2041-05-15")),
        Spec(name: "ОФЗ-ПК · выпуск 31", ticker: "SU-DEMO31", kind: "bond", cls: "bonds", currency: "RUB", price: 99.2, move: 0.0002, spread: 0.002,
             bond: Bond(months: [3, 6, 9, 12], day: 23, coupon: 41.4, maturity: (66, 23), floating: true)),
        Spec(name: "ЕвроТрейд · 28", ticker: "ET-28", kind: "bond", cls: "fx_bonds", currency: "USD", price: 99.45, move: -0.0003, spread: 0.002,
             bond: Bond(months: [1, 7], day: 20, coupon: 30, maturity: (13, 20))),
        Spec(name: "ЛУКОЙЛ", ticker: "LKOH", kind: "share", cls: "stocks", currency: "RUB", price: 5_500, move: 0.015, spread: 0.05,
             market: ("tinvest", "02cfdf61-6298-4c0f-a9ca-9cabc82afaf3", "RU0009024277", nil)),
        Spec(name: "Техносплав", ticker: "TECH", kind: "share", cls: "stocks", currency: "RUB", price: 548, move: -0.008, spread: 0.05),
        Spec(name: "Северный индекс", ticker: "SEVX", kind: "fund", cls: "fund", currency: "RUB", price: 1130, move: 0.009, spread: 0.025),
        Spec(name: "Ликвидность", ticker: "LIQ", kind: "fund", cls: "money_market", currency: "RUB", price: 1.92, move: 0.0135, spread: 0.0005),
        Spec(name: "Bitcoin", ticker: "BTC", kind: "crypto", cls: "crypto", currency: "USD", price: 61_400, move: 0.02, spread: 0.08,
             market: ("coingecko", "bitcoin", nil, nil)),
        Spec(name: "Ether", ticker: "ETH", kind: "crypto", cls: "crypto", currency: "USD", price: 3_080, move: 0.01, spread: 0.1,
             market: ("coingecko", "ethereum", nil, nil)),
        Spec(name: "Tether", ticker: "USDT", kind: "crypto", cls: "crypto", currency: "USD", price: 1, move: 0, spread: 0.0005,
             market: ("coingecko", "tether", nil, nil)),
    ]

    /// (счёт, инструмент, базовое количество, средняя цена: у облигаций — % номинала). Количество подгоняется под баланс счёта.
    static let positions: [(account: String, ticker: String, quantity: Double, average: Double)] = [
        (Demo.bonds, "SU-DEMO12", 120, 96.8), (Demo.bonds, "SU26238RMFS4", 390, 54.5), (Demo.bonds, "SU-DEMO31", 60, 98.6),
        (Demo.bonds, "LIQ", 12_000, 1.71),
        ("ИИС «Север»", "LKOH", 18, 5_200), ("ИИС «Север»", "TECH", 150, 611),
        ("Брокер «Восток»", "LKOH", 9, 5_450), ("Брокер «Восток»", "SEVX", 100, 1_010), ("Брокер «Восток»", "LIQ", 8_000, 1.84),
        ("Брокер «Восток» $", "ET-28", 2, 97.2),
        ("Биржа A", "BTC", 0.022, 44_800), ("Биржа A", "USDT", 1_006.4, 1), ("Биржа A", "ETH", 0.31, 3_650),
        ("Аппаратный кошелёк", "BTC", 0.012, 27_300), ("Аппаратный кошелёк", "ETH", 0.26, 1_980),
    ]

    static let accounts = Set(positions.map(\.account))
    static let ordered = positions.map(\.account).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }

    /// Деньги на счёте при снимке, в единицах валюты счёта.
    static let cash = [Demo.bonds: 1_800.0]

    /// Дивиденды: (тикер, реестр и выплата — месяц от текущего и день, на акцию).
    static let dividends: [(ticker: String, month: Int, record: Int, pay: Int, amount: Double)] = [
        ("TECH", -6, 10, 25, 35), ("TECH", -5, 6, 20, 24), ("TECH", 0, 26, 28, 28), ("TECH", 1, 12, 27, 38),
    ]
}

extension Generator {
    /// Начало портфеля: инструменты, цены, выплаты, снимок состава каждого инвестсчёта на `day` с количествами под его баланс.
    mutating func startPortfolio(_ day: Day) throws {
        let horizon = today.adding(days: 3 * 366)
        var ids: [String: Int64] = [:], specs: [String: DemoPortfolio.Spec] = [:]
        for spec in DemoPortfolio.instruments {
            let maturity = try spec.market?.maturity.map(Day.init)
                ?? spec.bond.map { b in Day(y: today.monthStart(b.maturity.months).y, m: today.monthStart(b.maturity.months).m, d: b.maturity.day) }
            let isBond = spec.kind == "bond"
            try db.execute(sql: """
                INSERT INTO instrument (kind, class, name, ticker, currency, source, source_key, isin, nominal_minor, floating, maturity_date)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [spec.kind, spec.cls, spec.name, spec.ticker, spec.currency, spec.market?.source ?? "manual",
                                 spec.market?.key, spec.market?.isin, isBond ? 100_000 : nil, spec.bond?.floating ?? false, maturity?.text])
            ids[spec.ticker] = db.lastInsertedRowID
            specs[spec.ticker] = spec
            if let market = spec.market,
               USDT.matches(kind: spec.kind, currency: spec.currency, source: market.source, key: market.key, ticker: spec.ticker) { continue }
            let coupons = spec.bond.map { couponDays($0, from: day.monthStart(-12), to: min(maturity!, horizon)) } ?? []

            // Синтетическая история на снимок и концы месяцев. Для источников оставляем сегодняшний день автоматике.
            let last = spec.market == nil ? today : max(day, today.previous)
            var dates = [day], m = day.monthStart(1)
            while m.monthEnd < last { dates.append(m.monthEnd); m = m.monthStart(1) }
            if dates.last != last { dates.append(last) }
            var price = spec.price / pow(1 + spec.move, Double(dates.count - 1))
            for d in dates {
                if d != day { price *= 1 + spec.move + spec.spread * (2 * rng.double() - 1) }
                let unit = isBond ? price * 10 : price
                var aci = 0.0
                if let b = spec.bond {
                    if let next = coupons.first(where: { $0 > d }) {
                        let prev = coupons.last { $0 <= d } ?? next.adding(days: -365 / b.months.count)
                        aci = b.coupon * Double(d.days(since: prev)) / Double(next.days(since: prev))
                    }
                }
                try db.execute(sql: "INSERT INTO price (instrument_id, date, price_nano, aci_nano) VALUES (?, ?, ?, ?)",
                               arguments: [ids[spec.ticker], d.text, Int64((unit * 1e9).rounded()), Int64((aci * 1e9).rounded())])
            }

            // Купоны и погашение. Флоатер: известен только ближайший будущий купон.
            if let b = spec.bond {
                var future = 0
                for pay in coupons {
                    if pay > today { future += 1 }
                    let amount: Int64? = b.floating && future > 1 ? nil : Int64(b.coupon * 1e9)
                    try insertPayout(ids[spec.ticker]!, "coupon", pay.adding(days: -1), pay, amount)
                }
                if maturity! <= horizon { try insertPayout(ids[spec.ticker]!, "principal", maturity!.adding(days: -1), maturity!, 1_000_000_000_000) }
            }
        }
        for d in DemoPortfolio.dividends {
            let month = today.monthStart(d.month)
            try insertPayout(ids[d.ticker]!, "dividend", Day(y: month.y, m: month.m, d: d.record), Day(y: month.y, m: month.m, d: d.pay),
                             Int64(d.amount * 1e9))
        }

        // Снимки состава: базовые количества, умноженные на коэффициент под баланс счёта.
        let ledger = Ledger(db)
        for account in DemoPortfolio.ordered {
            let rows = DemoPortfolio.positions.filter { $0.account == account }
            let cash = DemoPortfolio.cash[account] ?? 0
            let units = try rows.map { r in Double(try ledger.unitPrice(instrumentID: ids[r.ticker]!, on: day)) / 1e9 }
            let raw = zip(rows, units).reduce(0) { $0 + $1.0.quantity * $1.1 }
            let factor = (Double(balance[account]!) / 100 - cash) / raw
            let positions: [[String: Any]] = rows.map { r in
                let crypto = specs[r.ticker]!.kind == "crypto"
                let q = r.quantity * factor
                return ["instrument": ids[r.ticker]!,
                        "quantity": crypto ? String(format: "%.8f", q) : String(Int(q.rounded())),
                        "average_price": String(format: "%.6f", specs[r.ticker]!.kind == "bond" ? r.average * 10 : r.average)]
            }
            try writeHoldings(account, day, cash: cash, positions)
        }
    }

    /// Снимок состава, как его раз в месяц обновляет агент пользователя: те же позиции и текущие деньги.
    /// `sweep` — пополнение «Брокер «Север»» уходит в «Ликвидность», на счёте остаётся резерв.
    mutating func rewriteHoldings(_ name: String, _ day: Day, sweep: Bool) throws {
        let ledger = Ledger(db), account = accountID[name]!
        let cash = try ledger.balance(accountID: account, on: day)
        let liq = try Int64.fetchOne(db, sql: "SELECT id FROM instrument WHERE ticker = 'LIQ'")!
        let unit = try ledger.unitPrice(instrumentID: liq, on: day)
        let buy = sweep ? max(0, (cash - 180_000) * 10_000_000 / unit) : 0
        var positions: [[String: Any]] = []
        for row in try Row.fetchAll(db, sql: """
            SELECT p.instrument_id, p.quantity, p.avg_price_nano FROM position p
            WHERE p.snapshot_id = (SELECT id FROM holdings_snapshot WHERE account_id = ? ORDER BY date DESC LIMIT 1)
            """, arguments: [account]) {
            let id: Int64 = row["instrument_id"]
            var q: Int64 = row["quantity"], average: Int64 = row["avg_price_nano"]
            if id == liq && buy > 0 {
                let units = q / 100_000_000
                average = (units * average + buy * unit) / (units + buy)
                q = (units + buy) * 100_000_000
            }
            positions.append(["instrument": id, "quantity": Portfolio.text(q, Schema.quantityScale),
                              "average_price": Portfolio.text(average, Schema.priceScale)])
        }
        let left = cash - buy * unit / 10_000_000
        try writeHoldings(name, day, cash: Double(left) / Double(Market.pow10(try Currencies.scale(db, currencyOf[name]!))), positions)
    }

    private mutating func writeHoldings(_ account: String, _ day: Day, cash: Double, _ positions: [[String: Any]]) throws {
        let file = try JSONSerialization.data(withJSONObject: ["positions": positions])
        _ = try Holdings.set(db, account: account, date: day, cash: String(format: "%.2f", cash), file: file, dryRun: false)
        balance[account] = try Ledger(db).balance(accountID: accountID[account]!, on: day)
    }

    private func insertPayout(_ id: Int64, _ kind: String, _ record: Day, _ pay: Day, _ amount: Int64?) throws {
        try db.execute(sql: """
            INSERT INTO payout (instrument_id, kind, record_date, pay_date, amount_nano, fetched_at) VALUES (?, ?, ?, ?, ?, ?)
            """, arguments: [id, kind, record.text, pay.text, amount, today.text])
    }

    /// Даты купонов в [from, to] по месяцам и дню выпуска.
    private func couponDays(_ b: DemoPortfolio.Bond, from: Day, to: Day) -> [Day] {
        var out: [Day] = [], m = from.monthStart()
        while m <= to {
            if b.months.contains(m.m) {
                let d = Day(y: m.y, m: m.m, d: min(b.day, m.daysInMonth))
                if d >= from && d <= to { out.append(d) }
            }
            m = m.monthStart(1)
        }
        return out
    }
}

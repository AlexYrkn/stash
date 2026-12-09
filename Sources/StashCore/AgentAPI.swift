import Foundation
import GRDB

/// Команды агента (Д7, Д8): строка JSON-запроса → строка JSON-ответа. Без сокета, под тестами.
///
/// Запрос: `{"cmd": "import ops", "args": {"source": "nov.pdf", "dry_run": true}, "file": "<содержимое>"}`.
/// Ответ: `{"ok": true, "result": …}` или `{"ok": false, "error": {"code", "message"}}`.
/// Импорт с конфликтами — `ok: false`, код `conflict`, а в `result` список конфликтов.
public enum AgentAPI {
    /// `fetch` — HTTP для команд, которым нужны источники (T-Invest, CoinGecko): приложение даёт `HTTP.live`, тесты — заглушку.
    public static func handle(_ request: Data, vault: Vault?, fetch: HTTP.Fetch) -> Data {
        do {
            let req = try Request(request)
            guard let command = commands[req.cmd] else {
                throw APIError(.unknownCommand, "Нет команды «\(req.cmd)». Список — stash --help")
            }
            let unknown = Set(req.args.keys).subtracting(command.args)
            guard unknown.isEmpty else {
                throw APIError(.badInput, "«\(req.cmd)» не знает аргументов: \(unknown.sorted().map { "--" + $0.replacingOccurrences(of: "_", with: "-") }.joined(separator: ", "))")
            }
            if command.needsVault, vault == nil { throw APIError(.locked, "Открой stash и сейф") }
            return try command.run(req, vault, fetch)
        } catch let error as APIError {
            return failure(error)
        } catch {
            return failure(APIError(.internalError, error.localizedDescription))
        }
    }

    // MARK: команды

    private struct Command: Sendable {
        let summary: String
        var args: Set<String> = []
        var required: Set<String> = []
        var needsVault = true
        var takesFile = false
        let run: @Sendable (Request, Vault?, HTTP.Fetch) throws -> Data
    }

    private static let period: Set<String> = ["from", "to", "currency"]

    private static let commands: [String: Command] = [
        "status": Command(summary: "Имя открытого сейфа") { _, vault, _ in success(["vault": vault!.name]) },
        "schema": Command(summary: "JSON-схема партий импорта (ops, balances, periods, planned, migration)", needsVault: false) { _, _, _ in
            Data(#"{"ok":true,"result":"#.utf8) + Data(ImportSchema.json.utf8) + Data("}".utf8)
        },
        "catalog": Command(summary: "Каталог команд для адаптеров (MCP)", needsVault: false) { _, _, _ in success(catalog()) },

        "accounts": read("Список счетов") { db, _ in try Dictionaries.accounts(db) },
        "categories": read("Список категорий") { db, _ in try Dictionaries.categories(db) },
        "tags": read("Список тегов") { db, _ in try Dictionaries.tags(db) },
        "rules": read("Список правил категоризации") { db, _ in try Dictionaries.rules(db) },
        "accounts add": write("Добавить счёт (class: класс счёта)", ["name", "class", "currency"], required: ["name", "class", "currency"]) { db, a in
            try Dictionaries.addAccount(db, name: a.string("name"), class: a.string("class"), currency: a.string("currency"))
        },
        "accounts archive": write("Архивировать счёт", ["name"], required: ["name"]) { db, a in
            try Dictionaries.archiveAccount(db, name: a.string("name"))
            return ["archived": try a.string("name")]
        },
        "categories add": write("Добавить категорию (kind: expense|income)", ["name", "kind", "group"], required: ["name", "kind", "group"]) { db, a in
            try Dictionaries.addCategory(db, name: a.string("name"), kind: a.string("kind"), group: a.string("group"))
        },
        "tags add": write("Добавить тег-событие (from, to — даты YYYY-MM-DD)", ["name", "from", "to", "note"], required: ["name"]) { db, a in
            try Dictionaries.addTag(db, name: a.string("name"), from: a.optionalDay("from"), to: a.optionalDay("to"), note: a.optional("note"))
        },
        "rules add": write("Добавить правило категоризации", ["category", "kind", "match_merchant", "match_bank_category", "match_text", "amount_min", "amount_max", "tag"], required: ["category"]) { db, a in
            try Dictionaries.addRule(
                db, category: a.string("category"), kind: a.optional("kind"),
                matchMerchant: a.optional("match_merchant"), matchBankCategory: a.optional("match_bank_category"),
                matchText: a.optional("match_text"), amountMin: a.optional("amount_min"), amountMax: a.optional("amount_max"),
                tag: a.optional("tag"), origin: "agent")
        },
        "rules delete": write("Удалить правило по номеру", ["id"], required: ["id"]) { db, a in
            try Dictionaries.deleteRule(db, id: a.int("id"))
            return ["deleted": try a.int("id")]
        },
        "events": read("Список событий с итогами (currency: RUB|USD)", ["currency"]) { db, a in try Events.list(db, in: a.optional("currency") ?? "RUB") },
        "event": read("Детали события по тегу (currency: RUB|USD)", ["tag", "currency"], required: ["tag"]) { db, a in try Events.detail(db, tag: a.string("tag"), in: a.optional("currency") ?? "RUB") },
        "tags mark": write("Поставить или снять тег у операций (add, remove — id операций через запятую, из query ops)", ["tag", "add", "remove"], required: ["tag"]) { db, a in
            try Events.tagOps(db, tag: a.string("tag"), add: a.ids("add"), remove: a.ids("remove"))
        },
        "tags delete": write("Удалить тег; траты остаются, снимается только тег", ["name"], required: ["name"]) { db, a in
            try Events.delete(db, name: a.string("name"))
            return ["deleted": try a.string("name")]
        },

        "forecast": read("Прогноз по месяцам (currency: RUB|USD, today: дата YYYY-MM-DD)", ["currency", "today"]) { db, a in
            try Forecast.months(db, today: a.optionalDay("today") ?? Self.today(), in: a.optional("currency") ?? "RUB")
        },
        "planned list": read("Список плановых операций") { db, _ in try Planned.list(db) },
        "planned delete": write("Удалить плановую операцию по номеру", ["id"], required: ["id"]) { db, a in
            try Planned.delete(db, id: a.int("id"))
            return ["deleted": try a.int("id")]
        },

        "import ops": importCommand(.ops, "Импорт операций"),
        "import balances": importCommand(.balances, "Импорт остатков"),
        "import periods": importCommand(.periods, "Импорт периодов"),
        "import planned": importCommand(.planned, "Импорт плановых операций"),
        "import migration": importCommand(.migration, "Импорт миграции"),

        "batch list": read("Список партий импорта") { db, _ in try Batches.list(db) },
        "batch": read("Показать партию импорта по номеру", ["id"], required: ["id"]) { db, a in try Batches.show(db, id: a.int("id")) },
        "batch undo": write("Откатить партию импорта по номеру", ["id"], required: ["id"]) { db, a in
            try Batches.undo(db, id: a.int("id"))
            return ["undone": try a.int("id")]
        },

        "balances list": read("Сверки остатков, новые сверху (from, to — даты YYYY-MM-DD)", ["account", "from", "to"]) { db, a in
            try Balances.list(db, account: a.optional("account"), from: a.optionalDay("from"), to: a.optionalDay("to"))
        },
        "balances delete": write("Удалить сверку счёта на дату: баланс снова считается от предыдущей сверки",
                                 ["account", "date"], required: ["account", "date"]) { db, a in
            try Balances.delete(db, account: a.string("account"), date: a.day("date"))
        },
        "ops delete": write("Удалить операции (ids — номера через запятую, из query ops); перевод удаляется парой",
                            ["ids"], required: ["ids"]) { db, a in
            try Ops.delete(db, ids: a.ids("ids"))
        },
        "periods list": read("Записи за период: P&L, доходы и расходы без операций (from, to — даты YYYY-MM-DD)",
                             ["from", "to", "category"]) { db, a in
            try Periods.list(db, from: a.optionalDay("from"), to: a.optionalDay("to"), category: a.optional("category"))
        },
        "periods delete": write("Удалить запись за период по номеру (из periods list)", ["id"], required: ["id"]) { db, a in
            try Periods.delete(db, id: try a.int("id"))
        },

        "query ops": read("Операции за период (from, to — даты YYYY-MM-DD)", ["from", "to", "account", "category"], required: ["from", "to"]) { db, a in
            try Queries.ops(db, from: a.day("from"), to: a.day("to"), account: a.optional("account"), category: a.optional("category"))
        },
        "report": read("Отчёт за период (currency: RUB|USD)", period.union(["events_separate"]), required: ["from", "to"]) { db, a in
            try Ledger(db).report(from: a.day("from"), to: a.day("to"), in: a.optional("currency") ?? "RUB",
                                  eventsSeparate: a.flag("events_separate"))
        },
        "instruments find": Command(summary: "Найти бумагу в T-Invest или монету в CoinGecko (source: tinvest|coingecko, query: тикер, ISIN или название)",
                                    args: ["query", "source"], required: ["query", "source"]) { req, vault, fetch in
            let token = try vault!.db.read { try TInvest.storedToken($0) }
            return success(try Instruments.find(query: req.string("query"), source: req.string("source"), token: token, fetch: fetch))
        },
        "instruments add": Command(summary: "Добавить инструмент: source tinvest|coingecko + key из instruments find, или source manual + name, kind, currency; class — свой класс (например money_market)",
                                   args: ["source", "key", "class", "name", "kind", "currency"], required: ["source"]) { req, vault, fetch in
            let source = try req.string("source"), assetClass = try req.optional("class")
            if source == "manual" {
                return success(try vault!.db.write {
                    try Instruments.addManual($0, name: req.string("name"), kind: req.string("kind"), currency: req.string("currency"), assetClass: assetClass)
                })
            }
            let key = try req.string("key")
            let token = try vault!.db.read { try TInvest.storedToken($0) }
            let details = try Instruments.details(token, source: source, key: key, fetch: fetch)
            let added = try vault!.db.write { try Instruments.add($0, source: source, key: key, details: details, assetClass: assetClass) }
            guard added.priceDate == nil, !added.isUSDT else { return success(added) }
            // История цен и выплат сразу: без цены на дату `holdings set` в прошлое не запишется.
            let loaded = try Market.refresh(vault!.db, today: Self.today(), fetch: fetch, only: added.id)
            guard loaded.errors.isEmpty else {
                throw APIError(.source, "«\(added.name)» добавлен (id \(added.id)), но история цен не загрузилась: \(loaded.errors.joined(separator: "; ")). Повтори prices refresh")
            }
            return success(try vault!.db.read { try Instruments.info($0, added.id) })
        },
        "prices refresh": Command(summary: "Обновить цены и выплаты всех инструментов из T-Invest и CoinGecko (то же делает приложение каждый день)") { _, vault, fetch in
            success(try Market.refresh(vault!.db, today: Self.today(), fetch: fetch))
        },
        "instruments list": read("Инструменты сейфа с последней ценой") { db, _ in try Instruments.list(db) },
        "instruments class": write("Сменить класс инструмента (class: \(Schema.instrumentClasses.joined(separator: "|")))", ["id", "class"], required: ["id", "class"]) { db, a in
            try Instruments.setClass(db, id: a.int("id"), assetClass: a.string("class"))
        },
        "prices set": write("Цена ручного инструмента на дату (price — за единицу, aci — НКД)", ["id", "date", "price", "aci"], required: ["id", "date", "price"]) { db, a in
            try Instruments.setPrice(db, id: a.int("id"), date: a.day("date"), price: a.string("price"), aci: a.optional("aci"))
        },

        "holdings set": Command(summary: #"Снимок состава счёта на дату: позиции из file ({"positions": [{"instrument": id, "quantity": "10", "average_price": "101.5"}]}) и деньги cash — одной записью; dry_run — разница и оценка без записи"#,
                                args: ["account", "date", "cash", "dry_run"], required: ["account", "date", "cash"], takesFile: true) { req, vault, _ in
            guard let file = req.file else { throw APIError(.badInput, "Нужен --file с позициями") }
            return success(try vault!.db.write {
                try Holdings.set($0, account: req.string("account"), date: req.day("date"), cash: req.string("cash"),
                                 file: Data(file.utf8), dryRun: req.flag("dry_run"))
            })
        },
        "holdings delete": write("Удалить снимок состава счёта на дату; сверка денег на эту дату остаётся (balances delete)",
                                 ["account", "date"], required: ["account", "date"]) { db, a in
            try Holdings.delete(db, account: a.string("account"), date: a.day("date"))
        },
        "holdings list": read("Позиции, сведённые по счетам, и результат за период (group: securities|crypto; account — один счёт; по умолчанию с 1-го числа по сегодня)",
                              period.union(["group", "account"])) { db, a in
            let today = try Self.today()
            guard let group = Portfolio.Group(rawValue: try a.optional("group") ?? "securities") else {
                throw APIError(.badInput, "group: securities или crypto")
            }
            return try Portfolio.summary(db, group: group, from: a.optionalDay("from") ?? today.monthStart(), to: a.optionalDay("to") ?? today,
                                         in: a.optional("currency") ?? "RUB", account: a.optional("account"))
        },
        "payouts list": read("Купоны, дивиденды и возвраты номинала по бумагам портфеля с выплатой в [from, to]", period.union(["today"]), required: ["from", "to"]) { db, a in
            try Portfolio.payouts(db, from: a.day("from"), to: a.day("to"), today: a.optionalDay("today") ?? Self.today(), in: a.optional("currency") ?? "RUB")
        },

        "decomposition": read("Декомпозиция за период (currency: RUB|USD)", period, required: ["from", "to"]) { db, a in
            try Ledger(db).decomposition(from: a.day("from"), to: a.day("to"), in: a.optional("currency") ?? "RUB")
        },
    ]

    /// Каталог для адаптеров (MCP): одно место правды о командах, аргументах и обязательных.
    private struct CatalogEntry: Encodable {
        struct Arg: Encodable { let name, type: String; let required: Bool }
        let name, summary: String
        let args: [Arg]
        let file: Bool
    }

    private static func catalog() -> [CatalogEntry] {
        commands.filter { $0.key != "catalog" }.sorted { $0.key < $1.key }.map { name, command in
            CatalogEntry(name: name, summary: command.summary, args: command.args.sorted().map {
                .init(name: $0, type: ["dry_run", "events_separate"].contains($0) ? "boolean" : $0 == "id" ? "integer" : "string",
                      required: command.required.contains($0))
            }, file: command.takesFile)
        }
    }

    /// Сегодня по часам Mac; `--today D` задаёт дату явно (тесты, «а что было бы»).
    private static func today() throws -> Day {
        try Day(Date.now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day()))
    }

    private static func read<T: Encodable & Sendable>(_ summary: String, _ args: Set<String> = [], required: Set<String> = [], _ body: @escaping @Sendable (Database, Request) throws -> T) -> Command {
        Command(summary: summary, args: args, required: required) { req, vault, _ in success(try vault!.db.read { try body($0, req) }) }
    }

    private static func write<T: Encodable & Sendable>(_ summary: String, _ args: Set<String>, required: Set<String>, _ body: @escaping @Sendable (Database, Request) throws -> T) -> Command {
        Command(summary: summary, args: args, required: required) { req, vault, _ in success(try vault!.db.write { try body($0, req) }) }
    }

    private static func importCommand(_ kind: ImportKind, _ summary: String) -> Command {
        Command(summary: summary + " из JSON партии (file, формат — инструмент schema); dry_run — проверка без записи",
                args: ["source", "dry_run"], required: ["source"], takesFile: true) { req, vault, _ in
            guard let file = req.file else { throw APIError(.badInput, "Нужен --file с JSON партии (формат — stash schema)") }
            let source = try req.string("source")
            let dryRun = try req.flag("dry_run")
            let result = try vault!.db.write { try Importer.run($0, kind: kind, file: Data(file.utf8), source: source, dryRun: dryRun) }
            guard result.conflicts.isEmpty else {
                return encode(Envelope(ok: false, result: result,
                                       error: APIError(.conflict, "Конфликтов: \(result.conflicts.count). Ничего не записано")))
            }
            return success(result)
        }
    }

    // MARK: запрос и ответ

    struct Request: Sendable {
        let cmd: String
        let args: [String: Arg]
        let file: String?

        enum Arg: Sendable {
            case string(String), int(Int64), bool(Bool)
        }

        init(_ data: Data) throws {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cmd = object["cmd"] as? String else {
                throw APIError(.badInput, #"Запрос — JSON {"cmd": …, "args": {…}}"#)
            }
            var args: [String: Arg] = [:]
            for (key, value) in object["args"] as? [String: Any] ?? [:] {
                switch value {
                case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID(): args[key] = .bool(n.boolValue)
                case let n as NSNumber: args[key] = .int(n.int64Value)
                case let s as String: args[key] = .string(s)
                default: throw APIError(.badInput, "Аргумент --\(key): строка, число или флаг")
                }
            }
            (self.cmd, self.args, self.file) = (cmd, args, object["file"] as? String)
        }

        func optional(_ key: String) throws -> String? {
            switch args[key] {
            case nil: nil
            case .string(let s): s
            case .int(let n): String(n)
            case .bool: throw APIError(.badInput, "--\(key.replacingOccurrences(of: "_", with: "-")) нужно значение")
            }
        }

        func string(_ key: String) throws -> String {
            guard let value = try optional(key) else {
                throw APIError(.badInput, "Нужен --\(key.replacingOccurrences(of: "_", with: "-"))")
            }
            return value
        }

        func int(_ key: String) throws -> Int64 {
            guard let value = Int64(try string(key)) else { throw APIError(.badInput, "--\(key) — целое число") }
            return value
        }

        /// Номера через запятую: `1,2,3`; нет аргумента — пусто.
        func ids(_ key: String) throws -> [Int64] {
            try (optional(key) ?? "").split(separator: ",").map {
                guard let id = Int64($0.trimmingCharacters(in: .whitespaces)) else {
                    throw APIError(.badInput, "--\(key) — номера операций через запятую: 1,2,3")
                }
                return id
            }
        }

        func day(_ key: String) throws -> Day { try Day(string(key)) }
        func optionalDay(_ key: String) throws -> Day? { try optional(key).map(Day.init) }

        func flag(_ key: String) throws -> Bool {
            switch args[key] {
            case nil: false
            case .bool(let b): b
            default: throw APIError(.badInput, "--\(key.replacingOccurrences(of: "_", with: "-")) — флаг без значения")
            }
        }
    }

    private struct Envelope<T: Encodable>: Encodable {
        let ok: Bool
        var result: T?
        var error: APIError?
    }

    private struct Nothing: Encodable {}

    private static func success<T: Encodable>(_ value: T) -> Data { encode(Envelope(ok: true, result: value)) }
    private static func failure(_ error: APIError) -> Data { encode(Envelope<Nothing>(ok: false, error: error)) }

    private static func encode<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Кодирование своих типов не падает; если всё же упало — это ошибка программы, а не агента.
        return (try? encoder.encode(value)) ?? Data(#"{"ok":false,"error":{"code":"internal","message":"не удалось закодировать ответ"}}"#.utf8)
    }
}

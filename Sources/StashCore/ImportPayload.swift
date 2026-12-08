import Foundation

/// Вид файла импорта (`stash import <kind>`).
public enum ImportKind: String, Codable, CaseIterable, Sendable {
    case ops, balances, periods, planned, migration

    /// Разделы JSON, которые допустимы в файле этого вида.
    var sections: [String] {
        switch self {
        case .ops: ["operations"]
        case .balances: ["balances"]
        case .periods: ["periods"]
        case .planned: ["planned"]
        case .migration: ["fx", "balances", "periods"]
        }
    }
}

// MARK: - Формат файлов
//
// JSON, ключи в snake_case. Деньги — десятичные СТРОКИ (`"-1234.50"`, Д1), знаков после точки не больше,
// чем у валюты. Даты — `"YYYY-MM-DD"`, месяцы — `"YYYY-MM"`. Счета, категории, теги — по имени (справочник
// заводится заранее, Д5). Лишние ключи в записях игнорируются, пропущенные обязательные — ошибка `bad_input`.
//
// ops:       {"operations": [Operation]}
// balances:  {"balances": [Balance]}
// periods:   {"periods": [Period]}
// planned:   {"planned": [Planned]}
// migration: {"fx": [FX], "balances": [Balance], "periods": [Period]}  — одна партия, любой раздел можно опустить
//
// Связи внутри операций:
// - `id` — локальный ключ операции в файле (нужен, только если на неё ссылается возврат);
// - перевод: две операции `kind: "transfer"` с одинаковым `link` на разных счетах; в БД `link_id` обеих —
//   id первой из пары;
// - возврат (`kind: "refund"`): ровно одно из `refund_of` (локальный `id` траты в этом же файле)
//   или `refund_of_op` (id существующей траты в БД); в БД `link_id` возврата — id траты.

/// `kind`: expense (сумма < 0) | income (> 0) | refund (> 0) | transfer (≠ 0, без категории).
struct OperationInput: Decodable {
    var date: String
    var amount: String
    var currency: String
    var account: String
    var kind: String
    var category: String?
    var merchant: String?
    var bankCategory: String?
    var note: String?
    var tags: [String]?
    var id: String?
    var link: String?
    var refundOf: String?
    var refundOfOp: Int64?
    var allowDuplicate: Bool?
}

/// Сверка: валюта — валюта счёта.
struct BalanceInput: Decodable {
    var date: String
    var account: String
    var amount: String
}

/// `kind`: expense (положительная сумма = потрачено) | income (может быть отрицательной, например P&L брокера).
struct PeriodInput: Decodable {
    var from: String
    var to: String
    var kind: String
    var category: String
    var amount: String
    var currency: String
    var note: String?
    var tags: [String]?
}

/// `schedule`: once (нужна `date`) | monthly (нужен `day_of_month` 1…31); `source`: schedule | broker | plan.
/// `category` — категория вида `kind`; `tag` — имя тега; сумма не отрицательная.
struct PlannedInput: Decodable {
    var name: String
    var kind: String
    var category: String?
    var amount: String
    var currency: String
    var schedule: String
    var date: String?
    var dayOfMonth: Int?
    var fromMonth: String?
    var toMonth: String?
    var security: String?
    var tag: String?
    var source: String
}

/// Курс: рублей за единицу валюты, десятичная строка (`"92.35"`), хранится как REAL.
struct FXInput: Decodable {
    var date: String
    var currency: String
    var rate: String
}

struct ImportPayload: Decodable {
    var operations: [OperationInput]?
    var balances: [BalanceInput]?
    var periods: [PeriodInput]?
    var planned: [PlannedInput]?
    var fx: [FXInput]?

    /// Разбирает файл и проверяет, что в нём ровно те разделы, что положены виду. Ошибка — `bad_input`.
    static func decode(_ file: Data, kind: ImportKind) throws -> ImportPayload {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let payload: ImportPayload
        do {
            payload = try decoder.decode(ImportPayload.self, from: file)
        } catch let error as DecodingError {
            throw APIError(.badInput, "Файл не разобран: \(describe(error))")
        } catch {
            throw APIError(.badInput, "Файл не разобран: \(error.localizedDescription)")
        }
        let present = payload.presentSections
        if let extra = present.first(where: { !kind.sections.contains($0) }) {
            throw APIError(.badInput, "Для вида «\(kind.rawValue)» раздел «\(extra)» не нужен; ожидаются: \(kind.sections.joined(separator: ", "))")
        }
        if kind == .migration ? present.isEmpty : present.count != 1 {
            throw APIError(.badInput, "В файле вида «\(kind.rawValue)» нужен раздел: \(kind.sections.joined(separator: ", "))")
        }
        return payload
    }

    var presentSections: [String] { counts.keys.sorted() }

    var counts: [String: Int] {
        var result: [String: Int] = [:]
        result["operations"] = operations?.count
        result["balances"] = balances?.count
        result["periods"] = periods?.count
        result["planned"] = planned?.count
        result["fx"] = fx?.count
        return result
    }

    private static func describe(_ error: DecodingError) -> String {
        func path(_ context: DecodingError.Context, appending key: (any CodingKey)? = nil) -> String {
            var text = ""
            for k in context.codingPath + (key.map { [$0] } ?? []) {
                if let i = k.intValue { text += "[\(i)]" } else { text += (text.isEmpty ? "" : ".") + k.stringValue }
            }
            return text
        }
        switch error {
        case .keyNotFound(let key, let context): return "нет поля «\(path(context, appending: key))»"
        case .typeMismatch(_, let context): return "неверный тип в «\(path(context))» (деньги и курсы — строки: \"12.50\")"
        case .valueNotFound(_, let context): return "пустое значение в «\(path(context))»"
        case .dataCorrupted(let context): return "не JSON или битая структура\(path(context).isEmpty ? "" : " в «\(path(context))»")"
        @unknown default: return error.localizedDescription
        }
    }
}

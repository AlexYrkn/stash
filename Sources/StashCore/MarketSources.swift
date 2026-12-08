import Foundation
import GRDB
import Synchronization

// Источники рыночных данных (И12, И15, И27).
// Как у курса ЦБ: ядро строит запросы и разбирает ответы, сам HTTP-вызов делает приложение (`HTTP.Fetch`).

public enum HTTP {
    /// Запрос → (код ответа, тело). Ошибка — только транспорт (нет сети, TLS); код ≠ 200 разбирает источник.
    public typealias Fetch = @Sendable (URLRequest) throws -> (status: Int, body: Data)

    /// Синхронный вызов через `URLSession` — для сокета агента, который и так обслуживает клиента на своей очереди.
    public static let live: Fetch = { request in
        let response = if request.url?.host() == CoinGecko.host {
            try coinGeckoLimit.send { try send(request) }
        } else {
            try send(request)
        }
        return (response.status, response.body)
    }

    struct Response: Sendable {
        let status: Int
        let body: Data
        var retryAfter: TimeInterval?
    }

    private static let coinGeckoLimit = CoinGeckoRateLimit()

    private static func send(_ request: URLRequest) throws -> Response {
        final class Box: @unchecked Sendable { var result: Result<Response, Error>? }
        let box = Box(), done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error { box.result = .failure(error) }
            else {
                let http = response as? HTTPURLResponse
                let status = http?.statusCode ?? 0
                let delay = status == 429 ? retryDelay(http?.value(forHTTPHeaderField: "Retry-After")) : nil
                box.result = .success(Response(status: status, body: data ?? Data(), retryAfter: delay))
            }
            done.signal()
        }.resume()
        done.wait()
        do { return try box.result!.get() } catch {
            throw APIError(.source, "\(request.url?.host() ?? "источник") недоступен: \(error.localizedDescription)")
        }
    }

    private static func retryDelay(_ header: String?) -> TimeInterval? {
        guard let header else { return nil }
        if let seconds = Int(header), seconds >= 0 { return TimeInterval(seconds) }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return format.date(from: header).map { max(0, $0.timeIntervalSinceNow) }
    }
}

/// Публичный CoinGecko допускает от 5 запросов в минуту. Один бюджет на автоматику, UI и Agent API.
final class CoinGeckoRateLimit: Sendable {
    private struct State {
        var sent: [TimeInterval] = []
        var blockedUntil: TimeInterval = 0
    }

    private let state = Mutex(State())
    private let now: @Sendable () -> TimeInterval
    private let sleep: @Sendable (TimeInterval) -> Void

    init(now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         sleep: @escaping @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        self.now = now
        self.sleep = sleep
    }

    func send(_ request: () throws -> HTTP.Response) throws -> HTTP.Response {
        try state.withLock { state in
            guard state.blockedUntil <= now() else { return HTTP.Response(status: 429, body: Data()) }
            let first = try sendWithinBudget(request, sent: &state.sent)
            guard first.status == 429 else { return first }

            let delay = first.retryAfter ?? 60
            state.blockedUntil = now() + delay
            guard delay <= 60 else { return first }
            if delay > 0 { sleep(delay) }

            let retry = try sendWithinBudget(request, sent: &state.sent)
            if retry.status == 429 { state.blockedUntil = now() + (retry.retryAfter ?? 60) }
            return retry
        }
    }

    private func sendWithinBudget(_ request: () throws -> HTTP.Response, sent: inout [TimeInterval]) throws -> HTTP.Response {
        let current = now()
        sent.removeAll { current - $0 >= 60 }
        if sent.count >= 5 {
            sleep(60 - (current - sent[0]))
            let resumed = now()
            sent.removeAll { resumed - $0 >= 60 }
        }
        sent.append(now())
        return try request()
    }
}

/// Кандидат из поиска: что агент передаёт в `instruments add`.
public struct InstrumentCandidate: Codable, Sendable, Equatable {
    public var source: String
    public var key: String
    public var name: String
    public var ticker: String?
    public var isin: String?
    /// Режим торгов T-Invest (`TQBR`, `TQOB`…): у одной бумаги бывает несколько торгуемых листингов.
    public var board: String?
    public var kind: String
    /// У T-Invest поиск валюту не отдаёт — она приходит при `instruments add`.
    public var currency: String?
}

/// Описание инструмента от источника — то, что пишется в `instrument`.
struct InstrumentDetails: Equatable {
    var name: String
    var ticker: String?
    var isin: String?
    var kind: String
    var currency: String
    /// Номинал облигации в 10⁻⁹ валюты.
    var nominalNano: Int64?
    var floating = false
    var maturity: Day?
}

public enum TInvest {
    static let base = "https://invest-public-api.tbank.ru/rest/tinkoff.public.invest.api.contract.v1."
    static let tokenKey = "tinvest_token"

    static let noToken = APIError(.source, "Токен T-Invest не задан: Настройки → Источники")

    /// Токен из сейфа (Настройки → «Источники»); `nil` — не задан. Читается отдельно, чтобы сеть шла вне транзакции.
    public static func storedToken(_ db: Database) throws -> String? {
        try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key = ? AND value <> ''", arguments: [tokenKey])
    }

    /// Задать токен (Настройки → «Источники»); пустой — удалить. Агенту не доступно: это секрет.
    public static func setToken(_ db: Database, _ token: String) throws {
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty {
            try db.execute(sql: "DELETE FROM setting WHERE key = ?", arguments: [tokenKey])
        } else {
            try db.execute(sql: "INSERT OR REPLACE INTO setting (key, value) VALUES (?, ?)", arguments: [tokenKey, value])
        }
    }

    static func call(_ method: String, _ body: [String: Any], token: String, fetch: HTTP.Fetch) throws -> [String: Any] {
        var request = URLRequest(url: URL(string: base + method)!, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (status, data) = try fetch(request)
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard status == 200, let object else {
            let detail = (object?["message"] as? String) ?? String(decoding: data.prefix(200), as: UTF8.self)
            throw APIError(.source, "T-Invest \(method.split(separator: "/").last ?? ""): \(status) \(detail)")
        }
        return object
    }

    static let kinds = ["INSTRUMENT_TYPE_SHARE": "share", "INSTRUMENT_TYPE_BOND": "bond", "INSTRUMENT_TYPE_ETF": "fund"]

    /// Торгуемые через API листинги по тикеру, ISIN или названию (И27). Акции, облигации и фонды — остальное не берём.
    static func find(_ query: String, token: String, fetch: HTTP.Fetch) throws -> [InstrumentCandidate] {
        let reply = try call("InstrumentsService/FindInstrument", ["query": query, "apiTradeAvailableFlag": true], token: token, fetch: fetch)
        return (reply["instruments"] as? [[String: Any]] ?? []).compactMap { x in
            guard let kind = kinds[x["instrumentKind"] as? String ?? ""], let uid = x["uid"] as? String else { return nil }
            return InstrumentCandidate(source: "tinvest", key: uid, name: x["name"] as? String ?? "", ticker: x["ticker"] as? String,
                                       isin: x["isin"] as? String, board: x["classCode"] as? String, kind: kind, currency: nil)
        }
    }

    /// Карточка по `uid`; у облигаций — номинал, плавающий купон и дата погашения (`BondBy`).
    static func details(_ uid: String, token: String, fetch: HTTP.Fetch) throws -> InstrumentDetails {
        let by = ["idType": "INSTRUMENT_ID_TYPE_UID", "id": uid]
        guard let x = try call("InstrumentsService/GetInstrumentBy", by, token: token, fetch: fetch)["instrument"] as? [String: Any],
              let kind = kinds[x["instrumentKind"] as? String ?? ""] else {
            throw APIError(.badInput, "T-Invest: \(uid) — не акция, облигация или фонд")
        }
        var d = InstrumentDetails(name: x["name"] as? String ?? uid, ticker: x["ticker"] as? String, isin: x["isin"] as? String,
                                  kind: kind, currency: (x["currency"] as? String ?? "").uppercased())
        if kind == "bond", let bond = try call("InstrumentsService/BondBy", by, token: token, fetch: fetch)["instrument"] as? [String: Any] {
            d.nominalNano = (bond["nominal"] as? [String: Any]).map(nano)
            d.floating = bond["floatingCouponFlag"] as? Bool ?? false
            d.maturity = (bond["maturityDate"] as? String).flatMap { try? Day(String($0.prefix(10))) }
        }
        return d
    }

    /// `Quotation` / `MoneyValue` → целое в 10⁻⁹: `units` — строка int64, `nano` — int32 того же знака.
    static func nano(_ q: [String: Any]) -> Int64 {
        let units = Int64(q["units"] as? String ?? "") ?? (q["units"] as? NSNumber)?.int64Value ?? 0
        let nano = (q["nano"] as? NSNumber)?.int64Value ?? 0
        return units * 1_000_000_000 + nano
    }
}

public enum CoinGecko {
    static let host = "api.coingecko.com"
    static let base = "https://\(host)/api/v3/"

    static func call(_ path: String, fetch: HTTP.Fetch) throws -> Any {
        let (status, data) = try fetch(URLRequest(url: URL(string: base + path)!, timeoutInterval: 20))
        if status == 429 {
            throw APIError(.source, "CoinGecko ограничил частоту запросов (429). Повторите обновление позже.")
        }
        guard status == 200, let object = try? JSONSerialization.jsonObject(with: data) else {
            throw APIError(.source, "CoinGecko \(path.split(separator: "?").first ?? ""): \(status)")
        }
        return object
    }

    /// Монеты по названию или символу (`/search`). Цена монеты — в долларах (И15).
    static func find(_ query: String, fetch: HTTP.Fetch) throws -> [InstrumentCandidate] {
        let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        let coins = (try call("search?query=\(q)", fetch: fetch) as? [String: Any])?["coins"] as? [[String: Any]] ?? []
        return coins.prefix(10).compactMap { c in
            guard let id = c["id"] as? String else { return nil }
            return InstrumentCandidate(source: "coingecko", key: id, name: c["name"] as? String ?? id,
                                       ticker: (c["symbol"] as? String)?.uppercased(), isin: nil, board: nil, kind: "crypto", currency: "USD")
        }
    }

    static func details(_ id: String, fetch: HTTP.Fetch) throws -> InstrumentDetails {
        let path = "coins/\(id)?localization=false&tickers=false&market_data=false&community_data=false&developer_data=false"
        guard let c = try call(path, fetch: fetch) as? [String: Any], let name = c["name"] as? String else {
            throw APIError(.notFound, "CoinGecko: нет монеты «\(id)»")
        }
        return InstrumentDetails(name: name, ticker: (c["symbol"] as? String)?.uppercased(), isin: nil, kind: "crypto", currency: "USD")
    }
}

import Foundation

/// Проверка обновлений: последний релиз публичного репо на GitHub. Сетевой вызов — в приложении;
/// здесь адрес, разбор ответа и сравнение версий. Ставит обновление пользователь — скачивает DMG со страницы релиза.
public enum AppUpdate {
    public struct Release: Equatable, Sendable {
        /// Без префикса `v`: `0.2.0`.
        public let version: String
        /// Страница релиза с DMG.
        public let page: URL

        public init(version: String, page: URL) {
            self.version = version
            self.page = page
        }
    }

    public static let latestURL = URL(string: "https://api.github.com/repos/AlexYrkn/stash/releases/latest")!

    /// Ответ `releases/latest`: `tag_name` (`v0.2.0`) и `html_url`.
    public static func parse(_ data: Data) throws -> Release {
        struct Payload: Decodable {
            let tag_name: String
            let html_url: URL
        }
        let payload: Payload
        do { payload = try JSONDecoder().decode(Payload.self, from: data) } catch {
            throw APIError(.badInput, "Ответ GitHub не разобрать: \(error.localizedDescription)")
        }
        let version = payload.tag_name.hasPrefix("v") ? String(payload.tag_name.dropFirst()) : payload.tag_name
        guard numbers(version) != nil else { throw APIError(.badInput, "Версия релиза не вида 1.2.3: «\(payload.tag_name)»") }
        return Release(version: version, page: payload.html_url)
    }

    /// `remote` новее `local` по числам `major.minor.patch`; недостающие части — нули.
    public static func isNewer(_ remote: String, than local: String) -> Bool {
        guard let r = numbers(remote), let l = numbers(local) else { return false }
        let count = max(r.count, l.count)
        let pad = { (v: [Int]) in v + Array(repeating: 0, count: count - v.count) }
        return pad(l).lexicographicallyPrecedes(pad(r))
    }

    private static func numbers(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !parts.isEmpty, parts.allSatisfy({ $0 != nil && $0! >= 0 }) else { return nil }
        return parts.map { $0! }
    }
}

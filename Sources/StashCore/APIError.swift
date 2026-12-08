import Foundation

/// Ошибка ядра, понятная агенту: стабильный код + текст для человека. Уходит в ответ сокета как есть.
public struct APIError: Error, Equatable, LocalizedError, Sendable, Codable {
    public enum Code: String, Codable, Sendable {
        case badInput = "bad_input"          // формат запроса или файла
        case notFound = "not_found"          // счёт, категория, партия… не найдены
        case noFX = "no_fx"                  // нет курса на дату или раньше
        case noPrice = "no_price"            // нет цены инструмента на дату или раньше
        case source                          // источник рыночных данных недоступен, отказал или не настроен
        case conflict                        // запись противоречит уже внесённому
        case locked                          // приложение заблокировано / сейф не открыт
        case unknownCommand = "unknown_command"
        case internalError = "internal"     // сбой системы (сокет, файл), не ошибка агента
    }

    public let code: Code
    public let message: String

    public init(_ code: Code, _ message: String) { (self.code, self.message) = (code, message) }

    public var errorDescription: String? { message }
}

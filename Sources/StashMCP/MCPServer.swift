import Foundation

/// MCP-сервер (JSON-RPC 2.0, строка на сообщение) поверх Agent API (И2, И3).
/// `call` — отправка запроса Agent API (JSON) и ответ (JSON); сокет и приложение сюда не входят.
public struct MCPServer: Sendable {
    static let protocolVersion = "2025-06-18"
    static let instructions = "Инструменты — команды CLI stash. Приложение stash должно быть запущено с открытым сейфом. Формат партий для import_* — в результате инструмента schema; сама партия передаётся строкой JSON в аргументе file."

    let call: @Sendable (Data) -> Data

    public init(call: @escaping @Sendable (Data) -> Data) { self.call = call }

    /// Одна строка запроса → строка ответа; уведомления (нет `id`) без ответа.
    public func handle(_ line: Data) -> Data? {
        guard let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            return respond(id: NSNull(), error: (-32700, "Не разобрать JSON"))
        }
        guard let id = message["id"] else { return nil }
        guard let method = message["method"] as? String else { return respond(id: id, error: (-32600, "Нужен method")) }
        let params = message["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            return respond(id: id, result: [
                "protocolVersion": Self.protocolVersion,
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "stash", "version": "0.6"],
                "instructions": Self.instructions,
            ])
        case "ping":
            return respond(id: id, result: [String: Any]())
        case "tools/list":
            do { return respond(id: id, result: ["tools": try catalog().map(tool)]) } catch { return respond(id: id, error: (error.code, error.message)) }
        case "tools/call":
            do { return respond(id: id, result: try callTool(params)) } catch { return respond(id: id, error: (error.code, error.message)) }
        default:
            return respond(id: id, error: (-32601, "Нет метода «\(method)»"))
        }
    }

    // MARK: инструменты

    private struct Failure: Error { let code: Int, message: String }

    private func catalog() throws(Failure) -> [[String: Any]] {
        let reply = call(Data(#"{"cmd":"catalog"}"#.utf8))
        guard let object = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any] else {
            throw Failure(code: -32603, message: "Непонятный ответ приложения")
        }
        guard object["ok"] as? Bool == true, let entries = object["result"] as? [[String: Any]] else {
            throw Failure(code: -32603, message: (object["error"] as? [String: Any])?["message"] as? String ?? "Каталог недоступен")
        }
        return entries
    }

    private func tool(_ entry: [String: Any]) -> [String: Any] {
        var properties: [String: Any] = [:]
        var required: [String] = []
        for arg in entry["args"] as? [[String: Any]] ?? [] {
            guard let name = arg["name"] as? String else { continue }
            properties[name] = ["type": arg["type"] as? String ?? "string"]
            if arg["required"] as? Bool == true { required.append(name) }
        }
        if entry["file"] as? Bool == true {
            properties["file"] = ["type": "string", "description": "JSON партии, формат — инструмент schema"]
            required.append("file")
        }
        return [
            "name": (entry["name"] as? String ?? "").replacingOccurrences(of: " ", with: "_"),
            "description": entry["summary"] as? String ?? "",
            "inputSchema": ["type": "object", "properties": properties, "required": required] as [String: Any],
        ]
    }

    private func callTool(_ params: [String: Any]) throws(Failure) -> [String: Any] {
        let name = params["name"] as? String ?? ""
        let entries = try catalog()
        guard let entry = entries.first(where: { ($0["name"] as? String)?.replacingOccurrences(of: " ", with: "_") == name }),
              let cmd = entry["name"] as? String else {
            throw Failure(code: -32602, message: "Нет инструмента «\(name)»")
        }
        var args = params["arguments"] as? [String: Any] ?? [:]
        var request: [String: Any] = ["cmd": cmd]
        if let file = args.removeValue(forKey: "file") { request["file"] = file }
        request["args"] = args
        guard let body = try? JSONSerialization.data(withJSONObject: request),
              let object = (try? JSONSerialization.jsonObject(with: call(body))) as? [String: Any],
              let text = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            throw Failure(code: -32603, message: "Непонятный ответ приложения")
        }
        return ["content": [["type": "text", "text": String(decoding: text, as: UTF8.self)]], "isError": object["ok"] as? Bool != true]
    }

    // MARK: ответы

    private func respond(id: Any, result: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result], options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private func respond(id: Any, error: (Int, String)) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "error": ["code": error.0, "message": error.1]], options: [.sortedKeys, .withoutEscapingSlashes])
    }
}

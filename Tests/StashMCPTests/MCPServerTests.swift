import Foundation
import Synchronization
import Testing
@testable import StashMCP

@Suite struct MCPServerTests {
    static let catalog = """
        {"ok":true,"result":[
          {"name":"report","summary":"Отчёт","file":false,"args":[{"name":"from","type":"string","required":true},{"name":"events_separate","type":"boolean","required":false}]},
          {"name":"import ops","summary":"Импорт","file":true,"args":[{"name":"source","type":"string","required":true},{"name":"dry_run","type":"boolean","required":false}]}
        ]}
        """

    /// Сервер с поддельным приложением; `seen` копит запросы.
    func server(seen: Seen = Seen(), reply: String = MCPServerTests.catalog) -> MCPServer {
        MCPServer { request in
            seen.requests.withLock { $0.append(request) }
            return Data((String(decoding: request, as: UTF8.self).contains("catalog") ? Self.catalog : reply).utf8)
        }
    }

    final class Seen: Sendable {
        let requests = Mutex<[Data]>([])
    }

    func send(_ server: MCPServer, _ json: String) throws -> [String: Any]? {
        try server.handle(Data(json.utf8)).map { try #require(try JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
    }

    @Test func initialize() throws {
        let r = try #require(try send(server(), #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}"#))
        let result = try #require(r["result"] as? [String: Any])
        #expect(result["protocolVersion"] as? String == "2025-06-18")
        #expect((result["serverInfo"] as? [String: Any])?["name"] as? String == "stash")
        #expect((result["capabilities"] as? [String: Any])?["tools"] != nil)
        #expect(r["id"] as? Int == 1)
    }

    @Test func notificationsAndPing() throws {
        #expect(try send(server(), #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)
        let r = try #require(try send(server(), #"{"jsonrpc":"2.0","id":"a","method":"ping"}"#))
        #expect((r["result"] as? [String: Any])?.isEmpty == true)
    }

    @Test func toolsList() throws {
        let r = try #require(try send(server(), #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#))
        let tools = try #require((r["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        #expect(tools.map { $0["name"] as? String } == ["report", "import_ops"])
        let schema = try #require(tools[1]["inputSchema"] as? [String: Any])
        #expect(Set(schema["required"] as? [String] ?? []) == ["source", "file"])
        let properties = try #require(schema["properties"] as? [String: Any])
        #expect((properties["dry_run"] as? [String: Any])?["type"] as? String == "boolean")
        #expect(properties["file"] != nil)
        #expect(tools[0]["description"] as? String == "Отчёт")
    }

    @Test func toolsListErrorWhenAppDown() throws {
        let down = MCPServer { _ in Data(#"{"ok":false,"error":{"code":"not_running","message":"приложение stash не запущено"}}"#.utf8) }
        let r = try #require(try send(down, #"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#))
        #expect((r["error"] as? [String: Any])?["message"] as? String == "приложение stash не запущено")
    }

    @Test func toolsCallMapsNameArgsAndFile() throws {
        let seen = Seen()
        let s = server(seen: seen, reply: #"{"ok":true,"result":{"batch_id":7}}"#)
        let r = try #require(try send(s, #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"import_ops","arguments":{"source":"a.csv","dry_run":true,"file":"{\"operations\":[]}"}}}"#))
        let result = try #require(r["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == false)
        let text = try #require((result["content"] as? [[String: Any]])?.first?["text"] as? String)
        #expect(text.contains("batch_id"))

        let last = try #require(seen.requests.withLock { $0.last })
        let sent = try #require(try JSONSerialization.jsonObject(with: last) as? [String: Any])
        #expect(sent["cmd"] as? String == "import ops")
        #expect(sent["file"] as? String == #"{"operations":[]}"#)
        let args = try #require(sent["args"] as? [String: Any])
        #expect(args["file"] == nil)
        #expect(args["source"] as? String == "a.csv")
        #expect(args["dry_run"] as? Bool == true)
    }

    @Test func toolsCallErrorReplyIsError() throws {
        let s = server(reply: #"{"ok":false,"error":{"code":"locked","message":"Открой stash и сейф"}}"#)
        let r = try #require(try send(s, #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"report","arguments":{"from":"2026-01-01"}}}"#))
        #expect((r["result"] as? [String: Any])?["isError"] as? Bool == true)
    }

    @Test func unknownToolMethodAndParseError() throws {
        let u = try #require(try send(server(), #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"nope"}}"#))
        #expect((u["error"] as? [String: Any])?["code"] as? Int == -32602)
        let m = try #require(try send(server(), #"{"jsonrpc":"2.0","id":7,"method":"resources/list"}"#))
        #expect((m["error"] as? [String: Any])?["code"] as? Int == -32601)
        let p = try #require(try send(server(), "{oops"))
        #expect((p["error"] as? [String: Any])?["code"] as? Int == -32700)
        #expect(p["id"] is NSNull)
    }
}

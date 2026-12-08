import Darwin
import Foundation
import Testing
@testable import StashCore
@testable import StashMCP

/// Сеть в тестах запрещена: команда, которой нужен источник, получает стаб явно.
let offline: HTTP.Fetch = { request in
    Issue.record("Неожиданный запрос в сеть: \(request.url!)")
    throw APIError(.source, "offline")
}

/// Запрос → разобранный JSON-ответ.
func agentCall(_ cmd: String, _ args: [String: Any] = [:], file: String? = nil, vault: Vault?, fetch: HTTP.Fetch = offline) throws -> [String: Any] {
    var request: [String: Any] = ["cmd": cmd, "args": args]
    if let file { request["file"] = file }
    let reply = AgentAPI.handle(try JSONSerialization.data(withJSONObject: request), vault: vault, fetch: fetch)
    return try #require(try JSONSerialization.jsonObject(with: reply) as? [String: Any])
}

@Suite struct AgentAPITests {
    /// Запрос → разобранный JSON-ответ.
    func call(_ cmd: String, _ args: [String: Any] = [:], file: String? = nil, vault: Vault?) throws -> [String: Any] {
        var request: [String: Any] = ["cmd": cmd, "args": args]
        if let file { request["file"] = file }
        let reply = AgentAPI.handle(try JSONSerialization.data(withJSONObject: request), vault: vault, fetch: offline)
        return try #require(try JSONSerialization.jsonObject(with: reply) as? [String: Any])
    }

    func errorCode(_ reply: [String: Any]) -> String? { (reply["error"] as? [String: Any])?["code"] as? String }

    @Test func lockedWhenNoVault() throws {
        let reply = try call("report", ["from": "2026-01-01", "to": "2026-01-31"], vault: nil)
        #expect(reply["ok"] as? Bool == false)
        #expect(errorCode(reply) == "locked")
    }

    @Test func schemaWorksWithoutVault() throws {
        let reply = try call("schema", vault: nil)
        #expect(reply["ok"] as? Bool == true)
        #expect((reply["result"] as? [String: Any])?["ops"] != nil)
    }

    @Test func unknownCommandAndArgument() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        #expect(errorCode(try call("frobnicate", vault: v)) == "unknown_command")
        #expect(errorCode(try call("accounts", ["nmae": "x"], vault: v)) == "bad_input")
        #expect(errorCode(try call("Not JSON at all", vault: v)) == "unknown_command")
        let garbage = AgentAPI.handle(Data("{".utf8), vault: v, fetch: offline)
        #expect(String(decoding: garbage, as: UTF8.self).contains("bad_input"))
    }

    @Test func statusDictionariesImportReportUndo() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        #expect((try call("status", vault: v)["result"] as? [String: Any])?["vault"] as? String == "Тест")

        let added = try call("accounts add", ["name": "Вклад", "class": "deposit", "currency": "RUB"], vault: v)
        #expect(added["ok"] as? Bool == true)
        let accounts = try #require(try call("accounts", vault: v)["result"] as? [[String: Any]])
        #expect(accounts.contains { $0["name"] as? String == "Вклад" })

        let ops = """
            {"operations": [
              {"date": "2026-03-05", "amount": "100000.00", "currency": "RUB", "account": "Карта", "kind": "income", "category": "Зарплата"},
              {"date": "2026-03-07", "amount": "-2500.50", "currency": "RUB", "account": "Карта", "kind": "expense", "category": "Еда"}
            ]}
            """
        let dry = try call("import ops", ["source": "march.csv", "dry_run": true], file: ops, vault: v)
        #expect(dry["ok"] as? Bool == true)
        #expect((dry["result"] as? [String: Any])?["batch_id"] == nil)

        let imported = try call("import ops", ["source": "march.csv"], file: ops, vault: v)
        let batch = try #require((imported["result"] as? [String: Any])?["batch_id"] as? Int)

        let again = try call("import ops", ["source": "march.csv"], file: ops, vault: v)
        #expect(again["ok"] as? Bool == false)
        #expect(errorCode(again) == "conflict")
        #expect(((again["result"] as? [String: Any])?["conflicts"] as? [Any])?.isEmpty == false)

        let report = try #require(try call("report", ["from": "2026-03-01", "to": "2026-03-31"], vault: v)["result"] as? [String: Any])
        #expect(report["income_total"] as? String == "100000.00")
        #expect(report["expenses_total"] as? String == "2500.50")
        #expect(report["net"] as? String == "97499.50")

        #expect(try call("batch undo", ["id": batch], vault: v)["ok"] as? Bool == true)
        let after = try #require(try call("report", ["from": "2026-03-01", "to": "2026-03-31"], vault: v)["result"] as? [String: Any])
        #expect(after["income_total"] as? String == "0.00")
    }

    @Test func eventsRulesAndReportRoutes() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let ids = try v.db.write { db -> [Int64] in
            try ["2026-03-07", "2026-03-08"].map { date in
                try db.execute(sql: "INSERT INTO operation (date, amount_minor, currency, account_id, category_id, kind) VALUES (?, -100000, 'RUB', 1, 1, 'expense')",
                               arguments: [date])
                return db.lastInsertedRowID
            }
        }
        let marked = try call("tags mark", ["tag": "отпуск", "add": "\(ids[0]),\(ids[1])"], vault: v)
        #expect((marked["result"] as? [String: Any])?["added"] as? [Int] == ids.map(Int.init))
        let removed = try call("tags mark", ["tag": "отпуск", "remove": ids[1]], vault: v)
        #expect((removed["result"] as? [String: Any])?["removed"] as? [Int] == [Int(ids[1])])
        #expect(errorCode(try call("tags mark", ["tag": "нет", "add": "1"], vault: v)) == "not_found")
        #expect(errorCode(try call("tags mark", ["tag": "отпуск", "add": "x"], vault: v)) == "bad_input")

        let events = try #require(try call("events", ["currency": "RUB"], vault: v)["result"] as? [[String: Any]])
        #expect(events.first?["name"] as? String == "отпуск" && events.first?["total"] as? String == "1000.00" && events.first?["op_count"] as? Int == 1)
        let detail = try #require(try call("event", ["tag": "отпуск"], vault: v)["result"] as? [String: Any])
        #expect(((detail["by_category"] as? [[String: Any]])?.first)?["name"] as? String == "Еда")
        #expect((detail["ops"] as? [Any])?.count == 1)
        #expect(errorCode(try call("event", vault: v)) == "bad_input")

        let report = try #require(try call("report", ["from": "2026-03-01", "to": "2026-03-31", "events_separate": true], vault: v)["result"] as? [String: Any])
        #expect((report["events"] as? [[String: Any]])?.first?["tag"] as? String == "отпуск")
        #expect((report["expenses"] as? [[String: Any]])?.first?["amount"] as? String == "1000.00")   // вторая трата снята с события

        let rule = try call("rules add", ["category": "Еда", "match_text": "x"], vault: v)
        let ruleID = try #require((rule["result"] as? [String: Any])?["id"] as? Int)
        #expect((rule["result"] as? [String: Any])?["origin"] as? String == "agent")
        #expect(try call("rules delete", ["id": ruleID], vault: v)["ok"] as? Bool == true)
        #expect(errorCode(try call("rules delete", ["id": ruleID], vault: v)) == "not_found")

        #expect(try call("tags delete", ["name": "отпуск"], vault: v)["ok"] as? Bool == true)
        #expect((try call("events", [:], vault: v)["result"] as? [Any])?.isEmpty == true)
        #expect(errorCode(try call("tags delete", ["name": "отпуск"], vault: v)) == "not_found")
        #expect((try call("rules", vault: v)["result"] as? [Any])?.isEmpty == true)
    }

    @Test func importNeedsFileAndSource() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        #expect(errorCode(try call("import ops", ["source": "x"], vault: v)) == "bad_input")
        #expect(errorCode(try call("import ops", file: #"{"operations": []}"#, vault: v)) == "bad_input")
    }

    @Test func forecastAndPlannedRoutes() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let plan = #"{"planned": [{"name": "Зарплата", "kind": "income", "category": "Зарплата", "amount": "1000.00", "currency": "RUB", "schedule": "monthly", "day_of_month": 5, "source": "schedule"}]}"#
        #expect(try call("import planned", ["source": "p.json"], file: plan, vault: v)["ok"] as? Bool == true)

        let forecast = try #require(try call("forecast", ["today": "2026-12-10"], vault: v)["result"] as? [[String: Any]])
        #expect(forecast.map { $0["month"] as? String } == ["2026-12", "2027-01", "2027-02", "2027-03"])
        #expect(forecast[0]["is_current"] as? Bool == true && forecast[0]["spent_to_date"] as? String == "0.00")
        let line = try #require((forecast[0]["income"] as? [[String: Any]])?.first)
        #expect(line["status"] as? String == "missing" && line["days_left"] == nil && line["amount"] as? String == "1000.00")
        #expect(errorCode(try call("forecast", ["currency": "EUR"], vault: v)) == "bad_input")

        let list = try #require(try call("planned list", vault: v)["result"] as? [[String: Any]])
        let id = try #require(list.first?["id"] as? Int)
        #expect(list.first?["day_of_month"] as? Int == 5)
        #expect(try call("planned delete", ["id": id], vault: v)["ok"] as? Bool == true)
        #expect(errorCode(try call("planned delete", ["id": id], vault: v)) == "not_found")
        #expect((try call("planned list", vault: v)["result"] as? [Any])?.isEmpty == true)
    }

    /// Сквозной путь через настоящий unix-сокет.
    @Test func socketRoundTrip() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let path = FileManager.default.temporaryDirectory.appending(path: "s-\(UUID().uuidString.prefix(8)).sock").path
        let server = try AgentServer(path: path) { AgentAPI.handle($0, vault: v, fetch: offline) }
        defer { server.stop() }

        var info = stat()
        #expect(stat(path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o700)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in Array(path.utf8CString).withUnsafeBytes { dst.copyMemory(from: $0) } }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(rc == 0)
        let request = Data(#"{"cmd":"status","args":{}}"#.utf8) + Data([0x0A])
        _ = request.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        let reply = FileHandle(fileDescriptor: fd, closeOnDealloc: true).readDataToEndOfFile()
        #expect(String(decoding: reply, as: UTF8.self) == #"{"ok":true,"result":{"vault":"Тест"}}"# + "\n")
    }
}

@Suite struct AgentCatalogTests {
    func entries() throws -> [[String: Any]] {
        let reply = AgentAPI.handle(Data(#"{"cmd":"catalog"}"#.utf8), vault: nil, fetch: offline)
        let object = try #require(try JSONSerialization.jsonObject(with: reply) as? [String: Any])
        return try #require(object["result"] as? [[String: Any]])
    }

    @Test func catalogListsEveryCommand() throws {
        let list = try entries()
        let names = try list.map { try #require($0["name"] as? String) }
        #expect(!names.contains("catalog"))
        #expect(names.contains("accounts add") && names.contains("report") && names.contains("import ops"))
        for name in names {
            // каждая команда из каталога известна API (без сейфа — locked или ok, но не unknown_command)
            let reply = AgentAPI.handle(Data(#"{"cmd":"\#(name)"}"#.utf8), vault: nil, fetch: offline)
            #expect(!String(decoding: reply, as: UTF8.self).contains("unknown_command"))
        }
        #expect(Set(names).count == names.count)
        for entry in list { #expect((entry["summary"] as? String)?.isEmpty == false) }
        let imports = list.filter { ($0["name"] as? String)?.hasPrefix("import ") == true }
        #expect(imports.count == 5 && imports.allSatisfy { $0["file"] as? Bool == true })
        #expect(list.filter { $0["file"] as? Bool == true }.count == 6) // 5 импортов + holdings set
    }

    @Test func catalogArgTypesAndRequired() throws {
        let report = try #require(try entries().first { $0["name"] as? String == "report" })
        let args = try #require(report["args"] as? [[String: Any]])
        func arg(_ n: String) -> [String: Any]? { args.first { $0["name"] as? String == n } }
        #expect(arg("events_separate")?["type"] as? String == "boolean")
        #expect(arg("from")?["required"] as? Bool == true)
        #expect(arg("currency")?["required"] as? Bool == false)
        let undo = try #require(try entries().first { $0["name"] as? String == "batch undo" })
        #expect((undo["args"] as? [[String: Any]])?.first?["type"] as? String == "integer")
    }

    @Test func mcpEndToEnd() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let server = MCPServer { AgentAPI.handle($0, vault: v, fetch: offline) }
        let list = try #require(server.handle(Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)))
        let tools = try #require(((try JSONSerialization.jsonObject(with: list) as? [String: Any])?["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        #expect(tools.contains { $0["name"] as? String == "import_ops" })
        let call = try #require(server.handle(Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"status","arguments":{}}}"#.utf8)))
        let result = try #require((try JSONSerialization.jsonObject(with: call) as? [String: Any])?["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == false)
    }
}

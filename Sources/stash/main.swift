// CLI агента: argv → один JSON-запрос в сокет приложения → JSON-ответ в stdout (решения Д7–Д9).
// Команд CLI не знает: слова до первого флага — команда, число — `id`, `--флаг значение` — аргументы.
// `--file PATH` — содержимое файла уходит в запросе, `--socket PATH` — другой сокет.
// Коды выхода: 0 — ok, 1 — ошибка или конфликты, 2 — приложение не запущено.
import Darwin
import Foundation
import StashMCP

func die(_ code: Int32, _ message: String) -> Never {
    FileHandle.standardError.write(Data("stash: \(message)\n".utf8))
    exit(code)
}

func mcpCall(_ request: Data, socketPath path: String) -> Data {
    do throws(SocketError) { return try exchange(request, socketPath: path) } catch {
        let reply: [String: Any] = ["ok": false, "error": ["code": error.code, "message": error.message]]
        return (try? JSONSerialization.data(withJSONObject: reply)) ?? Data()
    }
}

/// `stash mcp`: строки JSON-RPC из stdin → ответы в stdout. Нет приложения — ответ-ошибка, не выход.
func runMCP(socketPath path: String) -> Never {
    let server = MCPServer { request in mcpCall(request, socketPath: path) }
    while let line = readLine() {
        guard !line.isEmpty, let reply = server.handle(Data(line.utf8)) else { continue }
        FileHandle.standardOutput.write(reply + Data([0x0A]))
    }
    exit(0)
}

let usage = """
    stash <команда> [--флаг значение]…   ответ — JSON
      status | schema
      accounts | categories | tags | rules
      accounts add --name N --class C --currency RUB      accounts archive --name N
      categories add --name N --kind expense|income --group G
      tags add --name N [--from D --to D --note T]      tags delete --name N   траты остаются, снимается только тег
      rules add --category C [--match-merchant …] [--match-bank-category …] [--match-text …] [--kind K] [--tag T]
                        [--amount-min N] [--amount-max N]        rules delete 12
      events [--currency RUB|USD]     event --tag T [--currency RUB|USD]
      tags mark --tag T [--add 1,2] [--remove 3]       id операций — из query ops
      import ops|balances|periods|planned|migration --file F.json --source NAME [--dry-run]
      batch list | batch 12 | batch undo 12
      balances list [--account A] [--from D --to D]     balances delete --account A --date D
      query ops --from D --to D [--account A] [--category C]     ops delete --ids 1,2
      periods list [--from D --to D] [--category C]     periods delete 12
      report --from D --to D [--currency RUB|USD] [--events-separate]
      decomposition --from D --to D [--currency RUB|USD]
      forecast [--currency RUB|USD] [--today D]     planned list     planned delete 12
      instruments find --source tinvest|coingecko --query SBER       instruments list
      instruments add --source tinvest|coingecko --key K [--class C]
      instruments add --source manual --name N --kind share|bond|fund|crypto|other --currency RUB [--class C]
      instruments class 12 --class money_market       prices set 12 --date D --price P [--aci A]   только ручные
      holdings set --account A --date D --cash X --file positions.json [--dry-run]
      holdings delete --account A --date D   сверка денег на эту дату остаётся (balances delete)
      holdings list [--group securities|crypto] [--account A] [--from D --to D] [--currency RUB|USD]
      payouts list --from D --to D [--currency RUB|USD] [--today D]
      prices refresh   цены и выплаты из T-Invest и CoinGecko (приложение делает это само каждый день)
      mcp   MCP-сервер по stdio: команды выше как инструменты (для Claude Desktop и др.)
    """

var words: [String] = []
var args: [String: Any] = [:]
var file: String?
var socketPath: String?
var rest = Array(CommandLine.arguments.dropFirst())
if rest.isEmpty || rest == ["--help"] || rest == ["-h"] { print(usage); exit(0) }

while !rest.isEmpty {
    let token = rest.removeFirst()
    if token.hasPrefix("--") {
        let key = String(token.dropFirst(2))
        let value = rest.first.flatMap { $0.hasPrefix("--") ? nil : $0 }
        if value != nil { rest.removeFirst() }
        switch key {
        case "file":
            guard let path = value else { die(1, "--file без пути") }
            guard let data = FileManager.default.contents(atPath: path), let text = String(data: data, encoding: .utf8) else {
                die(1, "не прочитать файл \(path)")
            }
            file = text
        case "socket":
            socketPath = value
        default:
            args[key.replacingOccurrences(of: "-", with: "_")] = value ?? true
        }
    } else if let id = Int(token), args.isEmpty {
        args["id"] = id
    } else if args.isEmpty {
        words.append(token)
    } else {
        die(1, "лишний аргумент «\(token)»\n\(usage)")
    }
}

/// Папка данных сборки, в которую вложен CLI (`<app>/Contents/Helpers/stash` → `Contents/Info.plist`, ключ `StashDataFolder`):
/// `stash-dev` у сборки для разработки. CLI вне бандла (`swift run`) — `stash`. Как `BuildFlavor` в ядре.
let dataFolder: String = {
    let exe = Bundle.main.executableURL!.resolvingSymlinksInPath()
    let plist = exe.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Info.plist")
    return (NSDictionary(contentsOf: plist)?["StashDataFolder"] as? String) ?? "stash"
}()
let root = ProcessInfo.processInfo.environment["STASH_ROOT"].map { URL(filePath: $0, directoryHint: .isDirectory) }
    ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/\(dataFolder)", directoryHint: .isDirectory)
let path = socketPath ?? root.appending(path: "agent.sock").path

if words == ["mcp"] { runMCP(socketPath: path) }

var request: [String: Any] = ["cmd": words.joined(separator: " "), "args": args]
if let file { request["file"] = file }

let payload = try JSONSerialization.data(withJSONObject: request)
let reply: Data
do { reply = try exchange(payload, socketPath: path) } catch { die(error.status, error.message) }
guard let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else {
    die(1, "непонятный ответ приложения: \(String(decoding: reply, as: UTF8.self))")
}
let pretty = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
print(String(decoding: pretty, as: UTF8.self))
exit(object["ok"] as? Bool == true ? 0 : 1)

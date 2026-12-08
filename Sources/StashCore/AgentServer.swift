import Darwin
import Foundation

/// Unix-сокет для агента (Д7): одна JSON-строка запрос → одна JSON-строка ответ, соединение на запрос.
/// Доступ — только своему пользователю: файл `srwx------` (umask до `bind`) и `getpeereid`.
/// Запросы выполняются по одному на последовательной очереди: записи в сейф не пересекаются.
public final class AgentServer: Sendable {
    public let path: String
    private let fd: Int32
    private let queue = DispatchQueue(label: "stash.agent")

    /// `handle` получает строку запроса без `\n` и возвращает ответ (тоже без `\n`). Вызывается на фоновой очереди.
    public init(path: String, handle: @escaping @Sendable (Data) -> Data) throws {
        self.path = path
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            throw APIError(.internalError, "Путь сокета длиннее 104 байт: \(path)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in bytes.withUnsafeBytes { dst.copyMemory(from: $0) } }

        try FileManager.default.createDirectory(at: URL(filePath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.posixError("socket") }
        let oldMask = umask(0o077)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        umask(oldMask)
        guard bound == 0, listen(fd, 16) == 0 else {
            let error = Self.posixError("bind/listen \(path)")
            close(fd)
            throw error
        }
        self.fd = fd
        signal(SIGPIPE, SIG_IGN)

        let queue = queue
        Thread.detachNewThread {
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 {
                    if errno == EINTR { continue }
                    return  // сокет закрыт в stop()
                }
                queue.async { Self.serve(client, handle) }
            }
        }
    }

    /// Закрыть сокет и удалить файл.
    public func stop() {
        close(fd)
        unlink(path)
    }

    private static func serve(_ client: Int32, _ handle: @Sendable (Data) -> Data) {
        defer { close(client) }
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else { return }
        var request = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while !request.contains(0x0A) {
            let n = read(client, &chunk, chunk.count)
            if n <= 0 { break }
            request.append(contentsOf: chunk[0..<n])
        }
        let line = request.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: false).first ?? Data()
        var reply = handle(Data(line))
        reply.append(0x0A)
        reply.withUnsafeBytes { buffer in
            var sent = 0
            while sent < buffer.count {
                let n = write(client, buffer.baseAddress! + sent, buffer.count - sent)
                if n <= 0 { return }
                sent += n
            }
        }
    }

    private static func posixError(_ what: String) -> APIError {
        APIError(.internalError, "\(what): \(String(cString: strerror(errno)))")
    }
}

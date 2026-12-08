// Обмен с приложением: один JSON-запрос в сокет → весь ответ. Общий для CLI и `stash mcp`.
import Darwin
import Foundation

struct SocketError: Error {
    let status: Int32  // код выхода CLI
    let code: String  // код ошибки в ответе MCP
    let message: String
}

func exchange(_ request: Data, socketPath path: String) throws(SocketError) -> Data {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(path.utf8CString)
    guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
        close(fd)
        throw SocketError(status: 1, code: "bad_socket", message: "путь сокета длиннее 104 байт: \(path)")
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { dst in pathBytes.withUnsafeBytes { dst.copyMemory(from: $0) } }
    let connected = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard connected == 0 else {
        close(fd)
        throw SocketError(status: 2, code: "not_running", message: "приложение stash не запущено (\(path))")
    }

    let payload = request + Data([0x0A])
    var sent = 0
    while sent < payload.count {
        let n = payload.withUnsafeBytes { write(fd, $0.baseAddress! + sent, payload.count - sent) }
        guard n > 0 else {
            close(fd)
            throw SocketError(status: 1, code: "socket_closed", message: "сокет закрылся при отправке")
        }
        sent += n
    }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true).readDataToEndOfFile()
}

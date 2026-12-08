import Foundation

/// Команда `stash` в PATH: симлинк `~/.local/bin/stash` → CLI внутри бандла (`Contents/Helpers/stash`).
/// Сборка для разработки ставит `stash-dev` (`BuildFlavor`), рабочую ссылку не трогает.
/// Чужой файл на месте ссылки не трогаем; чужой или устаревший симлинк заменяем — это только указатель.
public enum CLIInstall {
    public enum Status: Equatable, Sendable {
        /// CLI нет в бандле (запуск через `swift run`).
        case unavailable
        case notInstalled
        case installed
        /// Ссылка ведёт на другой бинарь (старая сборка, другая копия приложения).
        case linkedElsewhere(String)
        /// На месте ссылки обычный файл или папка.
        case occupied
    }

    public struct Occupied: LocalizedError {
        public let path: String
        public var errorDescription: String? { "\(path) уже занят другим файлом. Удалите его и повторите." }
    }

    public static var defaultLink: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/bin/\(BuildFlavor.name)")
    }

    public static var bundledCLI: URL {
        Bundle.main.bundleURL.appending(path: "Contents/Helpers/stash")
    }

    public static func status(link: URL = defaultLink, target: URL = bundledCLI) -> Status {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: target.path) else { return .unavailable }
        if let dest = try? fm.destinationOfSymbolicLink(atPath: link.path) {
            let resolved = URL(filePath: dest, relativeTo: link.deletingLastPathComponent()).standardizedFileURL
            return resolved.path == target.standardizedFileURL.path ? .installed : .linkedElsewhere(resolved.path)
        }
        return fm.fileExists(atPath: link.path) ? .occupied : .notInstalled
    }

    public static func install(link: URL = defaultLink, target: URL = bundledCLI) throws {
        let fm = FileManager.default
        switch status(link: link, target: target) {
        case .installed: return
        case .occupied: throw Occupied(path: link.path)
        case .linkedElsewhere: try fm.removeItem(at: link)
        case .notInstalled, .unavailable: break
        }
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
    }
}

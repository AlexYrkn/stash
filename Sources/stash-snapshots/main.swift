// PNG экранов на демо-сейфе (Е8): `swift run stash-snapshots [папка]` → build/snapshots/ по умолчанию.
import Foundation
import StashUI

let out = URL(filePath: CommandLine.arguments.dropFirst().first ?? "build/snapshots", directoryHint: .isDirectory)
do {
    let files = try await Snapshots.render(to: out)
    for f in files { print(f.path) }
} catch {
    FileHandle.standardError.write(Data("stash-snapshots: \(error.localizedDescription)\n".utf8))
    exit(1)
}

import Foundation
import Testing
@testable import StashCore

@Suite struct CLIInstallTests {
    let dir: URL
    let target: URL
    let link: URL

    init() throws {
        dir = FileManager.default.temporaryDirectory.appending(path: "cli-install-\(UUID().uuidString)")
        target = dir.appending(path: "stash.app/Contents/Helpers/stash")
        link = dir.appending(path: "home/.local/bin/stash")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: target.path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
    }

    @Test func installsLinkAndCreatesFolder() throws {
        #expect(CLIInstall.status(link: link, target: target) == .notInstalled)
        try CLIInstall.install(link: link, target: target)
        #expect(CLIInstall.status(link: link, target: target) == .installed)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
        try CLIInstall.install(link: link, target: target)  // повтор — без ошибки
    }

    @Test func replacesStaleLink() throws {
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/old/stash.app/Contents/Helpers/stash")
        #expect(CLIInstall.status(link: link, target: target) == .linkedElsewhere("/old/stash.app/Contents/Helpers/stash"))
        try CLIInstall.install(link: link, target: target)
        #expect(CLIInstall.status(link: link, target: target) == .installed)
    }

    @Test func keepsForeignFile() throws {
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: link.path, contents: Data("mine".utf8))
        #expect(CLIInstall.status(link: link, target: target) == .occupied)
        #expect(throws: CLIInstall.Occupied.self) { try CLIInstall.install(link: link, target: target) }
        #expect(FileManager.default.contents(atPath: link.path) == Data("mine".utf8))
    }

    @Test func unavailableWithoutBundledCLI() {
        #expect(CLIInstall.status(link: link, target: dir.appending(path: "missing")) == .unavailable)
    }
}

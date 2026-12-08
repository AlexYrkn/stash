import Foundation
import Testing
@testable import StashCore

@Suite struct AppUpdateTests {
    @Test func parsesLatestRelease() throws {
        let json = #"{"tag_name": "v0.2.0", "html_url": "https://github.com/AlexYrkn/stash/releases/tag/v0.2.0", "name": "x"}"#
        let release = try AppUpdate.parse(Data(json.utf8))
        #expect(release == .init(version: "0.2.0", page: URL(string: "https://github.com/AlexYrkn/stash/releases/tag/v0.2.0")!))
    }

    @Test func rejectsBadPayload() {
        #expect(throws: APIError.self) { try AppUpdate.parse(Data("{}".utf8)) }
        #expect(throws: APIError.self) {
            try AppUpdate.parse(Data(#"{"tag_name": "nightly", "html_url": "https://example.com"}"#.utf8))
        }
    }

    @Test func comparesVersionsNumerically() {
        #expect(AppUpdate.isNewer("0.2.0", than: "0.1.0"))
        #expect(AppUpdate.isNewer("0.10.0", than: "0.9.1"))
        #expect(AppUpdate.isNewer("1.0", than: "0.9.9"))
        #expect(AppUpdate.isNewer("0.1.1", than: "0.1"))
        #expect(!AppUpdate.isNewer("0.1.0", than: "0.1.0"))
        #expect(!AppUpdate.isNewer("0.1", than: "0.1.0"))
        #expect(!AppUpdate.isNewer("0.1.0", than: "0.2.0"))
        #expect(!AppUpdate.isNewer("abc", than: "0.1.0"))
    }
}

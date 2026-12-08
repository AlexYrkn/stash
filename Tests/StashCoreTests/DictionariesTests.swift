import Foundation
import GRDB
import Testing
@testable import StashCore

@Suite struct DictionariesTests {
    @Test func addAndListAccountsCategoriesTags() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        try v.db.write { db in
            let accounts = try Dictionaries.accounts(db)
            #expect(accounts.map(\.name) == ["Карта", "Наличные", "Доллары"])
            #expect(accounts[2] == AccountInfo(name: "Доллары", accountClass: "cash", currency: "USD", archived: false))
            let categories = try Dictionaries.categories(db)
            #expect(categories.count == 2)
            #expect(categories.first { $0.name == "Еда" } == CategoryInfo(name: "Еда", kind: "expense", group: "Быт"))
            try Dictionaries.addTag(db, name: "ремонт", from: Day("2026-01-01"), to: Day("2026-03-01"), note: "кухня")
            let tags = try Dictionaries.tags(db)
            #expect(tags.last == TagInfo(name: "ремонт", from: "2026-01-01", to: "2026-03-01", note: "кухня"))
        }
    }

    @Test func archiveAccountKeepsItListed() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        try v.db.write { db in
            try Dictionaries.archiveAccount(db, name: "Наличные")
            let accounts = try Dictionaries.accounts(db)
            #expect(accounts.first { $0.name == "Наличные" }?.archived == true)
            expectError(.notFound) { try Dictionaries.archiveAccount(db, name: "Нет") }
        }
    }

    @Test func duplicatesAreConflicts() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        try v.db.write { db in
            expectError(.conflict) { try Dictionaries.addAccount(db, name: "Карта", class: "bank", currency: "RUB") }
            expectError(.conflict) { try Dictionaries.addCategory(db, name: "Еда", kind: "expense", group: "Другое") }
            expectError(.conflict) { try Dictionaries.addTag(db, name: "отпуск") }
            // то же имя в другом виде — можно
            try Dictionaries.addCategory(db, name: "Еда", kind: "income", group: "Другое")
        }
    }

    @Test func validation() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        try v.db.write { db in
            expectError(.badInput) { try Dictionaries.addAccount(db, name: "X", class: "wallet", currency: "RUB") }
            expectError(.notFound) { try Dictionaries.addAccount(db, name: "X", class: "bank", currency: "XXX") }
            expectError(.badInput) { try Dictionaries.addAccount(db, name: " ", class: "bank", currency: "RUB") }
            expectError(.badInput) { try Dictionaries.addCategory(db, name: "X", kind: "transfer", group: "G") }
            expectError(.badInput) { try Dictionaries.addTag(db, name: "X", from: Day("2026-02-01"), to: Day("2026-01-01")) }
            let accounts = try Dictionaries.accounts(db)
            #expect(accounts.count == 3)
        }
    }

    @Test func rules() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try v.db.write { db in
            let rule = try Dictionaries.addRule(db, category: "Еда", matchMerchant: "Лавка", amountMin: "10.5", tag: "отпуск", origin: "agent", now: now)
            #expect(rule.origin == "agent" && rule.category == "Еда" && rule.matchAmountMin == "10.50" && rule.tag == "отпуск")
            #expect(rule.createdAt == now.formatted(.iso8601))
            let listed = try Dictionaries.rules(db)
            #expect(listed == [rule])
            expectError(.conflict) { try Dictionaries.addRule(db, category: "Еда", matchMerchant: "Лавка", amountMin: "10.5", tag: "отпуск", origin: "agent") }
            expectError(.badInput) { try Dictionaries.addRule(db, category: "Еда", origin: "agent") }                      // нет условий
            expectError(.notFound) { try Dictionaries.addRule(db, category: "Нет", matchText: "x", origin: "agent") }
            expectError(.badInput) { try Dictionaries.addRule(db, category: "Еда", kind: "transfer", matchText: "x", origin: "agent") }
            // имя в обоих видах: без kind неоднозначно, с kind — ок
            try Dictionaries.addCategory(db, name: "Прочее", kind: "expense", group: "Г")
            try Dictionaries.addCategory(db, name: "Прочее", kind: "income", group: "Г")
            expectError(.badInput) { try Dictionaries.addRule(db, category: "Прочее", matchText: "x", origin: "agent") }
            let income = try Dictionaries.addRule(db, category: "Прочее", kind: "income", matchText: "x", origin: "agent")
            #expect(income.kind == "income")
        }
    }

    @Test func ruleOriginAndDelete() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        try v.db.write { db in
            let mine = try Dictionaries.addRule(db, category: "Еда", matchText: "кафе", origin: "user")
            let theirs = try Dictionaries.addRule(db, category: "Еда", matchText: "лавка", origin: "agent")
            #expect(mine.origin == "user" && theirs.origin == "agent")
            expectError(.badInput) { try Dictionaries.addRule(db, category: "Еда", matchText: "x", origin: "bot") }
            try Dictionaries.deleteRule(db, id: mine.id)
            #expect(try Dictionaries.rules(db) == [theirs])
            expectError(.notFound) { try Dictionaries.deleteRule(db, id: mine.id) }
        }
    }

    @Test func importSchemaIsValidJSONForEveryKind() throws {
        let object = try #require(try JSONSerialization.jsonObject(with: Data(ImportSchema.json.utf8)) as? [String: [String: Any]])
        #expect(Set(object.keys) == Set(ImportKind.allCases.map(\.rawValue)))
        for (_, schema) in object { #expect(schema["$schema"] as? String == "https://json-schema.org/draft/2020-12/schema") }
    }
}

private func expectError(_ code: APIError.Code, sourceLocation: SourceLocation = #_sourceLocation, _ body: () throws -> some Any) {
    do {
        _ = try body()
        Issue.record("ожидалась ошибка \(code)", sourceLocation: sourceLocation)
    } catch let e as APIError {
        #expect(e.code == code, "\(e.message)", sourceLocation: sourceLocation)
    } catch {
        Issue.record("не APIError: \(error)", sourceLocation: sourceLocation)
    }
}

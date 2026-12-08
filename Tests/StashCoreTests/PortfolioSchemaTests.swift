import GRDB
import Testing
@testable import StashCore

/// Миграция `v2-portfolio`: таблицы портфеля, CNY, ставка налога на выплаты у счёта.
@Suite struct PortfolioSchemaTests {
    private func migrated() throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try Schema.migrator.migrate(q)
        return q
    }

    @Test func upgradesV1VaultKeepingData() throws {
        let q = try DatabaseQueue()
        try Schema.migrator.migrate(q, upTo: "v1")
        try q.write { try $0.execute(sql: "INSERT INTO account (id, name, class, currency) VALUES (1, 'Брокер', 'stocks', 'RUB')") }
        try Schema.migrator.migrate(q)
        try q.read { (db: Database) throws in
            #expect(try String.fetchOne(db, sql: "SELECT name FROM account WHERE id = 1") == "Брокер")
            #expect(try Int.fetchOne(db, sql: "SELECT payout_tax_bp FROM account WHERE id = 1") == 1300)
            #expect(try Int.fetchOne(db, sql: "SELECT scale FROM currency WHERE code = 'CNY'") == 2)
        }
    }

    @Test func instrumentConstraints() throws {
        let q = try migrated()
        try q.write { (db: Database) throws in
            try db.execute(sql: """
                INSERT INTO instrument (kind, class, name, ticker, isin, currency, source, source_key, nominal_minor, floating)
                VALUES ('bond', 'bonds', 'ОФЗ 29010', 'SU29010RMFS4', 'RU000A0JV4Q1', 'RUB', 'tinvest', 'uid-1', 100000, 1);
                INSERT INTO instrument (kind, class, name, currency, source, source_key)
                VALUES ('fund', 'money_market', 'Фонд ликвидности', 'RUB', 'tinvest', 'uid-2');
                INSERT INTO instrument (kind, class, name, currency, source) VALUES ('fund', 'fund', 'ОПИФ', 'RUB', 'manual');
                """)
            let bad = [
                // тот же ключ источника
                "INSERT INTO instrument (kind, class, name, currency, source, source_key) VALUES ('share', 'stocks', 'X', 'RUB', 'tinvest', 'uid-1')",
                // у ручного нет ключа, у источника — есть
                "INSERT INTO instrument (kind, class, name, currency, source, source_key) VALUES ('share', 'stocks', 'X', 'RUB', 'manual', 'k')",
                "INSERT INTO instrument (kind, class, name, currency, source) VALUES ('crypto', 'crypto', 'X', 'USD', 'coingecko')",
                // номинал и плавающий купон — только у облигаций
                "INSERT INTO instrument (kind, class, name, currency, source, nominal_minor) VALUES ('share', 'stocks', 'X', 'RUB', 'manual', 100)",
                "INSERT INTO instrument (kind, class, name, currency, source, floating) VALUES ('fund', 'fund', 'X', 'RUB', 'manual', 1)",
                "INSERT INTO instrument (kind, class, name, currency, source, maturity_date) VALUES ('share', 'stocks', 'X', 'RUB', 'manual', '2030-01-01')",
                // неизвестные класс, вид, валюта
                "INSERT INTO instrument (kind, class, name, currency, source) VALUES ('share', 'cash', 'X', 'RUB', 'manual')",
                "INSERT INTO instrument (kind, class, name, currency, source) VALUES ('future', 'other', 'X', 'RUB', 'manual')",
                "INSERT INTO instrument (kind, class, name, currency, source) VALUES ('share', 'stocks', 'X', 'HKD', 'manual')",
            ]
            for sql in bad { #expect(throws: DatabaseError.self, "\(sql)") { try db.execute(sql: sql) } }
        }
    }

    @Test func positionsPricesPayouts() throws {
        let q = try migrated()
        try q.write { (db: Database) throws in
            try db.execute(sql: """
                INSERT INTO account (id, name, class, currency) VALUES (1, 'Брокер', 'stocks', 'RUB');
                INSERT INTO instrument (id, kind, class, name, currency, source, source_key, nominal_minor)
                VALUES (1, 'bond', 'bonds', 'ОФЗ', 'RUB', 'tinvest', 'u1', 100000);
                INSERT INTO holdings_snapshot (id, account_id, date) VALUES (1, 1, '2026-12-01');
                INSERT INTO position (snapshot_id, instrument_id, quantity, avg_price_nano) VALUES (1, 1, 1000000000, 968000000000);
                INSERT INTO price (instrument_id, date, price_nano, aci_nano) VALUES (1, '2026-11-30', 502930000000, 35210000000);
                INSERT INTO payout (instrument_id, kind, record_date, pay_date, amount_nano, fetched_at)
                VALUES (1, 'coupon', '2026-12-01', '2026-12-02', 35400000000, '2026-12-07T09:00:00Z');
                INSERT INTO payout (instrument_id, kind, record_date, pay_date, fetched_at)
                VALUES (1, 'principal', '2041-05-13', '2041-05-15', '2026-12-07T09:00:00Z');
                """)
            let bad = [
                "INSERT INTO holdings_snapshot (account_id, date) VALUES (1, '2026-12-01')",                // снимок счёта на дату — один
                "INSERT INTO position (snapshot_id, instrument_id, quantity, avg_price_nano) VALUES (1, 1, 5, 1)", // бумага в снимке — один раз
                "INSERT INTO price (instrument_id, date, price_nano) VALUES (1, '2026-11-30', 1)",           // цена на день — одна
                "INSERT INTO payout (instrument_id, kind, record_date, pay_date, fetched_at) VALUES (1, 'coupon', '2026-12-01', '2026-12-03', 'x')",
                "INSERT INTO payout (instrument_id, kind, record_date, pay_date, fetched_at) VALUES (1, 'dividend', '2026-12-05', '2026-12-04', 'x')",
                "INSERT INTO payout (instrument_id, kind, record_date, pay_date, amount_nano, fetched_at) VALUES (1, 'dividend', '2027-01-01', '2027-01-02', 0, 'x')",
            ]
            for sql in bad { #expect(throws: DatabaseError.self, "\(sql)") { try db.execute(sql: sql) } }
            // инструмент в позиции не удалить; удаление счёта уносит снимки и позиции
            #expect(throws: DatabaseError.self) { try db.execute(sql: "DELETE FROM instrument WHERE id = 1") }
            try db.execute(sql: "DELETE FROM account WHERE id = 1")
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM position") == 0)
            try db.execute(sql: "DELETE FROM instrument WHERE id = 1")
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM price") == 0)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM payout") == 0)
        }
    }
}

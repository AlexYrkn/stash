import GRDB

/// Схема сейфа. Модель — таблица «Модель данных» в PLAN.md.
///
/// Соглашения:
/// - деньги — `amount_minor INTEGER` в минимальных единицах валюты (`currency.scale`), решение Р7;
/// - у операции знак = изменение баланса счёта (трата < 0, доход > 0, перевод: −/+ парой с общим `link_id`);
/// - даты — `TEXT` `YYYY-MM-DD`, время суток не хранится;
/// - откуда запись: `batch_id` (импорт агента) или `NULL` (ручной ввод). Откат партии — каскадом.
/// - курс — `REAL`, рублей за единицу валюты (крипта — через USD). Это множитель, деньги в нём не хранятся.
public enum Schema {
    public static let accountClasses = [
        "cash", "bank", "deposit", "bonds", "fx_bonds", "stocks", "fund", "crypto", "receivable", "other",
    ]

    public static var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()
        m.registerMigration("v1") { db in
            try db.execute(sql: """
            CREATE TABLE currency (
                code  TEXT PRIMARY KEY,
                scale INTEGER NOT NULL CHECK (scale BETWEEN 0 AND 18),
                kind  TEXT NOT NULL CHECK (kind IN ('fiat', 'crypto'))
            );
            INSERT INTO currency (code, scale, kind) VALUES
                ('RUB', 2, 'fiat'), ('USD', 2, 'fiat'),
                ('BTC', 8, 'crypto'), ('ETH', 8, 'crypto'), ('USDT', 6, 'crypto');

            CREATE TABLE batch (
                id          INTEGER PRIMARY KEY,
                kind        TEXT NOT NULL CHECK (kind IN ('ops', 'balances', 'periods', 'planned', 'migration')),
                source_file TEXT NOT NULL,
                sha256      TEXT NOT NULL,
                created_at  TEXT NOT NULL,
                undone_at   TEXT
            );
            CREATE INDEX batch_sha256 ON batch (sha256);

            CREATE TABLE account (
                id       INTEGER PRIMARY KEY,
                name     TEXT NOT NULL UNIQUE,
                class    TEXT NOT NULL CHECK (class IN (\(accountClasses.map { "'\($0)'" }.joined(separator: ", ")))),
                currency TEXT NOT NULL REFERENCES currency (code),
                archived INTEGER NOT NULL DEFAULT 0 CHECK (archived IN (0, 1)),
                sort     INTEGER NOT NULL DEFAULT 0
            );

            CREATE TABLE balance_snapshot (
                id           INTEGER PRIMARY KEY,
                account_id   INTEGER NOT NULL REFERENCES account (id) ON DELETE CASCADE,
                date         TEXT NOT NULL,
                amount_minor INTEGER NOT NULL,
                batch_id     INTEGER REFERENCES batch (id) ON DELETE CASCADE,
                UNIQUE (account_id, date)
            );

            CREATE TABLE category (
                id         INTEGER PRIMARY KEY,
                name       TEXT NOT NULL,
                kind       TEXT NOT NULL CHECK (kind IN ('expense', 'income')),
                group_name TEXT NOT NULL,
                archived   INTEGER NOT NULL DEFAULT 0 CHECK (archived IN (0, 1)),
                sort       INTEGER NOT NULL DEFAULT 0,
                UNIQUE (kind, name)
            );

            CREATE TABLE tag (
                id        INTEGER PRIMARY KEY,
                name      TEXT NOT NULL UNIQUE,
                from_date TEXT,
                to_date   TEXT,
                note      TEXT
            );

            CREATE TABLE operation (
                id            INTEGER PRIMARY KEY,
                date          TEXT NOT NULL,
                amount_minor  INTEGER NOT NULL,
                currency      TEXT NOT NULL REFERENCES currency (code),
                account_id    INTEGER NOT NULL REFERENCES account (id),
                category_id   INTEGER REFERENCES category (id),
                kind          TEXT NOT NULL CHECK (kind IN ('expense', 'income', 'transfer', 'refund')),
                merchant      TEXT,
                bank_category TEXT,
                note          TEXT,
                link_id       INTEGER,
                batch_id      INTEGER REFERENCES batch (id) ON DELETE CASCADE
            );
            CREATE INDEX operation_date ON operation (date);
            CREATE INDEX operation_account_date ON operation (account_id, date);
            CREATE INDEX operation_link ON operation (link_id) WHERE link_id IS NOT NULL;

            CREATE TABLE operation_tag (
                operation_id INTEGER NOT NULL REFERENCES operation (id) ON DELETE CASCADE,
                tag_id       INTEGER NOT NULL REFERENCES tag (id) ON DELETE CASCADE,
                PRIMARY KEY (operation_id, tag_id)
            );

            CREATE TABLE period_entry (
                id           INTEGER PRIMARY KEY,
                from_date    TEXT NOT NULL,
                to_date      TEXT NOT NULL CHECK (to_date >= from_date),
                category_id  INTEGER NOT NULL REFERENCES category (id),
                amount_minor INTEGER NOT NULL,
                currency     TEXT NOT NULL REFERENCES currency (code),
                note         TEXT,
                batch_id     INTEGER REFERENCES batch (id) ON DELETE CASCADE
            );
            CREATE INDEX period_entry_to ON period_entry (to_date);

            CREATE TABLE period_entry_tag (
                period_entry_id INTEGER NOT NULL REFERENCES period_entry (id) ON DELETE CASCADE,
                tag_id          INTEGER NOT NULL REFERENCES tag (id) ON DELETE CASCADE,
                PRIMARY KEY (period_entry_id, tag_id)
            );

            CREATE TABLE rule (
                id                  INTEGER PRIMARY KEY,
                match_merchant      TEXT,
                match_bank_category TEXT,
                match_text          TEXT,
                match_amount_min    INTEGER,
                match_amount_max    INTEGER,
                category_id         INTEGER NOT NULL REFERENCES category (id),
                kind                TEXT CHECK (kind IN ('expense', 'income', 'transfer', 'refund')),
                tag_id              INTEGER REFERENCES tag (id) ON DELETE SET NULL,
                origin              TEXT NOT NULL CHECK (origin IN ('user', 'agent')),
                created_at          TEXT NOT NULL,
                CHECK (COALESCE(match_merchant, match_bank_category, match_text,
                                match_amount_min, match_amount_max) IS NOT NULL)
            );

            CREATE TABLE planned (
                id           INTEGER PRIMARY KEY,
                name         TEXT NOT NULL,
                kind         TEXT NOT NULL CHECK (kind IN ('income', 'expense')),
                category_id  INTEGER REFERENCES category (id),
                amount_minor INTEGER NOT NULL CHECK (amount_minor >= 0),
                currency     TEXT NOT NULL REFERENCES currency (code),
                schedule     TEXT NOT NULL CHECK (schedule IN ('once', 'monthly')),
                date         TEXT,
                day_of_month INTEGER CHECK (day_of_month BETWEEN 1 AND 31),
                from_month   TEXT,
                to_month     TEXT,
                security     TEXT,
                tag_id       INTEGER REFERENCES tag (id) ON DELETE SET NULL,
                source       TEXT NOT NULL CHECK (source IN ('schedule', 'broker', 'plan')),
                batch_id     INTEGER REFERENCES batch (id) ON DELETE CASCADE,
                CHECK ((schedule = 'once' AND date IS NOT NULL) OR
                       (schedule = 'monthly' AND day_of_month IS NOT NULL))
            );

            CREATE TABLE fx_rate (
                date     TEXT NOT NULL,
                currency TEXT NOT NULL REFERENCES currency (code),
                rate     REAL NOT NULL CHECK (rate > 0),
                batch_id INTEGER REFERENCES batch (id) ON DELETE CASCADE,
                PRIMARY KEY (date, currency)
            );
            """)
        }
        // Портфель (И10–И27).
        // Количество — целое в 10⁻⁸ единицы (`quantityScale`); цены и выплаты на единицу — целое в 10⁻⁹ валюты
        // инструмента (`priceScale`, точность `Quotation` T-Invest). В копейки округляется только итоговая стоимость.
        m.registerMigration("v2-portfolio") { db in
            try db.execute(sql: """
            INSERT INTO currency (code, scale, kind) VALUES ('CNY', 2, 'fiat');

            ALTER TABLE account ADD COLUMN payout_tax_bp INTEGER NOT NULL DEFAULT 1300
                CHECK (payout_tax_bp BETWEEN 0 AND 10000);

            CREATE TABLE instrument (
                id           INTEGER PRIMARY KEY,
                kind         TEXT NOT NULL CHECK (kind IN (\(sqlList(instrumentKinds)))),
                class        TEXT NOT NULL CHECK (class IN (\(sqlList(instrumentClasses)))),
                name         TEXT NOT NULL,
                ticker       TEXT,
                isin         TEXT,
                currency     TEXT NOT NULL REFERENCES currency (code),
                source       TEXT NOT NULL CHECK (source IN (\(sqlList(instrumentSources)))),
                source_key   TEXT,
                nominal_minor INTEGER CHECK (nominal_minor > 0),
                floating     INTEGER NOT NULL DEFAULT 0 CHECK (floating IN (0, 1)),
                maturity_date TEXT,
                CHECK ((source = 'manual') = (source_key IS NULL)),
                CHECK (kind = 'bond' OR (nominal_minor IS NULL AND floating = 0 AND maturity_date IS NULL)),
                UNIQUE (source, source_key)
            );

            CREATE TABLE holdings_snapshot (
                id         INTEGER PRIMARY KEY,
                account_id INTEGER NOT NULL REFERENCES account (id) ON DELETE CASCADE,
                date       TEXT NOT NULL,
                UNIQUE (account_id, date)
            );

            CREATE TABLE position (
                snapshot_id    INTEGER NOT NULL REFERENCES holdings_snapshot (id) ON DELETE CASCADE,
                instrument_id  INTEGER NOT NULL REFERENCES instrument (id),
                quantity       INTEGER NOT NULL CHECK (quantity > 0),
                avg_price_nano INTEGER NOT NULL CHECK (avg_price_nano > 0),
                PRIMARY KEY (snapshot_id, instrument_id)
            ) WITHOUT ROWID;
            CREATE INDEX position_instrument ON position (instrument_id);

            CREATE TABLE price (
                instrument_id INTEGER NOT NULL REFERENCES instrument (id) ON DELETE CASCADE,
                date          TEXT NOT NULL,
                price_nano    INTEGER NOT NULL CHECK (price_nano >= 0),
                aci_nano      INTEGER NOT NULL DEFAULT 0 CHECK (aci_nano >= 0),
                PRIMARY KEY (instrument_id, date)
            ) WITHOUT ROWID;

            CREATE TABLE payout (
                id            INTEGER PRIMARY KEY,
                instrument_id INTEGER NOT NULL REFERENCES instrument (id) ON DELETE CASCADE,
                kind          TEXT NOT NULL CHECK (kind IN (\(sqlList(payoutKinds)))),
                record_date   TEXT NOT NULL,
                pay_date      TEXT NOT NULL CHECK (pay_date >= record_date),
                amount_nano   INTEGER CHECK (amount_nano > 0),
                fetched_at    TEXT NOT NULL,
                cancelled_at  TEXT,
                UNIQUE (instrument_id, kind, record_date)
            );
            CREATE INDEX payout_pay_date ON payout (pay_date);

            -- Настройки сейфа: токен T-Invest (И12) и др. Живут в зашифрованном сейфе, не в репо и не в логах.
            CREATE TABLE setting (
                key   TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            """)
        }
        return m
    }

    public static let stablecoinAssetClass = "stablecoin"

    /// Классы в «Капитале» в порядке показа, включая классы, которые бывают только у инструментов.
    public static let assetClasses = [
        "cash", "bank", "deposit", "bonds", "fx_bonds", "stocks", "fund", "money_market", "crypto", stablecoinAssetClass, "receivable", "other",
    ]

    /// Вид инструмента — от источника (T-Invest `instrumentKind`, CoinGecko — крипта).
    public static let instrumentKinds = ["share", "bond", "fund", "crypto", "other"]
    /// Класс в «Капитале» и строка дохода «Инвестиции» (И11, И20, И23). Ставится по виду и валюте,
    /// правится на инструменте: T-Invest не отличает фонды денежного рынка (И27).
    public static let instrumentClasses = ["stocks", "bonds", "fx_bonds", "fund", "money_market", "crypto", "other"]
    /// `manual` — отдельный источник для того, чего нет в T-Invest и CoinGecko: цену вводят руками или агент.
    public static let instrumentSources = ["tinvest", "coingecko", "manual"]
    /// `principal` — возврат номинала (амортизация и погашение): не доход, но часть результата бумаги.
    /// Сумма `NULL` — не определена: у флоатера это «≈ по текущей ставке», у остальных «неизвестно» (И13).
    public static let payoutKinds = ["coupon", "dividend", "principal"]

    /// Количество в позиции — в 10⁻⁸ единицы.
    public static let quantityScale = 8
    /// Цена и выплата на единицу — в 10⁻⁹ валюты инструмента.
    public static let priceScale = 9

    private static func sqlList(_ values: [String]) -> String {
        values.map { "'\($0)'" }.joined(separator: ", ")
    }
}

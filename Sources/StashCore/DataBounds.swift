import GRDB

/// Границы данных сейфа.
public enum DataBounds {
    /// Самая ранняя дата записи: операции, сверки, начала `PeriodEntry`. Пустой сейф — `nil`.
    public static func earliest(_ db: Database) throws -> Day? {
        try String.fetchOne(db, sql: """
            SELECT MIN(d) FROM (
                SELECT MIN(date) AS d FROM operation
                UNION ALL SELECT MIN(date) FROM balance_snapshot
                UNION ALL SELECT MIN(from_date) FROM period_entry)
            """).map(Day.init)
    }
}

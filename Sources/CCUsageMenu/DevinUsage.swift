import Foundation
import OSLog
import SQLite3

/// One assistant model call recorded by Devin CLI.
struct DevinMessageUsage: Sendable, Equatable {
    let messageID: String
    let timestamp: Date
    let model: String
    let inputTokens: Int64
    let outputTokens: Int64
    let cacheCreationTokens: Int64
    let cacheReadTokens: Int64
}

enum DevinUsageError: LocalizedError {
    case openFailed(String)
    case queryFailed(String)

    var errorDescription: String? {
        switch self {
        case .openFailed(let detail):
            return "Could not open Devin sessions.db: \(detail)"
        case .queryFailed(let detail):
            return "Could not read Devin sessions.db: \(detail)"
        }
    }
}

/// Read-only access to Devin CLI's local `sessions.db`.
///
/// Assistant rows in `message_nodes` carry per-call token metrics in the
/// `chat_message` JSON. Devin copies earlier messages into new rows when it
/// compacts or forks a conversation, so the same `message_id` can appear many
/// times with a later row `created_at`; callers must deduplicate by
/// `messageID` and bucket by `timestamp` (the original generation time).
struct DevinSessionDatabase: Sendable {
    let url: URL

    static func defaultURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        let dataHome = environment["XDG_DATA_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            .map { URL(fileURLWithPath: $0) }
            ?? homeDirectory.appendingPathComponent(".local/share")
        return dataHome.appendingPathComponent("devin/cli/sessions.db")
    }

    var exists: Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    func maxRowID() throws -> Int64 {
        try withConnection { db in
            try query(db, sql: "SELECT COALESCE(MAX(row_id), 0) FROM message_nodes", bind: { _ in }) { statement in
                sqlite3_column_int64(statement, 0)
            }.first ?? 0
        }
    }

    /// Reads assistant messages with `rowIDAfter < row_id <= rowIDThrough` and
    /// `createdAtFrom <= created_at < createdAtBefore` (row time, Unix seconds).
    func readMessages(
        rowIDAfter: Int64 = 0,
        rowIDThrough: Int64 = .max,
        createdAtFrom: Int64,
        createdAtBefore: Int64 = .max
    ) throws -> [DevinMessageUsage] {
        let sql = """
        SELECT
            m.row_id,
            json_extract(m.chat_message, '$.message_id'),
            COALESCE(
                CAST(strftime('%s', json_extract(m.chat_message, '$.metadata.created_at')) AS INTEGER),
                m.created_at
            ),
            COALESCE(json_extract(m.chat_message, '$.metadata.generation_model'), s.model, 'unknown'),
            COALESCE(json_extract(m.chat_message, '$.metadata.metrics.input_tokens'), 0),
            COALESCE(json_extract(m.chat_message, '$.metadata.metrics.output_tokens'), 0),
            COALESCE(json_extract(m.chat_message, '$.metadata.metrics.cache_creation_tokens'), 0),
            COALESCE(json_extract(m.chat_message, '$.metadata.metrics.cache_read_tokens'), 0)
        FROM message_nodes AS m
        LEFT JOIN sessions AS s ON s.id = m.session_id
        WHERE m.row_id > ?1 AND m.row_id <= ?2
          AND m.created_at >= ?3 AND m.created_at < ?4
          AND json_extract(m.chat_message, '$.role') = 'assistant'
          AND json_type(m.chat_message, '$.metadata.metrics') = 'object'
        """

        return try withConnection { db in
            try query(db, sql: sql, bind: { statement in
                sqlite3_bind_int64(statement, 1, rowIDAfter)
                sqlite3_bind_int64(statement, 2, rowIDThrough)
                sqlite3_bind_int64(statement, 3, createdAtFrom)
                sqlite3_bind_int64(statement, 4, createdAtBefore)
            }) { statement in
                let rowID = sqlite3_column_int64(statement, 0)
                let messageID = Self.text(statement, 1) ?? "row-\(rowID)"
                return DevinMessageUsage(
                    messageID: messageID,
                    timestamp: Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(statement, 2))),
                    model: Self.text(statement, 3) ?? "unknown",
                    inputTokens: sqlite3_column_int64(statement, 4),
                    outputTokens: sqlite3_column_int64(statement, 5),
                    cacheCreationTokens: sqlite3_column_int64(statement, 6),
                    cacheReadTokens: sqlite3_column_int64(statement, 7)
                )
            }
        }
    }

    private func withConnection<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        var db: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        defer { sqlite3_close_v2(db) }
        guard status == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "status \(status)"
            throw DevinUsageError.openFailed(message)
        }
        // Devin keeps writing to the database (WAL mode); wait briefly instead of failing.
        sqlite3_busy_timeout(db, 3_000)
        return try body(db)
    }

    private func query<T>(
        _ db: OpaquePointer,
        sql: String,
        bind: (OpaquePointer) -> Void,
        row: (OpaquePointer) -> T
    ) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DevinUsageError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        bind(statement)

        var rows: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                rows.append(row(statement))
            case SQLITE_DONE:
                return rows
            default:
                throw DevinUsageError.queryFailed(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    private static func text(_ statement: OpaquePointer, _ column: Int32) -> String? {
        guard let pointer = sqlite3_column_text(statement, column) else { return nil }
        return String(cString: pointer)
    }
}

/// Incrementally scans Devin's database and keeps deduplicated messages in memory.
///
/// The database has no index on `created_at`, so each scan reads the whole
/// table. After the first scan only rows with a higher `row_id` are read, plus
/// older rows when a caller asks for an earlier start date than before.
actor DevinUsageStore {
    static let shared = DevinUsageStore(database: DevinSessionDatabase(url: DevinSessionDatabase.defaultURL()))

    /// Copies are written after their original, but allow some clock skew
    /// between the row timestamp and the message's own timestamp.
    private static let scanSlack: Int64 = 60 * 60

    private let database: DevinSessionDatabase
    private var messagesByID: [String: DevinMessageUsage] = [:]
    private var scannedFrom: Int64?
    private var scannedThroughRowID: Int64 = 0

    init(database: DevinSessionDatabase) {
        self.database = database
    }

    func messages(from start: Date, before end: Date) throws -> [DevinMessageUsage] {
        guard database.exists else {
            reset()
            return []
        }

        let requestedFrom = Int64(start.timeIntervalSince1970) - Self.scanSlack
        let currentMaxRowID = try database.maxRowID()
        if currentMaxRowID < scannedThroughRowID {
            // The database was replaced or rows were removed; start over.
            reset()
        }

        if let scannedFrom {
            let coveredFrom = min(scannedFrom, requestedFrom)
            if currentMaxRowID > scannedThroughRowID {
                insert(try database.readMessages(
                    rowIDAfter: scannedThroughRowID,
                    rowIDThrough: currentMaxRowID,
                    createdAtFrom: coveredFrom
                ))
            }
            if requestedFrom < scannedFrom {
                insert(try database.readMessages(
                    rowIDThrough: scannedThroughRowID,
                    createdAtFrom: requestedFrom,
                    createdAtBefore: scannedFrom
                ))
            }
            self.scannedFrom = coveredFrom
        } else {
            insert(try database.readMessages(
                rowIDThrough: currentMaxRowID,
                createdAtFrom: requestedFrom
            ))
            scannedFrom = requestedFrom
        }
        scannedThroughRowID = max(scannedThroughRowID, currentMaxRowID)

        return messagesByID.values.filter { $0.timestamp >= start && $0.timestamp < end }
    }

    private func insert(_ messages: [DevinMessageUsage]) {
        for message in messages {
            if let existing = messagesByID[message.messageID], existing.timestamp <= message.timestamp {
                continue
            }
            messagesByID[message.messageID] = message
        }
    }

    private func reset() {
        messagesByID.removeAll()
        scannedFrom = nil
        scannedThroughRowID = 0
    }
}

protocol DevinUsageLoading: Sendable {
    func loadDaily(from start: Date, through end: Date, timeZone: TimeZone) async throws -> [DailyUsage]
}

/// Converts Devin messages into ccusage-shaped daily rows priced with LiteLLM.
struct DevinUsageClient: DevinUsageLoading {
    static let agentName = "devin"

    var store: DevinUsageStore = .shared
    var pricing: any ModelPricingProviding = LiteLLMPricingStore.shared

    func loadDaily(from start: Date, through end: Date, timeZone: TimeZone) async throws -> [DailyUsage] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let rangeStart = calendar.startOfDay(for: start)
        guard let rangeEnd = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: end)) else {
            return []
        }

        let messages = try await store.messages(from: rangeStart, before: rangeEnd)
        guard !messages.isEmpty else { return [] }

        let pricingTable = await pricing.pricingTable()
        return Self.dailyUsage(from: messages, timeZone: timeZone, pricing: pricingTable)
    }

    static func dailyUsage(
        from messages: [DevinMessageUsage],
        timeZone: TimeZone,
        pricing: ModelPricingTable?
    ) -> [DailyUsage] {
        struct Bucket {
            var input: Int64 = 0
            var output: Int64 = 0
            var cacheCreation: Int64 = 0
            var cacheRead: Int64 = 0
            var cost: Double = 0
        }

        var buckets: [String: [String: Bucket]] = [:]
        var resolvedPricing: [String: ModelPricing?] = [:]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        // Messages cluster on a few days; reuse the formatted period per day start.
        var periodsByDayStart: [Date: String] = [:]

        for message in messages {
            let dayStart = calendar.startOfDay(for: message.timestamp)
            let period: String
            if let cached = periodsByDayStart[dayStart] {
                period = cached
            } else {
                period = DateFormatters.periodString(from: dayStart, timeZone: timeZone)
                periodsByDayStart[dayStart] = period
            }
            let modelPricing: ModelPricing?
            if let cached = resolvedPricing[message.model] {
                modelPricing = cached
            } else {
                modelPricing = pricing?.pricing(for: message.model)
                resolvedPricing[message.model] = modelPricing
            }

            var bucket = buckets[period, default: [:]][message.model, default: Bucket()]
            bucket.input += message.inputTokens
            bucket.output += message.outputTokens
            bucket.cacheCreation += message.cacheCreationTokens
            bucket.cacheRead += message.cacheReadTokens
            bucket.cost += modelPricing?.cost(
                inputTokens: message.inputTokens,
                outputTokens: message.outputTokens,
                cacheCreationTokens: message.cacheCreationTokens,
                cacheReadTokens: message.cacheReadTokens
            ) ?? 0
            buckets[period, default: [:]][message.model] = bucket
        }

        return buckets.keys.sorted().map { period in
            let models = buckets[period] ?? [:]
            let breakdowns = models.keys.sorted().map { model in
                let bucket = models[model]!
                return ModelBreakdown(
                    modelName: model,
                    inputTokens: bucket.input,
                    outputTokens: bucket.output,
                    cacheCreationTokens: bucket.cacheCreation,
                    cacheReadTokens: bucket.cacheRead,
                    cost: bucket.cost,
                    isUnpriced: (resolvedPricing[model] ?? nil) == nil
                )
            }
            let usage = AgentUsage(
                agent: agentName,
                inputTokens: breakdowns.reduce(0) { $0 + $1.inputTokens },
                outputTokens: breakdowns.reduce(0) { $0 + $1.outputTokens },
                cacheCreationTokens: breakdowns.reduce(0) { $0 + $1.cacheCreationTokens },
                cacheReadTokens: breakdowns.reduce(0) { $0 + $1.cacheReadTokens },
                totalTokens: breakdowns.reduce(0) { $0 + $1.totalTokens },
                totalCost: breakdowns.reduce(0) { $0 + $1.cost },
                modelsUsed: breakdowns.map(\.modelName),
                modelBreakdowns: breakdowns
            )
            return DailyUsage(
                period: period,
                inputTokens: usage.inputTokens,
                outputTokens: usage.outputTokens,
                cacheCreationTokens: usage.cacheCreationTokens,
                cacheReadTokens: usage.cacheReadTokens,
                totalTokens: usage.totalTokens,
                totalCost: usage.totalCost,
                modelsUsed: usage.modelsUsed,
                modelBreakdowns: breakdowns,
                metadata: UsageMetadata(agents: [agentName]),
                agentBreakdowns: [usage]
            )
        }
    }
}

/// Loads ccusage output and adds Devin CLI usage read directly from its local database.
struct CombinedUsageClient: UsageLoading {
    private static let logger = Logger(subsystem: "local.ccusage.menu", category: "devin")

    var ccusage: any UsageLoading = CCUsageClient()
    var devin: any DevinUsageLoading = DevinUsageClient()

    func load(from start: Date, through end: Date, timeZone: TimeZone) async throws -> UsageReport {
        async let devinDays = loadDevin(from: start, through: end, timeZone: timeZone)
        let report = try await ccusage.load(from: start, through: end, timeZone: timeZone)
        return UsageReport.merging(report, with: await devinDays)
    }

    private func loadDevin(from start: Date, through end: Date, timeZone: TimeZone) async -> [DailyUsage] {
        do {
            return try await devin.loadDaily(from: start, through: end, timeZone: timeZone)
        } catch {
            // Devin is an optional source; keep showing ccusage data if it cannot be read.
            Self.logger.error("Failed to load Devin usage: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }
}

extension UsageReport {
    /// Flags model rows that ccusage reported without a price.
    func markingUnpricedModels() -> UsageReport {
        let unpriced = Set(totals.unpricedModels)
        guard !unpriced.isEmpty else { return self }
        func mark(_ models: [ModelBreakdown]) -> [ModelBreakdown] {
            models.map { model in
                var model = model
                if unpriced.contains(model.modelName) {
                    model.isUnpriced = true
                }
                return model
            }
        }
        return UsageReport(
            daily: daily.map { day in
                var day = day.replacingModelBreakdowns(mark(day.modelBreakdowns))
                day.agentBreakdowns = day.agentBreakdowns.map { $0.replacingModelBreakdowns(mark($0.modelBreakdowns)) }
                return day
            },
            totals: totals
        )
    }

    static func merging(_ report: UsageReport, with extraDays: [DailyUsage]) -> UsageReport {
        guard !extraDays.isEmpty else { return report }

        var daysByPeriod = Dictionary(
            report.daily.map { ($0.period, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        for extra in extraDays {
            daysByPeriod[extra.period] = daysByPeriod[extra.period].map { $0.merging(extra) } ?? extra
        }
        let daily = daysByPeriod.values.sorted { $0.period < $1.period }

        let extraUnpriced = extraDays.flatMap { $0.modelBreakdowns.filter(\.isUnpriced).map(\.modelName) }
        var unpricedModels = report.totals.unpricedModels
        for model in extraUnpriced where !unpricedModels.contains(model) {
            unpricedModels.append(model)
        }

        return UsageReport(
            daily: daily,
            totals: UsageTotals(
                inputTokens: report.totals.inputTokens + extraDays.reduce(0) { $0 + $1.inputTokens },
                outputTokens: report.totals.outputTokens + extraDays.reduce(0) { $0 + $1.outputTokens },
                cacheCreationTokens: report.totals.cacheCreationTokens
                    + extraDays.reduce(0) { $0 + $1.cacheCreationTokens },
                cacheReadTokens: report.totals.cacheReadTokens + extraDays.reduce(0) { $0 + $1.cacheReadTokens },
                totalTokens: report.totals.totalTokens + extraDays.reduce(0) { $0 + $1.totalTokens },
                totalCost: report.totals.totalCost + extraDays.reduce(0) { $0 + $1.totalCost },
                unpricedModels: unpricedModels
            )
        )
    }
}

extension DailyUsage {
    func merging(_ other: DailyUsage) -> DailyUsage {
        var breakdowns = modelBreakdowns
        for model in other.modelBreakdowns {
            if let index = breakdowns.firstIndex(where: { $0.modelName == model.modelName }) {
                let existing = breakdowns[index]
                breakdowns[index] = ModelBreakdown(
                    modelName: existing.modelName,
                    inputTokens: existing.inputTokens + model.inputTokens,
                    outputTokens: existing.outputTokens + model.outputTokens,
                    cacheCreationTokens: existing.cacheCreationTokens + model.cacheCreationTokens,
                    cacheReadTokens: existing.cacheReadTokens + model.cacheReadTokens,
                    cost: existing.cost + model.cost,
                    isUnpriced: existing.isUnpriced && model.isUnpriced
                )
            } else {
                breakdowns.append(model)
            }
        }

        var models = modelsUsed
        for model in other.modelsUsed where !models.contains(model) {
            models.append(model)
        }
        var agents = metadata?.agents ?? []
        for agent in other.metadata?.agents ?? [] where !agents.contains(agent) {
            agents.append(agent)
        }

        return DailyUsage(
            period: period,
            inputTokens: inputTokens + other.inputTokens,
            outputTokens: outputTokens + other.outputTokens,
            cacheCreationTokens: cacheCreationTokens + other.cacheCreationTokens,
            cacheReadTokens: cacheReadTokens + other.cacheReadTokens,
            totalTokens: totalTokens + other.totalTokens,
            totalCost: totalCost + other.totalCost,
            modelsUsed: models,
            modelBreakdowns: breakdowns,
            metadata: UsageMetadata(agents: agents),
            agentBreakdowns: agentBreakdowns + other.agentBreakdowns.filter { usage in
                !agentBreakdowns.contains(where: { $0.agent == usage.agent })
            }
        )
    }

    func replacingModelBreakdowns(_ breakdowns: [ModelBreakdown]) -> DailyUsage {
        DailyUsage(
            period: period,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cacheCreationTokens: cacheCreationTokens,
            cacheReadTokens: cacheReadTokens,
            totalTokens: totalTokens,
            totalCost: totalCost,
            modelsUsed: modelsUsed,
            modelBreakdowns: breakdowns,
            metadata: metadata,
            agentBreakdowns: agentBreakdowns
        )
    }
}

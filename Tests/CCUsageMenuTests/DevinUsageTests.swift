import Foundation
import SQLite3
import XCTest
@testable import CCUsageMenu

final class DevinUsageTests: XCTestCase {
    private var directory: URL!
    private var databaseURL: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevinUsageTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databaseURL = directory.appendingPathComponent("sessions.db")
        try execute("""
        CREATE TABLE sessions (id TEXT PRIMARY KEY, model TEXT NOT NULL);
        CREATE TABLE message_nodes (
          row_id INTEGER PRIMARY KEY AUTOINCREMENT,
          session_id TEXT NOT NULL,
          chat_message TEXT NOT NULL,
          created_at INTEGER NOT NULL
        );
        INSERT INTO sessions VALUES ('s1', 'swe-2-1-max');
        """)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testDefaultURLHonorsXDGDataHome() {
        let home = URL(fileURLWithPath: "/Users/example")
        XCTAssertEqual(
            DevinSessionDatabase.defaultURL(environment: [:], homeDirectory: home).path,
            "/Users/example/.local/share/devin/cli/sessions.db"
        )
        XCTAssertEqual(
            DevinSessionDatabase.defaultURL(environment: ["XDG_DATA_HOME": "/data"], homeDirectory: home).path,
            "/data/devin/cli/sessions.db"
        )
    }

    func testStoreDeduplicatesCopiedMessagesAndUsesOriginalTimestamp() async throws {
        // 2026-12-05T00:00:00Z
        let day = Int64(1_796_428_800)
        try insert(id: "m1", generatedAt: day + 100, rowCreatedAt: day + 100, output: 10)
        // Copied into a later row two days after the original.
        try insert(id: "m1", generatedAt: day + 100, rowCreatedAt: day + 2 * 86_400, output: 10)
        try insert(id: "m2", generatedAt: day + 200, rowCreatedAt: day + 200, output: 20, model: nil)
        try insertRaw(#"{"role":"user","message_id":"u1","metadata":{}}"#, createdAt: day + 300)
        try insertRaw(#"{"role":"assistant","message_id":"m3","metadata":{"metrics":null}}"#, createdAt: day + 300)

        let store = DevinUsageStore(database: DevinSessionDatabase(url: databaseURL))
        let messages = try await store.messages(
            from: Date(timeIntervalSince1970: TimeInterval(day)),
            before: Date(timeIntervalSince1970: TimeInterval(day + 86_400))
        )

        XCTAssertEqual(messages.map(\.messageID).sorted(), ["m1", "m2"])
        XCTAssertEqual(messages.reduce(0) { $0 + $1.outputTokens }, 30)
        // Falls back to the session model when the message has no generation model.
        XCTAssertEqual(messages.first(where: { $0.messageID == "m2" })?.model, "swe-2-1-max")
    }

    func testStoreReadsNewRowsAndEarlierRangesIncrementally() async throws {
        let day = Int64(1_796_428_800)
        try insert(id: "m1", generatedAt: day + 86_400 + 10, rowCreatedAt: day + 86_400 + 10, output: 1)
        try insert(id: "old", generatedAt: day + 10, rowCreatedAt: day + 10, output: 5)

        let store = DevinUsageStore(database: DevinSessionDatabase(url: databaseURL))
        let secondDay = Date(timeIntervalSince1970: TimeInterval(day + 86_400))
        let end = Date(timeIntervalSince1970: TimeInterval(day + 2 * 86_400))
        var messages = try await store.messages(from: secondDay, before: end)
        XCTAssertEqual(messages.map(\.messageID), ["m1"])

        try insert(id: "m2", generatedAt: day + 86_400 + 20, rowCreatedAt: day + 86_400 + 20, output: 2)
        messages = try await store.messages(from: secondDay, before: end)
        XCTAssertEqual(messages.map(\.messageID).sorted(), ["m1", "m2"])

        messages = try await store.messages(from: Date(timeIntervalSince1970: TimeInterval(day)), before: end)
        XCTAssertEqual(messages.map(\.messageID).sorted(), ["m1", "m2", "old"])
    }

    func testDailyUsagePricesKnownModelsAndFlagsUnpricedOnes() throws {
        let timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        // 2026-12-04T15:30:00Z is 2026-12-05 00:30 in Tokyo.
        let timestamp = Date(timeIntervalSince1970: 1_796_398_200)
        let pricing = ModelPricingTable(models: [
            "anthropic/claude-opus-5-5": ModelPricing(input: 1, output: 2, cacheCreation: 3, cacheRead: 0.5)
        ])
        let messages = [
            DevinMessageUsage(
                messageID: "a", timestamp: timestamp, model: "claude-opus-5-5-medium",
                inputTokens: 10, outputTokens: 5, cacheCreationTokens: 2, cacheReadTokens: 4
            ),
            DevinMessageUsage(
                messageID: "b", timestamp: timestamp, model: "swe-2-1-max",
                inputTokens: 100, outputTokens: 50, cacheCreationTokens: 0, cacheReadTokens: 1_000
            )
        ]

        let days = DevinUsageClient.dailyUsage(from: messages, timeZone: timeZone, pricing: pricing)

        XCTAssertEqual(days.map(\.period), ["2026-12-05"])
        let day = try XCTUnwrap(days.first)
        XCTAssertEqual(day.metadata?.agents, ["devin"])
        XCTAssertEqual(day.totalTokens, 1_171)
        XCTAssertEqual(day.totalCost, 10 + 10 + 6 + 2, accuracy: 0.0001)
        let opus = try XCTUnwrap(day.modelBreakdowns.first(where: { $0.modelName == "claude-opus-5-5-medium" }))
        XCTAssertFalse(opus.isUnpriced)
        let swe = try XCTUnwrap(day.modelBreakdowns.first(where: { $0.modelName == "swe-2-1-max" }))
        XCTAssertTrue(swe.isUnpriced)
        XCTAssertEqual(swe.cost, 0)
    }

    func testPricingAppliesTieredRatesPerTokenBucket() {
        let pricing = ModelPricing(
            input: 1, output: 1, cacheCreation: nil, cacheRead: 1,
            inputAboveThreshold: 2, cacheReadAboveThreshold: 3
        )
        XCTAssertEqual(
            pricing.cost(inputTokens: 200_010, outputTokens: 5, cacheCreationTokens: 7, cacheReadTokens: 200_001),
            200_000 + 20 + 5 + 0 + 200_000 + 3,
            accuracy: 0.0001
        )
    }

    func testPricingTableParsesLiteLLMJSONAndNormalizesNames() throws {
        let json = """
        {
          "sample_spec": {"input_cost_per_token": 9, "output_cost_per_token": 9},
          "cognition/swe-1.7": {"input_cost_per_token": 5e-07, "output_cost_per_token": 2.5e-06,
                                 "cache_read_input_token_cost": 2e-07},
          "no-price-model": {"mode": "chat"}
        }
        """
        let table = try ModelPricingTable(litellmJSON: Data(json.utf8))

        XCTAssertEqual(table.pricing(for: "swe-1-7")?.cacheRead, 2e-07)
        XCTAssertEqual(table.pricing(for: "SWE-1.7")?.input, 5e-07)
        XCTAssertNil(table.pricing(for: "no-price-model"))
        XCTAssertNil(table.pricing(for: "sample_spec"))
        XCTAssertNil(table.pricing(for: "swe-2-1-max"))
    }

    func testMergingAddsDevinToExistingDaysAndTotals() throws {
        let base = try JSONDecoder().decode(UsageReport.self, from: Data(Self.ccusageJSON.utf8))
            .markingUnpricedModels()
        XCTAssertEqual(base.daily[0].modelBreakdowns.first(where: { $0.modelName == "qwen" })?.isUnpriced, true)

        let devinDays = DevinUsageClient.dailyUsage(
            from: [
                DevinMessageUsage(
                    messageID: "a", timestamp: Date(timeIntervalSince1970: 1_796_428_800 + 60), model: "swe-2-1-max",
                    inputTokens: 1, outputTokens: 2, cacheCreationTokens: 0, cacheReadTokens: 3
                ),
                DevinMessageUsage(
                    messageID: "b", timestamp: Date(timeIntervalSince1970: 1_796_428_800 + 86_400), model: "swe-2-1-max",
                    inputTokens: 10, outputTokens: 0, cacheCreationTokens: 0, cacheReadTokens: 0
                )
            ],
            timeZone: TimeZone(identifier: "UTC")!,
            pricing: nil
        )

        let merged = UsageReport.merging(base, with: devinDays)

        XCTAssertEqual(merged.daily.map(\.period), ["2026-12-05", "2026-12-06"])
        XCTAssertEqual(merged.daily[0].metadata?.agents, ["claude", "devin"])
        XCTAssertEqual(merged.daily[0].totalTokens, 106)
        XCTAssertEqual(merged.daily[0].totalCost, 1.5, accuracy: 0.0001)
        XCTAssertEqual(merged.daily[1].metadata?.agents, ["devin"])
        XCTAssertEqual(merged.totals.totalTokens, 116)
        XCTAssertEqual(merged.totals.unpricedModels, ["qwen", "swe-2-1-max"])
        XCTAssertEqual(merged.daily[0].agentBreakdowns.map(\.agent), ["claude", "devin"])
    }

    func testFilteringNarrowsDayToSingleService() throws {
        let base = try JSONDecoder().decode(UsageReport.self, from: Data(Self.ccusageJSON.utf8))
            .markingUnpricedModels()
        let devinDays = DevinUsageClient.dailyUsage(
            from: [
                DevinMessageUsage(
                    messageID: "a", timestamp: Date(timeIntervalSince1970: 1_796_428_800 + 60), model: "swe-2-1-max",
                    inputTokens: 1, outputTokens: 2, cacheCreationTokens: 0, cacheReadTokens: 3
                )
            ],
            timeZone: TimeZone(identifier: "UTC")!,
            pricing: nil
        )
        let day = UsageReport.merging(base, with: devinDays).daily[0]

        XCTAssertEqual(day.filtered(to: nil).totalTokens, 106)

        let claude = day.filtered(to: "claude")
        XCTAssertEqual(claude.totalTokens, 100)
        XCTAssertEqual(claude.totalCost, 1.5, accuracy: 0.0001)
        XCTAssertEqual(claude.modelBreakdowns.first(where: { $0.modelName == "qwen" })?.isUnpriced, true)

        let devin = day.filtered(to: "devin")
        XCTAssertEqual(devin.totalTokens, 6)
        XCTAssertEqual(devin.modelBreakdowns.map(\.modelName), ["swe-2-1-max"])

        let codex = day.filtered(to: "codex")
        XCTAssertEqual(codex.totalTokens, 0)
        XCTAssertEqual(codex.period, "2026-12-05")
    }

    private static let ccusageJSON = """
    {
      "daily": [{
        "period": "2026-12-05",
        "inputTokens": 40, "outputTokens": 60, "cacheCreationTokens": 0, "cacheReadTokens": 0,
        "totalTokens": 100, "totalCost": 1.5,
        "modelsUsed": ["claude-opus-5-5", "qwen"],
        "modelBreakdowns": [
          {"modelName": "claude-opus-5-5", "inputTokens": 30, "outputTokens": 50,
           "cacheCreationTokens": 0, "cacheReadTokens": 0, "cost": 1.5},
          {"modelName": "qwen", "inputTokens": 10, "outputTokens": 10,
           "cacheCreationTokens": 0, "cacheReadTokens": 0, "cost": 0}
        ],
        "metadata": {"agents": ["claude"]},
        "agents": [{
          "agent": "claude",
          "inputTokens": 40, "outputTokens": 60, "cacheCreationTokens": 0, "cacheReadTokens": 0,
          "totalTokens": 100, "totalCost": 1.5,
          "modelsUsed": ["claude-opus-5-5", "qwen"],
          "modelBreakdowns": [
            {"modelName": "claude-opus-5-5", "inputTokens": 30, "outputTokens": 50,
             "cacheCreationTokens": 0, "cacheReadTokens": 0, "cost": 1.5},
            {"modelName": "qwen", "inputTokens": 10, "outputTokens": 10,
             "cacheCreationTokens": 0, "cacheReadTokens": 0, "cost": 0}
          ]
        }]
      }],
      "totals": {
        "inputTokens": 40, "outputTokens": 60, "cacheCreationTokens": 0, "cacheReadTokens": 0,
        "totalTokens": 100, "totalCost": 1.5, "unpricedModels": ["qwen"]
      }
    }
    """

    // MARK: - Fixture helpers

    private func insert(
        id: String,
        generatedAt: Int64,
        rowCreatedAt: Int64,
        output: Int64,
        model: String? = "swe-2-1-max"
    ) throws {
        let iso = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(generatedAt)))
        let modelField = model.map { #""generation_model":"\#($0)","# } ?? ""
        try insertRaw(
            #"{"role":"assistant","message_id":"\#(id)","metadata":{\#(modelField)"created_at":"\#(iso)","metrics":{"input_tokens":1,"output_tokens":\#(output),"cache_read_tokens":100,"cache_creation_tokens":null}}}"#,
            createdAt: rowCreatedAt
        )
    }

    private func insertRaw(_ chatMessage: String, createdAt: Int64) throws {
        let escaped = chatMessage.replacingOccurrences(of: "'", with: "''")
        try execute(
            "INSERT INTO message_nodes (session_id, chat_message, created_at) VALUES ('s1', '\(escaped)', \(createdAt));"
        )
    }

    private func execute(_ sql: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(databaseURL.path, &db) == SQLITE_OK else {
            throw DevinUsageError.openFailed("fixture")
        }
        defer { sqlite3_close(db) }
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(error)
            throw DevinUsageError.queryFailed(message)
        }
    }
}

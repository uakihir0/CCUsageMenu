import Foundation

struct UsageReport: Decodable, Sendable {
    let daily: [DailyUsage]
    let totals: UsageTotals
}

struct UsageTotals: Decodable, Sendable {
    let inputTokens: Int64
    let outputTokens: Int64
    let cacheCreationTokens: Int64
    let cacheReadTokens: Int64
    let totalTokens: Int64
    let totalCost: Double
    var unpricedModels: [String] = []
}

extension UsageTotals {
    private enum CodingKeys: String, CodingKey {
        case inputTokens
        case outputTokens
        case cacheCreationTokens
        case cacheReadTokens
        case totalTokens
        case totalCost
        case unpricedModels
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        inputTokens = try container.decode(Int64.self, forKey: .inputTokens)
        outputTokens = try container.decode(Int64.self, forKey: .outputTokens)
        cacheCreationTokens = try container.decode(Int64.self, forKey: .cacheCreationTokens)
        cacheReadTokens = try container.decode(Int64.self, forKey: .cacheReadTokens)
        totalTokens = try container.decode(Int64.self, forKey: .totalTokens)
        totalCost = try container.decode(Double.self, forKey: .totalCost)
        unpricedModels = try container.decodeIfPresent([String].self, forKey: .unpricedModels) ?? []
    }
}

struct DailyUsage: Decodable, Identifiable, Sendable {
    let period: String
    let inputTokens: Int64
    let outputTokens: Int64
    let cacheCreationTokens: Int64
    let cacheReadTokens: Int64
    let totalTokens: Int64
    let totalCost: Double
    let modelsUsed: [String]
    let modelBreakdowns: [ModelBreakdown]
    let metadata: UsageMetadata?
    /// Per-service rows from `ccusage --by-agent` (JSON key `agents`).
    var agentBreakdowns: [AgentUsage] = []

    var id: String { period }

    /// Returns this day narrowed to a single service, or itself when `agent` is nil.
    func filtered(to agent: String?) -> DailyUsage {
        guard let agent else { return self }
        guard let usage = agentBreakdowns.first(where: { $0.agent == agent }) else {
            return .empty(period: period)
        }
        return DailyUsage(
            period: period,
            inputTokens: usage.inputTokens,
            outputTokens: usage.outputTokens,
            cacheCreationTokens: usage.cacheCreationTokens,
            cacheReadTokens: usage.cacheReadTokens,
            totalTokens: usage.totalTokens,
            totalCost: usage.totalCost,
            modelsUsed: usage.modelsUsed,
            modelBreakdowns: usage.modelBreakdowns,
            metadata: UsageMetadata(agents: [agent]),
            agentBreakdowns: [usage]
        )
    }

    static func empty(period: String) -> DailyUsage {
        DailyUsage(
            period: period,
            inputTokens: 0,
            outputTokens: 0,
            cacheCreationTokens: 0,
            cacheReadTokens: 0,
            totalTokens: 0,
            totalCost: 0,
            modelsUsed: [],
            modelBreakdowns: [],
            metadata: nil
        )
    }
}

extension DailyUsage {
    private enum CodingKeys: String, CodingKey {
        case period
        case inputTokens
        case outputTokens
        case cacheCreationTokens
        case cacheReadTokens
        case totalTokens
        case totalCost
        case modelsUsed
        case modelBreakdowns
        case metadata
        case agentBreakdowns = "agents"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        period = try container.decode(String.self, forKey: .period)
        inputTokens = try container.decode(Int64.self, forKey: .inputTokens)
        outputTokens = try container.decode(Int64.self, forKey: .outputTokens)
        cacheCreationTokens = try container.decode(Int64.self, forKey: .cacheCreationTokens)
        cacheReadTokens = try container.decode(Int64.self, forKey: .cacheReadTokens)
        totalTokens = try container.decode(Int64.self, forKey: .totalTokens)
        totalCost = try container.decode(Double.self, forKey: .totalCost)
        modelsUsed = try container.decode([String].self, forKey: .modelsUsed)
        modelBreakdowns = try container.decode([ModelBreakdown].self, forKey: .modelBreakdowns)
        metadata = try container.decodeIfPresent(UsageMetadata.self, forKey: .metadata)
        agentBreakdowns = try container.decodeIfPresent([AgentUsage].self, forKey: .agentBreakdowns) ?? []
    }
}

/// Usage of a single service (Claude, Codex, Devin, ...) within a day.
struct AgentUsage: Decodable, Sendable {
    let agent: String
    let inputTokens: Int64
    let outputTokens: Int64
    let cacheCreationTokens: Int64
    let cacheReadTokens: Int64
    let totalTokens: Int64
    let totalCost: Double
    let modelsUsed: [String]
    let modelBreakdowns: [ModelBreakdown]

    func replacingModelBreakdowns(_ breakdowns: [ModelBreakdown]) -> AgentUsage {
        AgentUsage(
            agent: agent,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cacheCreationTokens: cacheCreationTokens,
            cacheReadTokens: cacheReadTokens,
            totalTokens: totalTokens,
            totalCost: totalCost,
            modelsUsed: modelsUsed,
            modelBreakdowns: breakdowns
        )
    }
}

struct ModelBreakdown: Decodable, Identifiable, Sendable {
    let modelName: String
    let inputTokens: Int64
    let outputTokens: Int64
    let cacheCreationTokens: Int64
    let cacheReadTokens: Int64
    let cost: Double
    /// True when no LiteLLM price was found, so `cost` is a placeholder zero.
    var isUnpriced: Bool = false

    var id: String { modelName }
    var totalTokens: Int64 {
        inputTokens + outputTokens + cacheCreationTokens + cacheReadTokens
    }
}

extension ModelBreakdown {
    private enum CodingKeys: String, CodingKey {
        case modelName
        case inputTokens
        case outputTokens
        case cacheCreationTokens
        case cacheReadTokens
        case cost
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        modelName = try container.decode(String.self, forKey: .modelName)
        inputTokens = try container.decode(Int64.self, forKey: .inputTokens)
        outputTokens = try container.decode(Int64.self, forKey: .outputTokens)
        cacheCreationTokens = try container.decode(Int64.self, forKey: .cacheCreationTokens)
        cacheReadTokens = try container.decode(Int64.self, forKey: .cacheReadTokens)
        cost = try container.decode(Double.self, forKey: .cost)
    }
}

struct UsageMetadata: Decodable, Sendable {
    let agents: [String]
}

struct UsageSnapshot: Sendable {
    let days: [DailyUsage]
    let todayKey: String

    var today: DailyUsage {
        days.first(where: { $0.period == todayKey }) ?? .empty(period: todayKey)
    }

    static func make(
        report: UsageReport,
        now: Date = Date(),
        calendar inputCalendar: Calendar = .current
    ) -> UsageSnapshot {
        let calendar = inputCalendar
        let formatter: DateFormatter = {
            let f = DateFormatter()
            f.calendar = calendar
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd"
            f.timeZone = calendar.timeZone
            return f
        }()
        let startOfToday = calendar.startOfDay(for: now)
        let rowsByPeriod = Dictionary(
            report.daily.map { ($0.period, $0) },
            uniquingKeysWith: { _, latest in latest }
        )

        let days = (-6...0).compactMap { offset -> DailyUsage? in
            guard let date = calendar.date(byAdding: .day, value: offset, to: startOfToday) else {
                return nil
            }
            let key = formatter.string(from: date)
            return rowsByPeriod[key] ?? .empty(period: key)
        }

        return UsageSnapshot(
            days: days,
            todayKey: formatter.string(from: startOfToday)
        )
    }
}

enum DateFormatters {
    static func periodString(from date: Date, timeZone: TimeZone) -> String {
        periodFormatter(timeZone: timeZone).string(from: date)
    }

    static func date(fromPeriod period: String, timeZone: TimeZone) -> Date? {
        periodFormatter(timeZone: timeZone).date(from: period)
    }

    static func weekdayString(
        from date: Date,
        language: AppLanguage,
        timeZone: TimeZone
    ) -> String {
        formatter(
            locale: language.locale,
            dateFormat: language == .japanese ? "E" : "EEE",
            timeZone: timeZone
        ).string(from: date)
    }

    static func selectedDayString(
        from date: Date,
        language: AppLanguage,
        timeZone: TimeZone
    ) -> String {
        formatter(
            locale: language.locale,
            dateFormat: language == .japanese ? "M月d日（E）" : "MMM d (EEE)",
            timeZone: timeZone
        ).string(from: date)
    }

    private static func periodFormatter(timeZone: TimeZone) -> DateFormatter {
        formatter(
            locale: Locale(identifier: "en_US_POSIX"),
            dateFormat: "yyyy-MM-dd",
            timeZone: timeZone
        )
    }

    private static func formatter(
        locale: Locale,
        dateFormat: String,
        timeZone: TimeZone
    ) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = locale
        formatter.dateFormat = dateFormat
        formatter.timeZone = timeZone
        return formatter
    }

    static let period: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static let weekday: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "E"
        return formatter
    }()

    static let weekdayEnglish: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.dateFormat = "EEE"
        return formatter
    }()

    static let updatedAt: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "H:mm"
        return formatter
    }()

    static let selectedDay: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "M月d日（E）"
        return formatter
    }()

    static let selectedDayEnglish: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.dateFormat = "MMM d (EEE)"
        return formatter
    }()
}

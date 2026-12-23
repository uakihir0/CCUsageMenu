import Foundation
import OSLog

/// Per-token prices from LiteLLM's `model_prices_and_context_window.json`.
struct ModelPricing: Sendable, Equatable {
    static let tierThreshold: Int64 = 200_000

    var input: Double
    var output: Double
    var cacheCreation: Double?
    var cacheRead: Double?
    var inputAboveThreshold: Double?
    var outputAboveThreshold: Double?
    var cacheCreationAboveThreshold: Double?
    var cacheReadAboveThreshold: Double?

    /// Mirrors ccusage: each token bucket of a single request is charged at the
    /// base rate up to 200k tokens and at the `*_above_200k_tokens` rate beyond.
    func cost(
        inputTokens: Int64,
        outputTokens: Int64,
        cacheCreationTokens: Int64,
        cacheReadTokens: Int64
    ) -> Double {
        Self.tiered(inputTokens, base: input, above: inputAboveThreshold)
            + Self.tiered(outputTokens, base: output, above: outputAboveThreshold)
            + Self.tiered(cacheCreationTokens, base: cacheCreation, above: cacheCreationAboveThreshold)
            + Self.tiered(cacheReadTokens, base: cacheRead, above: cacheReadAboveThreshold)
    }

    private static func tiered(_ tokens: Int64, base: Double?, above: Double?) -> Double {
        guard tokens > 0, let base else { return 0 }
        guard let above, tokens > tierThreshold else {
            return Double(tokens) * base
        }
        return Double(tierThreshold) * base + Double(tokens - tierThreshold) * above
    }
}

struct ModelPricingTable: Sendable {
    /// Provider prefixes tried when a model name is not a top-level LiteLLM key.
    private static let providerPrefixes = [
        "cognition/", "anthropic/", "openai/", "gemini/", "vertex_ai/", "xai/", "deepseek/", "openrouter/"
    ]
    /// Reasoning-effort suffixes Devin appends to model ids (e.g. `claude-opus-5-5-medium`).
    private static let effortSuffixes = ["-minimal", "-low", "-medium", "-high", "-xhigh", "-max"]

    private let models: [String: ModelPricing]

    init(models: [String: ModelPricing]) {
        var normalized: [String: ModelPricing] = [:]
        for (name, pricing) in models {
            normalized[name.lowercased()] = normalized[name.lowercased()] ?? pricing
        }
        self.models = normalized
    }

    init(litellmJSON data: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.coderReadCorrupt)
        }

        var models: [String: ModelPricing] = [:]
        for (name, value) in root where name != "sample_spec" {
            guard let entry = value as? [String: Any],
                  let input = Self.number(entry["input_cost_per_token"]),
                  let output = Self.number(entry["output_cost_per_token"]) else {
                continue
            }
            models[name] = ModelPricing(
                input: input,
                output: output,
                cacheCreation: Self.number(entry["cache_creation_input_token_cost"]),
                cacheRead: Self.number(entry["cache_read_input_token_cost"]),
                inputAboveThreshold: Self.number(entry["input_cost_per_token_above_200k_tokens"]),
                outputAboveThreshold: Self.number(entry["output_cost_per_token_above_200k_tokens"]),
                cacheCreationAboveThreshold: Self.number(entry["cache_creation_input_token_cost_above_200k_tokens"]),
                cacheReadAboveThreshold: Self.number(entry["cache_read_input_token_cost_above_200k_tokens"])
            )
        }
        self.init(models: models)
    }

    var isEmpty: Bool { models.isEmpty }

    func pricing(for model: String) -> ModelPricing? {
        for candidate in Self.candidates(for: model) {
            if let pricing = models[candidate] {
                return pricing
            }
            for prefix in Self.providerPrefixes {
                if let pricing = models[prefix + candidate] {
                    return pricing
                }
            }
        }
        return nil
    }

    private static func candidates(for model: String) -> [String] {
        let name = model.lowercased()
        var candidates = [name]
        if let suffix = effortSuffixes.first(where: { name.hasSuffix($0) }) {
            candidates.append(String(name.dropLast(suffix.count)))
        }
        // `swe-1-7` style ids map to LiteLLM's `swe-1.7`.
        for candidate in candidates {
            let dotted = candidate.replacingOccurrences(
                of: #"(\d)-(\d)"#,
                with: "$1.$2",
                options: .regularExpression
            )
            if dotted != candidate {
                candidates.append(dotted)
            }
        }
        return candidates
    }

    private static func number(_ value: Any?) -> Double? {
        (value as? NSNumber)?.doubleValue
    }
}

protocol ModelPricingProviding: Sendable {
    /// Returns nil when no pricing could be loaded (neither online nor cached).
    func pricingTable() async -> ModelPricingTable?
}

/// Downloads LiteLLM pricing, keeping it in memory and in a disk cache as a fallback.
actor LiteLLMPricingStore: ModelPricingProviding {
    static let shared = LiteLLMPricingStore()

    private static let sourceURL = URL(
        string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json"
    )!
    private static let refreshInterval: TimeInterval = 60 * 60
    private static let logger = Logger(subsystem: "local.ccusage.menu", category: "pricing")

    private let cacheURL: URL?
    private var table: ModelPricingTable?
    private var fetchedAt: Date?

    init(cacheURL: URL? = LiteLLMPricingStore.defaultCacheURL()) {
        self.cacheURL = cacheURL
    }

    func pricingTable() async -> ModelPricingTable? {
        if let table, let fetchedAt, Date().timeIntervalSince(fetchedAt) < Self.refreshInterval {
            return table
        }

        do {
            var request = URLRequest(url: Self.sourceURL)
            request.timeoutInterval = 20
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw URLError(.badServerResponse)
            }
            let fetched = try ModelPricingTable(litellmJSON: data)
            table = fetched
            fetchedAt = Date()
            saveCache(data)
            return fetched
        } catch {
            Self.logger.error("Failed to fetch LiteLLM pricing: \(error.localizedDescription, privacy: .public)")
        }

        if table == nil, let cached = loadCache() {
            table = cached
        }
        return table
    }

    private func loadCache() -> ModelPricingTable? {
        guard let cacheURL, let data = try? Data(contentsOf: cacheURL) else { return nil }
        return try? ModelPricingTable(litellmJSON: data)
    }

    private func saveCache(_ data: Data) {
        guard let cacheURL else { return }
        do {
            try FileManager.default.createDirectory(
                at: cacheURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: cacheURL, options: .atomic)
        } catch {
            Self.logger.error("Failed to cache LiteLLM pricing: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func defaultCacheURL() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("CCUsageMenu", isDirectory: true)
            .appendingPathComponent("litellm-pricing.json")
    }
}

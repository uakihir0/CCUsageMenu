import SwiftUI

struct DailyUsageDetails: View {
    let day: DailyUsage
    let language: AppLanguage
    /// Service shown alone in the details; nil shows every service.
    @Binding var selectedAgent: String?

    private var shownDay: DailyUsage {
        day.filtered(to: selectedAgent)
    }

    /// Keeps the selected service tappable even on days it was not used, so the filter can be cleared.
    private var agents: [String] {
        var agents = day.metadata?.agents ?? []
        if let selectedAgent, !agents.contains(selectedAgent) {
            agents.append(selectedAgent)
        }
        return agents
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            serviceDetails
            tokenDetails
            modelDetails
        }
    }

    private var serviceDetails: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle(language.text("サービス", "Services"))

            HStack(spacing: 10) {
                if agents.isEmpty {
                    Text(language.text("利用なし", "No usage"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(agents, id: \.self) { agent in
                        agentButton(agent)
                    }
                }
            }
            .frame(height: 18, alignment: .leading)
        }
    }

    private func agentButton(_ agent: String) -> some View {
        let isSelected = selectedAgent == agent

        return Button {
            selectedAgent = isSelected ? nil : agent
        } label: {
            HStack(spacing: 4) {
                AgentBrandIcon(agent: agent)
                Text(agent.capitalized)
            }
            .font(.caption.weight(isSelected ? .semibold : .regular))
            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
            .opacity(selectedAgent == nil || isSelected ? 1 : 0.5)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                isSelected ? Color.primary.opacity(0.1) : Color.clear,
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, -6)
        .help(
            isSelected
                ? language.text("すべてのサービスを表示", "Show all services")
                : language.text("\(agent.capitalized) のみ表示", "Show only \(agent.capitalized)")
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var tokenDetails: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(language.text("トークン内訳", "Token breakdown"))
            detailRow(language.text("入力", "Input"), value: shownDay.inputTokens)
            detailRow(language.text("出力", "Output"), value: shownDay.outputTokens)
            detailRow(
                language.text("キャッシュ作成", "Cache creation"),
                value: shownDay.cacheCreationTokens
            )
            detailRow(
                language.text("キャッシュ読込", "Cache read"),
                value: shownDay.cacheReadTokens
            )
        }
    }

    @ViewBuilder
    private var modelDetails: some View {
        if !shownDay.modelBreakdowns.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle(language.text("モデル別", "By model"))
                ForEach(shownDay.modelBreakdowns.sorted(by: { $0.cost > $1.cost })) { model in
                    HStack(spacing: 8) {
                        Image(systemName: "cpu")
                            .foregroundStyle(.secondary)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.modelName)
                                .font(.callout)
                                .lineLimit(1)
                            Text(
                                language.text(
                                    "\(UsageFormatters.compactTokens(model.totalTokens)) トークン",
                                    "\(UsageFormatters.compactTokens(model.totalTokens)) tokens"
                                )
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.isUnpriced {
                            Text("-")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .help(language.text(
                                    "LiteLLM の料金表にないため $0 として集計しています",
                                    "Counted as $0 because LiteLLM has no price for this model"
                                ))
                        } else {
                            Text(UsageFormatters.cost(model.cost))
                                .font(.callout.monospacedDigit())
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func detailRow(_ title: String, value: Int64) -> some View {
        HStack {
            Circle()
                .fill(.secondary)
                .frame(width: 6, height: 6)
            Text(title)
            Spacer()
            Text(UsageFormatters.compactTokens(value))
                .font(.callout.monospacedDigit())
        }
        .padding(.vertical, 1)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
    }
}

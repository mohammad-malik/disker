import DiskerCore
import SwiftUI

/// The strip along the bottom of the overview: Disker's own recommendations, and a way into
/// Clean Up.
///
/// It used to be titled "Recommendations" while showing Mole's figure — or, when Mole's output
/// could not be read, Mole's parser error — directly under a sidebar row also called
/// "Recommendations" with a different number. Now it shows what the Recommendations page
/// shows, and Mole's figure appears only as a secondary line once a preview exists.
struct RecommendationBar: View {
    @Bindable var model: AppModel

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "sparkles")
                .font(.title2)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(headline)
                    .font(.headline)
                    .monospacedDigit()
                Text(subheadline)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 12)
            Button("Clean Up…") { model.openCleanUp() }
                .controlSize(.large)
                .buttonStyle(.bordered)
                .fixedSize()
                .help("Clear caches and other files with Mole, after a preview")
            Button("Review") { model.select(.recommendations) }
                .controlSize(.large)
                // Not `.glassProminent`: this sits on the bar's glass, and the material is
                // never stacked on itself.
                .buttonStyle(.borderedProminent)
                .fixedSize()
                .disabled(model.recommendationsPending)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        // Floating chrome over the chart, so this is glass — and the chart running beneath
        // it is what the material lenses. Nothing is drawn on top of it.
        .floatingGlass(in: .rect(cornerRadius: 26))
    }

    private var safeBytes: UInt64 { model.reclaimableSafely }

    private var reviewBytes: UInt64 {
        model.recommendations.filter { $0.tier == .review }.reduce(0) { $0 &+ $1.size }
    }

    private var headline: String {
        if model.recommendationsPending { return "Looking for things to remove…" }
        if safeBytes > 0 { return "\(safeBytes.formattedBytes) can be removed safely" }
        if reviewBytes > 0 { return "\(reviewBytes.formattedBytes) worth reviewing" }
        return "Nothing obvious to remove"
    }

    private var subheadline: String {
        var parts: [String] = []
        if model.recommendationsPending {
            parts.append("Recommendations appear when the analysis finishes")
        } else if safeBytes > 0, reviewBytes > 0 {
            parts.append("\(reviewBytes.formattedBytes) more to review")
        } else if !model.recommendations.isEmpty {
            parts.append("\(model.recommendations.count) recommendations")
        } else {
            parts.append("No build folders or stale downloads found")
        }
        // Mole's figure only when a preview has actually been read; never its errors.
        // A cached figure from an earlier session says when it was taken.
        if let mole = model.cleanUp.headline?.totalReclaimable, mole > 0 {
            if let checked = model.cleanUp.headlineCheckedAt {
                parts.append(
                    "Clean Up found \(mole.formattedBytes) of caches "
                        + checked.formatted(.relative(presentation: .named)))
            } else {
                parts.append("Clean Up found \(mole.formattedBytes) of caches")
            }
        }
        return parts.joined(separator: " · ")
    }
}

/// The category legend: one dot, name and size per colour on the chart.
///
/// Reads the same subtree the chart does, so the hues listed are the hues on screen. How many
/// entries to show is the top bar's decision; this lays out whatever it is given.
struct CategoryLegend: View {
    let totals: [CategoryTotal]

    var body: some View {
        HStack(spacing: 18) {
            ForEach(totals) { entry in
                HStack(spacing: 5) {
                    Circle()
                        .fill(entry.category.color)
                        .frame(width: 8, height: 8)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(entry.category.rawValue)
                            .font(.caption)
                        Text(entry.size.formattedBytes)
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .fixedSize()
                .accessibilityElement(children: .combine)
            }
        }
    }
}

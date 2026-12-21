import DiskerCore
import SwiftUI

struct SidebarView: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow

    /// A standard source list with native selection.
    ///
    /// `List(selection:)` is what gives the sidebar the system's selection highlight in both
    /// active and inactive windows, arrow-key and type-to-select navigation, and VoiceOver's
    /// "selected" state, none of which hand-drawn button rows had. The binding routes through
    /// `AppModel.select`, which carries the side effects a row used to perform itself:
    /// Storage Overview returns the chart to the whole disk, a location opens that folder.
    ///
    /// Nothing here paints a background: a custom fill in a sidebar blocks the system's glass.
    var body: some View {
        List(selection: selection) {
            Section("Overview") {
                ForEach(AppModel.Section.overviewSection) { item in
                    row(title: item.title, symbol: item.symbolName, trailing: badge(for: item))
                        .tag(item)
                }
            }

            // Hidden until there is something to list. An empty "Locations" header over
            // nothing reads as a failure while the first scan is still running.
            if !topLevelLocations.isEmpty {
                Section("Locations") {
                    ForEach(topLevelLocations, id: \.name) { location in
                        if model.isScanning {
                            // Provisional rows show live totals during a scan without being
                            // selectable or actionable until the full tree is built.
                            row(
                                title: location.name, symbol: location.symbol,
                                trailing: location.size.formattedBytes
                            )
                            .disabled(true)
                        } else {
                            row(
                                title: location.name, symbol: location.symbol,
                                trailing: location.size.formattedBytes
                            )
                            .tag(AppModel.Section.location(location.name))
                        }
                    }
                }
            }

            Section("Tools") {
                row(
                    title: AppModel.Section.cleanUp.title,
                    symbol: AppModel.Section.cleanUp.symbolName,
                    trailing: badge(for: .cleanUp)
                )
                .tag(AppModel.Section.cleanUp)
                debloatRow
            }
        }
        .listStyle(.sidebar)
        // The split view's sidebar item brings the vibrancy; the list must not paint over it.
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                if let update = model.availableUpdate {
                    Divider()
                    UpdateCard(release: update)
                        .padding(.horizontal, 12)
                        .padding(.top, 12)
                }
                Divider()
                StorageCard(volume: model.volume)
                    .padding(12)
            }
        }
    }

    private var selection: Binding<AppModel.Section?> {
        Binding(
            get: { model.section },
            set: { newValue in
                guard let newValue else { return }
                model.select(newValue)
            })
    }

    /// One source-list row. Colours come from the list, so the selected row's text and
    /// symbol switch to the selection's own contrast without anything set here.
    private func row(title: String, symbol: String, trailing: String?) -> some View {
        HStack(spacing: 6) {
            Label(title, systemImage: symbol)
                .lineLimit(1)
            Spacer(minLength: 6)
            if let trailing {
                Text(trailing)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    // A truncated size is a wrong number, so this never shrinks. If the
                    // sidebar is dragged narrow enough, the title gives way instead.
                    .fixedSize()
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// Opens RemoveMacAI's window rather than selecting a section, so it carries no tag and
    /// is never highlighted. It sits with the tools because the model figure is a reason to
    /// click, and a menu item alone left the feature invisible.
    private var debloatRow: some View {
        Button {
            openWindow(id: DebloatWindow.id)
        } label: {
            HStack(spacing: 6) {
                Label("Debloat macOS", systemImage: "apple.intelligence")
                    .lineLimit(1)
                    .foregroundStyle(.primary)
                Spacer(minLength: 6)
                if let bytes = model.appleIntelligenceBytes, bytes > 0 {
                    Text(bytes.formattedBytes)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                Image(systemName: "arrow.up.forward.app")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("Opens in a separate window: turn off Apple Intelligence, analytics and other macOS extras, and delete the AI models")
        .accessibilityHint("Opens in a separate window")
    }

    private func badge(for item: AppModel.Section) -> String? {
        switch item {
        case .recommendations:
            return model.reclaimableSafely > 0 ? model.reclaimableSafely.formattedBytes : nil
        case .cleanUp:
            let total = model.cleanUp.headline?.totalReclaimable ?? 0
            return total > 0 ? total.formattedBytes : nil
        default:
            return nil
        }
    }

    private struct Location {
        let name: String
        let symbol: String
        let size: UInt64
    }

    private var topLevelLocations: [Location] {
        model.topLevelLocations
            .prefix(8)
            .map { node in
                Location(name: node.name, symbol: symbol(for: node.name), size: node.size)
            }
    }

    private func symbol(for name: String) -> String {
        switch name {
        case "Users": return "person.2"
        case "Applications": return "square.grid.2x2"
        case "Library": return "building.columns"
        case "System": return "gearshape"
        case "Volumes": return "externaldrive"
        case "opt", "usr", "bin", "sbin", "private", "var": return "folder.badge.gearshape"
        default: return "folder"
        }
    }
}

/// A newer Disker is out. In the sidebar rather than an alert: it is worth knowing, not
/// worth interrupting a scan for, and it stays put until the user acts on it.
struct UpdateCard: View {
    let release: AvailableRelease
    @Environment(\.openURL) private var openURL

    var body: some View {
        // Stacked rather than one row: at sidebar width a trailing button squeezed the title
        // into breaking mid-phrase.
        VStack(alignment: .leading, spacing: 6) {
            Label("Disker \(release.version) is available", systemImage: "arrow.down.circle.fill")
                .font(.subheadline.weight(.medium))
                .labelStyle(TintedIconLabelStyle())
            Text("Includes the latest Debloat fixes.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("Download") { openURL(release.url) }
                .controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // No material, for the same reason as `FreeSpaceCard`: the sidebar is already glass.
        .padding(.horizontal, 12)
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Download") { openURL(release.url) }
    }
}

/// An accent-coloured icon beside primary text.
private struct TintedIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon.foregroundStyle(.tint)
            configuration.title
        }
    }
}

/// How full the disk is, worded so the figure cannot be misread.
///
/// It used to say "Free Space 12%" over a bar filled to the *used* fraction, which read as
/// 12% used on a disk that was 88% full. Now the headline is the used share, the bar shows the
/// same thing, and the colour changes as it crosses 80% and 90%.
struct StorageCard: View {
    let volume: VolumeInfo?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Storage")
                    .font(.subheadline.weight(.medium))
                Spacer()
                if let volume {
                    Text("\(Int((volume.usedFraction * 100).rounded()))% used")
                        .font(.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(level(volume.usedFraction) == .normal ? AnyShapeStyle(.secondary) : AnyShapeStyle(color(for: volume.usedFraction)))
                }
            }

            // Drawn rather than a tinted `ProgressView`: the AppKit bar behind that drops its
            // tint when the app's appearance changes while running, so a nearly full disk
            // went back to reading as accent blue.
            let fraction = min(1, max(0, volume?.usedFraction ?? 0))
            Capsule()
                .fill(.quaternary)
                .frame(height: 6)
                .overlay(alignment: .leading) {
                    GeometryReader { proxy in
                        Capsule()
                            .fill(color(for: fraction))
                            .frame(width: proxy.size.width * CGFloat(fraction))
                    }
                }
                .accessibilityHidden(true)

            if let volume {
                Text("\(volume.availableCapacity.formattedBytes) available of \(volume.totalCapacity.formattedBytes)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)

                // Purgeable space is why "available" here can disagree with other tools.
                if volume.purgeableCapacity > 0 {
                    Text("\(volume.purgeableCapacity.formattedBytes) more macOS can free when needed")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        // No material. This sits inside the sidebar, which the system already renders in
        // Liquid Glass, and glass on glass is the one thing Apple rules out outright.
        .padding(.horizontal, 12)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    private enum Level { case normal, high, critical }

    private func level(_ fraction: Double) -> Level {
        fraction >= 0.9 ? .critical : fraction >= 0.8 ? .high : .normal
    }

    private func color(for fraction: Double) -> Color {
        switch level(fraction) {
        case .normal: return .accentColor
        case .high: return .orange
        case .critical: return .red
        }
    }

    private var accessibilityText: String {
        guard let volume else { return "Storage" }
        return "Storage, \(Int((volume.usedFraction * 100).rounded())) percent used, "
            + "\(volume.availableCapacity.formattedBytes) available of \(volume.totalCapacity.formattedBytes)"
    }
}

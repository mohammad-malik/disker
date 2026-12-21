import DiskerCore
import SwiftUI

/// Asks for Full Disk Access, before the first scan or after one that came up short.
///
/// Before the first scan this is the onboarding step: without the grant, Disker cannot measure
/// Mail, Messages and other protected folders, and macOS interrupts the scan with a separate
/// prompt for Desktop, Documents and Downloads. One explanation up front replaces those.
struct FullDiskAccessSheet: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss

    private var isOnboarding: Bool { model.accessSheetMode == .onboarding }

    private var unreadableCount: Int {
        if case .loaded(let result) = model.scanState { return result.inaccessibleCount }
        return 0
    }

    private var isDevelopmentBuild: Bool {
        Bundle.main.object(forInfoDictionaryKey: "DiskerDevelopmentBuild") as? Bool == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(isOnboarding ? "Let Disker see your whole disk" : "Some folders couldn't be read")
                        .font(.title3.weight(.semibold))
                    if !isOnboarding {
                        Text("\(unreadableCount.formatted()) folders were skipped")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Text(
                isOnboarding
                    ? "macOS protects folders like Mail, Messages and Safari. With Full Disk "
                        + "Access, Disker can measure them, and macOS won't stop the scan to ask "
                        + "about Desktop, Documents and Downloads one at a time."
                    : "macOS protects folders like Mail, Messages and Photos. Without Full Disk "
                        + "Access, Disker can't measure them, so the total it shows is lower than "
                        + "what's really on your disk."
            )
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)

            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    stepRow(1, "Click Open Privacy Settings")
                    stepRow(2, "Turn on Disker under Full Disk Access")
                    stepRow(3, isOnboarding ? "Come back here. Disker starts the scan." : "Come back and re-scan")
                }
                .padding(6)
            }

            Label("Disker only reads sizes and dates. It never sends anything off your Mac.", systemImage: "hand.raised")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            // Only for people building Disker themselves: without a stable signing identity
            // the grant silently disappears on the next build.
            if isDevelopmentBuild {
                Label(
                    "Development build: rebuilding gives Disker a new identity and turns this off "
                        + "again. Running Tools/create-signing-identity.sh once prevents that.",
                    systemImage: "hammer")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button(isOnboarding ? "Scan Without Access" : "Continue Anyway") {
                    if isOnboarding {
                        model.finishOnboarding(scanWithoutAccess: true)
                    } else {
                        dismiss()
                    }
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Open Privacy Settings") {
                    model.openFullDiskAccessSettings()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 460)
        // The onboarding sheet decides when the first scan starts, so it is only closed by a
        // choice: granting access (noticed when the app comes back to the front) or
        // scanning without it.
        .interactiveDismissDisabled(isOnboarding)
    }

    private func stepRow(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(number).")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.tint)
            Text(text).font(.callout)
            Spacer(minLength: 0)
        }
    }
}

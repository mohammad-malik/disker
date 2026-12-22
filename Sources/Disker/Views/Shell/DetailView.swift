import DiskerCore
import SwiftUI

/// The window's content column.
///
/// Split out of `ContentView` so an `NSHostingController` can own it — see `SplitShell` for
/// why the shell around it is AppKit.
///
/// This is the content layer, and it is deliberately opaque even though the window is not.
/// Figures over a chart have to stay readable regardless of what is behind the window, which
/// is exactly Apple's split: standard materials for content, Liquid Glass for the chrome
/// floating above it.
struct DetailView: View {
    @Bindable var model: AppModel

    /// Shared by every glass shape floating over the chart, so they can morph into one
    /// another as the breadcrumb grows and shrinks.
    @Namespace private var glassNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch model.section {
            case .overview, .location:
                chart
            case .recommendations:
                RecommendationsPanel(model: model)
            case .cleanUp:
                CleanUpView(model: model, cleanUp: model.cleanUp)
            }
        }
        // Each sidebar destination is its own page. Moving between them settles the new page
        // in with a short blur and lift rather than a hard cut; drilling into a folder stays
        // on the chart page, where the chart animates the change itself.
        .id(pageKey)
        .transition(reduceMotion ? .identity : .asymmetric(
            insertion: .modifier(
                active: SectionMotion(scale: 0.985, blur: 10, opacity: 0),
                identity: SectionMotion(scale: 1, blur: 0, opacity: 1)),
            removal: .opacity.animation(.easeOut(duration: 0.08))))
        .animation(reduceMotion ? nil : .smooth(duration: 0.34), value: pageKey)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        // Transient, and above the content rather than part of it — so this is one of the
        // few things that stays glass.
        .overlay(alignment: .top) {
            if let error = model.lastError {
                errorBanner(error)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(
            reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.9),
            value: model.lastError)
        // No `.inspector` here. The panel is a third item in the AppKit split view — see
        // `SplitShell` for why: the modifier's panel is clipped by this column, which left it
        // rounded along the top and square along the bottom while the sidebar beside it was
        // rounded all the way round.
    }

    private var pageKey: String {
        switch model.section {
        case .overview, .location: return "chart"
        case .recommendations: return "recommendations"
        case .cleanUp: return "cleanUp"
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .lineLimit(2)
            Spacer()
            Button("Dismiss") { model.lastError = nil }
                .buttonStyle(.borderless)
        }
        .padding(12)
        .floatingGlass(in: .rect(cornerRadius: 14))
    }

    /// The chart, and the handful of controls that float above it.
    ///
    /// This is the app's one legitimate use of custom Liquid Glass: a rich canvas with
    /// controls over it. They share a single `GlassEffectContainer` so they render in one
    /// sampling pass — glass cannot sample other glass — and so a hover on one carries its
    /// illumination to the others. The spacing stays well under the real separation between
    /// the three groups; larger, and they would blend into one shape at rest.
    private var chart: some View {
        GlassEffectContainer(spacing: 12) {
            chartContent
                // One top bar for the path and the legend. As two independent overlays they
                // were laid out without knowing about each other and collided on narrow
                // windows; in one row the path takes what it needs first and the legend
                // drops whole entries to fit what is left.
                .overlay(alignment: .top) {
                    // Empty on a first-run scan, and an empty row of capsules is just a
                    // glass artefact floating over a spinner.
                    if !model.breadcrumb.isEmpty, isShowingChart {
                        ChartTopBar(model: model, namespace: glassNamespace)
                            .padding(.horizontal, 16)
                            .padding(.top, 12)
                    }
                }
                .overlay(alignment: .bottom) {
                    // Only on the overview, and only once there is a finished scan to
                    // recommend from.
                    if case .overview = model.section, isShowingChart {
                        RecommendationBar(model: model)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 14)
                    }
                }
        }
    }

    private var isShowingChart: Bool {
        if case .loaded = model.scanState { return true }
        return false
    }

    @ViewBuilder
    private var chartContent: some View {
        switch model.scanState {
        case .scanning(let progress):
            // The chart fills in as the scan streams top-level totals, so the window is
            // useful within a second rather than after the whole walk. The spinner stays
            // only until the first folder has been measured.
            if let snapshot = model.provisionalSnapshot, !snapshot.root.children.isEmpty {
                SunburstView(model: model, namespace: glassNamespace)
                    .padding(26)
                    .overlay(alignment: .bottom) {
                        scanningPill(snapshot)
                            .padding(.bottom, 14)
                    }
            } else {
                scanningState(progress)
            }
        case .failed(let message):
            ContentUnavailableView {
                Label("Scan failed", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { Task { await model.scan() } }
            }
        case .loaded:
            // Full bleed. An earlier version reserved space above and below for the floating
            // controls, which meant the chart never actually passed beneath them — so the
            // glass had a flat pane to lens and looked like a dark card. Content running
            // under the material is the entire effect. Enough inset to keep the chart off
            // the pane edges, not so much that it stops reaching under the controls.
            SunburstView(model: model, namespace: glassNamespace)
                .padding(26)
        case .idle:
            ContentUnavailableView {
                Label(
                    model.lastScanWasCancelled ? "Scan stopped" : "No scan yet",
                    systemImage: model.lastScanWasCancelled ? "stop.circle" : "chart.pie")
            } description: {
                Text(
                    model.lastScanWasCancelled
                        ? "The scan was stopped before \(model.volumeDisplayName) finished analyzing."
                        : "Scan \(model.volumeDisplayName) to see what is using space.")
            } actions: {
                Button("Scan") { Task { await model.scan() } }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    /// A quiet progress note over the live chart. Plain material, not glass: it is status,
    /// not a control.
    private func scanningPill(_ snapshot: AppModel.ProvisionalSnapshot) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text("Scanning · \(snapshot.bytesScanned.formattedBytes) found")
                .font(.callout)
                .monospacedDigit()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: .capsule)
        .accessibilityElement(children: .combine)
    }

    private func scanningState(_ progress: ScanProgress?) -> some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.large)
            Text(
                progress.map {
                    "Scanning \(model.volumeDisplayName) · \($0.filesScanned.formatted()) files"
                } ?? "Scanning \(model.volumeDisplayName)…")
                .font(.headline)
                .monospacedDigit()
            if let progress {
                Text(model.displayScanPath(progress.currentPath))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 420)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }
}

/// A page settling in: a touch of scale, a blur that clears, and a fade.
private struct SectionMotion: ViewModifier {
    let scale: CGFloat
    let blur: CGFloat
    let opacity: Double

    func body(content: Content) -> some View {
        content
            .scaleEffect(scale)
            .blur(radius: blur)
            .opacity(opacity)
    }
}

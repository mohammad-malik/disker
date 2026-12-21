import DiskerCore
import SwiftUI

/// The Preview step while Mole works: the same card the review will fill, with an
/// indeterminate bar where the size breakdown will go, and placeholder rows in the shape of
/// the list to come. Nothing is changed during a preview.
struct CleanUpPreviewing: View {
    @Bindable var cleanUp: CleanUpModel
    let started: Date

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                CleanUpCard {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 12) {
                            CategoryBadge(look: CleanUpSectionStyle.look(for: cleanUp.operation), size: 36)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Previewing \(cleanUp.operation.title)…")
                                    .font(.title2.weight(.semibold))
                                Text("Asking Mole what it would remove. Nothing is changed during a preview.")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        ProgressView()
                            .progressViewStyle(.linear)
                            .accessibilityLabel("Preview in progress")
                        TimelineView(.periodic(from: started, by: 1)) { context in
                            Text(Duration.seconds(context.date.timeIntervalSince(started))
                                .formatted(.time(pattern: .minuteSecond)))
                                .font(.callout)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Elapsed time")
                        }
                    }
                }

                // The shape of what is coming, so the page doesn't jump when it arrives.
                CleanUpCard {
                    VStack(spacing: 14) {
                        ForEach(0..<4, id: \.self) { index in
                            HStack(spacing: 10) {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(.fill.secondary)
                                    .frame(width: 24, height: 24)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Category name").font(.body.weight(.semibold))
                                    Text("Caches and logs found inside").font(.callout)
                                }
                                Spacer()
                                Text("000 MB")
                            }
                            .opacity(1 - Double(index) * 0.18)
                        }
                    }
                    .redacted(reason: .placeholder)
                    .accessibilityHidden(true)
                }
            }
            .cleanUpColumn()
        }
        .scrollDisabled(true)
        .safeAreaBar(edge: .bottom) {
            GlassActionBar {
                EmptyView()
            } trailing: {
                Button("Stop Preview") { cleanUp.stopPreview() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
            }
        }
    }
}

/// The Running step: a real progress bar, what Mole is working on, and Stop.
struct CleanUpRunning: View {
    @Bindable var cleanUp: CleanUpModel
    let progress: CleanUpModel.RunProgress

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                CleanUpCard {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(progress.preview.operation == .clean ? "Cleaning" : "Deleting build folders")
                            .font(.headline)
                            .foregroundStyle(.secondary)
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(progress.tally.removedBytes.formattedBytes)
                                .font(.system(size: 40, weight: .bold))
                                .contentTransition(.numericText())
                            Text("of about \(progress.preview.reclaimableBytes.formattedBytes)")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                        }
                        .monospacedDigit()

                        if let fraction = progress.fraction {
                            ProgressView(value: fraction)
                                .progressViewStyle(.linear)
                                .accessibilityLabel("Cleanup progress")
                                .accessibilityValue("\(Int(fraction * 100)) percent")
                        } else {
                            ProgressView()
                                .progressViewStyle(.linear)
                                .accessibilityLabel("Cleanup progress")
                        }

                        HStack(alignment: .firstTextBaseline) {
                            Text(
                                "\(progress.tally.removedCount) removed"
                                    + (progress.tally.skippedCount > 0 ? " · \(progress.tally.skippedCount) protected" : "")
                            )
                            Spacer()
                            TimelineView(.periodic(from: progress.started, by: 1)) { context in
                                Text(Duration.seconds(context.date.timeIntervalSince(progress.started))
                                    .formatted(.time(pattern: .minuteSecond)))
                                    .accessibilityLabel("Elapsed time")
                            }
                        }
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    }
                }

                if progress.currentStep != nil || progress.tally.lastPath != nil {
                    CleanUpCard {
                        VStack(alignment: .leading, spacing: 8) {
                            if let step = progress.currentStep {
                                LabeledContent("Working on", value: step)
                            }
                            if progress.currentStep != nil, progress.tally.lastPath != nil {
                                Divider()
                            }
                            if let path = progress.tally.lastPath {
                                LabeledContent("Last removed") {
                                    Text(PathText.pretty(path))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                        }
                        .font(.callout)
                    }
                }

                CleanUpCard {
                    MoleLogDisclosure(log: progress.log)
                }
            }
            .cleanUpColumn()
        }
        .safeAreaBar(edge: .bottom) {
            GlassActionBar {
                GlassStatusText(
                    text: "Files Mole has already deleted stay deleted if you stop.",
                    symbol: "info.circle")
            } trailing: {
                Button(progress.isStopping ? "Stopping…" : "Stop") { cleanUp.stopRun() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                    .disabled(progress.isStopping)
            }
        }
    }
}

/// The Done step: what actually happened, from Mole's own record of the run.
struct CleanUpDone: View {
    @Bindable var model: AppModel
    @Bindable var cleanUp: CleanUpModel
    let outcome: CleanUpModel.RunOutcome

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                CleanUpCard {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 12) {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(tint)
                                .frame(width: 40, height: 40)
                                .overlay {
                                    Image(systemName: symbol)
                                        .font(.system(size: 20, weight: .semibold))
                                        .foregroundStyle(.white)
                                }
                                .accessibilityHidden(true)
                            Text(title)
                                .font(.system(size: 30, weight: .bold))
                                .monospacedDigit()
                        }
                        if outcome.freedBytes == nil, outcome.failure == nil {
                            Text("Disker couldn't read what Mole removed. Re-scan to see the disk as it is now.")
                                .foregroundStyle(.secondary)
                        }
                        if let failure = outcome.failure {
                            Text(failure.message)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }

                CleanUpCard {
                    VStack(spacing: 8) {
                        LabeledContent("Freed", value: outcome.freedBytes?.formattedBytes ?? "Unknown")
                        Divider()
                        LabeledContent("Items removed", value: outcome.itemCount?.formatted() ?? "Unknown")
                        if outcome.tally.skippedCount > 0 {
                            Divider()
                            LabeledContent("Skipped (protected)", value: outcome.tally.skippedCount.formatted())
                        }
                        if outcome.tally.failedCount > 0 {
                            Divider()
                            LabeledContent("Couldn't remove", value: outcome.tally.failedCount.formatted())
                        }
                        Divider()
                        LabeledContent(
                            "Time",
                            value: Duration.seconds(outcome.finished.timeIntervalSince(outcome.started))
                                .formatted(.time(pattern: .minuteSecond)))
                    }
                    .monospacedDigit()
                }

                CleanUpCard {
                    MoleLogDisclosure(log: outcome.log)
                }
            }
            .cleanUpColumn()
        }
        .safeAreaBar(edge: .bottom) {
            GlassActionBar {
                GlassStatusText(
                    text: "The chart still shows the disk as it was before this run.",
                    symbol: "chart.pie")
            } trailing: {
                Button("Done") { cleanUp.reset() }
                    .buttonStyle(.glass)
                Button("Re-scan Disk") {
                    cleanUp.diskChangedSinceScan = false
                    cleanUp.reset()
                    model.select(.overview)
                    Task { await model.scan() }
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var title: String {
        if outcome.wasStopped {
            return outcome.freedBytes.map { "Stopped — \($0.formattedBytes) freed" } ?? "Stopped"
        }
        if outcome.failure != nil { return "Mole stopped with an error" }
        return outcome.freedBytes.map { "Freed \($0.formattedBytes)" } ?? "Finished"
    }

    private var symbol: String {
        if outcome.failure != nil { return "exclamationmark.triangle.fill" }
        if outcome.wasStopped { return "stop.fill" }
        return "checkmark"
    }

    private var tint: Color {
        outcome.failure != nil ? .orange : outcome.wasStopped ? .gray : .green
    }
}

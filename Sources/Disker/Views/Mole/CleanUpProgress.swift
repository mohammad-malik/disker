import DiskerCore
import SwiftUI

/// The Running step: a real progress bar, what Mole is working on, and Stop.
struct CleanUpRunning: View {
    @Bindable var cleanUp: CleanUpModel
    let progress: CleanUpModel.RunProgress

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                Text(progress.preview.operation == .clean ? "Cleaning…" : "Deleting build folders…")
                    .font(.title3.weight(.semibold))

                if let fraction = progress.fraction {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                        .accessibilityLabel("Cleanup progress")
                        .accessibilityValue("\(Int(fraction * 100)) percent")
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                }

                HStack(alignment: .firstTextBaseline) {
                    Text(
                        "\(progress.tally.removedBytes.formattedBytes) of about "
                            + "\(progress.preview.reclaimableBytes.formattedBytes) · "
                            + "\(progress.tally.removedCount) removed"
                            + (progress.tally.skippedCount > 0 ? " · \(progress.tally.skippedCount) protected" : "")
                    )
                    .monospacedDigit()
                    Spacer()
                    TimelineView(.periodic(from: progress.started, by: 1)) { context in
                        Text(Duration.seconds(context.date.timeIntervalSince(progress.started))
                            .formatted(.time(pattern: .minuteSecond)))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Elapsed time")
                    }
                }
                .font(.callout)

                VStack(alignment: .leading, spacing: 4) {
                    if let step = progress.currentStep {
                        LabeledContent("Working on", value: step)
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
                .foregroundStyle(.secondary)

                MoleLogDisclosure(log: progress.log)
            }
            .padding(24)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            Divider()
            HStack {
                Text("Files Mole has already deleted stay deleted if you stop.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(progress.isStopping ? "Stopping…" : "Stop") { cleanUp.stopRun() }
                    .controlSize(.large)
                    .keyboardShortcut(.cancelAction)
                    .disabled(progress.isStopping)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
    }
}

/// The Done step: what actually happened, from Mole's own record of the run.
struct CleanUpDone: View {
    @Bindable var model: AppModel
    @Bindable var cleanUp: CleanUpModel
    let outcome: CleanUpModel.RunOutcome

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 16) {
                    Image(systemName: symbol)
                        .font(.system(size: 44, weight: .light))
                        .foregroundStyle(tint)
                        .accessibilityHidden(true)
                    Text(title)
                        .font(.title2.weight(.semibold))
                        .monospacedDigit()
                    if outcome.freedBytes == nil, outcome.failure == nil {
                        Text("Disker couldn't read what Mole removed. Re-scan to see the disk as it is now.")
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    if let failure = outcome.failure {
                        Text(failure.message)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .textSelection(.enabled)
                    }

                    Form {
                        LabeledContent("Freed", value: outcome.freedBytes?.formattedBytes ?? "Unknown")
                        LabeledContent("Items removed", value: outcome.itemCount?.formatted() ?? "Unknown")
                        if outcome.tally.skippedCount > 0 {
                            LabeledContent("Skipped (protected)", value: outcome.tally.skippedCount.formatted())
                        }
                        if outcome.tally.failedCount > 0 {
                            LabeledContent("Couldn't remove", value: outcome.tally.failedCount.formatted())
                        }
                        LabeledContent(
                            "Time",
                            value: Duration.seconds(outcome.finished.timeIntervalSince(outcome.started))
                                .formatted(.time(pattern: .minuteSecond)))
                    }
                    .formStyle(.grouped)
                    .monospacedDigit()
                    .frame(maxWidth: 420)
                    .scrollDisabled(true)
                    .fixedSize(horizontal: false, vertical: true)

                    MoleLogDisclosure(log: outcome.log)
                        .frame(maxWidth: 560)
                }
                .padding(28)
                .frame(maxWidth: .infinity)
            }
            Divider()
            HStack {
                Text("The chart still shows the disk as it was before this run.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") { cleanUp.reset() }
                Button("Re-scan Disk") {
                    cleanUp.diskChangedSinceScan = false
                    cleanUp.reset()
                    model.select(.overview)
                    Task { await model.scan() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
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
        if outcome.failure != nil { return "exclamationmark.triangle" }
        if outcome.wasStopped { return "stop.circle" }
        return "checkmark.circle"
    }

    private var tint: Color {
        outcome.failure != nil ? .orange : outcome.wasStopped ? .secondary : .green
    }
}

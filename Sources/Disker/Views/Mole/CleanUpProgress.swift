import AppKit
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
                                Text(cleanUp.operation == .installer
                                    ? "Looking for installers where Mole looks. Nothing is changed during a preview."
                                    : "Asking Mole what it would do. Nothing is changed during a preview.")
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

/// The Running step: a real progress bar, what is being worked on, and Stop.
struct CleanUpRunning: View {
    @Bindable var cleanUp: CleanUpModel
    let progress: CleanUpModel.RunProgress

    private var operation: MoleOperation { progress.preview.operation }

    private var heading: String {
        switch operation {
        case .clean: return "Cleaning"
        case .purge: return "Deleting build folders"
        case .installer: return "Moving installers to the Trash"
        case .uninstall: return "Uninstalling"
        case .optimize: return "Optimizing"
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                CleanUpCard {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(heading)
                            .font(.headline)
                            .foregroundStyle(.secondary)
                        if progress.isWaitingForAdmin {
                            Label(
                                progress.isStopping
                                    ? "Finishing the administrator step in progress…"
                                    : "Waiting for the administrator password…",
                                systemImage: "lock.shield")
                                .font(.title2.weight(.semibold))
                        } else if operation == .optimize {
                            Text(progress.currentStep ?? "Starting…")
                                .font(.system(size: 30, weight: .bold))
                                .lineLimit(1)
                                .contentTransition(.opacity)
                        } else {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(progress.tally.removedBytes.formattedBytes)
                                    .font(.system(size: 40, weight: .bold))
                                    .contentTransition(.numericText())
                                Text("of about \((progress.expectedBytes ?? progress.preview.reclaimableBytes).formattedBytes)")
                                    .font(.title3)
                                    .foregroundStyle(.secondary)
                            }
                            .monospacedDigit()
                        }

                        if let fraction = progress.fraction, !progress.isWaitingForAdmin {
                            ProgressView(value: fraction)
                                .progressViewStyle(.linear)
                                .accessibilityLabel("Progress")
                                .accessibilityValue("\(Int(fraction * 100)) percent")
                        } else {
                            ProgressView()
                                .progressViewStyle(.linear)
                                .accessibilityLabel("Progress")
                        }

                        HStack(alignment: .firstTextBaseline) {
                            Text(countLine)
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

                if operation != .optimize, progress.currentStep != nil || progress.tally.lastPath != nil {
                    CleanUpCard {
                        VStack(alignment: .leading, spacing: 8) {
                            if let step = progress.currentStep {
                                LabeledContent("Working on", value: step)
                            }
                            if progress.currentStep != nil, progress.tally.lastPath != nil {
                                Divider()
                            }
                            if let path = progress.tally.lastPath {
                                LabeledContent(operation.movesToTrash ? "Last moved" : "Last removed") {
                                    Text(PathText.pretty(path))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                        }
                        .font(.callout)
                    }
                }

                if !operation.movesToTrash {
                    CleanUpCard {
                        MoleLogDisclosure(log: progress.log)
                    }
                }
            }
            .cleanUpColumn()
        }
        .safeAreaBar(edge: .bottom) {
            GlassActionBar {
                GlassStatusText(text: stopNote, symbol: "info.circle")
            } trailing: {
                Button(progress.isStopping ? "Stopping…" : "Stop") { cleanUp.stopRun() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                    .disabled(progress.isStopping)
            }
        }
    }

    private var countLine: String {
        switch operation {
        case .optimize:
            return progress.adminResults.isEmpty ? "Mole is working through its checks" : "Administrator steps finished"
        case .installer, .uninstall:
            let total = progress.expectedCount.map { " of \($0)" } ?? ""
            return "\(progress.tally.removedCount)\(total) moved"
                + (progress.tally.failedCount > 0 ? " · \(progress.tally.failedCount) not moved" : "")
        case .clean, .purge:
            return "\(progress.tally.removedCount) removed"
                + (progress.tally.skippedCount > 0 ? " · \(progress.tally.skippedCount) protected" : "")
        }
    }

    private var stopNote: String {
        switch operation {
        case .clean, .purge: return "Files Mole has already deleted stay deleted if you stop."
        case .installer, .uninstall: return "If you stop, what has moved stays in the Trash."
        case .optimize: return "Changes already made stay if you stop."
        }
    }
}

/// The Done step: what actually happened, from Mole's own record of the run or Disker's
/// record of what it moved.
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
                        if let subtitle {
                            Text(subtitle)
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
                        facts
                        Divider()
                        LabeledContent(
                            "Time",
                            value: Duration.seconds(outcome.finished.timeIntervalSince(outcome.started))
                                .formatted(.time(pattern: .minuteSecond)))
                    }
                    .monospacedDigit()
                }

                if !outcome.adminResults.isEmpty {
                    CleanUpCard {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("With administrator rights", systemImage: "lock.shield")
                                .font(.headline)
                            ForEach(outcome.adminResults) { result in
                                adminRow(result)
                            }
                        }
                    }
                }

                if !outcome.homebrew.isEmpty {
                    CleanUpCard {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Homebrew", systemImage: "mug")
                                .font(.headline)
                            ForEach(outcome.homebrew) { result in
                                LabeledContent(result.name) {
                                    Text(result.problem == nil ? "No longer listed" : "Still listed")
                                        .foregroundStyle(result.problem == nil ? .secondary : Color.orange)
                                }
                                .help(result.problem ?? "Homebrew won't install it again on upgrade.")
                            }
                            if outcome.homebrew.contains(where: { $0.problem != nil }) {
                                CleanUpNote(
                                    "Homebrew couldn't finish for an app marked Still listed. The app is in the Trash either way; Homebrew may install it again when it upgrades.",
                                    symbol: "exclamationmark.triangle", tint: .orange)
                            }
                        }
                    }
                }

                if let removal = outcome.removal, !removal.failed.isEmpty || !removal.notReached.isEmpty {
                    CleanUpCard {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Left where they were")
                                .font(.headline)
                            ForEach(removal.failed) { failure in
                                pathRow(failure.target.path, reason: failure.reason)
                            }
                            ForEach(removal.notReached) { target in
                                pathRow(target.path, reason: "Not reached before you stopped.")
                            }
                        }
                    }
                }

                CleanUpCard {
                    MoleLogDisclosure(log: outcome.log)
                }
            }
            .cleanUpColumn()
        }
        .safeAreaBar(edge: .bottom) {
            GlassActionBar {
                if outcome.operation != .optimize {
                    GlassStatusText(
                        text: "The chart still shows the disk as it was before this run.",
                        symbol: "chart.pie")
                }
            } trailing: {
                if outcome.removal?.moved.isEmpty == false {
                    Button("Open Trash") {
                        NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory() + "/.Trash"))
                    }
                    .buttonStyle(.glass)
                }
                if outcome.operation == .optimize {
                    Button("Done") { cleanUp.reset() }
                        .buttonStyle(.glassProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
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
    }

    @ViewBuilder
    private var facts: some View {
        if let removal = outcome.removal {
            LabeledContent("Moved to the Trash", value: removal.moved.count.formatted())
            Divider()
            LabeledContent("Size", value: removal.movedBytes.formattedBytes)
            if !removal.failed.isEmpty {
                Divider()
                LabeledContent("Couldn't move", value: removal.failed.count.formatted())
            }
            if !removal.notReached.isEmpty {
                Divider()
                LabeledContent("Not reached", value: removal.notReached.count.formatted())
            }
        } else if outcome.operation == .optimize {
            let lines = MoleOutputParser.optimizeSummary(in: outcome.log)
                .filter { !$0.lowercased().contains("complete") && !$0.lowercased().contains("review the warnings") }
            if lines.isEmpty {
                LabeledContent("Result", value: outcome.failure == nil ? "Finished" : "Stopped early")
            } else {
                ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                    if index > 0 { Divider() }
                    Text(line)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else {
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
        }
    }

    private func adminRow(_ result: CleanUpModel.AdminStepResult) -> some View {
        let (symbol, color, note): (String, Color, String?) = {
            switch result.status {
            case .done: return ("checkmark.circle.fill", .green, nil)
            case .failed: return ("xmark.circle.fill", .orange, "Didn't work")
            case .skipped(let reason): return ("minus.circle.fill", .secondary, reason)
            }
        }()
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(color)
                .accessibilityHidden(true)
            Text(result.title)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if let note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func pathRow(_ path: String, reason: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text((path as NSString).lastPathComponent)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(reason)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .help(PathText.pretty(path))
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String? {
        if let removal = outcome.removal {
            if removal.moved.isEmpty { return "Nothing was moved." }
            return "You can put \(removal.moved.count == 1 ? "it" : "them") back from the Trash until you empty it."
        }
        if outcome.operation == .optimize { return nil }
        if outcome.freedBytes == nil, outcome.failure == nil {
            return "Disker couldn't read what Mole removed. Re-scan to see the disk as it is now."
        }
        return nil
    }

    private var title: String {
        if let removal = outcome.removal {
            let moved = removal.movedBytes.formattedBytes
            if outcome.wasStopped { return "Stopped — \(moved) moved to the Trash" }
            if removal.moved.isEmpty { return "Nothing moved" }
            switch outcome.operation {
            case .uninstall:
                let apps = Set(removal.moved.compactMap(\.group)).count
                return apps == 1 ? "Uninstalled 1 app" : "Uninstalled \(apps) apps"
            default:
                return "Moved \(moved) to the Trash"
            }
        }
        if outcome.operation == .optimize {
            if outcome.wasStopped { return "Optimize stopped" }
            return outcome.failure == nil ? "Optimize finished" : "Mole stopped with an error"
        }
        if outcome.wasStopped {
            return outcome.freedBytes.map { "Stopped — \($0.formattedBytes) freed" } ?? "Stopped"
        }
        if outcome.failure != nil { return "Mole stopped with an error" }
        return outcome.freedBytes.map { "Freed \($0.formattedBytes)" } ?? "Finished"
    }

    private var hasProblems: Bool {
        if outcome.failure != nil { return true }
        if let removal = outcome.removal, !removal.failed.isEmpty { return true }
        if outcome.adminResults.contains(where: { $0.status == .failed }) { return true }
        return outcome.homebrew.contains { $0.problem != nil }
    }

    private var symbol: String {
        if outcome.wasStopped { return "stop.fill" }
        if hasProblems { return "exclamationmark.triangle.fill" }
        return "checkmark"
    }

    private var tint: Color {
        outcome.wasStopped ? .gray : hasProblems ? .orange : .green
    }
}

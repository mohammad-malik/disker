import AppKit
import DiskerCore
import Observation
import os
import RemoveMacAIKit
import SwiftUI

/// Single source of truth for the window.
@MainActor
@Observable
final class AppModel {
    enum ScanState {
        case idle
        case scanning(ScanProgress?)
        case loaded(ScanResult)
        case failed(String)
    }

    /// Immutable partial snapshot streamed at ~5–10 Hz while a scan is running.
    ///
    /// Ordering is fixed when the scan root is read so wedges and sidebar rows fill in
    /// smoothly without jumping. Destructive actions stay disabled while `isProvisional` is true.
    struct ProvisionalSnapshot {
        let root: FileNode
        let filesScanned: Int
        let bytesScanned: UInt64
        let currentPath: String
        let topLevelEntries: [TopLevelProgress]
    }

    private static let perfLog = Logger(subsystem: "dev.disker.Disker", category: "Performance")
    private static let signposter = OSSignposter(logger: perfLog)
    private static let processLaunchWallTime: TimeInterval = AppModel.readProcessStartTime()
    private var loggedFirstFrame = false
    private var loggedFirstProvisional = false

    enum Section: Hashable, Identifiable {
        case overview
        case recommendations
        /// Mole's cleanup tools, as a native page. Called "Clean Up" rather than "Mole":
        /// people know what they want done, not the name of the tool doing it.
        case cleanUp
        /// A top-level folder from the scan, opened as its own view.
        case location(String)

        var id: String {
            switch self {
            case .overview: return "overview"
            case .recommendations: return "recommendations"
            case .cleanUp: return "cleanUp"
            case .location(let name): return "location:\(name)"
            }
        }

        var title: String {
            switch self {
            case .overview: return "Storage Overview"
            case .recommendations: return "Recommendations"
            case .cleanUp: return "Clean Up"
            case .location(let name): return name
            }
        }

        var symbolName: String {
            switch self {
            case .overview: return "chart.pie"
            case .recommendations: return "sparkles"
            case .cleanUp: return "wand.and.sparkles"
            case .location: return "folder"
            }
        }

        static var overviewSection: [Section] { [.overview, .recommendations] }
    }

    var section: Section = .overview

    /// Moves to a section the way the sidebar does.
    ///
    /// Choosing Storage Overview always returns the chart to the top of the disk. The chart is
    /// shared with the Locations rows, so without this a drill made under "Users" would still
    /// be showing when the user asked for the whole disk.
    func select(_ newSection: Section) {
        if case .location = newSection, isScanning { return }
        section = newSection
        switch newSection {
        case .overview:
            if drillPath.count > 1 { drillUp(to: 0) }
        case .location(let name):
            openLocation(named: name)
        case .cleanUp:
            cleanUp.reloadConfigFiles()
        case .recommendations:
            break
        }
    }

    /// The scan root's name for people: "Macintosh HD" rather than the data volume's
    /// "Data", which is an implementation detail of how macOS splits the boot disk.
    var volumeDisplayName: String {
        if let name = selectedVolume?.name, !name.isEmpty { return name }
        return volume?.name ?? "Disk"
    }

    /// A node's name as the window should show it: the volume's friendly name for the scan
    /// root (loaded or provisional), the folder's own name for everything else.
    func displayName(of node: FileNode?) -> String? {
        guard let node else { return nil }
        if let root = drillPath.first, node === root { return volumeDisplayName }
        if let provisional = provisionalSnapshot?.root, node === provisional {
            return volumeDisplayName
        }
        return node.name
    }

    /// Formats a live scan path for status display, replacing `/System/Volumes/Data` with
    /// the volume's friendly name or user-facing path.
    func displayScanPath(_ rawPath: String) -> String {
        if rawPath == scanRoot { return volumeDisplayName }
        if scanRoot == "/System/Volumes/Data" {
            let stripped = ScanOptions.stripDataVolumePrefix(rawPath)
            return stripped == "/" ? volumeDisplayName : stripped
        }
        return rawPath
    }
    /// The inspector is collapsible; the chart is the point of the window and deserves the
    /// space on a laptop display.
    ///
    /// This is the user's *preference*, not whether the panel is on screen — sections with
    /// nothing to inspect suppress it without disturbing the preference. Read
    /// `sectionSupportsInspector` alongside it rather than clearing this.
    var showsInspector = true

    /// Whether the current section has anything for the inspector to describe.
    ///
    /// Lives here because the detail view, the toolbar, and the View menu all need the same
    /// answer. It was duplicated across two of them, and the third never got the check at
    /// all — which is how the menu ended up offering "Hide Details" in sections that have
    /// no details to hide.
    var sectionSupportsInspector: Bool {
        switch section {
        case .overview, .location: return true
        case .recommendations, .cleanUp: return false
        }
    }

    /// The Clean Up page: Mole's previews, runs and lists. Shared with the sidebar badge and
    /// the overview strip, so all three describe the same preview.
    let cleanUp = CleanUpModel()

    init() {
        // Mole coordination. Protecting a path in Clean Up changes what Disker may suggest,
        // and a Clean that empties the Trash leaves nothing for ⌘Z to restore.
        cleanUp.onSettingsChanged = { [weak self] in self?.reanalyzeAfterMoleSettingsChange() }
        cleanUp.onTrashMayHaveBeenEmptied = { [weak self] in self?.undoManager.removeAllActions() }
    }
    var scanState: ScanState = .idle {
        // Recommendations from the previous scan describe a disk that is being re-read, so
        // the panel says "Analyzing…" until the new ones arrive rather than showing either
        // the old list or "nothing to clean".
        didSet { if case .scanning = scanState { recommendationsPending = true } }
    }
    var volume: VolumeInfo?
    /// Apple Intelligence models on disk, from RemoveMacAI. Nil until asked, and when Apple's
    /// asset service does not answer — in which case nothing advertises a figure.
    var appleIntelligenceBytes: UInt64?
    /// A newer Disker on GitHub, when the launch check found one.
    var availableUpdate: AvailableRelease?

    /// The Settings switch for the update check. On unless turned off.
    static let checksForUpdatesKey = "CheckForUpdates"

    /// Nodes from the scan root down to whatever the chart is currently centred on.
    /// Doubles as the breadcrumb and as the source of full paths, which is why nodes
    /// themselves carry no parent pointer.
    var drillPath: [FileNode] = []

    var hoveredSegment: SunburstSegment?
    var selectedSegment: SunburstSegment?

    /// Selects a wedge in response to a click, revealing the inspector if it is hidden.
    ///
    /// Selecting something is a request to see what it is, and the inspector is the only
    /// place that answer appears — leaving it collapsed makes the click look like it did
    /// nothing. Deliberately a method rather than a `didSet` on `selectedSegment`: that
    /// property is also cleared programmatically on rescan and on drilling, and none of
    /// those should reopen a panel the user closed.
    func selectFromClick(_ segment: SunburstSegment?) {
        guard !isScanning else {
            selectedSegment = nil
            return
        }
        selectedSegment = segment
        guard segment != nil, !showsInspector else { return }
        showsInspector = true
    }

    /// The folder the chart is centred on, expressed as a selectable segment.
    ///
    /// The hub is the only way to act on that folder: it has no wedge of its own, so before
    /// this there was no way to select it, and the inspector's Reveal and Move to Trash
    /// buttons only ever appeared for something *inside* it.
    ///
    /// `ring: -1` and `id: -1` keep it outside the drawn geometry. The chart highlights by
    /// segment id and hit-tests by ring, and both start at 0, so a negative pair cannot be
    /// mistaken for a wedge and light one up.
    var currentRootSegment: SunburstSegment? {
        guard !isScanning, let root = currentRoot else { return nil }
        return SunburstSegment(
            id: -1, node: root, ring: -1, startAngle: 0, endAngle: 2 * .pi,
            category: StorageCategory.classify(components: rootComponents),
            components: rootComponents)
    }

    /// Selects the folder the chart is centred on, as the hub's click does.
    func selectCurrentRoot() {
        guard !isScanning, let segment = currentRootSegment else { return }
        selectFromClick(segment)
    }

    var recommendations: [Recommendation] = [] {
        didSet {
            recommendationGroups = RecommendationGroup.group(recommendations)
            recommendationsPending = false
            reclaimableSafely = recommendations.reduce(UInt64(0)) { total, item in
                item.tier == .safe ? total &+ item.size : total
            }
        }
    }
    /// True from the start of a scan until its recommendations have been worked out.
    private(set) var recommendationsPending = false
    /// Grouped once on assignment, so the view never re-derives it while scrolling.
    private(set) var recommendationGroups: [RecommendationGroup] = []
    /// Cached sum of `.safe` recommendations, avoiding per-body filtering in SidebarView.
    private(set) var reclaimableSafely: UInt64 = 0

    /// Stored scanning flag so toolbar/chrome views only invalidate on start/finish rather
    /// than on every progress tick.
    private(set) var isScanning = false
    /// Live provisional snapshot streamed during a scan; `nil` once loaded or idle.
    private(set) var provisionalSnapshot: ProvisionalSnapshot?
    /// True while the UI is displaying provisional (in-progress) scan results.
    var isProvisional: Bool { isScanning && provisionalSnapshot != nil }
    /// Destructive actions (Trash / Empty Trash) are disabled on provisional or unloaded data.
    var canPerformDestructiveActions: Bool {
        // Not while Mole runs a real Clean either: it may empty the Trash Disker moves into.
        if case .loaded = scanState { return !isScanning && !cleanUp.isRunning }
        return false
    }
    /// Subtitle text isolated from `ContentView.body` so progress ticks do not rebuild SplitShell.
    private(set) var windowSubtitle: String = ""
    /// Cached top-level directories from the active (or provisional) scan for sidebar display.
    private(set) var topLevelLocations: [FileNode] = []
    /// True when the most recent scan ended in cancellation with no prior tree to restore,
    /// so `.idle` renders a "Scan stopped" state with a Scan action.
    private(set) var lastScanWasCancelled = false

    /// Cooperative cancellation flag and active scan task.
    private(set) var scanCancellationRequested = false
    private var activeScanTask: Task<ScanResult, Error>?
    /// Retained across a re-scan so cancelling restores the previous finished tree and its
    /// recommendations coherently.
    private var previousLoadedResult: ScanResult?
    private var previousRecommendations: [Recommendation] = []
    private var previousHasRecommendations = false
    /// Highest `ScanProgress.sequence` applied in the current scan so out-of-order main-actor
    /// hops never rewind the provisional chart.
    private var lastProvisionalSequence: UInt64 = 0

    /// Optional override for skipping TCC-protected folders when Full Disk Access is absent.
    /// `nil` automatically skips TCC locations whenever `hasFullDiskAccess` is `false`.
    var skipTCCProtectedLocationsOverride: Bool?

    /// Cancels any active scan cooperatively; no new directories are opened and scan state
    /// returns cleanly to the previous loaded result (or `.idle` on a first-launch scan).
    func cancelScan() {
        guard isScanning else { return }
        scanCancellationRequested = true
        activeScanTask?.cancel()
    }

    /// Records process-spawn → first frame timing once when the main window first appears.
    func markFirstFrameIfNeeded() {
        guard !loggedFirstFrame else { return }
        loggedFirstFrame = true
        let ms = Self.millisecondsSinceProcessLaunch()
        Self.perfLog.info("Timing launch_to_first_frame_ms=\(ms)")
    }

    private static func readProcessStartTime() -> TimeInterval {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        if sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0 {
            let tv = info.kp_proc.p_starttime
            return TimeInterval(tv.tv_sec) + TimeInterval(tv.tv_usec) / 1_000_000.0
        }
        return Date().timeIntervalSince1970
    }

    private static func millisecondsSinceProcessLaunch() -> Int {
        max(0, Int((Date().timeIntervalSince1970 - processLaunchWallTime) * 1000))
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int(elapsed.components.seconds) * 1000
            + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
    }
    /// Whether the grant is currently held. Starts optimistic so a launch showing a cached
    /// scan does not flash a warning before the real check has run.
    ///
    /// This has to be refreshed wherever a scan is *displayed*, not only where one is taken.
    /// Only `scan()` used to set it, so a cached scan was described using a grant state from
    /// whenever that scan happened to be taken — which could be days earlier, and was simply
    /// the `true` default on a fresh launch.
    var hasFullDiskAccess = true
    /// Granted, denied, or not determinable — the last is not treated as granted.
    private(set) var fullDiskAccess: FullDiskAccess.Status = .unknown

    enum AccessSheetMode {
        /// Before the first scan, so protected folders are not walked into blind.
        case onboarding
        /// After a scan that could not read some folders.
        case afterScan
    }
    var accessSheetMode: AccessSheetMode = .afterScan
    var showingAccessSheet = false {
        didSet {
            // Once someone has chosen to scan without access, the after-scan explanation is
            // not shown again on every scan. The inspector and Settings still say so.
            if showingAccessSheet, accessSheetMode == .afterScan,
                UserDefaults.standard.bool(forKey: Self.scansWithoutAccessKey)
            {
                showingAccessSheet = false
            }
        }
    }
    /// Remembers "Scan Without Access" across launches.
    static let scansWithoutAccessKey = "ScansWithoutFullDiskAccess"
    private var onboardingContinuation: CheckedContinuation<Void, Never>?

    /// Re-reads the grant. Called on launch and whenever the app comes back to the front,
    /// which is where people land after flipping the switch in System Settings.
    func refreshFullDiskAccess() {
        fullDiskAccess = FullDiskAccess.status
        hasFullDiskAccess = fullDiskAccess == .granted
        // Granted while the onboarding sheet waited: carry straight on to the scan.
        if fullDiskAccess == .granted, onboardingContinuation != nil {
            finishOnboarding(scanWithoutAccess: false)
        }
    }

    /// Holds the first scan until Full Disk Access is settled.
    ///
    /// Without the grant, walking into Desktop, Documents and Downloads raises a system
    /// prompt per folder, and the scan waits on each one. Asking first, with an explanation,
    /// is the difference between one decision and five surprise dialogs.
    func prepareForFirstScan() async {
        refreshFullDiskAccess()
        guard fullDiskAccess != .granted,
            !UserDefaults.standard.bool(forKey: Self.scansWithoutAccessKey)
        else { return }
        accessSheetMode = .onboarding
        showingAccessSheet = true
        await withCheckedContinuation { continuation in
            onboardingContinuation = continuation
        }
    }

    func finishOnboarding(scanWithoutAccess: Bool) {
        if scanWithoutAccess {
            UserDefaults.standard.set(true, forKey: Self.scansWithoutAccessKey)
        }
        // The mode is left alone here: the sheet is still animating away, and switching it
        // now flashed the after-scan wording ("0 folders were skipped") on the way out. It is
        // set where the after-scan sheet is raised instead.
        showingAccessSheet = false
        let continuation = onboardingContinuation
        onboardingContinuation = nil
        continuation?.resume()
    }

    /// Surfaced inline rather than as a modal alert — a failed delete is information,
    /// not a decision the user has to stop and make.
    var lastError: String?

    /// Drives Cmd+Z. Held here rather than on a view so undo survives selection changes.
    let undoManager = UndoManager()

    private let scanner = VolumeScanner()

    /// Volumes offered in the disk picker.
    var availableVolumes: [Volume] = []
    /// The volume currently being analysed.
    var selectedVolume: Volume?

    /// The data volume, not `/`. The sealed system volume is ~12 GB of immutable OS that a
    /// user can neither browse nor reclaim, so rooting the chart there would show them
    /// almost nothing they care about.
    var scanRoot: String { selectedVolume?.path ?? "/System/Volumes/Data" }

    /// Pending deletion awaiting confirmation, shown in a dialog before anything moves.
    var pendingDeletion: (path: String, name: String, size: UInt64, components: [String])?
    private var reconcileTask: Task<Void, Never>?
    private var pendingReconcileParents: [[String]] = []
    /// Bumped whenever the window starts describing something else, so a background pass
    /// still in flight for the old thing knows to throw its result away.
    private var treeGeneration = 0
    /// Bumped on every local tree mutation (delete, undo, scan, volume switch) so an
    /// in-flight reconcile pass drops its stale commit and lets the queued pass reconcile
    /// against the latest tree.
    private var treeRevision = 0

    func refreshVolumes() {
        // Single mount discovery per launch / refresh (S11).
        let volumes = VolumeCatalog.mountedVolumes()
        availableVolumes = volumes
        if selectedVolume == nil || !volumes.contains(where: { $0.id == selectedVolume?.id }) {
            selectedVolume = VolumeCatalog.defaultVolume(in: volumes)
        }
        refreshVolume()
    }

    /// Switches volumes and runs a fresh scan with progressive streamed results.
    func select(_ volume: Volume) async {
        guard volume.id != selectedVolume?.id else { return }
        cancelScan()
        cancelReconcile()
        treeGeneration += 1
        treeRevision += 1
        previousLoadedResult = nil
        previousRecommendations = []
        previousHasRecommendations = false
        lastScanWasCancelled = false
        selectedVolume = volume
        drillPath = []
        provisionalSnapshot = nil
        segments = []
        segmentsVersion += 1
        segmentHitIndex = SunburstHitIndex(segments: [])
        legendTotals = []
        topLevelLocations = []
        selectedSegment = nil
        hoveredSegment = nil
        pendingDeletion = nil
        pendingTrashEmpty = nil
        pendingClusterTrash = nil
        recommendations = []
        refreshVolume()
        await scan()
    }

    var currentRoot: FileNode? { drillPath.last }

    /// The root currently shown in the chart: the streaming provisional root while scanning,
    /// or the drilled folder when loaded.
    var displayedRoot: FileNode? {
        if isScanning { return provisionalSnapshot?.root }
        return currentRoot
    }

    var breadcrumb: [FileNode] { drillPath }

    var segments: [SunburstSegment] = []
    /// Monotonically incremented whenever `segments` changes, so `SunburstBaseCanvas` skips
    /// redrawing on pointer hover / selection changes.
    private(set) var segmentsVersion = 0
    /// Ring-bucketed O(log k) hit-test index built alongside `segments`.
    private(set) var segmentHitIndex = SunburstHitIndex(segments: [])

    func refreshVolume() {
        volume = VolumeInfo.current(for: scanRoot)
    }

    func makeScanOptions() -> ScanOptions {
        let skipTCC = skipTCCProtectedLocationsOverride ?? !hasFullDiskAccess
        return ScanOptions(skipTCCProtectedLocations: skipTCC)
    }

    func scan() async {
        // Cancel any in-flight scan or background reconcile before starting a new scan.
        if isScanning {
            activeScanTask?.cancel()
            activeScanTask = nil
        }
        cancelReconcile()

        if case .loaded(let existing) = scanState {
            previousLoadedResult = existing
            previousRecommendations = recommendations
            previousHasRecommendations = !recommendationsPending
        }

        treeGeneration += 1
        treeRevision += 1
        let generation = treeGeneration
        let targetRoot = scanRoot

        fullDiskAccess = FullDiskAccess.status
        hasFullDiskAccess = fullDiskAccess == .granted
        let scanOptions = makeScanOptions()
        let activeScanner = VolumeScanner(options: scanOptions)

        scanCancellationRequested = false
        lastScanWasCancelled = false
        lastProvisionalSequence = 0
        isScanning = true
        provisionalSnapshot = nil
        drillPath = []
        selectedSegment = nil
        hoveredSegment = nil
        pendingDeletion = nil
        pendingTrashEmpty = nil
        pendingClusterTrash = nil
        topLevelLocations = []
        segments = []
        segmentsVersion += 1
        segmentHitIndex = SunburstHitIndex(segments: [])
        legendTotals = []
        // Hide stale recommendations from the previous scan while the new scan and its
        // analysis are in flight. `recommendations.didSet` clears `recommendationsPending`,
        // so set `recommendationsPending = true` right afterwards.
        recommendations = []
        recommendationsPending = true
        scanState = .scanning(nil)
        updateWindowSubtitle()
        refreshVolume()

        let scanStarted = ContinuousClock.now
        let onProgress: @Sendable (ScanProgress) -> Void = { [weak self] progress in
            Task { @MainActor in
                guard let self else { return }
                guard generation == self.treeGeneration,
                    !self.scanCancellationRequested,
                    case .scanning = self.scanState
                else { return }
                self.applyProvisionalProgress(progress)
            }
        }
        let scanTask = Task<ScanResult, Error> {
            try await activeScanner.scan(path: targetRoot, onProgress: onProgress)
        }
        activeScanTask = scanTask

        do {
            let result = try await scanTask.value
            guard generation == treeGeneration, !scanCancellationRequested else {
                finishCancelledScan(generation: generation)
                return
            }

            let scanMs = Self.elapsedMilliseconds(since: scanStarted)
            Self.perfLog.info(
                "Timing scan_complete_ms=\(scanMs) files=\(result.root.fileCount) bytes=\(result.root.size) inaccessible=\(result.inaccessibleCount)"
            )

            activeScanTask = nil
            previousLoadedResult = result
            previousRecommendations = []
            previousHasRecommendations = false
            provisionalSnapshot = nil
            isScanning = false
            selectedSegment = nil
            hoveredSegment = nil
            scanState = .loaded(result)
            drillPath = [result.root]
            topLevelLocations = result.root.children.filter(\.isDirectory)
            rebuildSegments()
            updateWindowSubtitle()

            let analyzeStarted = ContinuousClock.now
            guard let analyzed = await analyzeLoadedTree(generation: generation) else { return }

            let analyzeMs = Self.elapsedMilliseconds(since: analyzeStarted)
            Self.perfLog.info(
                "Timing scan_done_to_recommendations_ready_ms=\(analyzeMs) count=\(analyzed.count)"
            )
            recommendations = analyzed
            previousRecommendations = analyzed
            previousHasRecommendations = true

            // Only raise the access prompt when it would change the numbers, and never again
            // once the user chose to scan without access: protected folders are skipped on
            // purpose then, so their being unreadable is expected rather than news.
            fullDiskAccess = FullDiskAccess.status
            hasFullDiskAccess = fullDiskAccess == .granted
            if !hasFullDiskAccess, result.inaccessibleCount > 0,
                !UserDefaults.standard.bool(forKey: Self.scansWithoutAccessKey)
            {
                accessSheetMode = .afterScan
                showingAccessSheet = true
            }
        } catch is CancellationError {
            finishCancelledScan(generation: generation)
        } catch {
            guard generation == treeGeneration else { return }
            activeScanTask = nil
            provisionalSnapshot = nil
            isScanning = false
            scanCancellationRequested = false
            drillPath = []
            selectedSegment = nil
            hoveredSegment = nil
            topLevelLocations = []
            segments = []
            segmentsVersion += 1
            segmentHitIndex = SunburstHitIndex(segments: [])
            legendTotals = []
            recommendations = []
            recommendationsPending = false
            scanState = .failed(error.localizedDescription)
            updateWindowSubtitle()
        }
    }

    private func finishCancelledScan(generation: Int) {
        guard generation == treeGeneration else { return }
        activeScanTask = nil
        provisionalSnapshot = nil
        isScanning = false
        scanCancellationRequested = false
        selectedSegment = nil
        hoveredSegment = nil
        if let previous = previousLoadedResult, previous.rootPath == scanRoot {
            lastScanWasCancelled = false
            scanState = .loaded(previous)
            drillPath = [previous.root]
            topLevelLocations = previous.root.children.filter(\.isDirectory)
            rebuildSegments()
            if previousHasRecommendations {
                recommendations = previousRecommendations
            } else {
                recommendations = []
                recommendationsPending = true
                Task { [weak self] in
                    guard let self,
                        let analyzed = await self.analyzeLoadedTree(generation: generation)
                    else { return }
                    self.recommendations = analyzed
                    self.previousRecommendations = analyzed
                    self.previousHasRecommendations = true
                }
            }
        } else {
            lastScanWasCancelled = true
            scanState = .idle
            drillPath = []
            topLevelLocations = []
            segments = []
            segmentsVersion += 1
            segmentHitIndex = SunburstHitIndex(segments: [])
            legendTotals = []
            recommendations = []
            recommendationsPending = false
        }
        updateWindowSubtitle()
    }

    private func applyProvisionalProgress(_ progress: ScanProgress) {
        if progress.sequence > 0 {
            guard progress.sequence > lastProvisionalSequence else { return }
            lastProvisionalSequence = progress.sequence
        }

        scanState = .scanning(progress)

        let rootName = (scanRoot as NSString).lastPathComponent
        let displayRootName = rootName.isEmpty ? scanRoot : rootName

        // Keep top-level entries in their deterministic `order` so chart wedges and sidebar
        // rows never swap positions mid-scan.
        let ordered = progress.topLevelEntries.sorted { $0.order < $1.order }
        let children: [FileNode] = ordered.compactMap { entry in
            guard entry.bytes > 0 else { return nil }
            return FileNode(
                name: entry.name,
                size: entry.bytes,
                kind: entry.isDirectory ? .directory : .file,
                fileCount: entry.files
            )
        }

        let provisionalRoot = FileNode(
            name: displayRootName,
            size: progress.bytesScanned,
            kind: .directory,
            children: children,
            fileCount: progress.filesScanned
        )

        provisionalSnapshot = ProvisionalSnapshot(
            root: provisionalRoot,
            filesScanned: progress.filesScanned,
            bytesScanned: progress.bytesScanned,
            currentPath: progress.currentPath,
            topLevelEntries: ordered
        )
        topLevelLocations = children.filter(\.isDirectory)
        segments = SunburstLayout.build(root: provisionalRoot, rootComponents: [])
        segmentsVersion += 1
        segmentHitIndex = SunburstHitIndex(segments: segments)
        legendTotals = StorageCategory.totals(for: provisionalRoot, rootComponents: [])
        updateWindowSubtitle()

        if !loggedFirstProvisional && !children.isEmpty {
            loggedFirstProvisional = true
            let ms = Self.millisecondsSinceProcessLaunch()
            Self.perfLog.info("Timing launch_to_first_provisional_ms=\(ms)")
        }
    }

    private func updateWindowSubtitle() {
        switch scanState {
        case .loaded(let result):
            if isReconciling {
                windowSubtitle = "\(result.root.size.formattedBytes) · updating…"
            } else {
                windowSubtitle = "\(result.root.size.formattedBytes) analyzed"
            }
        case .scanning(let progress):
            if let progress, progress.bytesScanned > 0 {
                windowSubtitle = "Scanning · \(progress.bytesScanned.formattedBytes) found"
            } else if let progress {
                windowSubtitle = "Scanning · \(progress.filesScanned.formatted()) files"
            } else {
                windowSubtitle = "Scanning…"
            }
        case .failed:
            windowSubtitle = "Scan failed"
        case .idle:
            windowSubtitle = ""
        }
    }

    /// Recommendations for the loaded tree as it is when the analysis ends. A deletion, undo
    /// or background re-measure while it ran changed that tree, so it goes again rather than
    /// bring back suggestions for things already gone. Nil once a newer scan has taken over.
    private func analyzeLoadedTree(generation: Int) async -> [Recommendation]? {
        while generation == treeGeneration, !isScanning, case .loaded(let result) = scanState {
            let revision = treeRevision
            let analyzed = await Self.analyzeOffMain(result)
            if generation == treeGeneration, revision == treeRevision { return analyzed }
        }
        return nil
    }

    private nonisolated static func analyzeOffMain(_ result: ScanResult) async
        -> [Recommendation]
    {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: RecommendationEngine.analyze(result: result))
            }
        }
    }

    /// Carries out a suggestion, or asks first when it cannot be taken back.
    ///
    /// The two actions are not interchangeable. A move to the Trash is reversible, so it
    /// happens on the click and offers ⌘Z; emptying the Trash is permanent, so it stops for
    /// a confirmation the way a deletion from the chart does.
    func act(on recommendation: Recommendation) {
        guard canPerformDestructiveActions, !recommendationsPending,
            validateInCurrentLoadedTree(path: recommendation.path) != nil
        else { return }
        switch recommendation.action {
        case .moveToTrash:
            trash(recommendation)
        case .emptyTrash:
            pendingTrashEmpty = recommendation
        }
    }

    /// The "Empty the Trash" suggestion waiting on its confirmation.
    var pendingTrashEmpty: Recommendation?

    /// A collapsed family waiting on its confirmation.
    var pendingClusterTrash: RecommendationCluster?

    /// Asks before moving a whole family to the Trash.
    ///
    /// Single rows act on the click, because one folder is easy to put back and ⌘Z is right
    /// there. A group is a dozen folders and several gigabytes in one gesture, which is worth
    /// a sentence naming what is about to happen even though it is just as reversible.
    func requestTrashing(of cluster: RecommendationCluster) {
        guard canPerformDestructiveActions, !recommendationsPending,
            cluster.items.contains(where: { validateInCurrentLoadedTree(path: $0.path) != nil })
        else { return }
        pendingClusterTrash = cluster
    }

    /// Moves every member of a family to the Trash, as one undoable step.
    ///
    /// One `moveToTrash` call and one undo registration, not one per member: fifteen entries
    /// on the undo stack would mean fifteen ⌘Z presses to reverse what took a single click,
    /// and a half-undone group is a state nobody asked for.
    func confirmClusterTrash() {
        guard canPerformDestructiveActions, !recommendationsPending,
            let cluster = pendingClusterTrash
        else { return }
        pendingClusterTrash = nil

        let validItems = cluster.items.filter { validateInCurrentLoadedTree(path: $0.path) != nil }
        guard !validItems.isEmpty else { return }

        let (trashed, failures) = TrashService.moveToTrash(paths: validItems.map(\.path))
        if let first = failures.first {
            lastError =
                trashed.isEmpty
                ? first.localizedDescription
                : "Moved \(trashed.count) of \(validItems.count). "
                    + first.localizedDescription
        }
        guard !trashed.isEmpty else { return }

        // Only the members that actually moved. A locked folder stays on disk, so it keeps its
        // row and its place in the chart.
        let moved = Set(trashed.map(\.originalPath))
        let removed = validItems.filter { moved.contains($0.path) }
        recommendations.removeAll { item in removed.contains { $0.id == item.id } }

        // Same as a single deletion: edit what we already know now, then re-scan only the
        // affected parent subtrees (and the Trash folder receiving the moved items) behind it.
        var detached: [(node: FileNode, components: [String])] = []
        var affectedParents: [[String]] = []
        for item in removed {
            guard let components = treeComponents(forAbsolute: item.path),
                let node = removeFromTree(at: components)
            else { continue }
            detached.append((node, components))
            affectedParents.append(Array(components.dropLast()))
        }
        affectedParents.append(contentsOf: trashDestinationComponents(for: trashed))
        reconcile(parentSubtrees: affectedParents)

        undoManager.registerUndo(withTarget: self) { model in
            let restoreFailures = TrashService.restore(trashed)
            if let failure = restoreFailures.first {
                model.lastError = failure.localizedDescription
            }
            model.recommendations.append(contentsOf: removed)
            model.recommendations.sort {
                $0.tier == $1.tier ? $0.size > $1.size : $0.tier < $1.tier
            }
            // Deepest first, so a parent that was itself detached is back before its child
            // needs somewhere to land.
            for entry in detached.sorted(by: { $0.components.count > $1.components.count }) {
                model.insertIntoTree(entry.node, at: entry.components)
            }
            model.reconcile(parentSubtrees: affectedParents)
        }
        undoManager.setActionName(
            removed.count == 1
                ? "Move \(removed[0].title) to Trash"
                : "Move \(removed.count) items to Trash")
    }

    /// Deletes the contents of the Trash for good.
    ///
    /// No undo is registered, and deliberately so: there is nothing left to restore from, and
    /// an Undo item that silently does nothing is worse than none. The stack is cleared
    /// whenever anything was actually deleted — partly because an older entry would sit under
    /// a menu item the user has every reason to read as "put back what I just emptied", and
    /// partly because those entries restore *from* the Trash, so this is the one operation
    /// that can invalidate every one of them at once.
    func confirmEmptyTrash() {
        guard canPerformDestructiveActions, !recommendationsPending,
            let recommendation = pendingTrashEmpty
        else { return }
        pendingTrashEmpty = nil
        guard let (_, trashComponents) = validateInCurrentLoadedTree(path: recommendation.path)
        else { return }

        let (freed, failures) = TrashService.emptyTrash(at: recommendation.path)
        if freed > 0 {
            undoManager.removeAllActions()
        }

        let trashParent = Array(trashComponents.dropLast())

        // A partial empty leaves files on disk, so neither the row nor the tree may be
        // dropped. The row is the only way to retry what is left, and removing the node would
        // report space as reclaimed that is still occupied — the one direction a disk analyzer
        // must never be wrong in. The figures stay as they were until the background re-walk
        // lands, which understates what was freed rather than overstating it.
        if let first = failures.first {
            lastError =
                freed == 0
                ? first.localizedDescription
                : "Emptied \(freed.formattedBytes). "
                    + "\(failures.count == 1 ? "1 item" : "\(failures.count) items") could not "
                    + "be removed, so the Trash is still listed. \(first.localizedDescription)"
            if freed > 0 { reconcile(parentComponents: trashParent) }
            return
        }

        recommendations.removeAll { $0.id == recommendation.id }

        // The folder still exists, now empty. Dropping the node is the honest edit for the
        // *sizes*, which is what the chart shows, and the targeted subtree rescan puts the
        // empty folder back a moment later.
        removeFromTree(at: trashComponents)
        reconcile(parentComponents: trashParent)
    }

    /// Moves a suggestion's target to the Trash and registers the inverse with the
    /// UndoManager, so Cmd+Z puts it straight back.
    private func trash(_ recommendation: Recommendation) {
        guard let (_, components) = validateInCurrentLoadedTree(path: recommendation.path) else {
            return
        }
        let (trashed, failures) = TrashService.moveToTrash(paths: [recommendation.path])

        if let first = failures.first {
            lastError = first.localizedDescription
            return
        }
        guard !trashed.isEmpty else { return }

        recommendations.removeAll { $0.id == recommendation.id }

        // Same treatment as a deletion from the chart: update what we already know now, and
        // re-scan only the affected parent subtree (plus the Trash directory) behind it.
        let parentComponents = Array(components.dropLast())
        let reconcileTargets = [parentComponents] + trashDestinationComponents(for: trashed)
        let removed = removeFromTree(at: components)
        reconcile(parentSubtrees: reconcileTargets)

        undoManager.registerUndo(withTarget: self) { model in
            let restoreFailures = TrashService.restore(trashed)
            if let failure = restoreFailures.first {
                model.lastError = failure.localizedDescription
            } else {
                model.recommendations.append(recommendation)
                model.recommendations.sort {
                    $0.tier == $1.tier ? $0.size > $1.size : $0.tier < $1.tier
                }
                if let removed {
                    model.insertIntoTree(removed, at: components)
                }
                model.reconcile(parentSubtrees: reconcileTargets)
            }
        }
        undoManager.setActionName("Move \(recommendation.title) to Trash")
    }

    /// "Continue Anyway" on the after-scan sheet: remembered like "Scan Without Access", so
    /// the sheet does not come back on every scan.
    func continueWithoutAccess() {
        UserDefaults.standard.set(true, forKey: Self.scansWithoutAccessKey)
        showingAccessSheet = false
    }

    /// Re-runs the suggestions on the tree already loaded, after the Mole whitelist changed.
    /// Mole coordination only: the analysis itself is the recommendation pipeline's.
    private func reanalyzeAfterMoleSettingsChange() {
        guard case .loaded = scanState, !isScanning else { return }
        let generation = treeGeneration
        Task {
            guard let analyzed = await analyzeLoadedTree(generation: generation) else { return }
            recommendations = analyzed
            previousRecommendations = analyzed
            previousHasRecommendations = true
        }
    }

    func openFullDiskAccessSettings() {
        NSWorkspace.shared.open(FullDiskAccess.settingsURL)
    }

    /// Path components from the scan root down to whatever the chart is currently centred on.
    ///
    /// The first entry of `drillPath` is the scan root itself, whose name ("Data") is not a
    /// component of any path below it.
    var rootComponents: [String] { drillPath.dropFirst().map(\.name) }

    /// Legend entries for whatever the chart is currently showing.
    ///
    /// Derived here, beside the segments, rather than in the legend's own `body`. The view
    /// re-evaluates on every hover, and this walks part of the tree.
    private(set) var legendTotals: [CategoryTotal] = []

    func rebuildSegments() {
        guard let root = currentRoot else {
            segments = []
            segmentsVersion += 1
            segmentHitIndex = SunburstHitIndex(segments: [])
            legendTotals = []
            return
        }
        let built = SunburstLayout.build(root: root, rootComponents: rootComponents)
        segments = built
        segmentsVersion += 1
        segmentHitIndex = SunburstHitIndex(segments: built)
        legendTotals = StorageCategory.totals(for: root, rootComponents: rootComponents)
    }

    /// Drills into a wedge, keeping every level between here and it.
    ///
    /// Takes the segment rather than its node because a node alone does not say where it
    /// sits. Wedges on the outer rings are several levels below the chart's root, and
    /// appending only the clicked node silently dropped its ancestors from `drillPath` —
    /// which is the stack that breadcrumbs, absolute paths, and category colouring are all
    /// derived from. Double-clicking `mohammadmalik` on ring 1 produced a breadcrumb reading
    /// "Data > mohammadmalik", coloured every folder under it grey because the path no longer
    /// began with `Users`, and handed `/System/Volumes/Data/mohammadmalik` to Reveal in
    /// Finder, Copy Path, and Move to Trash.
    func drillDown(into segment: SunburstSegment) {
        guard !isScanning, segment.node.isDirectory, !segment.node.children.isEmpty else { return }
        guard let root = currentRoot,
            let chain = root.chain(to: segment.components.dropFirst(rootComponents.count)),
            !chain.isEmpty
        else { return }
        drillPath.append(contentsOf: chain)
        selectedSegment = nil
        hoveredSegment = nil
        rebuildSegments()
    }

    func drillUp(to index: Int) {
        guard index < drillPath.count else { return }
        drillPath.removeSubrange((index + 1)...)
        selectedSegment = nil
        hoveredSegment = nil
        rebuildSegments()
    }

    /// Absolute path for a segment, rebuilt from the drill stack plus the segment's own
    /// components.
    func absolutePath(for segment: SunburstSegment) -> String {
        let base = rootComponents
        return path(joining: base + segment.components.dropFirst(base.count))
    }

    /// Absolute path of the breadcrumb entry at `index`, i.e. of `drillPath[index]`.
    func absolutePath(forDepth index: Int) -> String {
        path(joining: drillPath.prefix(index + 1).dropFirst().map(\.name))
    }

    /// A volume mounted at `/` makes `scanRoot` a lone slash, which would otherwise join into
    /// a doubled separator.
    private func path(joining components: some Sequence<String>) -> String {
        ([scanRoot] + components).joined(separator: "/")
            .replacingOccurrences(of: "//", with: "/")
    }

    func revealInFinder(_ segment: SunburstSegment) {
        reveal(path: absolutePath(for: segment))
    }

    func copyPath(_ segment: SunburstSegment) {
        copy(path: absolutePath(for: segment))
    }

    func revealInFinder(depth index: Int) {
        reveal(path: absolutePath(forDepth: index))
    }

    func copyPath(depth index: Int) {
        copy(path: absolutePath(forDepth: index))
    }

    private func reveal(path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    private func copy(path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    /// Re-reads the Apple Intelligence model size. Cheap enough to ask on launch, and asked
    /// again when the Debloat window closes, since deleting the models is what it is for.
    func loadAppleIntelligenceBytes() async {
        appleIntelligenceBytes = await Debloat.modelBytesOnDisk()
    }

    /// Looks for a newer Disker, unless the user turned that off or this is a local build.
    ///
    /// Once per launch. Disker is opened, used and closed, so a timer would rarely fire, and
    /// the RemoveMacAI fixes that make a release urgent are a reason to look every time.
    func checkForUpdates() async {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: Self.checksForUpdatesKey) as? Bool ?? true,
            Bundle.main.object(forInfoDictionaryKey: "DiskerDevelopmentBuild") as? Bool != true,
            let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
                as? String
        else { return }
        availableUpdate = await ReleaseCheck.fetch(current: current)
    }

    /// Opens the Clean Up page.
    func openCleanUp() {
        select(.cleanUp)
    }

    /// Jumps the chart to a top-level folder.
    ///
    /// Deliberately leaves `section` alone. Setting it back to `.overview` here would fight
    /// the sidebar selection that triggered this, so the highlight would snap away from the
    /// location the user just picked. The detail view renders `.location` and `.overview`
    /// identically — the difference is only which row stays selected.
    func openLocation(named name: String) {
        guard case .loaded(let result) = scanState,
            let node = result.root.children.first(where: { $0.name == name })
        else { return }
        drillPath = [result.root, node]
        selectedSegment = nil
        hoveredSegment = nil
        rebuildSegments()
    }

    /// Asks before moving a scanned item to the Trash.
    ///
    /// Deletion from the chart is confirmed rather than immediate: a wedge is a small target,
    /// clicks there are exploratory, and the sizes involved run to gigabytes.
    func requestDeletion(of segment: SunburstSegment) {
        guard segment.node.kind != .aggregate, !segment.components.isEmpty else { return }
        let targetPath = absolutePath(for: segment)
        guard let (_, validatedComponents) = validateInCurrentLoadedTree(path: targetPath),
            validatedComponents == segment.components
        else { return }
        pendingDeletion = (
            path: targetPath,
            name: segment.node.name,
            size: segment.node.size,
            // Carried through the confirmation so the tree edit afterwards does not have to
            // re-derive the position by parsing the absolute path back apart.
            components: validatedComponents
        )
    }

    /// Performs the confirmed deletion, registering undo.
    func confirmDeletion() {
        guard let pending = pendingDeletion else { return }
        pendingDeletion = nil
        guard !pending.components.isEmpty,
            let (_, validatedComponents) = validateInCurrentLoadedTree(path: pending.path),
            validatedComponents == pending.components
        else { return }

        let (trashed, failures) = TrashService.moveToTrash(paths: [pending.path])
        if let failure = failures.first {
            lastError = failure.localizedDescription
            return
        }
        guard !trashed.isEmpty else { return }

        // The chart updates now from what we already know, then reconciles only the affected
        // parent subtree (plus the Trash directory receiving the item) behind it rather than
        // re-walking the entire disk.
        let parentComponents = Array(pending.components.dropLast())
        let reconcileTargets = [parentComponents] + trashDestinationComponents(for: trashed)
        let removed = removeFromTree(at: pending.components)
        reconcile(parentSubtrees: reconcileTargets)

        undoManager.registerUndo(withTarget: self) { model in
            let restoreFailures = TrashService.restore(trashed)
            if let failure = restoreFailures.first {
                model.lastError = failure.localizedDescription
                return
            }
            if let removed {
                model.insertIntoTree(removed, at: pending.components)
            }
            model.reconcile(parentSubtrees: reconcileTargets)
        }
        undoManager.setActionName("Move \(pending.name) to Trash")
    }

    // MARK: - Keeping the tree current

    /// Whether a background re-walk is running behind an already-updated chart.
    private(set) var isReconciling = false

    /// Splits an absolute path into components relative to `scanRoot`, requiring a real path
    /// boundary so `/Volumes/Disk` never prefix-matches `/Volumes/Disk2/...`.
    private func treeComponents(forAbsolute path: String) -> [String]? {
        if scanRoot == "/" {
            guard path.hasPrefix("/") else { return nil }
            let components = path.dropFirst().split(separator: "/").map(String.init)
            return components.isEmpty ? nil : components
        }
        guard path.hasPrefix(scanRoot + "/") else { return nil }
        let components = path.dropFirst(scanRoot.count + 1).split(separator: "/").map(String.init)
        return components.isEmpty ? nil : components
    }

    /// Confirms that `path` belongs to the currently loaded tree and selected volume before
    /// any destructive action executes.
    private func validateInCurrentLoadedTree(path: String) -> (
        result: ScanResult, components: [String]
    )? {
        guard canPerformDestructiveActions,
            case .loaded(let result) = scanState,
            result.rootPath == scanRoot,
            let components = treeComponents(forAbsolute: path),
            result.root.chain(to: components) != nil
        else { return nil }
        return (result, components)
    }

    /// Resolves the Trash directory (e.g. `Users/<me>/.Trash`) that received `trashed` items
    /// so background reconciliation updates `~/.Trash`'s size and the "Empty the Trash"
    /// recommendation without re-walking the whole home folder.
    private func trashDestinationComponents(for trashed: [TrashService.TrashedItem]) -> [[String]] {
        var unique: [[String]] = []
        for item in trashed {
            let trashDir = item.trashedURL.deletingLastPathComponent().path
            let resolved: [String]?
            if let direct = treeComponents(forAbsolute: trashDir) {
                resolved = direct
            } else if scanRoot == "/System/Volumes/Data", trashDir.hasPrefix("/"),
                !trashDir.hasPrefix("/System/Volumes/Data/")
            {
                resolved = treeComponents(forAbsolute: "/System/Volumes/Data" + trashDir)
            } else {
                resolved = nil
            }
            if let resolved, !unique.contains(resolved) {
                unique.append(resolved)
            }
        }
        return unique
    }

    private func cancelReconcile() {
        reconcileTask?.cancel()
        reconcileTask = nil
        pendingReconcileParents = []
        isReconciling = false
    }

    /// Drops the node at `components` and returns it, so undo can put it back.
    @discardableResult
    private func removeFromTree(at components: [String]) -> FileNode? {
        guard case .loaded(let result) = scanState,
            let (root, removed) = result.root.removingDescendant(at: components)
        else { return nil }

        // Anything suggested from inside what was just deleted is gone too. The background
        // pass recomputes these properly; this only stops the list advertising a path that
        // no longer exists in the meantime.
        let deleted = path(joining: components)
        // While they are still being worked out there is nothing to remove, and assigning the
        // empty list would read as "no suggestions".
        if !recommendationsPending {
            recommendations.removeAll { $0.path == deleted || $0.path.hasPrefix(deleted + "/") }
        }

        adopt(root: root, from: result)
        return removed
    }

    private func insertIntoTree(_ node: FileNode, at components: [String]) {
        guard case .loaded(let result) = scanState,
            let root = result.root.insertingDescendant(node, at: components)
        else { return }
        adopt(root: root, from: result)
    }

    /// Swaps in an edited tree, keeping the chart where the user left it.
    ///
    /// `drillPath` holds node references, and the edit rebuilt the spine, so those have to be
    /// re-resolved by name or the breadcrumb keeps pointing at the pre-edit objects.
    private func adopt(root: FileNode, from previous: ScanResult) {
        treeRevision += 1
        let components = rootComponents
        let updated = ScanResult(
            root: root,
            rootPath: previous.rootPath,
            duration: previous.duration,
            inaccessibleCount: previous.inaccessibleCount,
            deduplicatedBytes: previous.deduplicatedBytes)
        previousLoadedResult = updated
        scanState = .loaded(updated)
        drillPath = [root] + (root.chain(to: components) ?? [])
        topLevelLocations = root.children.filter(\.isDirectory)
        selectedSegment = nil
        hoveredSegment = nil
        rebuildSegments()
        updateWindowSubtitle()
        refreshVolume()
    }

    /// Re-scans only the affected parent subtree(s) after a delete or undo (S9) and grafts
    /// the fresh subtree back into the loaded tree without re-walking the entire disk.
    private func reconcile(parentComponents: [String]? = nil) {
        let targets: [[String]] = parentComponents.map { [$0] } ?? [[]]
        reconcile(parentSubtrees: targets)
    }

    private func reconcile(parentSubtrees: [[String]]) {
        guard !isScanning, case .loaded = scanState else { return }
        for candidate in parentSubtrees {
            enqueueReconcileParent(candidate)
        }
        guard reconcileTask == nil else { return }
        let generation = treeGeneration
        isReconciling = true
        updateWindowSubtitle()
        reconcileTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled && !pendingReconcileParents.isEmpty {
                guard generation == treeGeneration else { break }
                let batch = pendingReconcileParents
                pendingReconcileParents = []
                await runReconcilePass(parents: batch, generation: generation)
            }
            if !Task.isCancelled && generation == treeGeneration {
                reconcileTask = nil
                isReconciling = false
                updateWindowSubtitle()
            }
        }
    }

    private func enqueueReconcileParent(_ candidate: [String]) {
        // Already covered by an existing ancestor queued for rescan.
        if pendingReconcileParents.contains(where: { candidate.starts(with: $0) }) {
            return
        }
        // Drop any queued descendants now covered by this higher ancestor.
        pendingReconcileParents.removeAll { $0.starts(with: candidate) }
        pendingReconcileParents.append(candidate)
    }

    private func runReconcilePass(parents: [[String]], generation: Int) async {
        let revisionAtStart = treeRevision
        let root = scanRoot
        guard !Task.isCancelled, generation == treeGeneration,
            case .loaded(let initialLoaded) = scanState, initialLoaded.rootPath == root
        else { return }

        let started = ContinuousClock.now
        let subtreeScanner = VolumeScanner(options: makeScanOptions())

        // If a large cluster touched many disparate parents, collapse to their lowest common
        // ancestor so we do one clean pass instead of dozens of tiny scans.
        let targets: [[String]]
        if parents.count > 8 {
            targets = [Self.lowestCommonAncestor(of: parents)]
        } else {
            targets = parents
        }

        var scannedSubtrees: [(resolved: [String], node: FileNode)] = []

        for target in targets {
            guard !Task.isCancelled, generation == treeGeneration, root == scanRoot else { return }
            if treeRevision != revisionAtStart {
                // Another delete or undo mutated the tree while this pass was awaiting; drop
                // this stale pass and re-enqueue its targets so the next pass grafts cleanly
                // onto the latest tree.
                for remaining in targets { enqueueReconcileParent(remaining) }
                return
            }

            // Walk upward if the target parent itself was removed on disk.
            var resolved = target
            while !resolved.isEmpty
                && !FileManager.default.fileExists(atPath: path(joining: resolved))
            {
                resolved.removeLast()
            }

            let targetPath = resolved.isEmpty ? root : path(joining: resolved)
            guard
                let subtreeResult = try? await subtreeScanner.scan(
                    path: targetPath, onProgress: { _ in }),
                !Task.isCancelled, generation == treeGeneration, root == scanRoot
            else { continue }

            if treeRevision != revisionAtStart {
                for remaining in targets { enqueueReconcileParent(remaining) }
                return
            }

            scannedSubtrees.append((resolved: resolved, node: subtreeResult.root))
        }

        guard !scannedSubtrees.isEmpty, !Task.isCancelled,
            generation == treeGeneration, root == scanRoot
        else { return }

        if treeRevision != revisionAtStart {
            for remaining in targets { enqueueReconcileParent(remaining) }
            return
        }

        // Apply every graft to the CURRENT loaded root rather than a snapshot captured
        // before the awaits.
        guard case .loaded(let currentLoaded) = scanState, currentLoaded.rootPath == root else {
            return
        }

        var updatedRoot = currentLoaded.root
        var anyGrafted = false
        for entry in scannedSubtrees {
            if entry.resolved.isEmpty {
                updatedRoot = entry.node
                anyGrafted = true
            } else if let grafted = updatedRoot.replacingDescendant(
                at: entry.resolved, with: entry.node)
            {
                updatedRoot = grafted
                anyGrafted = true
            } else if let inserted = updatedRoot.insertingDescendant(
                entry.node, at: entry.resolved)
            {
                // Handles a newly-populated `.Trash` that was absent in the prior tree.
                updatedRoot = inserted
                anyGrafted = true
            }
        }

        guard anyGrafted else { return }

        let reconciledResult = ScanResult(
            root: updatedRoot,
            rootPath: currentLoaded.rootPath,
            duration: currentLoaded.duration,
            inaccessibleCount: updatedRoot.inaccessibleCount,
            deduplicatedBytes: currentLoaded.deduplicatedBytes
        )

        let analyzed = await Self.analyzeOffMain(reconciledResult)
        guard !Task.isCancelled, generation == treeGeneration, root == scanRoot else { return }
        if treeRevision != revisionAtStart {
            for remaining in targets { enqueueReconcileParent(remaining) }
            return
        }

        let ms = Self.elapsedMilliseconds(since: started)
        Self.perfLog.info(
            "Timing subtree_reconcile_ms=\(ms) targets=\(targets.count)"
        )

        // An analysis of the tree this replaces must not land on top of it.
        treeRevision += 1
        let components = rootComponents
        previousLoadedResult = reconciledResult
        previousRecommendations = analyzed
        previousHasRecommendations = true
        scanState = .loaded(reconciledResult)
        drillPath = [updatedRoot] + (updatedRoot.chain(to: components) ?? [])
        topLevelLocations = updatedRoot.children.filter(\.isDirectory)
        selectedSegment = nil
        hoveredSegment = nil
        rebuildSegments()
        recommendations = analyzed
        updateWindowSubtitle()
        refreshVolume()
    }

    private static func lowestCommonAncestor(of paths: [[String]]) -> [String] {
        guard var common = paths.first else { return [] }
        for path in paths.dropFirst() {
            var matched = 0
            while matched < common.count && matched < path.count && common[matched] == path[matched] {
                matched += 1
            }
            common = Array(common.prefix(matched))
            if common.isEmpty { break }
        }
        return common
    }
}

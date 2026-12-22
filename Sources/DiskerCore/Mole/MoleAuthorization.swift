import Foundation

/// What a preview was taken against, kept with it so a run can prove it is about to do the
/// same thing.
///
/// Mole re-reads its whitelist and project folders on every run, so a preview only describes
/// a run that starts from the same files and the same options. Unprotecting a folder after a
/// preview, then confirming a dialog that quotes the preview's figure, would delete what the
/// user was never shown. This is the record that stops that: the options, the apps, and a
/// digest of each file, compared again immediately before anything runs.
public struct MoleAuthorization: Sendable, Equatable {
    public let configuration: MoleConfiguration
    /// Uninstall: the selected apps' bundle paths, sorted.
    public let appPaths: [String]
    public let whitelist: MoleConfigFile.Fingerprint
    public let purgePaths: MoleConfigFile.Fingerprint
    /// Bumped by every settings change Disker makes or notices.
    public internal(set) var generation: UInt64

    public init(
        configuration: MoleConfiguration, appPaths: [String],
        whitelist: MoleConfigFile.Fingerprint, purgePaths: MoleConfigFile.Fingerprint,
        generation: UInt64
    ) {
        self.configuration = configuration
        self.appPaths = appPaths.sorted()
        self.whitelist = whitelist
        self.purgePaths = purgePaths
        self.generation = generation
    }

    /// Reads both files now. Throws when either cannot be read, which is also when Mole
    /// itself refuses to run.
    public static func capture(
        configuration: MoleConfiguration, appPaths: [String] = [],
        directory: URL = MoleConfigFile.defaultDirectory, generation: UInt64
    ) throws -> MoleAuthorization {
        MoleAuthorization(
            configuration: configuration, appPaths: appPaths,
            whitelist: try MoleConfigFile(kind: .whitelist, directory: directory).fingerprint(),
            purgePaths: try MoleConfigFile(kind: .purgePaths, directory: directory).fingerprint(),
            generation: generation)
    }

    public enum Mismatch: Sendable, Equatable {
        case whitelist
        case purgePaths
        case options
        case apps
        case settingsChanged

        public var explanation: String {
            switch self {
            case .whitelist:
                return "Protected locations changed after the preview, so it no longer shows what Mole would remove."
            case .purgePaths:
                return "Project folders changed after the preview, so it no longer shows what Mole would remove."
            case .options:
                return "The options changed after the preview."
            case .apps:
                return "The selected apps changed after the preview."
            case .settingsChanged:
                return "Mole's settings changed after the preview."
            }
        }
    }

    /// The first way `current` differs from what was previewed, or nil when it is the same.
    public func mismatch(with current: MoleAuthorization) -> Mismatch? {
        if whitelist != current.whitelist { return .whitelist }
        if purgePaths != current.purgePaths { return .purgePaths }
        if configuration != current.configuration { return .options }
        if appPaths != current.appPaths { return .apps }
        if generation != current.generation { return .settingsChanged }
        return nil
    }
}

/// Who may run Mole, and when: one preview at a time, no run while one is in flight, and no
/// run that does not match a finished, recent preview of the same operation.
///
/// A value owned by the Clean Up model on the main actor. Kept out of the view model so the
/// rules can be tested without one.
public struct MoleRunGate: Sendable {

    /// Identifies one preview from start to finish. A result whose ticket is no longer the
    /// active one belongs to a preview that was stopped or replaced, and is dropped.
    public struct Ticket: Sendable, Equatable {
        public let operation: MoleOperation
        let serial: UInt64
        public let generation: UInt64
    }

    public struct Authorized: Sendable, Equatable {
        public let authorization: MoleAuthorization
        public let takenAt: Date
    }

    public enum Refusal: Error, Sendable, Equatable {
        case previewInProgress
        case runInProgress
        case noPreview
        case expired
        case changed(MoleAuthorization.Mismatch)

        public var explanation: String {
            switch self {
            case .previewInProgress: return "A preview is still running."
            case .runInProgress: return "Mole is already running."
            case .noPreview: return "Preview first, so you can see what Mole would remove."
            case .expired: return "The preview is over 15 minutes old. Preview again before running."
            case .changed(let mismatch): return mismatch.explanation + " Preview again."
            }
        }
    }

    /// A preview older than this is not run against. Disk contents move, and the user should
    /// be confirming what Mole is about to do now, not what it would have done this morning.
    public static let previewValidity: TimeInterval = 15 * 60

    public private(set) var generation: UInt64 = 0
    public private(set) var activePreview: Ticket?
    public private(set) var runningOperation: MoleOperation?
    public private(set) var authorized: [MoleOperation: Authorized] = [:]
    private var serial: UInt64 = 0

    public init() {}

    public var isPreviewing: Bool { activePreview != nil }
    public var isRunning: Bool { runningOperation != nil }
    public var isBusy: Bool { isPreviewing || isRunning }

    // MARK: - Previews

    /// Starts a preview, or nil while any preview or run is in flight. Forgets the
    /// operation's previous authorization: whatever the new preview says replaces it.
    public mutating func beginPreview(_ operation: MoleOperation) -> Ticket? {
        guard !isBusy else { return nil }
        serial &+= 1
        authorized[operation] = nil
        let ticket = Ticket(operation: operation, serial: serial, generation: generation)
        activePreview = ticket
        return ticket
    }

    /// Stop: the preview's result, whenever it arrives, is dropped.
    public mutating func cancelPreview() {
        activePreview = nil
    }

    /// Whether a finished preview may be shown. False when it was stopped or replaced, or
    /// when settings changed while it ran. A successful one that may be shown is recorded
    /// as what a run is allowed to do.
    public mutating func finishPreview(
        _ ticket: Ticket, authorization: MoleAuthorization?, takenAt: Date
    ) -> Bool {
        guard activePreview == ticket else { return false }
        activePreview = nil
        guard ticket.generation == generation else { return false }
        if let authorization {
            guard authorization.generation == generation else { return false }
            authorized[ticket.operation] = Authorized(authorization: authorization, takenAt: takenAt)
        }
        return true
    }

    // MARK: - Invalidation

    /// A whitelist or project-folder change, made here or noticed on disk. Voids every
    /// preview, finished or in flight.
    ///
    /// One exception, and only one: protecting a row the preview itself lists can only
    /// shrink what runs, so that preview may stay, re-stamped with the file as it is now.
    public mutating func settingsChanged(keeping operation: MoleOperation? = nil, refreshed: MoleAuthorization? = nil) {
        generation &+= 1
        let kept = operation.flatMap { authorized[$0] }
        authorized.removeAll()
        if let operation, let kept, var refreshed {
            refreshed.generation = generation
            authorized[operation] = Authorized(authorization: refreshed, takenAt: kept.takenAt)
        }
    }

    /// An option or app selection changed for one operation.
    public mutating func forget(_ operation: MoleOperation) {
        authorized[operation] = nil
    }

    // MARK: - Runs

    /// Why `operation` may not run against `current` right now, or nil when it may.
    public func refusal(
        for operation: MoleOperation, current: MoleAuthorization, now: Date = Date()
    ) -> Refusal? {
        if isPreviewing { return .previewInProgress }
        if isRunning { return .runInProgress }
        guard let entry = authorized[operation] else { return .noPreview }
        if now.timeIntervalSince(entry.takenAt) >= Self.previewValidity { return .expired }
        if let mismatch = entry.authorization.mismatch(with: current) { return .changed(mismatch) }
        return nil
    }

    /// Checks and, when allowed, marks the run as started. A preview authorizes one run.
    public mutating func beginRun(
        _ operation: MoleOperation, current: MoleAuthorization, now: Date = Date()
    ) -> Refusal? {
        if let refusal = refusal(for: operation, current: current, now: now) { return refusal }
        runningOperation = operation
        authorized[operation] = nil
        return nil
    }

    /// For Clean's optional Terminal run: checks the same things, then spends the authorization. No run
    /// is tracked, since Terminal owns it from here.
    public mutating func authorizeHandoff(
        _ operation: MoleOperation, current: MoleAuthorization, now: Date = Date()
    ) -> Refusal? {
        if let refusal = refusal(for: operation, current: current, now: now) { return refusal }
        authorized[operation] = nil
        return nil
    }

    public mutating func endRun() {
        runningOperation = nil
    }
}

import Combine
import Foundation
import G7SensorKit
import HealthKit
import LoopKitUI
import Network
import Swinject
import UIKit

/// What a mapping-version bump re-sends.
///
/// Going from stored version N to current version M applies every registered step
/// from N+1 through M. HealthKit is reset if any of those steps resets it, and the
/// Core Data rewind is the longest any of them asks for. A step that is not
/// registered falls back to a full reset, so a version bump with no rule cannot
/// leave HealthKit cursors in place while the new fields stay unsent.
/// A downgrade (stored version already at or above the running build) changes nothing:
/// cursors, anchors, and the stored version stay as they are.
enum HealthIngestMappingUpgrade {
    struct Step: Equatable {
        var resetHealthKit: Bool
        var rewindCoreDataDays: Int
    }

    struct Plan: Equatable {
        var resetHealthKit: Bool
        var rewindCoreDataDays: Int
    }

    /// The version being entered, and what that step needs re-sent.
    /// Versions 1 through 6 are the historical full reset. Versions 7 and 8 only
    /// rewind Core Data: `persistCoreDataRewind` writes the historical resume and
    /// does not call `beginBackfill`. Version 8 resends glucose with `trend`.
    /// Version 9 resends glucose with `source` in the payload.
    static let steps: [Int: Step] = [
        1: Step(resetHealthKit: true, rewindCoreDataDays: 90),
        2: Step(resetHealthKit: true, rewindCoreDataDays: 90),
        3: Step(resetHealthKit: true, rewindCoreDataDays: 90),
        4: Step(resetHealthKit: true, rewindCoreDataDays: 90),
        5: Step(resetHealthKit: true, rewindCoreDataDays: 90),
        6: Step(resetHealthKit: true, rewindCoreDataDays: 90),
        7: Step(resetHealthKit: false, rewindCoreDataDays: 90),
        8: Step(resetHealthKit: false, rewindCoreDataDays: 90),
        9: Step(resetHealthKit: false, rewindCoreDataDays: 90),
        10: Step(resetHealthKit: true, rewindCoreDataDays: 90)
    ]

    /// Used when the range N+1...M contains a version with no step.
    static let fullReset = Plan(resetHealthKit: true, rewindCoreDataDays: 90)

    static func plan(storedVersion: Int, currentVersion: Int) -> Plan? {
        guard storedVersion < currentVersion else { return nil }
        var resetHealthKit = false
        var rewindDays = 0
        for version in (storedVersion + 1) ... currentVersion {
            guard let step = steps[version] else { return fullReset }
            resetHealthKit = resetHealthKit || step.resetHealthKit
            rewindDays = max(rewindDays, step.rewindCoreDataDays)
        }
        return Plan(resetHealthKit: resetHealthKit, rewindCoreDataDays: rewindDays)
    }
}

/// How far back Health Ingest reads. The upload payload is unchanged: this is not a
/// mapping version. Launch does not start the longer window. History's Backfill
/// button does, and only for a year. A phone that already finished the previous
/// 90-day horizon then reads the older gap once. The last covered days are not
/// queried again.
///
/// The server upserts on `(type, id)`. The queue also skips a row whose receipt hash
/// matches. HealthKit ids are sample UUIDs. Trio ids are the same ids the live path uses.
enum HealthIngestHorizon {
    /// Previous automatic horizon. Installs from before this file existed covered this many days.
    static let legacyDays = 90
    static let days = 365

    static func clamp(_ days: Int) -> Int {
        min(max(days, 1), Self.days)
    }

    /// True when the History Backfill button should read the year (the gap, or the
    /// whole year when this phone has no HealthKit anchors yet). Shorter choices keep
    /// the manual window.
    static func requestsYear(_ days: Int) -> Bool {
        days >= Self.days
    }

    static func date(daysAgo days: Int, now: Date) -> Date {
        now.addingTimeInterval(-Double(days) * 24 * 3600)
    }

    struct Record: Codable, Equatable {
        var days: Int
        /// Set while a current pass should finish before the older gap starts.
        var pendingSince: Date?
        var pendingUntil: Date?
    }

    struct Input: Equatable {
        var now: Date
        var stored: Record?
        var backfillBusy: Bool
        /// An anchored HealthKit read has already run on this phone.
        var hasAnchors: Bool
    }

    enum Action: Equatable {
        case none
        case remember(Record)
        /// `until == nil` reads through now. A date stops before the days already uploaded.
        case start(since: Date, until: Date?, days: Int, record: Record)
    }

    static func plan(_ input: Input) -> Action {
        if let stored = input.stored, stored.days >= days, stored.pendingSince == nil {
            return .none
        }
        if let stored = input.stored, let since = stored.pendingSince, let until = stored.pendingUntil {
            if input.backfillBusy { return .none }
            // The recent window never ran, so a gap would skip it. Read the whole year.
            if !input.hasAnchors {
                let start = date(daysAgo: days, now: input.now)
                return .start(since: start, until: nil, days: days, record: Record(days: days))
            }
            return .start(since: since, until: until, days: days, record: Record(days: days))
        }

        let covered = input.stored?.days ?? legacyDays
        if covered >= days { return .none }

        let since = date(daysAgo: days, now: input.now)
        let until = date(daysAgo: covered, now: input.now)
        if input.backfillBusy {
            return .remember(Record(days: covered, pendingSince: since, pendingUntil: until))
        }
        if !input.hasAnchors {
            return .start(since: since, until: nil, days: days, record: Record(days: days))
        }
        guard since < until else {
            return .remember(Record(days: days))
        }
        return .start(since: since, until: until, days: days, record: Record(days: days))
    }
}

/// One launch undoes the build that started the 365-day read by itself.
/// The flag is written once. A later launch leaves a Backfill the person started.
enum HealthIngestHorizonMigration {
    struct Input: Equatable {
        var alreadyCancelled: Bool
        var horizon: HealthIngestHorizon.Record?
        var backfillActive: Bool
        var backfillDays: Int
        var hasHistoricalResume: Bool
        var hasHistoricalUntil: Bool
        var hasBackfillCursors: Bool
    }

    enum Action: Equatable {
        case alreadyDone
        /// A gap was stored and not started. Drop that intent. Leave the running pass.
        case clearPending(HealthIngestHorizon.Record)
        /// The automatic read is still open. Drop its cursors and window. Keep anchors.
        case cancelStartedExtension
        case markChecked
    }

    static func plan(_ input: Input) -> Action {
        if input.alreadyCancelled { return .alreadyDone }
        if let horizon = input.horizon, horizon.pendingSince != nil {
            return .clearPending(HealthIngestHorizon.Record(days: horizon.days))
        }
        if startedExtension(input) { return .cancelStartedExtension }
        return .markChecked
    }

    /// A finished year has no cursors, no open gap, and no active backfill.
    /// A mapping rewind has a historical cursor and no 365-day backfill window, so it is not this.
    private static func startedExtension(_ input: Input) -> Bool {
        guard let horizon = input.horizon,
              horizon.days >= HealthIngestHorizon.days,
              horizon.pendingSince == nil
        else { return false }
        if input.hasBackfillCursors { return true }
        if input.backfillActive && input.backfillDays >= HealthIngestHorizon.days { return true }
        if input.hasHistoricalResume && input.hasHistoricalUntil { return true }
        return false
    }
}

/// Which Core Data windows one pass reads, in order.
///
/// A HealthKit backfill still uses one cursor and is the only read that starts
/// `beginBackfill`. A Core Data rewind keeps a separate cursor: every pass reads
/// the live window first, then one historical chunk. That chunk never starts a
/// HealthKit backfill and never moves the backfill window.
enum HealthIngestDiabetesSchedule {
    struct Read: Equatable {
        enum Role: Equatable {
            case live
            case historical
            /// The Core Data window that belongs to an explicit HealthKit backfill.
            case healthKitBackfill
        }

        var role: Role
        var since: Date
        var until: Date?
    }

    struct Plan: Equatable {
        var reads: [Read]
        /// When true, write `historicalResume` (nil clears a finished rewind).
        var persistHistorical: Bool
        var historicalResume: Date?
        var persistDiabetesResume: Bool
        var diabetesResume: Date?
        /// Set when a HealthKit backfill was requested during a Core Data rewind.
        /// The live window stays the first read. Nil for every other plan.
        var healthKitBackfillSince: Date?
    }

    static let liveLookback: TimeInterval = 36 * 3600
    static let liveOverlap: TimeInterval = 6 * 3600
    static let maxLookback: TimeInterval = Double(HealthIngestHorizon.days) * 24 * 3600
    static let caughtUpSlack: TimeInterval = 60

    /// The earlier of "the last 36 hours" and "since the last live success",
    /// not older than the ingest horizon. Trio's own store still drops most
    /// treatment rows after about 90 days, so an older chunk is often empty.
    static func liveSince(now: Date, lastLiveSuccess: Date?) -> Date {
        let regular = now.addingTimeInterval(-liveLookback)
        let catchUp = lastLiveSuccess?.addingTimeInterval(-liveOverlap) ?? regular
        let oldest = now.addingTimeInterval(-maxLookback)
        return max(oldest, min(regular, catchUp))
    }

    static func windowEnd(from start: Date, chunk: TimeInterval, now: Date) -> Date? {
        let end = start.addingTimeInterval(chunk)
        return end < now.addingTimeInterval(-caughtUpSlack) ? end : nil
    }

    static func plan(
        now: Date,
        chunk: TimeInterval,
        lastLiveSuccess: Date?,
        backfillRequest: Date?,
        diabetesResume: Date?,
        historicalResume: Date?,
        historicalUntil: Date? = nil
    ) -> Plan {
        if let historical = historicalResume {
            return historicalPlan(
                now: now,
                chunk: chunk,
                lastLiveSuccess: lastLiveSuccess,
                historical: historical,
                backfillRequest: backfillRequest,
                historicalUntil: historicalUntil
            )
        }
        if let requested = backfillRequest {
            let until = windowEnd(from: requested, chunk: chunk, now: now)
            return Plan(
                reads: [Read(role: .healthKitBackfill, since: requested, until: until)],
                persistHistorical: false,
                historicalResume: nil,
                persistDiabetesResume: true,
                diabetesResume: until,
                healthKitBackfillSince: nil
            )
        }
        if let resume = diabetesResume {
            let until = windowEnd(from: resume, chunk: chunk, now: now)
            return Plan(
                reads: [Read(role: .live, since: resume, until: until)],
                persistHistorical: false,
                historicalResume: nil,
                persistDiabetesResume: true,
                diabetesResume: until,
                healthKitBackfillSince: nil
            )
        }
        let since = liveSince(now: now, lastLiveSuccess: lastLiveSuccess)
        let until = windowEnd(from: since, chunk: chunk, now: now)
        return Plan(
            reads: [Read(role: .live, since: since, until: until)],
            persistHistorical: false,
            historicalResume: nil,
            persistDiabetesResume: true,
            diabetesResume: until,
            healthKitBackfillSince: nil
        )
    }

    private static func historicalPlan(
        now: Date,
        chunk: TimeInterval,
        lastLiveSuccess: Date?,
        historical: Date,
        backfillRequest: Date?,
        historicalUntil: Date?
    ) -> Plan {
        let live = liveSince(now: now, lastLiveSuccess: lastLiveSuccess)
        var reads = [Read(role: .live, since: live, until: nil)]
        var next: Date? = historical
        let caughtUp = now.addingTimeInterval(-caughtUpSlack)
        if historical >= caughtUp || (historicalUntil.map { historical >= $0 } ?? false) {
            next = nil
        } else {
            let chunkEnd = historical.addingTimeInterval(chunk)
            let end = historicalUntil.map { min(chunkEnd, $0) } ?? chunkEnd
            let reachedLimit = historicalUntil.map { end >= $0 } ?? false
            if end >= caughtUp || reachedLimit {
                let until = reachedLimit && end < caughtUp ? historicalUntil : nil
                reads.append(Read(role: .historical, since: historical, until: until))
                next = nil
            } else {
                reads.append(Read(role: .historical, since: historical, until: end))
                next = end
            }
        }
        return Plan(
            reads: reads,
            persistHistorical: true,
            historicalResume: next,
            persistDiabetesResume: false,
            diabetesResume: nil,
            healthKitBackfillSince: backfillRequest
        )
    }
}

/// An explicit, committed Trio deletion (or replacement of a different ingest ID).
/// A storage window, retention sweep, or failed fetch is never evidence of deletion.
enum HealthIngestDeletionOutbox {
    struct Target: Hashable {
        let type: String
        let id: String

        var tombstoneID: String { "deletion:\(type):\(id)" }
    }

    private static let lock = NSLock()
    private static let filename = "explicit-deletions.json"

    static func note(_ targets: [Target], at: Date = Date()) {
        guard !targets.isEmpty else { return }
        do {
            let disk = try HealthIngestDisk.makeDefault()
            try record(targets, in: disk.directory, at: at)
        } catch {
            warning(.healthKit, "Health Ingest could not save an explicit deletion", error: error)
        }
    }

    static func record(_ targets: [Target], in directory: URL, at: Date) throws {
        guard !targets.isEmpty else { return }
        try lock.withLock {
            var pending = try load(in: directory)
            var known = Set(pending.map(\.id))
            for target in targets where known.insert(target.tombstoneID).inserted {
                pending.append(
                    HealthIngestRecord(
                        type: HealthIngestType.deletion,
                        id: target.tombstoneID,
                        start: at,
                        end: nil,
                        tz: HealthIngestTime.zoneIdentifier,
                        payload: .object([
                            "targetType": .string(target.type),
                            "targetId": .string(target.id),
                            "detectedAt": .string(HealthIngestTime.string(from: at)),
                            "reason": .string("removed")
                        ])
                    )
                )
            }
            try save(pending, in: directory)
        }
    }

    static func pending(in directory: URL) throws -> [HealthIngestRecord] {
        try lock.withLock { try load(in: directory) }
    }

    static func target(of tombstone: HealthIngestRecord) -> Target? {
        guard tombstone.type == HealthIngestType.deletion,
              case let .object(fields) = tombstone.payload,
              case let .string(type)? = fields["targetType"],
              case let .string(id)? = fields["targetId"]
        else { return nil }
        return Target(type: type, id: id)
    }

    static func excludingTargets(of tombstones: [HealthIngestRecord], from records: [HealthIngestRecord]) -> [HealthIngestRecord] {
        guard !tombstones.isEmpty else { return records }
        let targets = Set(tombstones.compactMap(target(of:)))
        return records.filter { !targets.contains(Target(type: $0.type, id: $0.id)) }
    }

    static func acknowledge(batch: [HealthIngestRecord], acks: [HealthIngestAck], in directory: URL) throws {
        // Match only tombstones actually sent in this request, not acknowledgements for the target row.
        let statuses = Dictionary(
            acks.filter { $0.type == HealthIngestType.deletion }.map { ($0.id, $0.status) },
            uniquingKeysWith: { _, latest in latest }
        )
        let confirmed = Dictionary(
            batch.filter { $0.type == HealthIngestType.deletion && (statuses[$0.id] == .accepted || statuses[$0.id] == .duplicate) }
                .map { ($0.id, $0.payload) },
            uniquingKeysWith: { _, latest in latest }
        )
        guard !confirmed.isEmpty else { return }
        try lock.withLock {
            let pending = try load(in: directory)
            let remaining = pending.filter { confirmed[$0.id] != $0.payload }
            if remaining.count != pending.count { try save(remaining, in: directory) }
        }
    }

    private static func load(in directory: URL) throws -> [HealthIngestRecord] {
        let path = directory.appendingPathComponent(filename)
        do {
            return try HealthIngestWire.makeDecoder().decode([HealthIngestRecord].self, from: Data(contentsOf: path))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    private static func save(_ pending: [HealthIngestRecord], in directory: URL) throws {
        let data = try HealthIngestWire.makeEncoder().encode(pending)
        try data.write(to: directory.appendingPathComponent(filename), options: .atomic)
    }
}

/// Uploads Trio and HealthKit data to a private ingest server. The loop never waits on this.
/// Work runs on a utility task, batches, and backs off. The queue is on disk.
final class HealthIngestUploader: ObservableObject, Injectable {
    @Injected() private var keychain: Keychain!
    @Injected() private var settingsManager: SettingsManager!
    @Injected() private var profiles: TherapyProfileStorage!
    @Injected() private var healthStore: HKHealthStore!
    @Injected() private var broadcaster: Broadcaster!

    @Published private(set) var preferences = HealthIngestPreferences.initial
    @Published private(set) var status = HealthIngestStatus()
    /// Picker value when no backfill is running. A running pass shows its own day count.
    @Published private(set) var backfillDayChoice = 7

    private var settingsStore: HealthIngestSettingsStore!
    private let stateLock = NSLock()
    private var storedPreferences = HealthIngestPreferences.initial
    private var lastSuccess: Date?
    private var lastError: String?
    private var failureKind: HealthIngestFailureKind?
    private var backfillSince: Date?
    private var backfillRunning = false
    private var consecutiveFailures = 0
    /// True after this process has issued a HealthKit read during the open backfill.
    /// The History phase stays on the server line until then, when uploads are failing.
    private var healthKitReadOnLastPass = false
    private var healthKitRetryRequested = false
    /// Set once `noteNetworkPath` wakes the loop because a path became satisfied.
    private(set) var networkWakeCount = 0
    private let horizonMigrationLock = NSLock()
    private let pathQueue = DispatchQueue(label: "health-ingest.path", qos: .utility)
    private var pathMonitor: NWPathMonitor?

    private var disk: HealthIngestDisk?
    private var queue: HealthIngestQueue?
    private var health: HealthIngestHealthKitReader?
    private let container: Resolver
    private let client = HealthIngestClient()
    private let wake = HealthIngestWake()
    private var loopTask: Task<Void, Never>?
    private var contentCancellable: AnyCancellable?
    private var started = false
    private let adapter = HealthIngestDiabetesAdapter()
    /// Guarded by `stateLock`. False until the app says otherwise, so a launch caused by
    /// HealthKit background delivery starts with the small background budget.
    private var appActive = false
    private var diabetesResume: Date?
    /// Core Data rewind cursor. Independent of `diabetesResume` and of the HealthKit backfill.
    private var historicalResume: Date?
    /// When set, the historical cursor stops here instead of walking to now.
    /// The recent days on the other side of this date are already uploaded.
    private var historicalUntil: Date?
    /// Accepted rows since this rewrite started. Shown on the same card as a HealthKit backfill.
    private var rewriteRowsSent = 0
    private var rewriteRowsSavedAt: Date?
    private var lastDiabetesRead: Date?
    /// Test seam. A Core Data rewind is already on disk; return before the mapping
    /// version is saved, as if the process was killed between the two writes.
    var stopAfterPersistingCoreDataRewind = false
    private var backfillDayCount = 0
    private var backfillWindowStart: Date?
    private var backfillRowsSent = 0
    private var backfillChosenDays = 7
    private var backfillProgressSavedAt: Date?
    private var lifecycle = Set<AnyCancellable>()

    /// How much one pass may read, hold, and send. Backgrounded work is kept small because
    /// iOS gives a background process far less memory before it jetsams it.
    private struct Budget {
        var hkPageLimit: Int
        var backfillPages: Int
        var incrementalPages: Int
        var flushBatches: Int
        var backlogHighWater: Int
        var diabetesChunk: TimeInterval
        var minDiabetesInterval: TimeInterval

        var appState: HealthIngestBackfillPageRecord.AppState

        static let foreground = Budget(
            hkPageLimit: 500,
            backfillPages: HealthIngestPassBudget.foregroundBackfillPages,
            incrementalPages: 2,
            flushBatches: 8,
            backlogHighWater: HealthIngestBacklog.foregroundHighWater,
            diabetesChunk: 2 * 24 * 3600,
            minDiabetesInterval: 0,
            appState: .foreground
        )
        static let background = Budget(
            hkPageLimit: HealthIngestPassBudget.backgroundPageRowCap,
            backfillPages: HealthIngestPassBudget.backgroundBackfillPages,
            incrementalPages: 1,
            flushBatches: 2,
            backlogHighWater: HealthIngestBacklog.backgroundHighWater,
            diabetesChunk: 24 * 3600,
            minDiabetesInterval: 600,
            appState: .background
        )
    }

    init(resolver: Resolver) {
        container = resolver
        injectServices(resolver)
        settingsStore = HealthIngestSettingsStore(keychain: keychain)
        let stored = settingsStore.load()
        let loaded = stored.withAllCategoriesOn()
        if loaded != stored {
            settingsStore.save(loaded)
        }
        storedPreferences = loaded
        preferences = loaded
        status.hasToken = settingsStore.hasToken()
        observeLifecycle()
        if loaded.enabled {
            // Never decode the on-disk queue or start HealthKit on the
            // main actor. loadServices() resolves this type on MainActor
            // before first UI.
            scheduleStart()
        }
    }

    /// A relaunch over an existing directory. The reader is created and not loaded;
    /// the status is the one `prepare()` publishes. Tests use this to catch a restore
    /// that reads cursors before they are loaded from disk.
    init(relaunchFrom disk: HealthIngestDisk, preferences: HealthIngestPreferences) {
        container = Assembler().resolver
        let defaults = UserDefaults(suiteName: "health-ingest-relaunch-\(UUID().uuidString)") ?? .standard
        settingsStore = HealthIngestSettingsStore(
            defaults: defaults,
            keychain: BaseKeychain(serviceName: "trio.health-ingest.relaunch.\(UUID().uuidString)", synchronizable: false)
        )
        let normalized = preferences.withAllCategoriesOn()
        storedPreferences = normalized
        self.preferences = normalized
        self.disk = disk
        health = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk)
        historicalResume = disk.loadHistoricalResume()
        historicalUntil = disk.loadHistoricalUntil()
        rewriteRowsSent = disk.loadRewriteRowsSent()
    }

    /// Restores backfill progress the way a launch does, then returns the status snapshot
    /// that launch publishes. The reader must still be unloaded.
    func publishRelaunchStatus() -> HealthIngestStatus {
        restoreBackfillProgress()
        let snapshot = makeSnapshot(depth: 0, priorityDepth: 0)
        Task { @MainActor [weak self] in
            self?.status = snapshot
        }
        return snapshot
    }

    @MainActor func setEnabled(_ enabled: Bool, baseURL: String, deviceID: String) {
        var prefs = currentPreferences()
        prefs.enabled = enabled
        prefs.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        prefs.deviceID = deviceID
        commit(prefs)
    }

    @MainActor func setServer(baseURL: String, deviceID: String) {
        var prefs = currentPreferences()
        prefs.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        prefs.deviceID = deviceID
        commit(prefs)
    }

    /// Turning a category off stops new collection for that category. Records of
    /// that type already on the on-device queue are left there until they are
    /// accepted, dropped after repeated rejects, or the queue file is cleared.
    @MainActor func setCategory(_ category: HealthIngestCategory, enabled: Bool) {
        var prefs = currentPreferences()
        prefs.categories[category.rawValue] = enabled
        commit(prefs)
        if prefs.enabled, enabled, category.readsHealthKit {
            Task.detached(priority: .utility) { [weak self] in
                await self?.health?.requestAuthorization()
            }
        }
    }

    @MainActor func setToken(_ raw: String) {
        settingsStore.setToken(raw)
        settingsStore.bumpTokenRevision()
        status.hasToken = settingsStore.hasToken()
        poke()
    }

    @MainActor func clearToken() {
        settingsStore.setToken("")
        settingsStore.bumpTokenRevision()
        status.hasToken = false
    }

    func tokenRevision() -> Int { settingsStore.tokenRevision() }

    func connectionCheck() -> HealthIngestConnectionCheck? { settingsStore.loadConnection() }

    @MainActor func rememberConnection(_ check: HealthIngestConnectionCheck) {
        settingsStore.saveConnection(check)
    }

    @MainActor func clearConnectionCheck() {
        settingsStore.saveConnection(nil)
    }

    @MainActor func testConnection(baseURL: String, deviceID: String) async -> HealthIngestProbe {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        var prefs = currentPreferences()
        prefs.baseURL = trimmed
        prefs.deviceID = deviceID
        commit(prefs)
        guard let origin = HealthIngestOrigin.parse(trimmed) else {
            return .badURL
        }
        guard let token = settingsStore.token() else {
            return .missingToken
        }
        let started = Date()
        do {
            let code = try await client.status(origin: origin, token: token)
            if (200 ... 299).contains(code) {
                let milliseconds = max(0, Int(Date().timeIntervalSince(started) * 1000))
                return .connected(milliseconds: milliseconds)
            }
            if code == 401 { return .tokenRejected }
            return .http(code)
        } catch let error as URLError where error.code == .timedOut {
            return .timedOut
        } catch {
            return .unreachable
        }
    }

    @MainActor func backfill(days: Int) {
        guard currentPreferences().enabled else { return }
        requestHealthKitRetry()
        let bounded = HealthIngestHorizon.clamp(days)
        if HealthIngestHorizon.requestsYear(bounded) {
            if disk != nil, health != nil {
                startRequestedHorizonBackfill()
                poke()
            } else {
                Task.detached(priority: .utility) { [weak self] in
                    guard let self, (try? self.prepare()) != nil else { return }
                    self.startRequestedHorizonBackfill()
                    self.poke()
                }
            }
            return
        }
        let since = Date().addingTimeInterval(-Double(bounded) * 24 * 3600)
        stateLock.lock()
        backfillSince = min(backfillSince ?? since, since)
        backfillRunning = true
        backfillDayCount = bounded
        backfillWindowStart = since
        backfillRowsSent = 0
        healthKitReadOnLastPass = false
        stateLock.unlock()
        poke()
        publishSnapshot(depth: status.queueDepth, priorityDepth: status.priorityDepth, backfillDepth: status.backfillDepth)
        if disk != nil {
            saveActiveBackfill()
        } else {
            Task.detached(priority: .utility) { [weak self] in
                guard let self, (try? self.prepare()) != nil else { return }
                self.saveActiveBackfill()
            }
        }
    }

    @MainActor func rememberBackfillDays(_ days: Int) {
        let bounded = HealthIngestHorizon.clamp(days)
        backfillDayChoice = bounded
        stateLock.lock()
        backfillChosenDays = bounded
        stateLock.unlock()
        Task.detached(priority: .utility) { [weak self] in
            guard let self, (try? self.prepare()) != nil else { return }
            self.saveBackfillChoice()
        }
    }

    @MainActor func clearRejections() {
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            if let queue = try? self.prepare() {
                await queue.clearRejections()
                let depth = await queue.depth()
                let priorityDepth = await queue.priorityDepth()
                let backfillDepth = await queue.backfillDepth()
                self.publishSnapshot(depth: depth, priorityDepth: priorityDepth, backfillDepth: backfillDepth)
            }
        }
    }

    @MainActor func clearReadErrors() {
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            guard let queue = try? self.prepare(), let disk = self.disk else { return }
            disk.saveReadErrorLog(HealthIngestReadErrorLog())
            let depth = await queue.depth()
            let priorityDepth = await queue.priorityDepth()
            let backfillDepth = await queue.backfillDepth()
            self.publishSnapshot(depth: depth, priorityDepth: priorityDepth, backfillDepth: backfillDepth)
        }
    }

    /// Clears HealthKit backfill cursors and rejected receipts, drops queued
    /// HealthKit records from an older mapping, and starts a fresh backfill.
    @MainActor func resetBackfill(days: Int) {
        guard currentPreferences().enabled else { return }
        Task.detached(priority: .utility) { [weak self] in
            await self?.performResetBackfill(days: days)
        }
    }

    private func performResetBackfill(days: Int) async {
        guard let queue = try? prepare(), let health, let disk else { return }
        await queue.forgetRejectedReceipts()
        await queue.dropTypes(HealthIngestType.contractResendTypes)
        health.resetBackfillCursors()
        HealthIngestLoopCapture.requeueStoredProfiles()
        HealthIngestMealReminder.requeueCurrent()
        disk.saveMappingVersion(HealthIngestWire.mappingVersion)
        let depth = await queue.depth()
        let priorityDepth = await queue.priorityDepth()
        let backfillDepth = await queue.backfillDepth()
        await MainActor.run { [weak self] in
            guard let self else { return }
            self.publishSnapshot(depth: depth, priorityDepth: priorityDepth, backfillDepth: backfillDepth)
            self.backfill(days: days)
        }
    }

    func applyMappingUpgradeIfNeeded() async {
        if disk == nil || health == nil {
            guard (try? prepare()) != nil else { return }
        }
        guard let disk, let health else { return }
        let stored = disk.loadMappingVersion()
        guard let plan = HealthIngestMappingUpgrade.plan(
            storedVersion: stored,
            currentVersion: HealthIngestWire.mappingVersion
        ) else { return }
        if plan.resetHealthKit {
            let queue = self.queue ?? HealthIngestQueue(disk: disk)
            await queue.forgetRejectedReceipts()
            await queue.clearRejections()
            await queue.dropTypes(HealthIngestType.contractResendTypes)
            health.resetBackfillCursors()
            HealthIngestLoopCapture.requeueStoredProfiles()
            HealthIngestMealReminder.requeueCurrent()
            if plan.rewindCoreDataDays > 0 {
                rewindCoreDataRead(days: plan.rewindCoreDataDays)
            }
        } else if plan.rewindCoreDataDays > 0 {
            // The rewind is on disk before the version. A kill between the two
            // leaves the old version, so the next launch retries and keeps this cursor.
            persistCoreDataRewind(days: plan.rewindCoreDataDays)
            if stopAfterPersistingCoreDataRewind { return }
        }
        disk.saveMappingVersion(HealthIngestWire.mappingVersion)
        let depth = await queue?.depth() ?? 0
        let priorityDepth = await queue?.priorityDepth() ?? 0
        let backfillDepth = await queue?.backfillDepth() ?? 0
        publishSnapshot(depth: depth, priorityDepth: priorityDepth, backfillDepth: backfillDepth)
    }

    /// Writes the Core Data rewind cursor. A cursor already on disk is kept, so a
    /// retry after a kill does not move it. Does not call `beginBackfill` and does
    /// not write the HealthKit backfill window.
    private func persistCoreDataRewind(days: Int) {
        guard let disk else { return }
        let existing = disk.loadHistoricalResume()
        let since: Date
        if let existing {
            since = existing
        } else {
            let bounded = HealthIngestHorizon.clamp(days)
            since = Date().addingTimeInterval(-Double(bounded) * 24 * 3600)
            disk.saveHistoricalResume(since)
            disk.saveHistoricalUntil(nil)
            disk.saveDiabetesResume(nil)
            disk.saveRewriteRowsSent(0)
            stateLock.lock()
            historicalUntil = nil
            stateLock.unlock()
        }
        stateLock.lock()
        historicalResume = since
        if existing == nil {
            diabetesResume = nil
            backfillSince = nil
            rewriteRowsSent = 0
            rewriteRowsSavedAt = nil
        }
        stateLock.unlock()
    }

    /// HealthKit-resetting steps only. The next diabetes read starts here and calls
    /// `beginBackfill`. A Core Data-only step uses `persistCoreDataRewind` instead.
    private func rewindCoreDataRead(days: Int) {
        let bounded = HealthIngestHorizon.clamp(days)
        let since = Date().addingTimeInterval(-Double(bounded) * 24 * 3600)
        stateLock.lock()
        backfillSince = min(backfillSince ?? since, since)
        backfillRunning = true
        backfillDayCount = bounded
        backfillWindowStart = since
        backfillRowsSent = 0
        stateLock.unlock()
        saveActiveBackfill()
    }

    /// History tapped Backfill for a year. Uses `HealthIngestHorizon.plan` so a phone
    /// that already covered 90 days reads the older gap, not the whole window.
    /// Does not change payloads, anchors, or the mapping version.
    func startRequestedHorizonBackfill() {
        horizonMigrationLock.lock()
        defer { horizonMigrationLock.unlock() }
        cancelAutomaticHorizonUnlocked()
        guard let disk else { return }
        let hasAnchors = !disk.loadAnchors().isEmpty
        var stored = disk.loadHorizon()
        if stored?.pendingSince != nil {
            stored = HealthIngestHorizon.Record(days: stored?.days ?? HealthIngestHorizon.legacyDays)
        }
        if let current = stored, current.days >= HealthIngestHorizon.days, current.pendingSince == nil, hasAnchors {
            // The year is already recorded. Another tap still reads the gap, not the last 90 days.
            stored = HealthIngestHorizon.Record(days: HealthIngestHorizon.legacyDays)
        }
        let action = HealthIngestHorizon.plan(
            HealthIngestHorizon.Input(
                now: Date(),
                stored: stored,
                backfillBusy: false,
                hasAnchors: hasAnchors
            )
        )
        guard case .start(let since, let until, let days, let record) = action else { return }
        startHorizonRead(since: since, until: until, days: days)
        disk.saveHorizon(record)
    }

    /// Drops a year read that a previous build started on launch. Runs once.
    /// Anchors, uploaded ids, and the mapping version stay. A pass started after
    /// this flag is set is not touched.
    func cancelAutomaticHorizonIfNeeded() {
        horizonMigrationLock.lock()
        defer { horizonMigrationLock.unlock() }
        cancelAutomaticHorizonUnlocked()
    }

    private func cancelAutomaticHorizonUnlocked() {
        guard let disk else { return }
        let horizon = disk.loadHorizon()
        let progress = disk.loadBackfillProgress()
        let action = HealthIngestHorizonMigration.plan(
            HealthIngestHorizonMigration.Input(
                alreadyCancelled: disk.loadAutoHorizonCancelled(),
                horizon: horizon,
                backfillActive: progress?.active ?? false,
                backfillDays: progress?.days ?? 0,
                hasHistoricalResume: disk.loadHistoricalResume() != nil,
                hasHistoricalUntil: disk.loadHistoricalUntil() != nil,
                hasBackfillCursors: !disk.loadCursors().isEmpty
            )
        )
        switch action {
        case .alreadyDone:
            return
        case .clearPending(let record):
            disk.saveHorizon(record)
            disk.saveAutoHorizonCancelled()
        case .markChecked:
            disk.saveAutoHorizonCancelled()
        case .cancelStartedExtension:
            if let health {
                health.resetBackfillCursors()
            } else {
                disk.saveCursors([:])
                disk.saveBackfillUntils([:])
            }
            disk.saveHistoricalResume(nil)
            disk.saveHistoricalUntil(nil)
            disk.saveRewriteRowsSent(0)
            disk.saveHorizon(HealthIngestHorizon.Record(days: HealthIngestHorizon.legacyDays))
            disk.saveBackfillProgress(
                HealthIngestPersistedBackfill(
                    days: 0,
                    windowStart: Date(timeIntervalSince1970: 0),
                    rowsSent: 0,
                    chosenDays: progress?.chosenDays ?? 7,
                    active: false
                )
            )
            stateLock.lock()
            historicalResume = nil
            historicalUntil = nil
            rewriteRowsSent = 0
            rewriteRowsSavedAt = nil
            backfillRunning = false
            backfillDayCount = 0
            backfillWindowStart = nil
            backfillRowsSent = 0
            backfillSince = nil
            healthKitReadOnLastPass = false
            stateLock.unlock()
            disk.saveAutoHorizonCancelled()
        }
    }

    private func startHorizonRead(since: Date, until: Date?, days: Int) {
        guard let health, let disk else { return }
        health.beginBackfill(since: since, until: until, preferences: currentPreferences())
        stateLock.lock()
        let resume = historicalResume
        stateLock.unlock()
        // A Core Data rewrite that is already walking keeps its own cursor.
        // The HealthKit window is still the requested gap.
        if resume == nil {
            disk.saveHistoricalResume(since)
            disk.saveHistoricalUntil(until)
            stateLock.lock()
            historicalResume = since
            historicalUntil = until
            stateLock.unlock()
        }
        stateLock.lock()
        backfillRunning = true
        backfillDayCount = days
        backfillWindowStart = since
        backfillRowsSent = 0
        healthKitReadOnLastPass = false
        stateLock.unlock()
        saveActiveBackfill()
        publishSnapshot(
            depth: status.queueDepth,
            priorityDepth: status.priorityDepth,
            backfillDepth: status.backfillDepth
        )
    }

    private func commit(_ incoming: HealthIngestPreferences) {
        var prefs = incoming
        prefs.deviceID = prefs.normalizedDeviceID
        stateLock.lock()
        storedPreferences = prefs
        stateLock.unlock()
        settingsStore.save(prefs)
        preferences = prefs
        if prefs.enabled {
            scheduleStart()
        } else {
            stop()
        }
        poke()
    }

    private func currentPreferences() -> HealthIngestPreferences {
        stateLock.lock()
        defer { stateLock.unlock() }
        return storedPreferences
    }

    private func observeLifecycle() {
        // The app's NotificationCenter protocol hides Foundation.NotificationCenter.
        Foundation.NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in self?.setActive(false) }
            .store(in: &lifecycle)
        Foundation.NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.setActive(true)
                self?.poke()
            }
            .store(in: &lifecycle)
        // HealthKit reads fail while the phone is locked. Retry as soon as the data is readable
        // instead of waiting out the idle delay.
        Foundation.NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
            .sink { [weak self] _ in
                self?.requestHealthKitRetry()
                self?.poke()
            }
            .store(in: &lifecycle)
        Task { @MainActor [weak self] in
            self?.setActive(UIApplication.shared.applicationState == .active)
        }
    }

    private func setActive(_ active: Bool) {
        stateLock.lock()
        appActive = active
        stateLock.unlock()
    }

    private func currentBudget() -> Budget {
        stateLock.lock()
        defer { stateLock.unlock() }
        return appActive ? .foreground : .background
    }

    private func requestHealthKitRetry() {
        stateLock.withLock { healthKitRetryRequested = true }
    }

    private func takeHealthKitRetryRequest() -> Bool {
        stateLock.withLock {
            let requested = healthKitRetryRequested
            healthKitRetryRequested = false
            return requested
        }
    }

    /// Starts the upload loop on a utility thread. Must not be called on the
    /// main actor: `prepare()` JSON-decodes the on-disk queue and receipts.
    private func scheduleStart() {
        Task.detached(priority: .utility) { [weak self] in
            self?.start()
        }
    }

    private func start() {
        if started {
            ensureLoopRunning()
            refreshObservers()
            return
        }
        let queue: HealthIngestQueue
        do {
            queue = try prepare()
        } catch {
            stateLock.lock()
            lastError = HealthIngestStatus.queueOpenError
            failureKind = .queueOpen
            stateLock.unlock()
            publishSnapshot(depth: 0, priorityDepth: 0)
            warning(.healthKit, "Health Ingest queue failed to open", error: error)
            return
        }
        broadcaster.register(SettingsObserver.self, observer: self)
        broadcaster.register(PreferencesObserver.self, observer: self)
        contentCancellable = CoreDataStack.shared.contentChangePublisher
            .debounce(for: .seconds(20), scheduler: DispatchQueue.global(qos: .utility))
            .sink { [weak self] _ in self?.poke() }
        refreshObservers()
        startConnectivityWatch()
        loopTask = Task.detached(priority: .utility) { [weak self] in
            await self?.run()
        }
        started = true
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let depth = await queue.depth()
            let priorityDepth = await queue.priorityDepth()
            let backfillDepth = await queue.backfillDepth()
            self.publishSnapshot(depth: depth, priorityDepth: priorityDepth, backfillDepth: backfillDepth)
        }
    }

    private func stop() {
        guard started else { return }
        started = false
        loopTask?.cancel()
        loopTask = nil
        contentCancellable?.cancel()
        contentCancellable = nil
        health?.stopObservers()
        stopConnectivityWatch()
        broadcaster.unregister(SettingsObserver.self, observer: self)
        broadcaster.unregister(PreferencesObserver.self, observer: self)
    }

    private func refreshObservers() {
        guard let health else { return }
        let prefs = currentPreferences()
        if prefs.enabled, prefs.requestsHealthData {
            health.startObservers { [weak self] in self?.poke() }
            Task.detached(priority: .utility) { [weak self] in
                await self?.health?.requestAuthorization()
            }
        } else {
            health.stopObservers()
        }
    }

    private func prepare() throws -> HealthIngestQueue {
        if let queue { return queue }
        let disk = try HealthIngestDisk.makeDefault()
        let queue = HealthIngestQueue(disk: disk)
        let health = HealthIngestHealthKitReader(store: healthStore, disk: disk)
        self.disk = disk
        self.queue = queue
        self.health = health
        let persisted = disk.loadStatus()
        stateLock.lock()
        lastSuccess = persisted.lastSuccess
        lastError = persisted.lastError
        failureKind = persisted.failureKind
        diabetesResume = disk.loadDiabetesResume()
        historicalResume = disk.loadHistoricalResume()
        historicalUntil = disk.loadHistoricalUntil()
        rewriteRowsSent = disk.loadRewriteRowsSent()
        stateLock.unlock()
        restoreBackfillProgress()
        return queue
    }

    private func run() async {
        if let queue {
            await queue.reconcileRejectedCount()
            // Older versions queued retention-derived deletions. The only deletions
            // eligible now are replayed from the explicit, acknowledgement-backed outbox.
            await queue.dropTypes([HealthIngestType.deletion])
        }
        await applyMappingUpgradeIfNeeded()
        while !Task.isCancelled {
            let prefs = currentPreferences()
            let configured = HealthIngestOrigin.parse(prefs.baseURL) != nil && settingsStore.hasToken()
            guard prefs.enabled, configured else {
                await wake.wait(seconds: 30)
                continue
            }
            let seen = await wake.current()
            await collectAndSend()
            if Task.isCancelled { return }
            if await wake.current() != seen { continue }
            let failures = consecutiveFailures
            let wait = failures > 0 ? HealthIngestBackoff.delay(afterFailures: failures) : await idleDelay()
            await wake.wait(seconds: wait)
        }
    }

    private func idleDelay() async -> TimeInterval {
        let prefs = currentPreferences()
        let pendingBackfill = health?.hasPendingBackfill(preferences: prefs) ?? false
        let ready: Bool
        if let queue {
            ready = await queue.hasReady()
        } else {
            ready = false
        }
        let activity = lockedActivity()
        if pendingBackfill || ready || activity.catchingUp { return activity.active ? 5 : 30 }
        return 90
    }

    struct FlushOutcome {
        var sentAny: Bool
        var failed: Bool
        /// Trio rows are still queued and were not sendable on this pass.
        var priorityRemaining = false
    }

    /// Shared by the upload pass and tests. A closure that returns true stops the drain.
    private final class FlushMark {
        var sentAny: Bool
        var failed: Bool
        var blocked: Bool

        init(sentAny: Bool, failed: Bool) {
            self.sentAny = sentAny
            self.failed = failed
            blocked = false
        }
    }

    /// Sends already-ready queue items. Must not await HealthKit or a Core Data reread.
    private func flushReadyBatches(
        queue: HealthIngestQueue,
        origin: URL,
        token: String,
        deviceID: String,
        maxBatches: Int
    ) async -> FlushOutcome {
        var sentAny = false
        var failed = false
        var batches = 0
        while batches < maxBatches, !Task.isCancelled {
            let batch = await queue.nextBatch(
                limit: HealthIngestWire.maxBatchRecords,
                maxBytes: HealthIngestWire.maxBatchBytes
            )
            if batch.isEmpty { break }
            let outcome = await send(batch, origin: origin, token: token, queue: queue, deviceID: deviceID)
            batches += 1
            if outcome {
                failed = true
                break
            }
            sentAny = true
        }
        return FlushOutcome(sentAny: sentAny, failed: failed)
    }

    /// Sends ready batches until the Trio lane is empty, a send fails, or the
    /// next ready batch has no Trio row (the rest are waiting out a backoff).
    /// Does not stop at the pass's batch budget. A batch may also carry Health
    /// rows that filled the remainder. Must not await HealthKit or Core Data.
    func flushPriorityUntilDrained(
        queue: HealthIngestQueue,
        sendBatch: ([HealthIngestRecord]) async -> Bool
    ) async -> FlushOutcome {
        var sentAny = false
        var failed = false
        var priorityRemaining = false
        while !Task.isCancelled {
            let depth = await queue.priorityDepth()
            if depth == 0 { break }
            let batch = await queue.nextBatch(
                limit: HealthIngestWire.maxBatchRecords,
                maxBytes: HealthIngestWire.maxBatchBytes
            )
            guard batch.contains(where: { HealthIngestType.isPriorityLane($0.type) }) else {
                priorityRemaining = true
                break
            }
            if await sendBatch(batch) {
                failed = true
                priorityRemaining = await queue.priorityDepth() > 0
                break
            }
            sentAny = true
            let after = await queue.priorityDepth()
            if after >= depth {
                priorityRemaining = after > 0
                break
            }
        }
        return FlushOutcome(sentAny: sentAny, failed: failed, priorityRemaining: priorityRemaining)
    }

    /// Records the latest live G7 snapshot, then drains the Trio lane.
    private func drainPriorityBeforeSlowRead(
        queue: HealthIngestQueue,
        origin: URL,
        token: String,
        deviceID: String,
        enqueue: ([HealthIngestRecord]) async -> Void
    ) async -> FlushOutcome {
        let events = liveCGMRecords()
        if !events.isEmpty {
            await enqueue(events)
        }
        return await flushPriorityUntilDrained(queue: queue) { batch in
            await self.send(batch, origin: origin, token: token, queue: queue, deviceID: deviceID)
        }
    }

    /// Sends `hk_backfill_page` on the existing event lane. A queue miss stays on device
    /// as the same JSON, so the page is still measurable.
    private func uploadBackfillPageLogs(
        health: HealthIngestHealthKitReader,
        queue: HealthIngestQueue,
        disk: HealthIngestDisk
    ) async {
        let logs = health.drainBackfillPageLogs()
        guard !logs.isEmpty else { return }
        let saved = await queue.enqueuePage(logs)
        if !saved.succeeded {
            HealthIngestBackfillPageRecord.storeOnDevice(logs, directory: disk.directory)
        }
    }

    private func collectAndSend() async {
        guard let queue = try? prepare(), let disk, let health else { return }
        let prefs = currentPreferences()
        guard let origin = HealthIngestOrigin.parse(prefs.baseURL), let token = settingsStore.token() else { return }
        if takeHealthKitRetryRequest() { health.retryHealthKitReadsNow() }

        let deletionFailure = await prepareExplicitDeletions(queue: queue, disk: disk)
        // Drain the existing queue first. A hung HealthKit incremental or backfill
        // used to run before any send, so lastSuccess and queue depth could freeze
        // after the first 4-batch flush.
        var sentAny = false
        var failed = false
        let firstFlush = await flushReadyBatches(
            queue: queue,
            origin: origin,
            token: token,
            deviceID: prefs.normalizedDeviceID,
            maxBatches: currentBudget().flushBatches
        )
        sentAny = firstFlush.sentAny
        failed = firstFlush.failed

        let budget = currentBudget()
        var oversized = 0
        var errors: [HealthIngestFailure] = []

        func enqueuePage(_ records: [HealthIngestRecord], fromBackfill: Bool = false) async -> Bool {
            let added = await queue.enqueuePage(records, fromBackfill: fromBackfill)
            oversized += added.oversized
            if added.queued > 0 {
                debug(.healthKit, "Health Ingest queued \(added.queued) records")
            }
            return added.succeeded
        }

        let mark = FlushMark(sentAny: sentAny, failed: failed)
        let settingsActivations = HealthIngestSettingsActivationStore(disk: disk)
        if !failed, !Task.isCancelled {
            // Live G7 fields are logging only. This does not read or write the
            // Core Data rewind cursor. Snapshot before the live window so those
            // glucose rows can pick up the current trend rate.
            let liveEvents = liveCGMRecords()
            if !liveEvents.isEmpty {
                _ = await enqueuePage(liveEvents)
            }
            let now = Date()
            let throttled = budget.minDiabetesInterval > 0
                && (lockedLastDiabetesRead().map { now.timeIntervalSince($0) < budget.minDiabetesInterval } ?? false)
            // HealthKit depth used to skip this read while catching up, so recent glucose
            // and treatments waited behind a backfill. Only this lane's own cap applies.
            let gate = HealthIngestReadGate.decide(
                healthKitDepth: await queue.regularDepth(),
                priorityDepth: await queue.priorityDepth(),
                highWater: budget.backlogHighWater,
                throttled: throttled
            )
            if gate.readDiabetes {
                let devices = resolverDevices()
                let readErrors = await runScheduledDiabetesPass(
                    now: now,
                    chunk: budget.diabetesChunk,
                    read: { spec in
                        let diabetes = await adapter.records(
                            since: spec.since,
                            until: spec.until,
                            preferences: prefs,
                            settings: settingsManager,
                            profiles: profiles,
                            pumpModel: devices.model,
                            supportedBasalRates: devices.rates,
                            liveProfile: self.liveTherapyProfile()
                        )
                        var batch = diabetes.records
                        let batchErrors = diabetes.errors
                        if spec.role != .historical {
                            if prefs.isOn(.loopCycles) {
                                batch.append(contentsOf: timeZoneChange(disk: disk))
                                batch.append(contentsOf: HealthIngestLoopCapture.drainStats())
                                batch.append(contentsOf: HealthIngestLoopCapture.drainProfiles())
                            }
                            batch.append(contentsOf: HealthIngestTherapy.drain(preferences: prefs))
                        }
                        batch.append(contentsOf: settingsActivations.activations(alongside: batch, now: now))
                        return (batch, batchErrors)
                    },
                    onHealthKitBackfill: { since in
                        health.beginBackfill(since: since, preferences: prefs)
                    },
                    enqueueDurably: { records in
                        guard let pending = try? HealthIngestDeletionOutbox.pending(in: disk.directory) else { return false }
                        let eligible = HealthIngestDeletionOutbox.excludingTargets(of: pending, from: records)
                        let saved = await enqueuePage(eligible)
                        if saved {
                            settingsActivations.noteQueued(eligible)
                        }
                        return saved
                    },
                    beforeStoredHistory: { _ in
                        let outcome = await self.drainPriorityBeforeSlowRead(
                            queue: queue,
                            origin: origin,
                            token: token,
                            deviceID: prefs.normalizedDeviceID,
                            enqueue: { records in
                                _ = await enqueuePage(records)
                            }
                        )
                        mark.sentAny = mark.sentAny || outcome.sentAny
                        if outcome.failed { mark.failed = true }
                        return outcome.failed || outcome.priorityRemaining
                    }
                )
                errors.append(contentsOf: readErrors)
                setLastDiabetesRead(now)
            }
            sentAny = mark.sentAny
            failed = mark.failed
            if !failed, !Task.isCancelled {
                // The historical chunk may have queued more Trio rows. Drain them
                // before any HealthKit page.
                let flush = await drainPriorityBeforeSlowRead(
                    queue: queue,
                    origin: origin,
                    token: token,
                    deviceID: prefs.normalizedDeviceID,
                    enqueue: { records in
                        _ = await enqueuePage(records)
                    }
                )
                sentAny = sentAny || flush.sentAny
                failed = failed || flush.failed
                mark.blocked = flush.failed || flush.priorityRemaining
            }
        }
        var attemptedHealthRead = false
        var healthReadMessages: [HealthIngestFailure] = []
        // A failed Trio flush used to skip this whole section, so the day counter
        // sat on "Reading Health samples" while nothing was read. HealthKit still
        // pauses at the lane's high water, and a locked phone still returns the
        // pause line from the reader. Trio rows are not capped or dropped.
        let healthPolicy = HealthIngestCollectPolicy.decide(
            HealthIngestCollectPolicy.Input(
                trioFlushFailed: failed,
                trioRowsWaiting: mark.blocked,
                healthKitDepth: await queue.regularDepth(),
                highWater: budget.backlogHighWater
            )
        )
        if healthPolicy.readHealthKit, !Task.isCancelled {
            attemptedHealthRead = true
            if health.hasPendingBackfill(preferences: prefs) {
                health.backfillAppState = budget.appState
                health.backgroundTimeRemaining = {
                    await MainActor.run { UIApplication.shared.backgroundTimeRemaining }
                }
                healthReadMessages.append(
                    contentsOf: await health.backfill(
                        preferences: prefs,
                        pageLimit: budget.hkPageLimit,
                        maxPages: budget.backfillPages,
                        durableSink: { records in
                            await enqueuePage(records, fromBackfill: true)
                        }
                    )
                )
                await uploadBackfillPageLogs(health: health, queue: queue, disk: disk)
            }
            let locked = healthReadMessages.contains(where: { $0.kind == .paused })
            if !Task.isCancelled, !locked {
                healthReadMessages.append(
                    contentsOf: await health.incremental(
                        preferences: prefs,
                        pageLimit: budget.hkPageLimit,
                        maxPagesPerKind: budget.incrementalPages,
                        durableSink: { records in
                            await enqueuePage(records)
                        }
                    )
                )
            }
        }
        if healthPolicy.flushQueuedHealth, !Task.isCancelled {
            let flush = await flushReadyBatches(
                queue: queue,
                origin: origin,
                token: token,
                deviceID: prefs.normalizedDeviceID,
                maxBatches: max(budget.flushBatches / 2, 1)
            )
            sentAny = sentAny || flush.sentAny
            failed = failed || flush.failed
        }
        applyHealthReadResult(attempted: attemptedHealthRead, failures: healthReadMessages)
        let readProblem = errors.first { $0.kind != .paused } ?? deletionFailure
        if let readProblem {
            setFailure(readProblem)
        }
        if sentAny {
            setLastSuccess(Date())
        }
        if !failed {
            consecutiveFailures = 0
        }
        if oversized > 0 {
            let message = HealthIngestStatus.oversizedError
            setFailure(HealthIngestFailure(kind: .oversized, message: message))
            warning(.healthKit, "Health Ingest \(message)")
        }
        setHealthKitReadHappened(attemptedHealthRead)
        let historyStillOpen = lockedHistoricalResume() != nil && lockedHistoricalUntil() != nil
        storeBackfillRunning(health.hasPendingBackfill(preferences: prefs) || historyStillOpen)
        let depth = await queue.depth()
        let priorityDepth = await queue.priorityDepth()
        let backfillDepth = await queue.backfillDepth()
        publishSnapshot(depth: depth, priorityDepth: priorityDepth, backfillDepth: backfillDepth)
        disk.saveStatus(
            HealthIngestPersistedStatus(
                lastSuccess: lockedSuccess(),
                lastError: lockedError(),
                failureKind: lockedFailureKind()
            )
        )
    }

    /// Returns true when the batch should stop the send loop and back off.
    private func send(
        _ batch: [HealthIngestRecord],
        origin: URL,
        token: String,
        queue: HealthIngestQueue,
        deviceID: String
    ) async -> Bool {
        let envelope = HealthIngestEnvelope(
            schemaVersion: HealthIngestWire.schemaVersion,
            device: HealthIngestDevice(
                id: deviceID,
                app: HealthIngestWire.appName,
                appVersion: HealthIngestAppVersion.current()
            ),
            records: batch
        )
        // Serialization and gzip make many temporary strings and buffers. Drain them
        // before the network wait so only the request body stays alive.
        var encoded: Data?
        var compressed: Data?
        autoreleasepool {
            encoded = try? HealthIngestWire.encodeEnvelope(envelope)
            if let encoded { compressed = HealthIngestWire.gzipIfWorthwhile(encoded) }
        }
        guard let raw = encoded else {
            setFailure(HealthIngestFailure(kind: .encode, message: HealthIngestStatus.encodeError))
            return true
        }
        let background = HealthIngestBackgroundTask()
        await background.begin()
        defer { Task { await background.end() } }

        do {
            let (code, data) = try await client.post(
                origin: origin,
                token: token,
                body: compressed ?? raw,
                gzip: compressed != nil
            )
            if code == 403 {
                noteUpload(.http(code: code, at: Date()))
                setFailure(HealthIngestFailure(kind: .deviceRejected, message: HealthIngestStatus.deviceIdRejectedError))
                _ = await queue.resolve(batch: batch, acks: [], transportFailed: true)
                consecutiveFailures += 1
                return true
            }
            if code == 401 {
                noteUpload(.tokenRejected(at: Date()))
                setFailure(HealthIngestFailure(kind: .tokenRejected, message: HealthIngestStatus.tokenRejectedError))
                _ = await queue.resolve(batch: batch, acks: [], transportFailed: true)
                consecutiveFailures += 1
                return true
            }
            guard code == 200 else {
                noteUpload(.http(code: code, at: Date()))
                setFailure(HealthIngestFailure(kind: .http, message: "The server returned HTTP \(code)."))
                _ = await queue.resolve(batch: batch, acks: [], transportFailed: true)
                consecutiveFailures += 1
                return true
            }
            let acks = try HealthIngestWire.parseAcks(data)
            noteUpload(.succeeded(at: Date()))
            noteAcceptedRows(HealthIngestAck.acceptedRowCount(acks))
            var durableAcks = acks
            if let disk {
                do {
                    try HealthIngestDeletionOutbox.acknowledge(batch: batch, acks: acks, in: disk.directory)
                } catch {
                    // Keep the queued tombstone retryable if retiring the outbox entry
                    // failed. An accepted receipt would otherwise suppress a retry.
                    durableAcks.removeAll { $0.type == HealthIngestType.deletion && $0.status != .rejected }
                    warning(.healthKit, "Health Ingest could not retire an acknowledged deletion", error: error)
                }
            }
            if let reject = await queue.resolve(batch: batch, acks: durableAcks, transportFailed: false) {
                let message = "A record was rejected: \(String(reject.prefix(180)))"
                setFailure(HealthIngestFailure(kind: .recordRejected, message: message))
                warning(.healthKit, "Health Ingest \(message)")
            } else {
                setFailure(nil)
            }
            return false
        } catch let error as HealthIngestWireError where error == .unrecognizedResponse {
            setFailure(HealthIngestFailure(kind: .unreadableResponse, message: HealthIngestStatus.unreadableResponseError))
            _ = await queue.resolve(batch: batch, acks: [], transportFailed: true)
            consecutiveFailures += 1
            return true
        } catch let error as URLError where error.code == .timedOut {
            noteUpload(.timedOut(at: Date()))
            setFailure(HealthIngestFailure(kind: .unreachable, message: Self.networkMessage(error)))
            _ = await queue.resolve(batch: batch, acks: [], transportFailed: true)
            consecutiveFailures += 1
            warning(.healthKit, "Health Ingest upload failed: \(Self.networkMessage(error))")
            return true
        } catch {
            noteUpload(.unreachable(at: Date()))
            setFailure(HealthIngestFailure(kind: .unreachable, message: Self.networkMessage(error)))
            _ = await queue.resolve(batch: batch, acks: [], transportFailed: true)
            consecutiveFailures += 1
            warning(.healthKit, "Health Ingest upload failed: \(Self.networkMessage(error))")
            return true
        }
    }

    /// Reads the live window, then one historical chunk when a Core Data rewind is
    /// in progress, and enqueues each before the next read starts. Returns read errors.
    /// `beginBackfill` runs only from `onHealthKitBackfill`.
    /// `beforeStoredHistory` runs before a historical or HealthKit-window read,
    /// after the live window is already enqueued. Return true to skip that read
    /// and leave the historical cursor where it is.
    func runScheduledDiabetesPass(
        now: Date,
        chunk: TimeInterval,
        read: (HealthIngestDiabetesSchedule.Read) async -> (records: [HealthIngestRecord], errors: [HealthIngestFailure]),
        onHealthKitBackfill: (Date) -> Void,
        enqueue: ([HealthIngestRecord]) async -> Void,
        beforeStoredHistory: ((HealthIngestDiabetesSchedule.Read) async -> Bool)? = nil
    ) async -> [HealthIngestFailure] {
        await runScheduledDiabetesPass(
            now: now,
            chunk: chunk,
            read: read,
            onHealthKitBackfill: onHealthKitBackfill,
            enqueueDurably: { records in
                await enqueue(records)
                return true
            },
            beforeStoredHistory: beforeStoredHistory
        )
    }

    func runScheduledDiabetesPass(
        now: Date,
        chunk: TimeInterval,
        read: (HealthIngestDiabetesSchedule.Read) async -> (records: [HealthIngestRecord], errors: [HealthIngestFailure]),
        onHealthKitBackfill: (Date) -> Void,
        enqueueDurably: ([HealthIngestRecord]) async -> Bool,
        beforeStoredHistory: ((HealthIngestDiabetesSchedule.Read) async -> Bool)? = nil
    ) async -> [HealthIngestFailure] {
        let plan = takeDiabetesPlan(now: now, chunk: chunk)
        var errors: [HealthIngestFailure] = []
        var completed = true
        var startedHealthKitBackfill = false
        let requestedBackfill = plan.healthKitBackfillSince ?? plan.reads.first { $0.role == .healthKitBackfill }?.since
        for (index, spec) in plan.reads.enumerated() {
            if Task.isCancelled {
                completed = false
                break
            }
            if spec.role != .live, let beforeStoredHistory, await beforeStoredHistory(spec) {
                completed = false
                break
            }
            let batch = await read(spec)
            errors.append(contentsOf: batch.errors)
            // Partial reads can still deliver the rows that were fetched, but neither a
            // partial read nor a failed durable write proves this cursor is covered.
            if !Task.isCancelled, !(await enqueueDurably(batch.records)) {
                errors.append(HealthIngestFailure(kind: .queueOpen, message: "Could not save Trio records to the on-device queue."))
            }
            guard !Task.isCancelled, errors.isEmpty else {
                completed = false
                break
            }
            if spec.role == .healthKitBackfill {
                startedHealthKitBackfill = true
                onHealthKitBackfill(spec.since)
            }
            if index == 0, spec.role != .healthKitBackfill, let since = plan.healthKitBackfillSince {
                startedHealthKitBackfill = true
                onHealthKitBackfill(since)
            }
        }
        if completed {
            commitDiabetesPlan(plan)
        } else if !startedHealthKitBackfill, let requestedBackfill {
            restoreBackfillRequest(requestedBackfill)
        }
        return errors
    }

    func currentSnapshot() -> HealthIngestStatus {
        makeSnapshot(depth: 0, priorityDepth: 0)
    }

    private func takeDiabetesPlan(now: Date, chunk: TimeInterval) -> HealthIngestDiabetesSchedule.Plan {
        stateLock.lock()
        let requested = backfillSince
        let resume = diabetesResume
        let historical = historicalResume
        let limit = historicalUntil
        let success = lastSuccess
        if requested != nil { backfillSince = nil }
        stateLock.unlock()
        var plan = HealthIngestDiabetesSchedule.plan(
            now: now,
            chunk: chunk,
            lastLiveSuccess: success,
            backfillRequest: requested,
            diabetesResume: resume,
            historicalResume: historical,
            historicalUntil: limit
        )
        // A leftover single cursor would hide the live window for the rest of the rewind.
        if historical != nil, resume != nil {
            plan.persistDiabetesResume = true
            plan.diabetesResume = nil
        }
        return plan
    }

    /// `takeDiabetesPlan` consumes a backfill request. Put it back when that
    /// Core Data window was not read.
    private func restoreBackfillRequest(_ since: Date) {
        stateLock.lock()
        backfillSince = min(backfillSince ?? since, since)
        stateLock.unlock()
    }

    private func commitDiabetesPlan(_ plan: HealthIngestDiabetesSchedule.Plan) {
        if plan.persistDiabetesResume {
            setDiabetesResume(plan.diabetesResume)
        }
        if plan.persistHistorical {
            setHistoricalResume(plan.historicalResume)
        }
    }

    private func lockedDiabetesResume() -> Date? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return diabetesResume
    }

    private func setDiabetesResume(_ date: Date?) {
        stateLock.lock()
        diabetesResume = date
        stateLock.unlock()
        disk?.saveDiabetesResume(date)
    }

    private func setHistoricalResume(_ date: Date?) {
        stateLock.lock()
        historicalResume = date
        if date == nil {
            historicalUntil = nil
            rewriteRowsSent = 0
            rewriteRowsSavedAt = nil
        }
        stateLock.unlock()
        disk?.saveHistoricalResume(date)
        if date == nil {
            disk?.saveHistoricalUntil(nil)
            disk?.saveRewriteRowsSent(0)
        }
    }

    private func lockedHistoricalResume() -> Date? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return historicalResume
    }

    private func lockedHistoricalUntil() -> Date? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return historicalUntil
    }

    /// NSLock is unavailable directly inside an async function.
    private func lockedActivity() -> (active: Bool, catchingUp: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (appActive, diabetesResume != nil || historicalResume != nil)
    }

    private func lockedLastDiabetesRead() -> Date? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return lastDiabetesRead
    }

    private func setLastDiabetesRead(_ date: Date) {
        stateLock.lock()
        lastDiabetesRead = date
        stateLock.unlock()
    }

    private func setFailure(_ failure: HealthIngestFailure?) {
        stateLock.lock()
        lastError = failure?.message
        failureKind = failure?.kind
        stateLock.unlock()
    }

    /// A locked-device HealthKit failure is the pause line, not a red error.
    /// A later read that is not locked clears that line. Other errors stay.
    /// The display sentence is stored and shown. It is not used to choose the kind.
    func applyHealthReadResult(attempted: Bool, failures: [HealthIngestFailure]) {
        let real = failures.filter { $0.kind != .paused }
        let paused = failures.contains { $0.kind == .paused }
        stateLock.lock()
        if let failure = real.first {
            lastError = failure.message
            failureKind = failure.kind
        } else if paused {
            if lastError == nil || failureKind == .paused {
                lastError = HealthIngestStatus.pausedUntilUnlock
                failureKind = .paused
            }
        } else if attempted, failureKind == .paused {
            lastError = nil
            failureKind = nil
        }
        stateLock.unlock()
    }

    private func setLastSuccess(_ date: Date) {
        stateLock.lock()
        lastSuccess = date
        stateLock.unlock()
        guard var check = settingsStore.loadConnection(), check.kind == .connected else { return }
        let prefs = currentPreferences()
        let url = prefs.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard check.url == url, check.deviceID == prefs.normalizedDeviceID, check.tokenRevision == settingsStore.tokenRevision() else {
            return
        }
        check.testedAt = date
        settingsStore.saveConnection(check)
    }

    /// Records the transport result for the current address and token. A later failure
    /// replaces Connected. Latency is left to `afterUpload`, which keeps it only when known.
    private func noteUpload(_ outcome: HealthIngestUploadOutcome) {
        let prefs = currentPreferences()
        let check = HealthIngestConnectionCheck.afterUpload(
            previous: settingsStore.loadConnection(),
            outcome: outcome,
            url: prefs.baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            deviceID: prefs.normalizedDeviceID,
            tokenRevision: settingsStore.tokenRevision()
        )
        settingsStore.saveConnection(check)
    }

    private func storeBackfillRunning(_ running: Bool) {
        stateLock.lock()
        let startQueued = backfillSince != nil
        let hadWindow = backfillWindowStart != nil
        backfillRunning = running || startQueued
        stateLock.unlock()
        if running {
            recoverMissingBackfillWindow()
            saveActiveBackfill()
        } else if !startQueued, hadWindow {
            clearActiveBackfill()
        }
    }

    private func lockedSuccess() -> Date? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return lastSuccess
    }

    private func lockedError() -> String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return lastError
    }

    private func lockedFailureKind() -> HealthIngestFailureKind? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return failureKind
    }

    /// Server-accepted rows for the pass that is running now. Queued and duplicate rows are not included.
    /// The count is written at most every 30 seconds; the end of the pass flushes it as well.
    /// A Core Data rewrite keeps its own count for the same card.
    private func noteAcceptedRows(_ count: Int) {
        guard count > 0 else { return }
        stateLock.lock()
        var saveBackfill = false
        var saveRewrite = false
        let now = Date()
        if backfillRunning {
            backfillRowsSent += count
            if backfillProgressSavedAt.map({ now.timeIntervalSince($0) >= 30 }) ?? true {
                backfillProgressSavedAt = now
                saveBackfill = true
            }
        }
        if historicalResume != nil {
            rewriteRowsSent += count
            if rewriteRowsSavedAt.map({ now.timeIntervalSince($0) >= 30 }) ?? true {
                rewriteRowsSavedAt = now
                saveRewrite = true
            }
        }
        stateLock.unlock()
        if saveBackfill { saveActiveBackfill() }
        if saveRewrite { saveRewriteRows() }
    }

    private func saveRewriteRows() {
        let count = lockedRewriteRowsSent()
        disk?.saveRewriteRowsSent(count)
    }

    private func lockedRewriteRowsSent() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return rewriteRowsSent
    }

    private func restoreBackfillProgress() {
        guard let health, let disk else { return }
        cancelAutomaticHorizonIfNeeded()
        let stored = disk.loadBackfillProgress()
        let prefs = currentPreferences()
        let resolved = HealthIngestBackfillRestore.resolve(
            stored: stored,
            pending: health.hasPendingBackfill(preferences: prefs),
            earliestCursor: health.oldestPendingCursor(preferences: prefs),
            now: Date()
        )
        stateLock.lock()
        backfillChosenDays = resolved.chosenDays
        backfillDayCount = resolved.active ? resolved.days : 0
        backfillWindowStart = resolved.active ? resolved.windowStart : nil
        backfillRowsSent = resolved.active ? resolved.rowsSent : 0
        if resolved.active { backfillRunning = true }
        stateLock.unlock()
        let choice = resolved.chosenDays
        Task { @MainActor [weak self] in
            self?.backfillDayChoice = choice
        }
        let record = HealthIngestPersistedBackfill(
            days: resolved.days,
            windowStart: resolved.windowStart,
            rowsSent: resolved.rowsSent,
            chosenDays: resolved.chosenDays,
            active: resolved.active
        )
        if resolved.active || stored != nil, stored != record {
            disk.saveBackfillProgress(record)
        }
    }

    private func saveActiveBackfill() {
        guard let disk else { return }
        stateLock.lock()
        let record = HealthIngestPersistedBackfill(
            days: backfillDayCount,
            windowStart: backfillWindowStart ?? Date(),
            rowsSent: backfillRowsSent,
            chosenDays: backfillChosenDays,
            active: true
        )
        backfillProgressSavedAt = Date()
        stateLock.unlock()
        disk.saveBackfillProgress(record)
    }

    private func saveBackfillChoice() {
        guard let disk else { return }
        stateLock.lock()
        let active = backfillWindowStart != nil && backfillRunning
        let record = HealthIngestPersistedBackfill(
            days: active ? backfillDayCount : 0,
            windowStart: backfillWindowStart ?? Date(timeIntervalSince1970: 0),
            rowsSent: active ? backfillRowsSent : 0,
            chosenDays: backfillChosenDays,
            active: active
        )
        stateLock.unlock()
        disk.saveBackfillProgress(record)
    }

    private func clearActiveBackfill() {
        guard let disk else { return }
        stateLock.lock()
        backfillDayCount = 0
        backfillWindowStart = nil
        backfillRowsSent = 0
        let chosen = backfillChosenDays
        stateLock.unlock()
        disk.saveBackfillProgress(
            HealthIngestPersistedBackfill(
                days: 0,
                windowStart: Date(timeIntervalSince1970: 0),
                rowsSent: 0,
                chosenDays: chosen,
                active: false
            )
        )
    }

    /// A pass can be marked running before `backfill(days:)` writes a window: cursors were
    /// restored, or a diabetes catch-up called `beginBackfill`. The earliest cursor is the
    /// same window `HealthIngestBackfillRestore` uses, not the picker's default of 7 days.
    private func recoverMissingBackfillWindow() {
        stateLock.lock()
        let running = backfillRunning
        let missing = backfillDayCount == 0 || backfillWindowStart == nil
        stateLock.unlock()
        guard running, missing, let health else { return }
        let cursor = health.oldestPendingCursor(preferences: currentPreferences())
        guard let cursor else { return }
        let recovered = HealthIngestBackfillProgress.recover(earliestCursor: cursor, now: Date())
        stateLock.lock()
        let stillMissing = backfillDayCount == 0 || backfillWindowStart == nil
        if stillMissing {
            backfillDayCount = recovered.days
            backfillWindowStart = recovered.windowStart
            backfillChosenDays = recovered.days
        }
        stateLock.unlock()
        guard stillMissing else { return }
        saveActiveBackfill()
        let choice = recovered.days
        Task { @MainActor [weak self] in
            self?.backfillDayChoice = choice
        }
    }

    private func backfillProgress(preferences: HealthIngestPreferences) -> HealthIngestBackfillProgress? {
        recoverMissingBackfillWindow()
        stateLock.lock()
        let running = backfillRunning
        let days = backfillDayCount
        let start = backfillWindowStart
        let rows = backfillRowsSent
        let resume = diabetesResume
        let readHealth = healthKitReadOnLastPass
        stateLock.unlock()
        guard running, days > 0, let start else { return nil }
        let cursor = health?.oldestPendingCursor(preferences: preferences)
        let frontier = HealthIngestBackfillProgress.frontier(start: start, cursor: cursor, resume: resume)
        let end = health?.pendingBackfillEnd(preferences: preferences)
        return HealthIngestBackfillProgress.measure(
            start: start,
            frontier: frontier,
            days: days,
            rowsSent: rows,
            phase: HealthIngestBackfillPhase.label(
                uploadsFailing: HealthIngestBackfillPhase.uploadsAreFailing(kind: lockedFailureKind()),
                healthKitReadHappened: readHealth
            ),
            end: end
        )
    }

    func setHealthKitReadHappened(_ happened: Bool) {
        stateLock.lock()
        healthKitReadOnLastPass = happened
        stateLock.unlock()
    }

    private func publishSnapshot(depth: Int, priorityDepth: Int, backfillDepth: Int = 0) {
        let snapshot = makeSnapshot(depth: depth, priorityDepth: priorityDepth, backfillDepth: backfillDepth)
        Task { @MainActor [weak self] in
            self?.status = snapshot
        }
    }

    private func makeSnapshot(depth: Int, priorityDepth: Int, backfillDepth: Int = 0) -> HealthIngestStatus {
        let prefs = currentPreferences()
        let log = disk?.loadRejectLog() ?? HealthIngestRejectLog()
        let readLog = disk?.loadReadErrorLog() ?? HealthIngestReadErrorLog()
        let running = lockedBackfillRunning()
        let frontier = lockedHistoricalResume()
        return HealthIngestStatus(
            lastSuccess: lockedSuccess(),
            lastError: lockedError(),
            failureKind: lockedFailureKind(),
            queueDepth: depth,
            priorityDepth: priorityDepth,
            backfillDepth: backfillDepth,
            failureCount: consecutiveFailures,
            rejectedCount: log.total,
            hasToken: settingsStore.hasToken(),
            backfillRunning: running,
            latestRejectReason: log.latestReason,
            rejectGroups: log.groups(),
            backfill: running ? backfillProgress(preferences: prefs) : nil,
            rewrite: frontier.map { rewriteProgress(frontier: $0) },
            typeReadErrors: health?.readErrors(preferences: prefs) ?? [],
            readErrorEvents: readLog.events,
            backfillChunkSeconds: health?.chunkSpans(preferences: prefs) ?? [:]
        )
    }

    /// Day N of the 90-day Core Data window. The cursor is the frontier; the window is the last 90 days.
    private func rewriteProgress(frontier: Date) -> HealthIngestBackfillProgress {
        let days = HealthIngestMappingUpgrade.steps[HealthIngestWire.mappingVersion]?.rewindCoreDataDays ?? 90
        let start = Date().addingTimeInterval(-Double(days) * 24 * 3600)
        return HealthIngestBackfillProgress.measure(
            start: start,
            frontier: frontier,
            days: days,
            rowsSent: lockedRewriteRowsSent(),
            phase: HealthIngestStatus.rewritingPhase
        )
    }

    private func lockedBackfillRunning() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return backfillRunning
    }

    /// Reads the current G7 manager, if this process has one. Pairing codes,
    /// shared keys, and Share credentials are not copied.
    private func liveCGMRecords() -> [HealthIngestRecord] {
        guard let glucose = container.resolve(FetchGlucoseManager.self),
              let manager = glucose.cgmManager as? G7CGMManager
        else { return [] }
        return HealthIngestLiveCGM.observe(HealthIngestLiveCGM.snapshot(from: manager))
    }

    /// Read-only. These are the files the loop already passes to oref.
    private func liveTherapyProfile() -> TrioTherapyProfile? {
        guard let storage = container.resolve(FileStorage.self) else { return nil }
        return HealthIngestLiveProfile.read(storage)
    }

    private func resolverDevices() -> (model: String?, rates: [Double]) {
        guard let devices = container.resolve(DeviceDataManager.self) else { return (nil, []) }
        let model = devices.pumpName.value.trimmingCharacters(in: .whitespacesAndNewlines)
        return (model.isEmpty ? nil : model, devices.pumpManager?.supportedBasalRates ?? [])
    }

    private func timeZoneChange(disk: HealthIngestDisk) -> [HealthIngestRecord] {
        let current = TimeZone.current.identifier
        let previous = disk.loadTimeZone()
        disk.saveTimeZone(current)
        guard let previous, previous != current else { return [] }
        let now = Date()
        return [
            HealthIngestRecord(
                type: HealthIngestType.tzChange,
                id: "tz:\(HealthIngestTime.string(from: now))",
                start: now,
                end: nil,
                tz: current,
                payload: .object([
                    "from": .string(previous),
                    "to": .string(current),
                    "at": .string(HealthIngestTime.string(from: now))
                ])
            )
        ]
    }

    func prepareExplicitDeletions(queue: HealthIngestQueue, disk: HealthIngestDisk) async -> HealthIngestFailure? {
        do {
            let pending = try HealthIngestDeletionOutbox.pending(in: disk.directory)
            guard !pending.isEmpty else { return nil }
            if await queue.discardSuperseded(by: pending), await queue.enqueue(pending) {
                return nil
            }
        } catch {
            warning(.healthKit, "Health Ingest could not read explicit deletions", error: error)
        }
        return HealthIngestFailure(kind: .queueOpen, message: "Could not stage explicit deletions in the on-device queue.")
    }

    /// Restarts the upload loop if it exited while the service was still enabled.
    private func ensureLoopRunning() {
        if let loopTask, !loopTask.isCancelled { return }
        loopTask = Task.detached(priority: .utility) { [weak self] in
            await self?.run()
        }
    }

    private func poke() {
        if started {
            ensureLoopRunning()
        }
        Task { await wake.signal() }
    }

    /// `NWPathMonitor` calls this on every path update, including the current path at start.
    /// A change to satisfied interrupts the upload backoff. An unsatisfied path does not.
    func noteNetworkPath(satisfied: Bool) {
        guard satisfied else { return }
        stateLock.lock()
        networkWakeCount += 1
        stateLock.unlock()
        poke()
    }

    private func startConnectivityWatch() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            self?.noteNetworkPath(satisfied: HealthIngestConnectivity.shouldWake(path.status))
        }
        monitor.start(queue: pathQueue)
        pathMonitor = monitor
    }

    private func stopConnectivityWatch() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private static func networkMessage(_ error: Error) -> String {
        if let urlError = error as? URLError {
            return "Could not reach the server (code \(urlError.code.rawValue))."
        }
        return "Could not reach the server."
    }
}

extension HealthIngestUploader: SettingsObserver {
    func settingsDidChange(_: TrioSettings) { poke() }
}

extension HealthIngestUploader: PreferencesObserver {
    func preferencesDidChange(_: Preferences) { poke() }
}

enum HealthIngestConnectivity {
    /// A path that can carry packets. `requiresConnection` still cannot, so it does not wake the loop.
    static func shouldWake(_ status: NWPath.Status) -> Bool {
        status == .satisfied
    }
}

struct HealthIngestClient {
    var session: URLSession

    init(session: URLSession = HealthIngestClient.makeSession()) {
        self.session = session
    }

    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 45
        configuration.timeoutIntervalForResource = 60
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }

    func post(origin: URL, token: String, body: Data, gzip: Bool) async throws -> (Int, Data) {
        guard let url = HealthIngestWire.endpoint(origin, path: HealthIngestWire.ingestPath) else {
            throw HealthIngestWireError.invalidOrigin
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(HealthIngestWire.authorizationValue(token: token), forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if gzip {
            request.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
        }
        request.httpBody = body
        return try await perform(request)
    }

    func status(origin: URL, token: String) async throws -> Int {
        guard let url = HealthIngestWire.endpoint(origin, path: HealthIngestWire.statusPath) else {
            throw HealthIngestWireError.invalidOrigin
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(HealthIngestWire.authorizationValue(token: token), forHTTPHeaderField: "Authorization")
        let (code, _) = try await perform(request)
        return code
    }

    private func perform(_ request: URLRequest) async throws -> (Int, Data) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (http.statusCode, data)
    }
}

private final class HealthIngestBackgroundTask {
    private var id: UIBackgroundTaskIdentifier = .invalid

    @MainActor func begin() {
        guard id == .invalid else { return }
        id = UIApplication.shared.beginBackgroundTask(withName: "HealthIngest") { [weak self] in
            Task { @MainActor in self?.end() }
        }
    }

    @MainActor func end() {
        guard id != .invalid else { return }
        let ending = id
        id = .invalid
        UIApplication.shared.endBackgroundTask(ending)
    }
}

private actor HealthIngestWake {
    private var generation = 0

    func signal() { generation += 1 }

    func current() -> Int { generation }

    func wait(seconds: TimeInterval) async {
        let start = generation
        let steps = max(Int(seconds * 2), 1)
        for _ in 0 ..< steps {
            if Task.isCancelled || generation != start { return }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }
}

import Foundation
import HealthKit
import UIKit

enum HealthIngestSleep {
    /// Server stages. Apple's finer values collapse onto this set.
    static func stage(hkValue: Int) -> String {
        switch HKCategoryValueSleepAnalysis(rawValue: hkValue) {
        case .asleep,
             .asleepUnspecified:
            return "asleep"
        case .asleepCore: return "core"
        case .asleepDeep: return "deep"
        case .asleepREM: return "rem"
        case .awake: return "awake"
        case .inBed: return "inBed"
        default: return "asleep"
        }
    }
}

/// `HKInsulinDeliveryReason` as the ingest enum. Absent or unrecognized values stay nil.
enum HealthIngestInsulinDeliveryReason: String, Equatable {
    case basal
    case bolus

    static func mapped(_ reason: HKInsulinDeliveryReason) -> Self? {
        switch reason {
        case .basal: return .basal
        case .bolus: return .bolus
        @unknown default: return nil
        }
    }
}

/// A query that hit the reader's timeout. Not an `HKError` code.
enum HealthIngestBackfillErrorCode {
    static let timedOut = 1_001
}

/// One HealthKit type's backfill cursor. A finished type keeps its cursor and sets
/// `completed`, so it is not the same as a type whose cursor is still moving.
/// `windowStart` is the earliest start this type was asked to cover.
/// `coveredUntil` is the exclusive end already read. `readThroughNow` means that
/// read had no end. Older files omit these and they stay unknown.
struct HealthIngestTypeBackfillState: Codable, Equatable {
    var cursor: Date?
    var lastPageSize: Int?
    var lastErrorCode: Int?
    var completed: Bool
    var windowStart: Date? = nil
    var coveredUntil: Date? = nil
    var readThroughNow: Bool? = nil
}

struct HealthIngestBackfillStateFile: Codable, Equatable {
    var version: Int
    var types: [String: HealthIngestTypeBackfillState]
}

/// Version 1 is the cursors file alone: a missing cursor meant the type was finished,
/// including when a short page had not reached the query's end. Version 2 keeps a
/// typed row per type and does not treat a short page as finished. Version 2 also
/// reopened those finished types at the window start and dropped their end bound,
/// so a later read could span the whole year. Version 3 keeps a type that already
/// finished its bound, and puts a known bound back on a type that was reopened
/// with no end and has not read a page since.
enum HealthIngestBackfillStateMigration {
    static let currentVersion = 3

    struct Input: Equatable {
        var legacyCursors: [String: Date]
        var readTypes: [String]
        var progress: HealthIngestPersistedBackfill?
        var horizonDays: Int?
        var now: Date
        var untils: [String: Date] = [:]
        var historicalUntil: Date? = nil
        var storedVersion: Int? = nil
        var storedTypes: [String: HealthIngestTypeBackfillState] = [:]
    }

    struct Output: Equatable {
        var version: Int
        var types: [String: HealthIngestTypeBackfillState]
        var untils: [String: Date]
    }

    /// Current files are returned as stored. Version 2 is repaired in place.
    /// Older files keep a legacy cursor, and a missing cursor is re-checked from
    /// the window start. A re-check uses a known pass bound when one is stored,
    /// and does not move a cursor that is already past the window start.
    /// A fresh install has no window and is left empty.
    static func plan(_ input: Input) -> Output {
        if let version = input.storedVersion, version >= currentVersion {
            return Output(version: version, types: input.storedTypes, untils: input.untils)
        }
        if let version = input.storedVersion, version >= 2 {
            let repaired = repair(input)
            return Output(version: currentVersion, types: repaired.types, untils: repaired.untils)
        }
        return migrateLegacy(input)
    }

    /// A type reopened at the window start, with no end and no successful page,
    /// gets the pass bound when one is known. Its cursor stays where it is.
    static func repair(_ input: Input) -> (types: [String: HealthIngestTypeBackfillState], untils: [String: Date]) {
        var types = input.storedTypes
        var untils = input.untils
        guard let window = windowStart(input.progress) else { return (types, untils) }
        guard let bound = passBound(untils: untils, historicalUntil: input.historicalUntil, earliest: window) else {
            return (types, untils)
        }
        for (recordType, state) in types {
            guard isStuckReopen(state, windowStart: window, until: untils[recordType]) else { continue }
            untils[recordType] = bound
            var updated = state
            if updated.windowStart == nil {
                updated.windowStart = window
            }
            types[recordType] = updated
        }
        return (types, untils)
    }

    static func isStuckReopen(_ state: HealthIngestTypeBackfillState, windowStart: Date, until: Date?) -> Bool {
        guard !state.completed, until == nil, state.lastPageSize == nil, let cursor = state.cursor else {
            return false
        }
        return abs(cursor.timeIntervalSince(windowStart)) < 1
    }

    /// The latest known end that is still after the cursor. A missing bound stays missing.
    static func passBound(untils: [String: Date], historicalUntil: Date?, earliest: Date?) -> Date? {
        let known = untils.values.max() ?? historicalUntil
        guard let known else { return nil }
        if let earliest, known <= earliest { return nil }
        return known
    }

    private static func windowStart(_ progress: HealthIngestPersistedBackfill?) -> Date? {
        guard let progress, progress.windowStart.timeIntervalSince1970 > 0 else { return nil }
        return progress.windowStart
    }

    private static func migrateLegacy(_ input: Input) -> Output {
        let resume = resumeCursor(input)
        var types: [String: HealthIngestTypeBackfillState] = [:]
        var reopened: [String] = []
        for recordType in input.readTypes {
            if let cursor = input.legacyCursors[recordType] {
                types[recordType] = HealthIngestTypeBackfillState(
                    cursor: cursor,
                    lastPageSize: nil,
                    lastErrorCode: nil,
                    completed: false
                )
            } else if let resume {
                types[recordType] = HealthIngestTypeBackfillState(
                    cursor: resume,
                    lastPageSize: nil,
                    lastErrorCode: nil,
                    completed: false,
                    windowStart: resume
                )
                reopened.append(recordType)
            }
        }
        var untils = input.untils
        if let bound = passBound(untils: input.untils, historicalUntil: input.historicalUntil, earliest: resume) {
            for recordType in reopened where untils[recordType] == nil {
                untils[recordType] = bound
            }
        }
        return Output(version: currentVersion, types: types, untils: untils)
    }

    /// Where a type with no saved cursor should be read from again.
    /// An in-progress pass uses its window start, else the earliest cursor's window.
    /// A recorded year with no cursors left is read from the start of that year.
    /// A 90-day horizon, or a picker value with no pass, does not start a read.
    static func resumeCursor(_ input: Input) -> Date? {
        if let progress = input.progress, progress.active, progress.windowStart.timeIntervalSince1970 > 0 {
            return progress.windowStart
        }
        if let earliest = input.legacyCursors.values.min() {
            return HealthIngestBackfillProgress.recover(earliestCursor: earliest, now: input.now).windowStart
        }
        if let days = input.horizonDays, days >= HealthIngestHorizon.days {
            return input.now.addingTimeInterval(-Double(days) * 24 * 3600)
        }
        return nil
    }
}

/// Whether `beginBackfill` should read a type again. A finished type whose stored
/// window already includes the request is left alone. A larger request reads the
/// part that was not covered, and does not move the cursor past samples that
/// have not been read.
enum HealthIngestBackfillWindow {
    struct Read: Equatable {
        var cursor: Date
        var until: Date?
        var windowStart: Date
        var coveredUntil: Date?
        var readThroughNow: Bool?
    }

    struct Finished: Equatable {
        var coveredUntil: Date?
        var readThroughNow: Bool?
        var queryUntil: Date?
    }

    /// Nil when the type already covers `[since, until)` and must not be queried.
    static func read(for state: HealthIngestTypeBackfillState, since: Date, until: Date?) -> Read? {
        if covers(state, since: since, until: until) {
            return nil
        }
        if state.completed, let start = state.windowStart, since < start, endIsInside(state, until: until) {
            let gapEnd = until.map { min($0, start) } ?? start
            return Read(
                cursor: since,
                until: gapEnd,
                windowStart: since,
                coveredUntil: state.readThroughNow == true ? nil : state.coveredUntil,
                readThroughNow: state.readThroughNow
            )
        }
        let cursor: Date
        if let pending = state.completed ? nil : state.cursor {
            cursor = min(pending, since)
        } else {
            cursor = since
        }
        let preserve = !state.completed
        return Read(
            cursor: cursor,
            until: until,
            windowStart: min(state.windowStart ?? since, since),
            coveredUntil: preserve ? state.coveredUntil : nil,
            readThroughNow: preserve ? state.readThroughNow : nil
        )
    }

    static func covers(_ state: HealthIngestTypeBackfillState, since: Date, until: Date?) -> Bool {
        guard state.completed, let start = state.windowStart, since >= start else { return false }
        if state.readThroughNow == true { return true }
        guard let covered = state.coveredUntil else { return false }
        guard let until else { return false }
        return until <= covered
    }

    static func finish(state: HealthIngestTypeBackfillState, queryUntil: Date?) -> Finished {
        if state.readThroughNow == true {
            return Finished(coveredUntil: nil, readThroughNow: true, queryUntil: nil)
        }
        if let covered = state.coveredUntil, let queryUntil, covered > queryUntil {
            return Finished(coveredUntil: covered, readThroughNow: nil, queryUntil: covered)
        }
        if queryUntil == nil {
            return Finished(coveredUntil: nil, readThroughNow: true, queryUntil: nil)
        }
        return Finished(coveredUntil: queryUntil, readThroughNow: nil, queryUntil: queryUntil)
    }

    private static func endIsInside(_ state: HealthIngestTypeBackfillState, until: Date?) -> Bool {
        if state.readThroughNow == true { return true }
        guard let covered = state.coveredUntil else { return false }
        guard let until else { return false }
        return until <= covered
    }
}

/// One HealthKit query's date window. Workouts are read in fixed chunks so a
/// page is never a whole-year predicate. Other types keep a single end bound.
enum HealthIngestBackfillPage {
    static let workoutChunk: TimeInterval = 7 * 24 * 3600

    struct Query: Equatable {
        var end: Date?
        /// An empty result finishes the type. A workout chunk that ends sooner advances.
        var emptyFinishesType: Bool
        /// Cursor after an empty chunk that is not the end of the type.
        var emptyAdvance: Date?
    }

    static func query(recordType: String, cursor: Date, until: Date?, now: Date) -> Query {
        guard recordType == HealthIngestType.workout else {
            return Query(end: until, emptyFinishesType: true, emptyAdvance: nil)
        }
        let chunkEnd = cursor.addingTimeInterval(workoutChunk)
        let end = until.map { min(chunkEnd, $0) } ?? min(chunkEnd, now)
        let finishes = until.map { end >= $0 } ?? (end >= now)
        return Query(end: end, emptyFinishesType: finishes, emptyAdvance: finishes ? nil : end)
    }
}

/// Reads HealthKit samples for the uploader. Tests substitute a scripted implementation.
protocol HealthIngestHealthKitQuerying: AnyObject {
    func samples(
        type: HKSampleType,
        predicate: NSPredicate,
        limit: Int,
        timeout: TimeInterval
    ) async throws -> [HKSample]

    func anchored(
        type: HKSampleType,
        predicate: NSPredicate?,
        anchor: HKQueryAnchor?,
        limit: Int,
        timeout: TimeInterval
    ) async throws -> (samples: [HKSample], anchor: HKQueryAnchor?)
}

enum HealthIngestProtectedData {
    /// `HKErrorDatabaseInaccessible`. The app's own `HKError` enum hides HealthKit's type,
    /// so the code is named here. Apple assigns it 6.
    static let databaseInaccessibleCode = 6

    /// The device is locked, so this page was not read.
    static func isDatabaseInaccessible(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == HKErrorDomain && nsError.code == databaseInaccessibleCode
    }
}

/// Incremental HealthKit reads. Anchors persist on disk. The first sync is one day; older samples
/// come from an explicit backfill, paged so a long history does not run as one radio burst.
final class HealthIngestHealthKitReader {
    static let queryTimeout: TimeInterval = 30
    /// Workouts are larger samples and were hitting the 30s limit.
    static let workoutQueryTimeout: TimeInterval = 90

    static func timeout(for recordType: String) -> TimeInterval {
        recordType == HealthIngestType.workout ? workoutQueryTimeout : queryTimeout
    }

    /// The underlying error text, not a generic "could not backfill" line.
    static func pausedFailure() -> HealthIngestFailure {
        HealthIngestFailure(kind: .paused, message: HealthIngestStatus.pausedUntilUnlock)
    }

    static func readFailure(recordType: String, error: Error) -> HealthIngestFailure {
        HealthIngestFailure(kind: .read, message: failureText(recordType: recordType, error: error))
    }

    static func errorCode(_ error: Error) -> Int {
        if error is HealthIngestQueryTimeout {
            return HealthIngestBackfillErrorCode.timedOut
        }
        return (error as NSError).code
    }

    static func failureText(recordType: String, error: Error) -> String {
        if error is HealthIngestQueryTimeout {
            return "\(recordType) timed out"
        }
        let detail = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if detail.isEmpty { return recordType }
        return "\(recordType): \(detail)"
    }

    private let store: HKHealthStore
    private let disk: HealthIngestDisk
    private let queries: HealthIngestHealthKitQuerying
    private let lock = NSLock()
    private var observers: [HKObserverQuery] = []
    private var anchors: [String: HKQueryAnchor] = [:]
    private var states: [String: HealthIngestTypeBackfillState] = [:]
    /// Exclusive end for a gap backfill. Nil reads through now.
    private var untils: [String: Date] = [:]
    private var loaded = false
    /// Nil follows the device lock. Tests set this so a locked read can be simulated.
    var protectedDataOverride: Bool?
    /// Nil uses the clock. Tests pin the migration's "now".
    var backfillStateNow: Date?

    init(store: HKHealthStore, disk: HealthIngestDisk, queries: HealthIngestHealthKitQuerying? = nil) {
        self.store = store
        self.disk = disk
        self.queries = queries ?? HealthIngestHealthStoreQueries(store: store)
    }

    /// False while the iPhone is locked. HealthKit then returns `errorDatabaseInaccessible`.
    private func deviceCanReadProtectedData() async -> Bool {
        if let protectedDataOverride { return protectedDataOverride }
        return await MainActor.run { UIApplication.shared.isProtectedDataAvailable }
    }

    func requestAuthorization() async {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        let types = Set(Self.readTypes().map(\.sampleType) as [HKObjectType])
        guard !types.isEmpty else { return }
        do {
            try await store.requestAuthorization(toShare: [], read: types)
        } catch {
            warning(.healthKit, "Health Ingest HealthKit authorization failed", error: error)
        }
    }

    func startObservers(wake: @escaping () -> Void) {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        stopObservers()
        for kind in Self.readTypes() {
            let query = HKObserverQuery(sampleType: kind.sampleType, predicate: nil) { _, completion, _ in
                wake()
                completion()
            }
            observers.append(query)
            store.execute(query)
            store.enableBackgroundDelivery(for: kind.sampleType, frequency: .hourly) { _, error in
                if let error {
                    warning(.healthKit, "Health Ingest background delivery failed for \(kind.recordType)", error: error)
                }
            }
        }
    }

    func stopObservers() {
        for query in observers {
            store.stop(query)
        }
        observers.removeAll()
        for kind in Self.readTypes() {
            store.disableBackgroundDelivery(for: kind.sampleType) { _, _ in }
        }
    }

    /// `until` stops the read before samples that were already uploaded. Nil reads through now.
    /// A type that already finished this same window keeps its bound and is not read again.
    /// A larger window reads only the part that was not covered.
    func beginBackfill(since: Date, until: Date? = nil, preferences: HealthIngestPreferences) {
        loadIfNeeded()
        lock.lock()
        for kind in Self.readTypes() where preferences.isOn(kind.category) {
            let state = states[kind.recordType] ?? HealthIngestTypeBackfillState(
                cursor: nil,
                lastPageSize: nil,
                lastErrorCode: nil,
                completed: false
            )
            guard let read = HealthIngestBackfillWindow.read(for: state, since: since, until: until) else {
                continue
            }
            states[kind.recordType] = HealthIngestTypeBackfillState(
                cursor: read.cursor,
                lastPageSize: nil,
                lastErrorCode: nil,
                completed: false,
                windowStart: read.windowStart,
                coveredUntil: read.coveredUntil,
                readThroughNow: read.readThroughNow
            )
            untils[kind.recordType] = read.until
        }
        lock.unlock()
        persist()
    }

    func resetBackfillCursors() {
        loadIfNeeded()
        lock.lock()
        states.removeAll()
        untils.removeAll()
        lock.unlock()
        persist()
    }

    func hasPendingBackfill(preferences: HealthIngestPreferences) -> Bool {
        loadIfNeeded()
        lock.lock()
        defer { lock.unlock() }
        return Self.readTypes().contains { kind in
            preferences.isOn(kind.category) && pendingCursor(kind.recordType) != nil
        }
    }

    /// Receives one page of mapped records. The reader never accumulates pages, so at most
    /// one page of `HKSample`s and records is alive at a time.
    typealias PageSink = ([HealthIngestRecord]) async -> Void

    /// Anchored reads, `pageLimit` samples per query and at most `maxPagesPerKind` queries per
    /// type per call. Remaining samples are picked up by the next call because the anchor only
    /// advances past samples that were handed to `sink`. A failed or locked read does not
    /// move the anchor. Returns user-visible errors.
    func incremental(
        preferences: HealthIngestPreferences,
        pageLimit: Int,
        maxPagesPerKind: Int,
        sink: PageSink
    ) async -> [HealthIngestFailure] {
        guard HKHealthStore.isHealthDataAvailable() else { return [] }
        if await deviceCanReadProtectedData() == false {
            return [Self.pausedFailure()]
        }
        loadIfNeeded()
        var errors: [HealthIngestFailure] = []
        for kind in Self.readTypes() where preferences.isOn(kind.category) {
            if Task.isCancelled { break }
            let pageErrors = await anchoredPages(kind: kind, limit: pageLimit, maxPages: maxPagesPerKind, sink: sink)
            errors.append(contentsOf: pageErrors)
            if pageErrors.contains(where: { $0.kind == .paused }) {
                return errors
            }
        }
        return errors
    }

    /// Backfill reads round-robin across types, one `pageLimit` page at a time, `maxPages` pages
    /// in total per call. The cursor for a type only advances after its page went to `sink`.
    /// A failed or locked read leaves that cursor where it is, so the same window is retried.
    func backfill(
        preferences: HealthIngestPreferences,
        pageLimit: Int,
        maxPages: Int,
        sink: PageSink
    ) async -> [HealthIngestFailure] {
        guard HKHealthStore.isHealthDataAvailable() else { return [] }
        if await deviceCanReadProtectedData() == false {
            return [Self.pausedFailure()]
        }
        loadIfNeeded()
        var errors: [HealthIngestFailure] = []
        var skipped: Set<String> = []
        var pages = 0
        while pages < maxPages, !Task.isCancelled {
            var progressed = false
            for kind in Self.readTypes() where preferences.isOn(kind.category) {
                if pages >= maxPages || Task.isCancelled { break }
                if skipped.contains(kind.recordType) { continue }
                guard cursor(for: kind.recordType) != nil else { continue }
                progressed = true
                pages += 1
                if let failure = await backfillOnePage(kind: kind, limit: pageLimit, sink: sink) {
                    errors.append(failure)
                    if failure.kind == .paused {
                        return errors
                    }
                    skipped.insert(kind.recordType)
                }
            }
            if !progressed { break }
        }
        return errors
    }

    private func anchoredPages(kind: SampleKind, limit: Int, maxPages: Int, sink: PageSink) async -> [HealthIngestFailure] {
        var pages = 0
        while pages < maxPages, !Task.isCancelled {
            let existing = anchor(for: kind.recordType)
            let predicate: NSPredicate? = existing == nil
                ? HKQuery.predicateForSamples(withStart: Date().addingTimeInterval(-24 * 3600), end: nil, options: .strictStartDate)
                : nil
            do {
                let page = try await queries.anchored(
                    type: kind.sampleType,
                    predicate: predicate,
                    anchor: existing,
                    limit: limit,
                    timeout: Self.timeout(for: kind.recordType)
                )
                // The phone may have locked while the query was in flight. An empty success
                // in that state must not be treated as "caught up", and a new anchor must
                // not be saved: either one would skip the samples we could not read.
                if await deviceCanReadProtectedData() == false {
                    return [Self.pausedFailure()]
                }
                let count = page.samples.count
                let records = autoreleasepool { page.samples.compactMap { Self.map($0, kind: kind) } }
                if !records.isEmpty { await sink(records) }
                setAnchor(page.anchor, for: kind.recordType)
                persist()
                pages += 1
                if count < limit { break }
            } catch {
                if error is CancellationError || Task.isCancelled { return [] }
                warning(.healthKit, "Health Ingest \(kind.recordType) query failed", error: error)
                if HealthIngestProtectedData.isDatabaseInaccessible(error) {
                    return [Self.pausedFailure()]
                }
                return [Self.readFailure(recordType: kind.recordType, error: error)]
            }
        }
        return []
    }

    /// Returns an error message, or nil when the page was read (or the type had nothing left).
    /// A page shorter than `limit` is not the end of the type. HealthKit can return fewer
    /// samples than requested while later samples still match the predicate, and it does
    /// that without an error. The type is finished only when the query returns no rows
    /// for the rest of the window, or a sample is at or past the query's end bound.
    private func backfillOnePage(kind: SampleKind, limit: Int, sink: PageSink) async -> HealthIngestFailure? {
        guard let cursor = cursor(for: kind.recordType) else { return nil }
        let until = untilDate(for: kind.recordType)
        if let until, cursor >= until {
            savePage(recordType: kind.recordType, cursor: cursor, pageSize: 0, completed: true)
            return nil
        }
        let now = backfillStateNow ?? Date()
        let page = HealthIngestBackfillPage.query(
            recordType: kind.recordType,
            cursor: cursor,
            until: until,
            now: now
        )
        if page.emptyFinishesType, let end = page.end, cursor >= end {
            savePage(recordType: kind.recordType, cursor: cursor, pageSize: 0, completed: true)
            return nil
        }
        let predicate = HKQuery.predicateForSamples(withStart: cursor, end: page.end, options: .strictStartDate)
        do {
            let samples = try await queries.samples(
                type: kind.sampleType,
                predicate: predicate,
                limit: limit,
                timeout: Self.timeout(for: kind.recordType)
            )
            // Same rule as the anchored path: do not finish or advance this cursor unless
            // the page was actually readable. An empty result while locked used to clear it.
            if await deviceCanReadProtectedData() == false {
                recordReadError(recordType: kind.recordType, code: HealthIngestProtectedData.databaseInaccessibleCode)
                return Self.pausedFailure()
            }
            let kept = samples.filter { sample in
                guard let until else { return true }
                return sample.startDate < until
            }
            guard let last = kept.last else {
                if let advance = page.emptyAdvance {
                    savePage(recordType: kind.recordType, cursor: advance, pageSize: samples.count, completed: false)
                } else {
                    savePage(recordType: kind.recordType, cursor: cursor, pageSize: samples.count, completed: true)
                }
                return nil
            }
            let records = autoreleasepool { kept.compactMap { Self.map($0, kind: kind) } }
            if !records.isEmpty { await sink(records) }
            let reachedEnd = until.map { last.startDate >= $0 || kept.count < samples.count } ?? false
            if reachedEnd {
                savePage(recordType: kind.recordType, cursor: cursor, pageSize: samples.count, completed: true)
            } else if last.startDate > cursor {
                savePage(recordType: kind.recordType, cursor: last.startDate, pageSize: samples.count, completed: false)
            } else {
                savePage(
                    recordType: kind.recordType,
                    cursor: last.startDate.addingTimeInterval(1),
                    pageSize: samples.count,
                    completed: false
                )
            }
            return nil
        } catch {
            if error is CancellationError || Task.isCancelled { return nil }
            warning(.healthKit, "Health Ingest \(kind.recordType) backfill failed", error: error)
            recordReadError(recordType: kind.recordType, code: Self.errorCode(error))
            if HealthIngestProtectedData.isDatabaseInaccessible(error) {
                return Self.pausedFailure()
            }
            return Self.readFailure(recordType: kind.recordType, error: error)
        }
    }

    private func cursor(for recordType: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return pendingCursor(recordType)
    }

    /// Caller holds `lock`. A completed type keeps its cursor date and is not pending.
    private func pendingCursor(_ recordType: String) -> Date? {
        guard let state = states[recordType], !state.completed else { return nil }
        return state.cursor
    }

    private func savePage(recordType: String, cursor: Date, pageSize: Int, completed: Bool) {
        updateState(recordType: recordType) { state in
            state.cursor = cursor
            state.lastPageSize = pageSize
            state.lastErrorCode = nil
            state.completed = completed
        }
        persist()
    }

    private func recordReadError(recordType: String, code: Int) {
        updateState(recordType: recordType) { state in
            state.lastErrorCode = code
        }
        persist()
    }

    private func updateState(recordType: String, _ body: (inout HealthIngestTypeBackfillState) -> Void) {
        lock.lock()
        var state = states[recordType] ?? HealthIngestTypeBackfillState(
            cursor: nil,
            lastPageSize: nil,
            lastErrorCode: nil,
            completed: false
        )
        body(&state)
        if state.completed {
            let finished = HealthIngestBackfillWindow.finish(state: state, queryUntil: untils[recordType])
            state.coveredUntil = finished.coveredUntil
            state.readThroughNow = finished.readThroughNow
            untils[recordType] = finished.queryUntil
        }
        states[recordType] = state
        lock.unlock()
    }

    private func untilDate(for recordType: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return untils[recordType]
    }

    func oldestPendingCursor(preferences: HealthIngestPreferences) -> Date? {
        loadIfNeeded()
        lock.lock()
        defer { lock.unlock() }
        let dates = Self.readTypes().compactMap { kind -> Date? in
            guard preferences.isOn(kind.category) else { return nil }
            return pendingCursor(kind.recordType)
        }
        return dates.min()
    }

    /// Pending types that have a read error. The code is the stored `lastErrorCode`.
    func readErrors(preferences: HealthIngestPreferences) -> [HealthIngestTypeReadError] {
        loadIfNeeded()
        lock.lock()
        defer { lock.unlock() }
        return Self.readTypes().compactMap { kind in
            guard preferences.isOn(kind.category) else { return nil }
            guard let state = states[kind.recordType], !state.completed, let code = state.lastErrorCode else {
                return nil
            }
            return HealthIngestTypeReadError(recordType: kind.recordType, code: code)
        }
    }

    /// The exclusive end shared by every pending type. Nil when any pending type
    /// reads through now, so progress keeps the full day count.
    func pendingBackfillEnd(preferences: HealthIngestPreferences) -> Date? {
        loadIfNeeded()
        lock.lock()
        defer { lock.unlock() }
        var ends: [Date] = []
        for kind in Self.readTypes() where preferences.isOn(kind.category) {
            guard pendingCursor(kind.recordType) != nil else { continue }
            guard let until = untils[kind.recordType] else { return nil }
            ends.append(until)
        }
        return ends.max()
    }

    private func loadIfNeeded() {
        lock.lock()
        if loaded {
            lock.unlock()
            return
        }
        loaded = true
        let legacyCursors = disk.loadCursors()
        let storedState = disk.loadBackfillState()
        untils = disk.loadBackfillUntils()
        for (key, data) in disk.loadAnchors() {
            if let anchor = try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data) {
                anchors[key] = anchor
            }
        }
        if let storedState, storedState.version >= HealthIngestBackfillStateMigration.currentVersion {
            states = storedState.types
            lock.unlock()
            return
        }
        let horizon = disk.loadHorizon()
        let horizonDays: Int?
        if let horizon, horizon.pendingSince == nil, horizon.days >= HealthIngestHorizon.days {
            horizonDays = horizon.days
        } else {
            horizonDays = nil
        }
        let output = HealthIngestBackfillStateMigration.plan(
            HealthIngestBackfillStateMigration.Input(
                legacyCursors: legacyCursors,
                readTypes: Self.readTypes().map(\.recordType),
                progress: disk.loadBackfillProgress(),
                horizonDays: horizonDays,
                now: backfillStateNow ?? Date(),
                untils: untils,
                historicalUntil: disk.loadHistoricalUntil(),
                storedVersion: storedState?.version,
                storedTypes: storedState?.types ?? [:]
            )
        )
        states = output.types
        untils = output.untils
        lock.unlock()
        persist()
    }

    private func persist() {
        lock.lock()
        let states = self.states
        let untils = self.untils
        var pending: [String: Date] = [:]
        for (recordType, state) in states where !state.completed {
            if let cursor = state.cursor {
                pending[recordType] = cursor
            }
        }
        var stored: [String: Data] = [:]
        for (key, anchor) in anchors {
            if let data = try? NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true) {
                stored[key] = data
            }
        }
        lock.unlock()
        disk.saveCursors(pending)
        disk.saveBackfillState(
            HealthIngestBackfillStateFile(
                version: HealthIngestBackfillStateMigration.currentVersion,
                types: states
            )
        )
        disk.saveBackfillUntils(untils)
        disk.saveAnchors(stored)
    }

    private func anchor(for key: String) -> HKQueryAnchor? {
        lock.lock()
        defer { lock.unlock() }
        return anchors[key]
    }

    private func setAnchor(_ anchor: HKQueryAnchor?, for key: String) {
        guard let anchor else { return }
        lock.lock()
        anchors[key] = anchor
        lock.unlock()
    }

    private struct SampleKind {
        var recordType: String
        var category: HealthIngestCategory
        var sampleType: HKSampleType
    }

    private static func readTypes() -> [SampleKind] {
        var kinds: [SampleKind] = [
            SampleKind(recordType: HealthIngestType.workout, category: .workouts, sampleType: HKWorkoutType.workoutType())
        ]
        let quantities: [(String, HealthIngestCategory, HKQuantityTypeIdentifier)] = [
            (HealthIngestType.heartRate, .heart, .heartRate),
            (HealthIngestType.restingHR, .heart, .restingHeartRate),
            (HealthIngestType.hrv, .heart, .heartRateVariabilitySDNN),
            (HealthIngestType.activeEnergy, .activity, .activeEnergyBurned),
            (HealthIngestType.exerciseMinutes, .activity, .appleExerciseTime),
            (HealthIngestType.hkGlucose, .appleHealth, .bloodGlucose),
            (HealthIngestType.hkInsulin, .appleHealth, .insulinDelivery),
            (HealthIngestType.hkCarbs, .appleHealth, .dietaryCarbohydrates)
        ]
        for (recordType, category, identifier) in quantities {
            if let type = HKQuantityType.quantityType(forIdentifier: identifier) {
                kinds.append(SampleKind(recordType: recordType, category: category, sampleType: type))
            }
        }
        if let sleep = HKCategoryType.categoryType(forIdentifier: .sleepAnalysis) {
            kinds.append(SampleKind(recordType: HealthIngestType.sleepStage, category: .sleep, sampleType: sleep))
        }
        return kinds
    }

    private static func map(_ sample: HKSample, kind: SampleKind) -> HealthIngestRecord? {
        if let workout = sample as? HKWorkout, kind.recordType == HealthIngestType.workout {
            return mapWorkout(workout)
        }
        if let quantity = sample as? HKQuantitySample {
            return mapQuantity(quantity, recordType: kind.recordType)
        }
        if let category = sample as? HKCategorySample, kind.recordType == HealthIngestType.sleepStage {
            return mapSleep(category)
        }
        return nil
    }

    private static func mapWorkout(_ workout: HKWorkout) -> HealthIngestRecord? {
        guard workout.endDate >= workout.startDate else { return nil }
        var energy: Double?
        if let type = HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned),
           let sum = workout.statistics(for: type)?.sumQuantity()
        {
            energy = sum.doubleValue(for: .kilocalorie())
        }
        var heartRate: Double?
        if let type = HKQuantityType.quantityType(forIdentifier: .heartRate),
           let average = workout.statistics(for: type)?.averageQuantity()
        {
            heartRate = average.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
        }
        let distance = workout.totalDistance.map { $0.doubleValue(for: .meter()) }
        guard let payload = HealthIngestHealthMapping.workoutPayload(
            activity: activityName(workout.workoutActivityType),
            durationSeconds: workout.duration,
            energyKcal: energy,
            distanceMeters: distance,
            avgHeartRate: heartRate,
            workoutActivityType: Int(workout.workoutActivityType.rawValue)
        ) else { return nil }
        return record(
            sample: workout,
            type: HealthIngestType.workout,
            id: workout.uuid.uuidString,
            start: workout.startDate,
            end: workout.endDate,
            payload: payload
        )
    }

    private static func mapQuantity(_ sample: HKQuantitySample, recordType: String) -> HealthIngestRecord? {
        let value: Double
        switch recordType {
        case HealthIngestType.heartRate,
             HealthIngestType.restingHR:
            value = sample.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
        case HealthIngestType.hrv:
            value = sample.quantity.doubleValue(for: HKUnit.secondUnit(with: .milli))
        case HealthIngestType.activeEnergy:
            value = sample.quantity.doubleValue(for: .kilocalorie())
        case HealthIngestType.exerciseMinutes:
            value = sample.quantity.doubleValue(for: .minute())
        case HealthIngestType.hkGlucose,
             HealthIngestType.hkInsulin,
             HealthIngestType.hkCarbs:
            return mapAppleHealthQuantity(sample, recordType: recordType)
        default:
            return nil
        }
        guard let payload = HealthIngestHealthMapping.quantityPayload(recordType: recordType, value: value) else {
            return nil
        }
        guard case .value(let end) = HealthIngestHealthMapping.sampleEnd(
            recordType: recordType,
            start: sample.startDate,
            end: sample.endDate
        ) else { return nil }
        return record(
            sample: sample,
            type: recordType,
            id: sample.uuid.uuidString,
            start: sample.startDate,
            end: end,
            payload: payload
        )
    }

    /// Testable entry for an Apple Health quantity sample. The backfill uses the same function.
    static func record(forQuantity sample: HKQuantitySample, recordType: String) -> HealthIngestRecord? {
        mapQuantity(sample, recordType: recordType)
    }

    private static func mapAppleHealthQuantity(_ sample: HKQuantitySample, recordType: String) -> HealthIngestRecord? {
        let payload: HealthIngestJSON?
        switch recordType {
        case HealthIngestType.hkGlucose:
            let mgdl = sample.quantity.doubleValue(for: HealthIngestHealthMapping.milligramsPerDeciliter)
            payload = HealthIngestHealthMapping.glucosePayload(mgdl: mgdl)
        case HealthIngestType.hkInsulin:
            let units = sample.quantity.doubleValue(for: .internationalUnit())
            payload = HealthIngestHealthMapping.insulinPayload(
                units: units,
                deliveryReason: HealthIngestHealthMapping.insulinDeliveryReason(metadata: sample.metadata),
                wasUserEntered: HealthIngestHealthMapping.wasUserEntered(metadata: sample.metadata)
            )
        case HealthIngestType.hkCarbs:
            let grams = sample.quantity.doubleValue(for: .gram())
            payload = HealthIngestHealthMapping.carbPayload(
                grams: grams,
                wasUserEntered: HealthIngestHealthMapping.wasUserEntered(metadata: sample.metadata)
            )
        default:
            return nil
        }
        guard let payload else { return nil }
        guard case .value(let end) = HealthIngestHealthMapping.sampleEnd(
            recordType: recordType,
            start: sample.startDate,
            end: sample.endDate
        ) else { return nil }
        return record(
            sample: sample,
            type: recordType,
            id: sample.uuid.uuidString,
            start: sample.startDate,
            end: end,
            payload: payload
        )
    }

    private static func mapSleep(_ sample: HKCategorySample) -> HealthIngestRecord? {
        let payload = HealthIngestHealthMapping.sleepPayload(
            hkValue: sample.value,
            sourceBundleIdentifier: sample.sourceRevision.source.bundleIdentifier,
            productType: sample.sourceRevision.productType
        )
        guard case .value(let end) = HealthIngestHealthMapping.sampleEnd(
            recordType: HealthIngestType.sleepStage,
            start: sample.startDate,
            end: sample.endDate
        ) else { return nil }
        return record(
            sample: sample,
            type: HealthIngestType.sleepStage,
            id: sample.uuid.uuidString,
            start: sample.startDate,
            end: end,
            payload: payload
        )
    }

    /// Copies `HKSample.sourceRevision.source` and, when present, `HKDevice`.
    /// Invalid strings are omitted later by `HealthIngestProvenance`; a missing device
    /// leaves the device fields nil.
    private static func record(
        sample: HKSample,
        type: String,
        id: String,
        start: Date,
        end: Date?,
        payload: HealthIngestJSON
    ) -> HealthIngestRecord {
        let source = sample.sourceRevision.source
        let device = sample.device
        return HealthIngestRecord(
            type: type,
            id: id,
            start: start,
            end: end,
            tz: HealthIngestTime.zoneIdentifier,
            payload: payload,
            sourceName: source.name,
            sourceBundleIdentifier: source.bundleIdentifier,
            deviceName: device?.name,
            deviceModel: device?.model,
            deviceManufacturer: device?.manufacturer,
            productType: sample.sourceRevision.productType
        )
    }

    private static func activityName(_ type: HKWorkoutActivityType) -> String {
        switch type {
        case .cycling: return "cycling"
        case .socialDance,
             .cardioDance: return "dance"
        case .elliptical: return "elliptical"
        case .functionalStrengthTraining: return "functionalStrengthTraining"
        case .hiking: return "hiking"
        case .highIntensityIntervalTraining: return "highIntensityIntervalTraining"
        case .mixedCardio: return "mixedCardio"
        case .pilates: return "pilates"
        case .rowing: return "rowing"
        case .running: return "running"
        case .stairClimbing: return "stairClimbing"
        case .swimming: return "swimming"
        case .traditionalStrengthTraining: return "traditionalStrengthTraining"
        case .walking: return "walking"
        case .yoga: return "yoga"
        default:
            // HKWorkoutActivityType.dance is raw value 14. It is deprecated, and older workouts still use it.
            if type.rawValue == 14 { return "dance" }
            return "hkWorkoutActivityType.\(type.rawValue)"
        }
    }
}

/// The production HealthKit queries. A locked-device error is delivered as a thrown error
/// and the new anchor from that callback is ignored, so the reader can leave its cursor alone.
private final class HealthIngestHealthStoreQueries: HealthIngestHealthKitQuerying {
    private let store: HKHealthStore

    init(store: HKHealthStore) {
        self.store = store
    }

    func anchored(
        type: HKSampleType,
        predicate: NSPredicate?,
        anchor: HKQueryAnchor?,
        limit: Int,
        timeout: TimeInterval
    ) async throws -> (samples: [HKSample], anchor: HKQueryAnchor?) {
        let gate = HealthKitQueryGate<(samples: [HKSample], anchor: HKQueryAnchor?)>(store: store)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.setContinuation(continuation)
                let query = HKAnchoredObjectQuery(
                    type: type,
                    predicate: predicate,
                    anchor: anchor,
                    limit: max(limit, 1)
                ) { _, samples, _, newAnchor, error in
                    if let error {
                        gate.finish(.failure(error))
                    } else {
                        gate.finish(.success((samples ?? [], newAnchor)))
                    }
                }
                gate.attach(query)
                gate.startTimeout(seconds: timeout)
            }
        } onCancel: {
            gate.cancel()
        }
    }

    func samples(
        type: HKSampleType,
        predicate: NSPredicate,
        limit: Int,
        timeout: TimeInterval
    ) async throws -> [HKSample] {
        let gate = HealthKitQueryGate<[HKSample]>(store: store)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.setContinuation(continuation)
                let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)
                let query = HKSampleQuery(
                    sampleType: type,
                    predicate: predicate,
                    limit: limit,
                    sortDescriptors: [sort]
                ) { _, samples, error in
                    if let error {
                        gate.finish(.failure(error))
                    } else {
                        gate.finish(.success(samples ?? []))
                    }
                }
                gate.attach(query)
                gate.startTimeout(seconds: timeout)
            }
        } onCancel: {
            gate.cancel()
        }
    }
}



/// Builds HealthKit ingest payloads using the server contract field names.
/// Values are sent as stored; only non-finite numbers are dropped, because JSON cannot represent them.
enum HealthIngestHealthMapping {
    static let source = "healthkit"

    enum SampleEnd: Equatable {
        case drop
        case value(Date?)
    }

    static func quantityPayload(recordType: String, value: Double) -> HealthIngestJSON? {
        guard value.isFinite else { return nil }
        let key: String
        switch recordType {
        case HealthIngestType.heartRate, HealthIngestType.restingHR:
            key = "bpm"
        case HealthIngestType.hrv:
            key = "sdnnMs"
        case HealthIngestType.activeEnergy:
            key = "kcal"
        case HealthIngestType.exerciseMinutes:
            key = "minutes"
        default:
            return nil
        }
        return .object([
            key: .number(value),
            "source": .string(source)
        ])
    }

    /// Milligrams per deciliter, built from HealthKit units. Not parsed from a unit string.
    static let milligramsPerDeciliter: HKUnit = HKUnit.gramUnit(with: .milli)
        .unitDivided(by: .literUnit(with: .deci))

    static func glucosePayload(mgdl: Double) -> HealthIngestJSON? {
        guard mgdl.isFinite else { return nil }
        return .object([
            "mgdl": .number(mgdl),
            "source": .string(source)
        ])
    }

    static func insulinPayload(
        units: Double,
        deliveryReason: HealthIngestInsulinDeliveryReason?,
        wasUserEntered: Bool?
    ) -> HealthIngestJSON? {
        guard units.isFinite else { return nil }
        return .object([
            "units": .number(units),
            "deliveryReason": deliveryReason.map { .string($0.rawValue) } ?? .null,
            "wasUserEntered": wasUserEntered.map { .bool($0) } ?? .null,
            "source": .string(source)
        ])
    }

    static func carbPayload(grams: Double, wasUserEntered: Bool?) -> HealthIngestJSON? {
        guard grams.isFinite else { return nil }
        return .object([
            "grams": .number(grams),
            "wasUserEntered": wasUserEntered.map { .bool($0) } ?? .null,
            "source": .string(source)
        ])
    }

    /// `HKMetadataKeyInsulinDeliveryReason`. A bool, a string, or an unknown raw value is nil.
    static func insulinDeliveryReason(metadata: [String: Any]?) -> HealthIngestInsulinDeliveryReason? {
        guard let metadata, let raw = metadata[HKMetadataKeyInsulinDeliveryReason] else { return nil }
        guard let number = raw as? NSNumber else { return nil }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        guard let reason = HKInsulinDeliveryReason(rawValue: number.intValue) else { return nil }
        return HealthIngestInsulinDeliveryReason.mapped(reason)
    }

    /// `HKMetadataKeyWasUserEntered`. A non-number is nil. The bool is not parsed from text.
    static func wasUserEntered(metadata: [String: Any]?) -> Bool? {
        guard let metadata, let raw = metadata[HKMetadataKeyWasUserEntered] else { return nil }
        guard let number = raw as? NSNumber else { return nil }
        return number.boolValue
    }

    static func workoutPayload(
        activity: String,
        durationSeconds: TimeInterval,
        energyKcal: Double?,
        distanceMeters: Double?,
        avgHeartRate: Double?,
        workoutActivityType: Int
    ) -> HealthIngestJSON? {
        let name = activity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        guard durationSeconds.isFinite else { return nil }
        return .object([
            "activity": .string(name),
            "durationSeconds": .number(durationSeconds),
            "energyKcal": energyKcal.flatMap(HealthIngestPayload.finiteNumber),
            "distanceMeters": distanceMeters.flatMap(HealthIngestPayload.finiteNumber),
            "avgHeartRate": avgHeartRate.flatMap(HealthIngestPayload.finiteNumber),
            "workoutActivityType": .number(Double(workoutActivityType)),
            "source": .string(source)
        ])
    }

    /// `sourceBundleIdentifier` and `productType` are the typed HealthKit source.
    /// A real sleep sample always has a bundle id. `productType` is sent when Apple set one.
    static func sleepPayload(
        hkValue: Int,
        sourceBundleIdentifier: String? = nil,
        productType: String? = nil
    ) -> HealthIngestJSON {
        .object([
            "stage": .string(HealthIngestSleep.stage(hkValue: hkValue)),
            "source": .string(source),
            "sourceBundleIdentifier": HealthIngestProvenance.accepted(sourceBundleIdentifier).map { .string($0) },
            "productType": HealthIngestProvenance.accepted(productType).map { .string($0) }
        ])
    }

    /// Send the sample's own start and end. Interval types still include `end`
    /// when it equals or precedes `start`; the server should accept those timestamps.
    static func sampleEnd(recordType: String, start: Date, end: Date) -> SampleEnd {
        let interval = recordType == HealthIngestType.activeEnergy
            || recordType == HealthIngestType.exerciseMinutes
            || recordType == HealthIngestType.sleepStage
            || recordType == HealthIngestType.workout
            || recordType == HealthIngestType.hkGlucose
            || recordType == HealthIngestType.hkInsulin
            || recordType == HealthIngestType.hkCarbs
        if interval { return .value(end) }
        return .value(end == start ? nil : end)
    }
}

/// Times out and cancels a HealthKit query without resuming its continuation twice.
/// A TaskGroup around the query would still wait for the query task on exit, so
/// the timeout lives here and `store.stop` plus a one-shot resume unblock the caller.
struct HealthIngestQueryTimeout: Error {}

private final class HealthKitQueryGate<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private let store: HKHealthStore
    private var continuation: CheckedContinuation<Value, Error>?
    private var query: HKQuery?
    private var timeoutTask: Task<Void, Never>?
    private var finished = false

    init(store: HKHealthStore) {
        self.store = store
    }

    func setContinuation(_ continuation: CheckedContinuation<Value, Error>) {
        lock.lock()
        if finished {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func attach(_ query: HKQuery) {
        lock.lock()
        if finished {
            lock.unlock()
            store.stop(query)
            return
        }
        self.query = query
        lock.unlock()
        store.execute(query)
    }

    func startTimeout(seconds: TimeInterval) {
        let task = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            } catch {
                return
            }
            self?.finish(.failure(HealthIngestQueryTimeout()))
        }
        lock.lock()
        if finished {
            lock.unlock()
            task.cancel()
            return
        }
        timeoutTask = task
        lock.unlock()
    }

    func cancel() {
        finish(.failure(CancellationError()))
    }

    func finish(_ result: Result<Value, Error>) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        let query = self.query
        self.query = nil
        let timeoutTask = self.timeoutTask
        self.timeoutTask = nil
        lock.unlock()
        timeoutTask?.cancel()
        if let query {
            store.stop(query)
        }
        switch result {
        case .success(let value):
            continuation?.resume(returning: value)
        case .failure(let error):
            continuation?.resume(throwing: error)
        }
    }
}

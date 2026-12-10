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

enum HealthIngestReadMode: String, Codable {
    case incremental
    case backfill
}

/// Keep the predicate unchanged while reusing an anchor. The date cursor is
/// advanced only after this entire half-open interval has been exhausted.
struct HealthIngestBackfillChunkCursor: Codable, Equatable {
    // The disk's ISO8601 dates have millisecond precision. An anchor must
    // retain the exact predicate, even if the device restarts within a chunk.
    var endSeconds: TimeInterval
    var finishesType: Bool
    var anchor: Data?

    var end: Date { Date(timeIntervalSinceReferenceDate: endSeconds) }
}

struct HealthIngestReadRetry: Codable, Equatable {
    var consecutiveFailures: Int
    var notBefore: Date?

    static func failed(after previous: Int, at: Date, locked: Bool) -> Self {
        let failures = min(max(previous, 0), 30) + 1
        return Self(
            consecutiveFailures: failures,
            notBefore: locked ? nil : at.addingTimeInterval(HealthIngestBackoff.delay(afterFailures: failures))
        )
    }

    static func isReady(_ notBefore: Date?, at: Date) -> Bool {
        notBefore.map { $0 <= at } ?? true
    }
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
    /// Seconds the next page reads. Nil uses the type's default chunk.
    /// Files written before this field existed omit it and keep that default.
    var chunkSeconds: TimeInterval? = nil
    /// Successful pages in a row at `chunkSeconds`. Nil is zero. A real timeout clears it.
    /// Every saved page counts, including one that advances inside the window.
    var consecutiveSuccesses: Int? = nil
    /// Failed reads in a row. Nil is zero. A successful page clears it.
    var consecutiveFailures: Int? = nil
    var notBefore: Date? = nil
    var activeChunk: HealthIngestBackfillChunkCursor? = nil
    var cursorSeconds: TimeInterval? = nil
    /// Sample ids already emitted at `cursor`. The next page drops them so a capped
    /// read can start at that instant again without duplicating those rows or
    /// skipping another sample that shares the instant. Nil after a strict advance.
    var boundarySampleIDs: [String]? = nil

    var exactCursor: Date? { cursorSeconds.map(Date.init(timeIntervalSinceReferenceDate:)) ?? cursor }
}

struct HealthIngestIncrementalReadState: Codable, Equatable {
    /// Keep a failed bootstrap's original start until it establishes an anchor.
    var startSeconds: TimeInterval? = nil
    var retry: HealthIngestReadRetry? = nil
    /// Last incremental failure. Nil after a page is saved. Shown with the backfill code.
    var lastErrorCode: Int? = nil
}

struct HealthIngestBackfillStateFile: Codable, Equatable {
    var version: Int
    var types: [String: HealthIngestTypeBackfillState]
    var incremental: [String: HealthIngestIncrementalReadState]? = nil
    /// Keep window bounds and their cursors in the same atomic write.
    var untilSeconds: [String: TimeInterval]? = nil
}

/// Version 1 is the cursors file alone: a missing cursor meant the type was finished,
/// including when a short page had not reached the query's end. Version 2 keeps a
/// typed row per type and does not treat a short page as finished. Version 2 also
/// reopened those finished types at the window start and dropped their end bound,
/// so a later read could span the whole year. Version 3 puts a known bound back on
/// a type reopened with no end, but leaves it pending at the window start even when
/// coverage had already reached that bound. Version 4 resumes at the covered edge,
/// or marks the type finished when that edge has reached the bound. A span with no
/// recorded coverage is still read.
enum HealthIngestBackfillStateMigration {
    static let currentVersion = 4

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

    /// Current files are returned as stored. Version 2 is repaired in place, then
    /// coverage is settled. Older files keep a legacy cursor, and a missing cursor
    /// is re-checked from the window start. A re-check uses a known pass bound when
    /// one is stored, and does not move a cursor that is already past the window
    /// start. A fresh install has no window and is left empty.
    static func plan(_ input: Input) -> Output {
        if let version = input.storedVersion, version >= currentVersion {
            return Output(version: version, types: input.storedTypes, untils: input.untils)
        }
        let base: (types: [String: HealthIngestTypeBackfillState], untils: [String: Date])
        if let version = input.storedVersion, version >= 2 {
            base = repair(input)
        } else {
            let legacy = migrateLegacy(input)
            base = (legacy.types, legacy.untils)
        }
        let settled = settleCoverage(types: base.types, untils: base.untils)
        return Output(version: currentVersion, types: settled.types, untils: settled.untils)
    }

    /// A cursor behind recorded coverage moves to that edge. A type whose coverage
    /// or cursor has reached its end is finished. Coverage that stops short of a
    /// later bound stays pending at that edge. A type with no recorded coverage
    /// keeps its cursor, including one parked at the window start.
    static func settleCoverage(
        types: [String: HealthIngestTypeBackfillState],
        untils: [String: Date]
    ) -> (types: [String: HealthIngestTypeBackfillState], untils: [String: Date]) {
        var types = types
        var untils = untils
        for (recordType, var state) in types {
            let until = untils[recordType]
            if state.readThroughNow != true, let covered = state.coveredUntil, let cursor = state.cursor, cursor < covered {
                state.cursor = covered
            }
            if state.readThroughNow == true {
                state.completed = true
                types[recordType] = state
                continue
            }
            let coveredReached = state.coveredUntil.map { covered in
                until.map { covered >= $0 } ?? false
            } ?? false
            let cursorReached = state.cursor.map { cursor in
                until.map { cursor >= $0 } ?? false
            } ?? false
            if coveredReached || cursorReached {
                state.completed = true
                if let until {
                    let covered = state.coveredUntil.map { max($0, until) } ?? until
                    state.coveredUntil = covered
                    untils[recordType] = covered
                }
            } else if let covered = state.coveredUntil, let until, covered < until {
                state.completed = false
                if state.cursor == nil || (state.cursor ?? covered) < covered {
                    state.cursor = covered
                }
            }
            types[recordType] = state
        }
        return (types, untils)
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
        if let start = state.windowStart, since < start, endIsInside(state, until: until) {
            let gapEnd = until.map { min($0, start) } ?? start
            return Read(
                cursor: since,
                until: gapEnd,
                windowStart: since,
                coveredUntil: state.readThroughNow == true ? nil : state.coveredUntil,
                readThroughNow: state.readThroughNow
            )
        }
        let covered = state.readThroughNow == true ? nil : state.coveredUntil
        let pending = state.completed ? nil : state.exactCursor
        var cursor = pending ?? since
        // Samples from this window's start up to the cursor were already read.
        // An earlier `since` before that start is a real gap and is read from there.
        if since < cursor {
            let start = state.windowStart ?? cursor
            if since < start {
                cursor = since
            }
        }
        if pending == nil, let covered, cursor < covered {
            let start = state.windowStart ?? covered
            if since >= start {
                cursor = covered
            }
        }
        if let until, cursor >= until {
            return nil
        }
        let preserve = !state.completed || covered != nil || state.readThroughNow == true
        return Read(
            cursor: cursor,
            until: until,
            windowStart: min(state.windowStart ?? since, since),
            coveredUntil: preserve ? covered : nil,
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

/// Chunk length and query timeout for one HealthKit type. The reader does not
/// branch on these values. A heavy type uses a short chunk so the page returns
/// inside its timeout. A year of exercise minutes is tens of thousands of rows;
/// six hours of that is one page.
enum HealthIngestBackfillRead {
    struct Spec: Equatable {
        var chunk: TimeInterval
        var timeout: TimeInterval
    }

    /// A type with no row still uses `HealthIngestBackfillPage.query`.
    static let fallback = Spec(chunk: 24 * 3600, timeout: 30)

    static let specs: [String: Spec] = [
        HealthIngestType.workout: Spec(chunk: 7 * 24 * 3600, timeout: 90),
        HealthIngestType.heartRate: Spec(chunk: 6 * 3600, timeout: 30),
        HealthIngestType.restingHR: Spec(chunk: 14 * 24 * 3600, timeout: 30),
        HealthIngestType.hrv: Spec(chunk: 24 * 3600, timeout: 30),
        HealthIngestType.activeEnergy: Spec(chunk: 6 * 3600, timeout: 30),
        HealthIngestType.exerciseMinutes: Spec(chunk: 6 * 3600, timeout: 30),
        HealthIngestType.hkGlucose: Spec(chunk: 6 * 3600, timeout: 30),
        HealthIngestType.hkInsulin: Spec(chunk: 24 * 3600, timeout: 30),
        HealthIngestType.hkCarbs: Spec(chunk: 24 * 3600, timeout: 30),
        HealthIngestType.sleepStage: Spec(chunk: 14 * 24 * 3600, timeout: 30)
    ]

    static func spec(for recordType: String) -> Spec {
        specs[recordType] ?? fallback
    }
}

/// How far a backfill page shrinks or grows its next window.
/// Every type uses this. The floor, the slow-query line, and the grow rule do not
/// depend on the record type. The ceiling is at least a week, and never shorter
/// than the type's own default.
enum HealthIngestBackfillChunk {
    /// Shortest span a shrink may request. A page that still times out stays here and retries.
    static let floor: TimeInterval = 15 * 60
    /// Longest span a type may grow to, unless its default is already longer.
    static let maxSpan: TimeInterval = 7 * 24 * 3600
    /// Sparse fast pages in a row before the span doubles.
    static let successesBeforeGrow = 2
    /// A page under this fraction of the row cap is sparse enough to grow.
    /// 0.6 covers a glucose page of about 134 rows against the 250-row background cap.
    static let growRowFraction = 0.6
    /// A finished page at least this slow shrinks, even though it did not time out.
    static let slowQuery: TimeInterval = 30

    static func ceiling(defaultChunk: TimeInterval) -> TimeInterval {
        max(defaultChunk, maxSpan)
    }

    static func clamped(_ stored: TimeInterval?, defaultChunk: TimeInterval) -> TimeInterval {
        guard let stored, stored > 0 else { return defaultChunk }
        return min(ceiling(defaultChunk: defaultChunk), max(floor, stored))
    }

    /// Half of `current`, but not shorter than `floor`.
    static func shrink(_ current: TimeInterval) -> TimeInterval {
        max(floor, current / 2)
    }

    struct Grown: Equatable {
        var chunk: TimeInterval
        var successes: Int
    }

    /// A capped page or a slow page halves the span and clears the grow streak.
    /// A page under `growRowFraction` of the cap whose query was under `slowQuery`
    /// counts toward doubling, up to `ceiling`. A window shorter than the chunk,
    /// cut off by the bound, keeps the span and the streak: it did not sample a
    /// full chunk. Anything between holds the span and clears the streak.
    static func adjusted(
        current: TimeInterval,
        successes: Int,
        rows: Int,
        limit: Int,
        querySeconds: TimeInterval,
        capped: Bool,
        defaultChunk: TimeInterval,
        clipped: Bool = false
    ) -> Grown {
        let ceiling = ceiling(defaultChunk: defaultChunk)
        let span = min(max(current, floor), ceiling)
        if capped || querySeconds >= slowQuery {
            return Grown(chunk: shrink(span), successes: 0)
        }
        if clipped {
            return Grown(chunk: span, successes: successes)
        }
        let roomy = limit > 0 && Double(rows) < Double(limit) * growRowFraction
        guard roomy else {
            return Grown(chunk: span, successes: 0)
        }
        if span >= ceiling {
            return Grown(chunk: ceiling, successes: 0)
        }
        let next = successes + 1
        guard next >= successesBeforeGrow else {
            return Grown(chunk: span, successes: next)
        }
        return Grown(chunk: min(ceiling, span * 2), successes: 0)
    }
}

/// One HealthKit query's date window. Every type uses this. `chunk` comes from
/// `HealthIngestBackfillRead` and is not chosen inside this function.
enum HealthIngestBackfillPage {
    struct Query: Equatable {
        var end: Date?
        /// An empty result finishes the type when the chunk has reached the bound.
        var emptyFinishesType: Bool
        /// Cursor after an empty chunk that is not the end of the type.
        var emptyAdvance: Date?
    }

    static func query(cursor: Date, until: Date?, now: Date, chunk: TimeInterval) -> Query {
        let chunkEnd = cursor.addingTimeInterval(max(chunk, 1))
        let bound = until ?? now
        let end = min(chunkEnd, bound)
        let finishes = end >= bound
        return Query(end: end, emptyFinishesType: finishes, emptyAdvance: finishes ? nil : end)
    }
}

/// Where the date cursor goes after one sorted page inside a bounded window.
/// A full page does not jump to the window end. It resumes at the last sample's
/// start, skipping ids already emitted there, so a tie at that instant is neither
/// dropped nor uploaded again. A page filled by one instant asks for a larger page
/// before that instant is left behind.
enum HealthIngestHistoricalCursor {
    /// Largest page requested when one instant fills the caller's page.
    static let tiePageCap = 2_000

    struct Mark: Equatable {
        var start: Date
        var id: String
    }

    enum Step: Equatable {
        /// No sample starts in `[cursor, windowEnd)`.
        case finishedWindow
        /// The next page includes this instant again and drops `seen` ids. Earlier instants are done.
        case reread(Date, seen: [String])
        /// The next page starts at this instant. It is strictly after the page that was read.
        case advance(Date)
        /// The page was one instant and still filled `limit`. Ask for `Int` samples next.
        /// `seen` are the ids already emitted while the cursor stays put.
        case largerPage(Int, seen: [String])
    }

    /// `samples` are sorted by start date, earliest first, and are the rows HealthKit
    /// returned before ids already emitted were removed. A short page has every row
    /// in the window, so the next query starts strictly after the last start. A full
    /// page may have been cut inside the last instant, so the next query starts at
    /// that instant and skips the ids returned there.
    static func step(
        cursor: Date,
        windowEnd: Date,
        samples: [Mark],
        limit: Int,
        alreadySeen: [String] = []
    ) -> Step {
        let capped = min(max(limit, 1), tiePageCap)
        guard let last = samples.last else { return .finishedWindow }
        if samples.count < capped {
            return advance(past: last.start, cursor: cursor, windowEnd: windowEnd)
        }
        guard let first = samples.first, first.start < last.start, last.start > cursor else {
            let enlarged = min(tiePageCap, capped * 2)
            let seen = unique(alreadySeen + samples.map(\.id))
            if enlarged > capped {
                return .largerPage(enlarged, seen: seen)
            }
            return advance(past: last.start, cursor: cursor, windowEnd: windowEnd)
        }
        let seen = unique(samples.filter { $0.start == last.start }.map(\.id))
        return .reread(last.start, seen: seen)
    }

    private static func advance(past last: Date, cursor: Date, windowEnd: Date) -> Step {
        let next = Date(timeIntervalSinceReferenceDate: last.timeIntervalSinceReferenceDate.nextUp)
        if next <= cursor || next >= windowEnd { return .finishedWindow }
        return .advance(next)
    }

    private static func unique(_ ids: [String]) -> [String] {
        Array(Set(ids)).sorted()
    }
}

/// How many historical pages one pass may read, and when a background pass should stop.
enum HealthIngestPassBudget {
    /// Historical pages one background pass may start. At most one page per type,
    /// so a lagging type cannot take the pass. The pass also stops when less than
    /// `backgroundTimeReserve` remains, which keeps a slow query from filling this
    /// cap. Five pages of 250 rows leave room for one background incremental page
    /// under the 1500-row pause.
    static let backgroundBackfillPages = 5
    /// Rows in one background HealthKit page. Foreground stays on its own limit.
    static let backgroundPageRowCap = 250
    static let foregroundBackfillPages = 4
    /// Leave this much background time before starting another historical page.
    static let backgroundTimeReserve: TimeInterval = 8

    /// The first page of a pass always starts. Later background pages wait for reserve time.
    static func allowsAnotherHistoricalPage(
        appState: HealthIngestBackfillPageRecord.AppState,
        pagesStarted: Int,
        remaining: TimeInterval
    ) -> Bool {
        guard appState == .background, pagesStarted > 0 else { return true }
        return remaining >= backgroundTimeReserve
    }
}

/// Active time for a HealthKit query timeout. A frozen or backgrounded wait is not a timeout
/// that shrinks the chunk: wall-clock sleep includes time the process was not running.
enum HealthIngestQueryTiming {
    static let slice: TimeInterval = 0.25
    static let sliceNanoseconds: UInt64 = 250_000_000
    /// A slice this much longer than intended means the process was frozen.
    static let suspensionSlack: TimeInterval = 1

    struct Slice: Equatable {
        var intended: TimeInterval
        var wall: TimeInterval
        var backgrounded: Bool
    }

    struct Budget: Equatable {
        var active: TimeInterval = 0
        var suspended = false
        var backgrounded = false
    }

    static func fold(_ budget: Budget, _ slice: Slice) -> Budget {
        var next = budget
        if slice.wall > slice.intended + suspensionSlack {
            next.suspended = true
            return next
        }
        if slice.backgrounded {
            next.backgrounded = true
        }
        next.active += min(max(slice.wall, 0), slice.intended + suspensionSlack)
        return next
    }

    /// The query has used its active budget. Suspension alone does not stop it.
    static func shouldStop(_ budget: Budget, limit: TimeInterval) -> Bool {
        budget.active >= limit
    }

    /// Shrink only for a foreground query that actually ran for the whole budget.
    static func shouldShrink(_ budget: Budget, limit: TimeInterval) -> Bool {
        shouldStop(budget, limit: limit) && !budget.suspended && !budget.backgrounded
    }
}

enum HealthIngestProcessActivity {
    /// True when this process is not the foreground app. Tests can replace it.
    static var isBackgrounded: @Sendable () async -> Bool = {
        await MainActor.run { UIApplication.shared.applicationState != .active }
    }
}

/// The record types `HealthIngestHealthKitReader` backfills, in read order.
struct HealthIngestBackfillKind: Equatable {
    var recordType: String
    var sampleIdentifier: String
}

/// Reads HealthKit samples for the uploader. Tests substitute a scripted implementation.
protocol HealthIngestHealthKitQuerying: AnyObject {
    func anchoredPage(
        type: HKSampleType,
        predicate: NSPredicate?,
        anchor: HKQueryAnchor?,
        limit: Int,
        timeout: TimeInterval
    ) async throws -> HealthIngestAnchoredPage

    /// Sorted by start date, earliest first, at most `limit` samples. Used for
    /// historical chunks. Live reads keep `anchoredPage`.
    func historicalSamples(
        type: HKSampleType,
        predicate: NSPredicate,
        limit: Int,
        timeout: TimeInterval
    ) async throws -> [HKSample]
}

struct HealthIngestAnchoredPage {
    var samples: [HKSample]
    var anchor: HKQueryAnchor?
    var deletedCount: Int

    var isEmpty: Bool { samples.isEmpty && deletedCount == 0 }
}

enum HealthIngestProtectedData {
    /// `HKErrorDatabaseInaccessible`. The app's own `HKError` enum hides HealthKit's type,
    /// so the code is named here. Apple assigns it 6.
    static let databaseInaccessibleCode = 6
    static let errorDomain = HKErrorDomain

    /// The device is locked, so this page was not read.
    static func isDatabaseInaccessible(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == HKErrorDomain && nsError.code == databaseInaccessibleCode
    }
}

/// Incremental HealthKit reads. Anchors persist on disk. The first sync is one day; older samples
/// come from an explicit backfill, paged so a long history does not run as one radio burst.
final class HealthIngestHealthKitReader {
    static func timeout(for recordType: String) -> TimeInterval {
        HealthIngestBackfillRead.spec(for: recordType).timeout
    }

    static func backfillKinds() -> [HealthIngestBackfillKind] {
        readTypes().map {
            HealthIngestBackfillKind(recordType: $0.recordType, sampleIdentifier: $0.sampleType.identifier)
        }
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
    private var incrementalStates: [String: HealthIngestIncrementalReadState] = [:]
    /// Next historical page size when one instant filled the last page. Not persisted.
    private var tiePageLimits: [String: Int] = [:]
    private var windowGeneration: [String: UUID] = [:]
    /// Exclusive end for a gap backfill. Nil reads through now.
    private var untils: [String: Date] = [:]
    private var loaded = false
    /// Nil follows the device lock. Tests set this so a locked read can be simulated.
    var protectedDataOverride: Bool?
    /// Nil uses the clock. Tests pin the reader's "now".
    var backfillStateNow: Date?
    /// Foreground unless the uploader is on the background budget. Tests set this.
    var backfillAppState: HealthIngestBackfillPageRecord.AppState = .foreground
    /// Remaining iOS background time. The default reads the device. Tests pin it.
    var backgroundTimeRemaining: @Sendable () async -> TimeInterval = {
        await MainActor.run { UIApplication.shared.backgroundTimeRemaining }
    }
    private var pageLogRecords: [HealthIngestRecord] = []
    private var now: Date { backfillStateNow ?? Date() }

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
            if !state.completed, state.exactCursor == read.cursor, state.windowStart == read.windowStart,
               untils[kind.recordType] == read.until
            {
                continue
            }
            windowGeneration[kind.recordType] = UUID()
            states[kind.recordType] = HealthIngestTypeBackfillState(
                cursor: read.cursor,
                lastPageSize: nil,
                lastErrorCode: nil,
                completed: false,
                windowStart: read.windowStart,
                coveredUntil: read.coveredUntil,
                readThroughNow: read.readThroughNow,
                chunkSeconds: state.chunkSeconds,
                consecutiveSuccesses: state.consecutiveSuccesses,
                cursorSeconds: read.cursor.timeIntervalSinceReferenceDate,
                boundarySampleIDs: state.exactCursor == read.cursor ? state.boundarySampleIDs : nil
            )
            untils[kind.recordType] = read.until
        }
        persistLocked()
        lock.unlock()
    }

    func resetBackfillCursors() {
        loadIfNeeded()
        lock.lock()
        states.removeAll()
        untils.removeAll()
        windowGeneration.removeAll()
        persistLocked()
        lock.unlock()
    }

    /// Manual sync or a protected-data unlock may retry without waiting for the
    /// scheduled time. Keep the failure streak until that type and mode succeeds.
    func retryHealthKitReadsNow() {
        loadIfNeeded()
        lock.lock()
        defer { lock.unlock() }
        var changed = false
        for key in Array(states.keys) where states[key]?.notBefore != nil {
            states[key]?.notBefore = nil
            changed = true
        }
        for key in Array(incrementalStates.keys) where incrementalStates[key]?.retry?.notBefore != nil {
            incrementalStates[key]?.retry?.notBefore = nil
            changed = true
        }
        if changed { persistLocked() }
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
    typealias PageSink = ([HealthIngestRecord]) async -> Bool

    /// Anchored reads, `pageLimit` samples per query and at most `maxPagesPerKind` queries per
    /// type per call. Remaining samples are picked up by the next call because the anchor only
    /// advances past samples that were handed to `sink`. A failed or locked read does not
    /// move the anchor. Returns user-visible errors.
    func incremental(
        preferences: HealthIngestPreferences,
        pageLimit: Int,
        maxPagesPerKind: Int,
        durableSink: PageSink
    ) async -> [HealthIngestFailure] {
        guard HKHealthStore.isHealthDataAvailable() else { return [] }
        if await deviceCanReadProtectedData() == false {
            return [Self.pausedFailure()]
        }
        loadIfNeeded()
        var errors: [HealthIngestFailure] = []
        for kind in Self.readTypes() where preferences.isOn(kind.category) {
            if Task.isCancelled { break }
            let pageErrors = await anchoredPages(kind: kind, limit: pageLimit, maxPages: maxPagesPerKind, sink: durableSink)
            errors.append(contentsOf: pageErrors)
            if pageErrors.contains(where: { $0.kind == .paused }) {
                return errors
            }
        }
        return errors
    }

    /// One page from the oldest pending type, then the next. Each type gets at most
    /// one page per call, so a lagging type cannot take the whole pass. A failed page
    /// does not count toward `maxPages` and that type is skipped for the rest of the
    /// call. The cursor advances only after the page went to `sink`. A failed or locked
    /// read leaves it where it is. A background pass stops when little background time
    /// is left, before it starts another page.
    func backfill(
        preferences: HealthIngestPreferences,
        pageLimit: Int,
        maxPages: Int,
        durableSink: PageSink
    ) async -> [HealthIngestFailure] {
        guard HKHealthStore.isHealthDataAvailable() else { return [] }
        if await deviceCanReadProtectedData() == false {
            return [Self.pausedFailure()]
        }
        loadIfNeeded()
        var errors: [HealthIngestFailure] = []
        var skipping: Set<String> = []
        var pages = 0
        var attempts = 0
        while pages < maxPages, !Task.isCancelled {
            if backfillAppState == .background, attempts > 0 {
                let remaining = await backgroundTimeRemaining()
                if !HealthIngestPassBudget.allowsAnotherHistoricalPage(
                    appState: backfillAppState,
                    pagesStarted: attempts,
                    remaining: remaining
                ) {
                    break
                }
            }
            guard let kind = nextBackfillKind(preferences: preferences, skipping: skipping) else { break }
            attempts += 1
            if let failure = await backfillOnePage(
                kind: kind,
                limit: pageLimit,
                pagesThisPass: attempts,
                sink: durableSink
            ) {
                errors.append(failure)
                if failure.kind == .paused {
                    return errors
                }
                skipping.insert(kind.recordType)
            } else {
                skipping.insert(kind.recordType)
                pages += 1
            }
        }
        return errors
    }

    /// Page records collected during the last `backfill` call. The uploader sends them.
    func drainBackfillPageLogs() -> [HealthIngestRecord] {
        lock.lock()
        defer { lock.unlock() }
        let records = pageLogRecords
        pageLogRecords.removeAll()
        return records
    }

    /// Oldest pending cursor first. Ties keep `readTypes` order.
    private func nextBackfillKind(preferences: HealthIngestPreferences, skipping: Set<String>) -> SampleKind? {
        lock.lock()
        defer { lock.unlock() }
        let at = now
        return Self.readTypes().compactMap { kind -> (SampleKind, Date)? in
            guard preferences.isOn(kind.category), !skipping.contains(kind.recordType),
                  let cursor = pendingCursor(kind.recordType),
                  HealthIngestReadRetry.isReady(states[kind.recordType]?.notBefore, at: at)
            else { return nil }
            return (kind, cursor)
        }.min { $0.1 < $1.1 }?.0
    }

    private func anchoredPages(kind: SampleKind, limit: Int, maxPages: Int, sink: PageSink) async -> [HealthIngestFailure] {
        guard maxPages > 0, let start = incrementalStart(for: kind.recordType) else { return [] }
        let timeout = Self.timeout(for: kind.recordType)
        var pages = 0
        while pages < maxPages, !Task.isCancelled {
            let existing = anchor(for: kind.recordType)
            // Once bootstrapped, keep the existing unbounded incremental
            // feed so newly added samples with older dates are still read.
            let queryStart = existing == nil ? start.date : nil
            let predicate = queryStart.map {
                HKQuery.predicateForSamples(withStart: $0, end: nil, options: .strictStartDate)
            }
            let window = ReadWindow(start: queryStart, end: nil, timeout: timeout, chunk: nil)
            do {
                let page = try await queries.anchoredPage(
                    type: kind.sampleType,
                    predicate: predicate,
                    anchor: existing,
                    limit: max(limit, 1),
                    timeout: timeout
                )
                if await deviceCanReadProtectedData() == false {
                    throw Self.lockedReadError
                }
                if Task.isCancelled { return [] }
                try validateProgress(page, oldAnchor: existing)
                let records = autoreleasepool { page.samples.compactMap { Self.map($0, kind: kind) } }
                if !records.isEmpty, await !sink(records) {
                    return [Self.queueWriteFailure()]
                }
                saveIncrementalPage(recordType: kind.recordType, anchor: page.anchor)
                pages += 1
                if page.isEmpty { break }
            } catch {
                if Self.wasCancelled(error) { return [] }
                return [recordReadError(recordType: kind.recordType, mode: .incremental, error: error, window: window)]
            }
        }
        return []
    }

    private struct HistoricalRead {
        var cursor: Date
        var end: Date
        var finishesType: Bool
        var chunk: TimeInterval
        var generation: UUID?
    }

    private func historicalRead(recordType: String) -> HistoricalRead? {
        lock.lock()
        defer { lock.unlock() }
        guard let cursor = pendingCursor(recordType), states[recordType] != nil else { return nil }
        let chunk = HealthIngestBackfillChunk.clamped(
            states[recordType]?.chunkSeconds,
            defaultChunk: HealthIngestBackfillRead.spec(for: recordType).chunk
        )
        let bound = untils[recordType] ?? now
        let end = min(cursor.addingTimeInterval(chunk), bound)
        return HistoricalRead(
            cursor: cursor,
            end: end,
            finishesType: end >= bound,
            chunk: chunk,
            generation: windowGeneration[recordType]
        )
    }

    private func historicalLimit(recordType: String, requested: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let requested = max(requested, 1)
        let boosted = tiePageLimits[recordType] ?? requested
        return min(HealthIngestHistoricalCursor.tiePageCap, max(requested, boosted))
    }

    /// A sorted date-bounded page. An empty page ends the window. A full page moves
    /// the date cursor only as far as the samples that were read, so one instant
    /// cannot pin the cursor and a timeout can shrink the next window.
    private func backfillOnePage(
        kind: SampleKind,
        limit: Int,
        pagesThisPass: Int,
        sink: PageSink
    ) async -> HealthIngestFailure? {
        guard let read = historicalRead(recordType: kind.recordType) else { return nil }
        let spec = HealthIngestBackfillRead.spec(for: kind.recordType)
        if read.cursor >= read.end {
            saveHistoricalPage(
                recordType: kind.recordType,
                read: read,
                count: 0,
                rows: 0,
                limit: 1,
                capped: false,
                querySeconds: 0,
                step: .finishedWindow
            )
            noteBackfillPage(
                recordType: kind.recordType,
                read: read,
                rows: 0,
                step: .finishedWindow,
                outcome: .ok,
                queryMs: 0,
                pagesThisPass: pagesThisPass
            )
            return nil
        }
        let pageLimit = historicalLimit(recordType: kind.recordType, requested: limit)
        let predicate = HKQuery.predicateForSamples(withStart: read.cursor, end: read.end, options: .strictStartDate)
        let window = ReadWindow(start: read.cursor, end: read.end, timeout: spec.timeout, chunk: read.chunk)
        let queryStarted = Date()
        do {
            let fetched = try await queries.historicalSamples(
                type: kind.sampleType,
                predicate: predicate,
                limit: pageLimit,
                timeout: spec.timeout
            )
            let queryMs = Self.milliseconds(since: queryStarted)
            if await deviceCanReadProtectedData() == false {
                throw Self.lockedReadError
            }
            if Task.isCancelled { return nil }
            // Samples exactly on the upper edge belong to the next half-open
            // window. No source, value, or duration is used to select samples.
            let kept = fetched.filter { $0.startDate >= read.cursor && $0.startDate < read.end }
                .sorted { $0.startDate < $1.startDate }
            let raw = Array(kept.prefix(pageLimit))
            let seen = boundarySampleIDs(recordType: kind.recordType)
            let fresh = raw.filter { !seen.contains($0.uuid.uuidString) }
            let records = autoreleasepool {
                fresh.compactMap { Self.map($0, kind: kind) }
            }
            let step = HealthIngestHistoricalCursor.step(
                cursor: read.cursor,
                windowEnd: read.end,
                samples: raw.map { HealthIngestHistoricalCursor.Mark(start: $0.startDate, id: $0.uuid.uuidString) },
                limit: pageLimit,
                alreadySeen: Array(seen)
            )
            let capped = raw.count >= pageLimit
            let querySeconds = Double(queryMs) / 1000
            if !records.isEmpty, await !sink(records) {
                noteBackfillPage(
                    recordType: kind.recordType,
                    read: read,
                    rows: fresh.count,
                    step: step,
                    outcome: .queueWrite,
                    queryMs: queryMs,
                    pagesThisPass: pagesThisPass
                )
                return Self.queueWriteFailure()
            }
            saveHistoricalPage(
                recordType: kind.recordType,
                read: read,
                count: fresh.count,
                rows: raw.count,
                limit: pageLimit,
                capped: capped,
                querySeconds: querySeconds,
                step: step
            )
            noteBackfillPage(
                recordType: kind.recordType,
                read: read,
                rows: fresh.count,
                step: step,
                outcome: .ok,
                queryMs: queryMs,
                pagesThisPass: pagesThisPass
            )
            return nil
        } catch {
            let queryMs = Self.milliseconds(since: queryStarted)
            if Self.wasCancelled(error) { return nil }
            if let timeout = error as? HealthIngestQueryTimeout, !timeout.shrinksChunk {
                noteBackfillPage(
                    recordType: kind.recordType,
                    read: read,
                    rows: 0,
                    step: nil,
                    outcome: .timeout,
                    queryMs: queryMs,
                    pagesThisPass: pagesThisPass
                )
                return nil
            }
            let failure = recordReadError(
                recordType: kind.recordType,
                mode: .backfill,
                error: error,
                window: window,
                historical: read
            )
            if HealthIngestProtectedData.isDatabaseInaccessible(error) {
                noteBackfillPage(
                    recordType: kind.recordType,
                    read: read,
                    rows: 0,
                    step: nil,
                    outcome: .locked,
                    queryMs: queryMs,
                    pagesThisPass: pagesThisPass
                )
            } else if error is HealthIngestQueryTimeout {
                noteBackfillPage(
                    recordType: kind.recordType,
                    read: read,
                    rows: 0,
                    step: nil,
                    outcome: .timeout,
                    queryMs: queryMs,
                    pagesThisPass: pagesThisPass
                )
            }
            return failure
        }
    }

    private func noteBackfillPage(
        recordType: String,
        read: HistoricalRead,
        rows: Int,
        step: HealthIngestHistoricalCursor.Step?,
        outcome: HealthIngestBackfillPageRecord.Outcome,
        queryMs: Int,
        pagesThisPass: Int
    ) {
        let record = HealthIngestBackfillPageRecord.make(
            HealthIngestBackfillPageRecord.Event(
                sampleType: recordType,
                chunkSeconds: read.chunk,
                windowStart: read.cursor,
                windowEnd: read.end,
                rows: rows,
                step: step.map { HealthIngestBackfillPageRecord.Step($0) },
                outcome: outcome,
                queryMs: queryMs,
                appState: backfillAppState,
                pagesThisPass: pagesThisPass
            )
        )
        lock.lock()
        pageLogRecords.append(record)
        lock.unlock()
    }

    private static func milliseconds(since start: Date) -> Int {
        max(0, Int((Date().timeIntervalSince(start) * 1000).rounded()))
    }

    private struct ReadWindow {
        var start: Date?
        var end: Date?
        var timeout: TimeInterval
        var chunk: TimeInterval?
    }

    private static let lockedReadError = NSError(
        domain: HKErrorDomain,
        code: HealthIngestProtectedData.databaseInaccessibleCode
    )

    private static func wasCancelled(_ error: Error) -> Bool {
        !(error is HealthIngestQueryTimeout) && (error is CancellationError || Task.isCancelled)
    }

    private static func queueWriteFailure() -> HealthIngestFailure {
        HealthIngestFailure(kind: .queueOpen, message: "Health Ingest could not save a HealthKit page. It will retry.")
    }

    private func validateProgress(_ page: HealthIngestAnchoredPage, oldAnchor: HKQueryAnchor?) throws {
        guard !page.isEmpty else { return }
        guard let anchor = page.anchor, anchor != oldAnchor else {
            throw NSError(domain: "HealthIngestHealthKitAnchor", code: 1)
        }
    }

    /// Caller holds `lock`. A completed type keeps its cursor date and is not pending.
    private func pendingCursor(_ recordType: String) -> Date? {
        guard let state = states[recordType], !state.completed else { return nil }
        return state.exactCursor
    }

    private func boundarySampleIDs(recordType: String) -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(states[recordType]?.boundarySampleIDs ?? [])
    }

    private func saveHistoricalPage(
        recordType: String,
        read: HistoricalRead,
        count: Int,
        rows: Int,
        limit: Int,
        capped: Bool,
        querySeconds: TimeInterval,
        step: HealthIngestHistoricalCursor.Step
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard windowGeneration[recordType] == read.generation, var state = states[recordType],
              !state.completed, state.exactCursor == read.cursor
        else { return }
        state.lastPageSize = count
        state.lastErrorCode = nil
        state.consecutiveFailures = 0
        state.notBefore = nil
        state.activeChunk = nil
        let moved: Date?
        switch step {
        case .finishedWindow:
            moved = max(read.cursor, read.end)
            state.boundarySampleIDs = nil
            tiePageLimits[recordType] = nil
        case .advance(let cursor):
            moved = cursor
            state.boundarySampleIDs = nil
            tiePageLimits[recordType] = nil
        case .reread(let cursor, let seen):
            moved = cursor
            state.boundarySampleIDs = seen
            tiePageLimits[recordType] = nil
        case .largerPage(let limit, let seen):
            moved = nil
            state.boundarySampleIDs = seen
            tiePageLimits[recordType] = limit
        }
        if let cursor = moved {
            state.cursor = cursor
            state.cursorSeconds = cursor.timeIntervalSinceReferenceDate
            let finishedWindow = step == .finishedWindow
            state.completed = finishedWindow && read.finishesType
            if state.completed {
                let finished = HealthIngestBackfillWindow.finish(state: state, queryUntil: untils[recordType])
                state.coveredUntil = finished.coveredUntil
                state.readThroughNow = finished.readThroughNow
                untils[recordType] = finished.queryUntil
            } else if state.readThroughNow != true {
                state.coveredUntil = max(state.coveredUntil ?? cursor, cursor)
            }
        }
        let spec = HealthIngestBackfillRead.spec(for: recordType)
        let currentChunk = HealthIngestBackfillChunk.clamped(state.chunkSeconds, defaultChunk: spec.chunk)
        // `state.chunkSeconds` is still the span this page used. A bound that
        // ended the query early is not evidence the data is sparse.
        let queried = read.end.timeIntervalSince(read.cursor)
        let clipped = queried + 0.001 < read.chunk
        let grown = HealthIngestBackfillChunk.adjusted(
            current: currentChunk,
            successes: state.consecutiveSuccesses ?? 0,
            rows: rows,
            limit: limit,
            querySeconds: querySeconds,
            capped: capped,
            defaultChunk: spec.chunk,
            clipped: clipped
        )
        state.chunkSeconds = grown.chunk == spec.chunk ? nil : grown.chunk
        state.consecutiveSuccesses = grown.successes == 0 ? nil : grown.successes
        states[recordType] = state
        persistLocked()
        resolveReadErrorsLocked(recordType: recordType, mode: .backfill)
    }

    private func recordReadError(
        recordType: String,
        mode: HealthIngestReadMode,
        error: Error,
        window: ReadWindow,
        historical: HistoricalRead? = nil
    ) -> HealthIngestFailure {
        let at = now
        let locked = HealthIngestProtectedData.isDatabaseInaccessible(error)
        let code = Self.errorCode(error)
        let failure = locked ? Self.pausedFailure() : Self.readFailure(recordType: recordType, error: error)
        lock.lock()
        defer { lock.unlock() }
        switch mode {
        case .backfill:
            guard let historical, windowGeneration[recordType] == historical.generation,
                  var state = states[recordType], !state.completed, state.exactCursor == historical.cursor
            else { return failure }
            let retry = HealthIngestReadRetry.failed(after: state.consecutiveFailures ?? 0, at: at, locked: locked)
            state.lastErrorCode = code
            state.consecutiveFailures = retry.consecutiveFailures
            state.notBefore = retry.notBefore
            state.consecutiveSuccesses = 0
            if error is HealthIngestQueryTimeout {
                let next = HealthIngestBackfillChunk.shrink(historical.chunk)
                let spec = HealthIngestBackfillRead.spec(for: recordType)
                state.chunkSeconds = next >= spec.chunk ? nil : next
                state.activeChunk = nil
                tiePageLimits[recordType] = nil
            }
            states[recordType] = state
        case .incremental:
            var state = incrementalStates[recordType] ?? HealthIngestIncrementalReadState()
            state.retry = HealthIngestReadRetry.failed(after: state.retry?.consecutiveFailures ?? 0, at: at, locked: locked)
            state.lastErrorCode = code
            incrementalStates[recordType] = state
        }
        persistLocked()
        var log = disk.loadReadErrorLog()
        log.record(
            recordType: recordType,
            code: code,
            at: at,
            chunkStart: window.start ?? at,
            chunkEnd: window.end,
            timeoutSeconds: window.timeout,
            chunkSpanSeconds: window.chunk.map { Int($0.rounded()) },
            mode: mode,
            errorDomain: error is HealthIngestQueryTimeout ? nil : (error as NSError).domain
        )
        disk.saveReadErrorLog(log)
        return failure
    }

    private func resolveReadErrorsLocked(recordType: String, mode: HealthIngestReadMode) {
        var log = disk.loadReadErrorLog()
        if log.events.contains(where: {
            $0.recordType == recordType && $0.resolvedAt == nil
                && ($0.mode == mode || ($0.mode == nil && mode == .backfill))
        }) {
            log.resolve(recordType: recordType, mode: mode, at: now)
            disk.saveReadErrorLog(log)
        }
    }

    /// A non-nil selection with a nil date means a legacy unbounded predicate.
    private struct IncrementalStart {
        var date: Date?
    }

    private func incrementalStart(for recordType: String) -> IncrementalStart? {
        lock.lock()
        defer { lock.unlock() }
        var state = incrementalStates[recordType] ?? HealthIngestIncrementalReadState()
        guard HealthIngestReadRetry.isReady(state.retry?.notBefore, at: now) else { return nil }
        if state.startSeconds == nil, anchors[recordType] == nil {
            state.startSeconds = now.addingTimeInterval(-24 * 3600).timeIntervalSinceReferenceDate
            incrementalStates[recordType] = state
            persistLocked()
        }
        return IncrementalStart(date: state.startSeconds.map(Date.init(timeIntervalSinceReferenceDate:)))
    }

    private func saveIncrementalPage(recordType: String, anchor: HKQueryAnchor?) {
        lock.lock()
        defer { lock.unlock() }
        if let anchor { anchors[recordType] = anchor }
        incrementalStates[recordType]?.retry = nil
        incrementalStates[recordType]?.lastErrorCode = nil
        persistLocked()
        resolveReadErrorsLocked(recordType: recordType, mode: .incremental)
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
            if let state = states[kind.recordType], !state.completed, let code = state.lastErrorCode {
                return HealthIngestTypeReadError(
                    recordType: kind.recordType,
                    code: code,
                    consecutiveFailures: state.consecutiveFailures ?? 0,
                    chunkSeconds: HealthIngestBackfillChunk.clamped(
                        state.chunkSeconds,
                        defaultChunk: HealthIngestBackfillRead.spec(for: kind.recordType).chunk
                    )
                )
            }
            guard let code = incrementalStates[kind.recordType]?.lastErrorCode else { return nil }
            return HealthIngestTypeReadError(
                recordType: kind.recordType,
                code: code,
                consecutiveFailures: incrementalStates[kind.recordType]?.retry?.consecutiveFailures ?? 0,
                chunkSeconds: HealthIngestBackfillRead.spec(for: kind.recordType).chunk
            )
        }
    }

    /// The span the next page will use for each type that has backfill state.
    func chunkSpans(preferences: HealthIngestPreferences) -> [String: TimeInterval] {
        loadIfNeeded()
        lock.lock()
        defer { lock.unlock() }
        var spans: [String: TimeInterval] = [:]
        for kind in Self.readTypes() where preferences.isOn(kind.category) {
            guard states[kind.recordType] != nil else { continue }
            spans[kind.recordType] = HealthIngestBackfillChunk.clamped(
                states[kind.recordType]?.chunkSeconds,
                defaultChunk: HealthIngestBackfillRead.spec(for: kind.recordType).chunk
            )
        }
        return spans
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
        defer { lock.unlock() }
        if loaded {
            return
        }
        loaded = true
        let legacyCursors = disk.loadCursors()
        let storedState = disk.loadBackfillState()
        untils = storedState?.untilSeconds?.mapValues(Date.init(timeIntervalSinceReferenceDate:)) ?? disk.loadBackfillUntils()
        incrementalStates = storedState?.incremental ?? [:]
        for (key, data) in disk.loadAnchors() {
            if let anchor = try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data) {
                anchors[key] = anchor
            }
        }
        if let storedState, storedState.version >= HealthIngestBackfillStateMigration.currentVersion {
            states = storedState.types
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
                now: now,
                untils: untils,
                historicalUntil: disk.loadHistoricalUntil(),
                storedVersion: storedState?.version,
                storedTypes: storedState?.types ?? [:]
            )
        )
        states = output.types
        untils = output.untils
        persistLocked()
    }

    /// Keep writes serialized with mutations so an older snapshot cannot overtake
    /// a reset or a newer checkpoint.
    private func persistLocked() {
        var pending: [String: Date] = [:]
        for (recordType, state) in states where !state.completed {
            if let cursor = state.exactCursor {
                pending[recordType] = cursor
            }
        }
        var stored: [String: Data] = [:]
        for (key, anchor) in anchors {
            if let data = try? NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true) {
                stored[key] = data
            }
        }
        disk.saveBackfillState(
            HealthIngestBackfillStateFile(
                version: HealthIngestBackfillStateMigration.currentVersion,
                types: states,
                incremental: incrementalStates,
                untilSeconds: untils.mapValues(\.timeIntervalSinceReferenceDate)
            )
        )
        disk.saveCursors(pending)
        disk.saveBackfillUntils(untils)
        disk.saveAnchors(stored)
    }

    private func anchor(for key: String) -> HKQueryAnchor? {
        lock.lock()
        defer { lock.unlock() }
        return anchors[key]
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

    func anchoredPage(
        type: HKSampleType,
        predicate: NSPredicate?,
        anchor: HKQueryAnchor?,
        limit: Int,
        timeout: TimeInterval
    ) async throws -> HealthIngestAnchoredPage {
        let gate = HealthKitQueryGate<HealthIngestAnchoredPage>(store: store)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.setContinuation(continuation)
                let query = HKAnchoredObjectQuery(
                    type: type,
                    predicate: predicate,
                    anchor: anchor,
                    limit: max(limit, 1)
                ) { _, samples, deleted, newAnchor, error in
                    if let error {
                        gate.finish(.failure(error))
                    } else {
                        gate.finish(.success(
                            HealthIngestAnchoredPage(samples: samples ?? [], anchor: newAnchor, deletedCount: deleted?.count ?? 0)
                        ))
                    }
                }
                gate.attach(query)
                gate.startTimeout(seconds: timeout)
            }
        } onCancel: {
            gate.cancel()
        }
    }

    func historicalSamples(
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
                    limit: max(limit, 1),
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
struct HealthIngestQueryTimeout: Error, Equatable {
    /// False when the app was suspended or backgrounded during the query.
    /// The chunk is left alone so a frozen wait cannot shrink it.
    var shrinksChunk: Bool = true
}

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
            return
        }
        self.query = query
        // HealthKit executes asynchronously. Serialize the submission with
        // cancellation so stop cannot happen before execute.
        store.execute(query)
        lock.unlock()
    }

    func startTimeout(seconds: TimeInterval) {
        let task = Task { [weak self] in
            var budget = HealthIngestQueryTiming.Budget()
            while !Task.isCancelled {
                let backgrounded = await HealthIngestProcessActivity.isBackgrounded()
                let started = Date()
                do {
                    try await Task.sleep(nanoseconds: HealthIngestQueryTiming.sliceNanoseconds)
                } catch {
                    return
                }
                budget = HealthIngestQueryTiming.fold(
                    budget,
                    HealthIngestQueryTiming.Slice(
                        intended: HealthIngestQueryTiming.slice,
                        wall: Date().timeIntervalSince(started),
                        backgrounded: backgrounded
                    )
                )
                guard HealthIngestQueryTiming.shouldStop(budget, limit: seconds) else { continue }
                self?.finish(.failure(HealthIngestQueryTimeout(
                    shrinksChunk: HealthIngestQueryTiming.shouldShrink(budget, limit: seconds)
                )))
                return
            }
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

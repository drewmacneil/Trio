import Foundation

/// One switch in Settings. Record types that travel together share a category.
enum HealthIngestCategory: String, CaseIterable, Identifiable, Codable {
    case glucose
    case insulin
    case carbs
    case adjustments
    case pumpEvents
    case profilesAndSettings
    case loopCycles
    case workouts
    case heart
    case sleep
    case activity
    /// Apple Health glucose, insulin, and carbs. Not Trio's own treatment records.
    case appleHealth

    var id: String { rawValue }

    var title: String {
        switch self {
        case .glucose: return "Glucose"
        case .insulin: return "Boluses, SMBs, and temp basals"
        case .carbs: return "Carbs"
        case .adjustments: return "Overrides and temp targets"
        case .pumpEvents: return "Pump events"
        case .profilesAndSettings: return "Profiles and settings"
        case .loopCycles: return "Loop cycles"
        case .workouts: return "Workouts"
        case .heart: return "Heart rate, resting heart rate, and HRV"
        case .sleep: return "Sleep"
        case .activity: return "Active energy and exercise minutes"
        case .appleHealth: return "Apple Health glucose, insulin, and carbs"
        }
    }

    var readsHealthKit: Bool {
        switch self {
        case .activity,
             .appleHealth,
             .heart,
             .sleep,
             .workouts:
            return true
        case .adjustments,
             .carbs,
             .glucose,
             .insulin,
             .loopCycles,
             .profilesAndSettings,
             .pumpEvents:
            return false
        }
    }

    var recordTypes: Set<String> {
        switch self {
        case .activity: return [HealthIngestType.activeEnergy, HealthIngestType.exerciseMinutes]
        case .adjustments: return [HealthIngestType.override, HealthIngestType.tempTarget]
        case .carbs: return [HealthIngestType.carbs, HealthIngestType.mealReminder]
        case .glucose: return [HealthIngestType.glucose, HealthIngestType.cgmEvent]
        case .heart: return [HealthIngestType.heartRate, HealthIngestType.hrv, HealthIngestType.restingHR]
        case .insulin: return [
                HealthIngestType.bolus,
                HealthIngestType.bolusDecision,
                HealthIngestType.bolusFailure,
                HealthIngestType.smb,
                HealthIngestType.tempBasal
            ]
        case .loopCycles: return [
                HealthIngestType.loopCycle,
                HealthIngestType.loopStat,
                HealthIngestType.effectiveProfile,
                HealthIngestType.tzChange,
                HealthIngestType.hkBackfillPage
            ]
        case .profilesAndSettings: return [
                HealthIngestType.profileSnapshot,
                HealthIngestType.settingsSnapshot,
                HealthIngestType.settingsActivation,
                HealthIngestType.profileSwitch,
                HealthIngestType.deletion
            ]
        case .pumpEvents: return [HealthIngestType.pumpEvent]
        case .sleep: return [HealthIngestType.sleepStage]
        case .workouts: return [HealthIngestType.workout]
        case .appleHealth: return [
                HealthIngestType.hkGlucose,
                HealthIngestType.hkInsulin,
                HealthIngestType.hkCarbs
            ]
        }
    }
}

struct HealthIngestPreferences: Codable, Equatable {
    var enabled: Bool
    var baseURL: String
    /// Must match the token's device id or the server returns 403.
    var deviceID: String
    /// Missing keys stay on, so turning the service on uploads every category until one is switched off.
    var categories: [String: Bool]

    static let initial = HealthIngestPreferences(
        enabled: false,
        baseURL: "",
        deviceID: HealthIngestWire.defaultDeviceID,
        categories: [:]
    )

    var normalizedDeviceID: String {
        let trimmed = deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? HealthIngestWire.defaultDeviceID : trimmed
    }

    func isOn(_ category: HealthIngestCategory) -> Bool {
        categories[category.rawValue] ?? true
    }

    /// Every category on, saved as explicit true. Does not start a read or a backfill.
    func withAllCategoriesOn() -> HealthIngestPreferences {
        var copy = self
        for category in HealthIngestCategory.allCases {
            copy.categories[category.rawValue] = true
        }
        return copy
    }

    var requestsHealthData: Bool {
        HealthIngestCategory.allCases.contains { $0.readsHealthKit && isOn($0) }
    }

    private enum CodingKeys: String, CodingKey {
        case enabled
        case baseURL
        case deviceID
        case categories
    }

    init(enabled: Bool, baseURL: String, deviceID: String, categories: [String: Bool]) {
        self.enabled = enabled
        self.baseURL = baseURL
        self.deviceID = deviceID
        self.categories = categories
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        baseURL = try container.decodeIfPresent(String.self, forKey: .baseURL) ?? ""
        deviceID = try container.decodeIfPresent(String.self, forKey: .deviceID) ?? HealthIngestWire.defaultDeviceID
        categories = try container.decodeIfPresent([String: Bool].self, forKey: .categories) ?? [:]
        if deviceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            deviceID = HealthIngestWire.defaultDeviceID
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(enabled, forKey: .enabled)
        try container.encode(baseURL, forKey: .baseURL)
        try container.encode(deviceID, forKey: .deviceID)
        try container.encode(categories, forKey: .categories)
    }
}

struct HealthIngestRejectEvent: Codable, Equatable, Identifiable {
    var type: String
    var reason: String
    var message: String
    var at: Date

    var id: String { "\(type)|\(reason)|\(at.timeIntervalSinceReferenceDate)" }
}

/// One reason inside a record type, for the rejection detail screen.
struct HealthIngestRejectGroup: Equatable, Identifiable {
    var type: String
    var reason: String
    var message: String
    var count: Int
    var lastSeen: Date

    var id: String { "\(type)\n\(reason)" }
}

enum HealthIngestBackfillPhase {
    static let readingHealthSamples = "Reading Health samples"
    static let waitingForServer = "Waiting to reach the server"

    /// The History line. A failed upload that has not read HealthKit yet is not "Reading".
    static func label(uploadsFailing: Bool, healthKitReadHappened: Bool) -> String {
        if uploadsFailing, !healthKitReadHappened {
            return waitingForServer
        }
        return readingHealthSamples
    }

    /// Network and HTTP upload failures. A HealthKit read error is not one of these,
    /// and a locked phone keeps its own pause line. The kind is set where the
    /// failure is recorded. The display sentence is not inspected.
    static func uploadsAreFailing(kind: HealthIngestFailureKind?) -> Bool {
        switch kind {
        case .unreachable, .http, .unreadableResponse: return true
        default: return false
        }
    }
}

/// Why the last upload or read failed. The card and the history line switch on this,
/// never on the display sentence stored beside it.
enum HealthIngestFailureKind: String, Codable, Equatable {
    case paused
    case tokenRejected
    case deviceRejected
    case unreachable
    case http
    case unreadableResponse
    case read
    case queueOpen
    case encode
    case oversized
    case recordRejected
}

struct HealthIngestFailure: Equatable {
    var kind: HealthIngestFailureKind
    var message: String
}

/// A HealthKit read that failed for one type and left the others moving.
/// `code` is `HealthIngestTypeBackfillState.lastErrorCode`. The display line is built
/// from these fields. It is not parsed back into them.
struct HealthIngestTypeReadError: Equatable, Identifiable {
    var recordType: String
    var code: Int
    /// Failed reads in a row for this type. The card waits for `HealthIngestCardPolicy.persistedFailureCount`.
    var consecutiveFailures: Int = 0
    /// Span the next page will read.
    var chunkSeconds: TimeInterval = 0
    var id: String { recordType }
}

/// Sentences for a read error. Built from `kind` and the type's display name.
/// A stored message is never parsed back into these fields.
enum HealthIngestReadErrorCopy {
    static func codeText(_ code: Int) -> String {
        String(code)
    }

    /// The trailing code on a Diagnostics row. A locked-database row keeps the
    /// raw number and labels it, so "6" is not a bare count. The string is the
    /// digits themselves, with no grouping separator.
    static func trailingCode(kind: HealthIngestReadErrorKind, code: Int) -> String {
        let raw = codeText(code)
        switch kind {
        case .databaseInaccessible:
            return "Code \(raw)"
        case .timedOut, .other:
            return raw
        }
    }

    /// Display name as it reads inside a sentence. Lowercasing the whole name
    /// turns "Apple Health glucose" into "apple health glucose". A proper name
    /// or an acronym keeps its capitals. An ordinary title drops only its first
    /// capital, so "Heart rate" reads as "heart rate".
    static func sentenceName(_ recordType: String) -> String {
        let name = HealthIngestType.displayName(recordType)
        guard let first = name.first else { return name }
        if name.dropFirst().contains(where: \.isUppercase) {
            return name
        }
        return first.lowercased() + name.dropFirst()
    }

    static func label(kind: HealthIngestReadErrorKind, recordType: String) -> String {
        let name = sentenceName(recordType)
        switch kind {
        case .timedOut:
            return "Timed out reading \(name)"
        case .databaseInaccessible:
            return "Couldn't read \(name) while the iPhone was locked"
        case .other:
            return "Couldn't read \(name)"
        }
    }

    /// Hours, minutes, or days without a unit sentence: "6 h", "45 min", "7 d".
    static func compactSpan(seconds: Int) -> String {
        let span = max(0, seconds)
        if span > 0, span % 86_400 == 0 {
            return "\(span / 86_400) d"
        }
        if span > 0, span % 3600 == 0 {
            return "\(span / 3600) h"
        }
        if span > 0, span % 60 == 0 {
            return "\(span / 60) min"
        }
        return "\(span) s"
    }

    /// Compact span for a Diagnostics row: "6 h chunk", "45 min chunk".
    static func chunkLabel(seconds: Int) -> String {
        "\(compactSpan(seconds: seconds)) chunk"
    }

    /// The type's span now, distinct from the span stored on the log row.
    static func currentChunkLabel(seconds: Int) -> String {
        "Current \(chunkLabel(seconds: seconds))"
    }

    /// The type's next history window. Live reads do not show a chunk.
    static func currentWindowLabel(seconds: Int) -> String {
        "Current window \(compactSpan(seconds: seconds))"
    }

    /// Short reason on a coalesced row. The type name is already the title.
    static func shortReason(kind: HealthIngestReadErrorKind) -> String {
        switch kind {
        case .timedOut:
            return "Timed out"
        case .databaseInaccessible:
            return "Locked phone"
        case .other:
            return "Couldn't read"
        }
    }

    /// Detail code. The word keeps a bare "6" from reading as a count.
    static func detailCode(kind: HealthIngestReadErrorKind, code: Int) -> String {
        let raw = codeText(code)
        switch kind {
        case .databaseInaccessible:
            return "Locked (code \(raw))"
        case .timedOut:
            return "Timed out (code \(raw))"
        case .other:
            return "Couldn't read (code \(raw))"
        }
    }

    /// Trailing count on a coalesced row. One failure has no count to show.
    static func failureCount(_ count: Int) -> String? {
        guard count > 1 else { return nil }
        return "\(count) failures"
    }

    /// Clock time when the failure is today, otherwise the month and day.
    /// Today takes the clock time out of `when`, so the list does not repeat
    /// "Today at". An older day drops the year and the time.
    static func lastStamp(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            let full = when(date, now: now, calendar: calendar)
            let prefix = "Today at "
            if full.hasPrefix(prefix) {
                return String(full.dropFirst(prefix.count))
            }
            return full
        }
        let locale = calendar.locale ?? .autoupdatingCurrent
        return date.formatted(
            Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
                .month(.abbreviated)
                .day()
        )
    }

    static func groupSubtitle(
        kind: HealthIngestReadErrorKind,
        at: Date,
        resolved: Bool,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        let reason = shortReason(kind: kind)
        let stamp = lastStamp(at, now: now, calendar: calendar)
        if resolved {
            return "\(reason) · resolved \(stamp)"
        }
        return "\(reason) · last \(stamp) · retrying"
    }

    /// What the failed read was asking HealthKit for. A live read has no end
    /// and no chunk; a history read shows the date range and how long it was.
    static func reading(
        _ event: HealthIngestReadErrorEvent,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        switch HealthIngestReadErrorLane.of(event.mode) {
        case .live:
            return "Live, from \(when(event.chunkStart, now: now, calendar: calendar))"
        case .history:
            let base = range(start: event.chunkStart, end: event.chunkEnd, now: now, calendar: calendar)
            guard let end = event.chunkEnd else { return base }
            let seconds = Int(end.timeIntervalSince(event.chunkStart).rounded())
            guard seconds > 0 else { return base }
            return "\(base) (\(compactSpan(seconds: seconds)))"
        }
    }

    /// Chunk stored on a history read. Live reads leave this off; the chunk
    /// size is not what failed.
    static func recordedWindow(_ event: HealthIngestReadErrorEvent) -> String? {
        guard HealthIngestReadErrorLane.of(event.mode) == .history, let seconds = event.chunkSpanSeconds else {
            return nil
        }
        return compactSpan(seconds: seconds)
    }

    static func spanText(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let days = total / 86_400
        let hours = (total % 86_400) / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        var parts: [String] = []
        if days > 0 {
            parts.append(days == 1 ? "1 day" : "\(days) days")
        }
        if hours > 0 {
            parts.append(hours == 1 ? "1 hour" : "\(hours) hours")
        }
        if minutes > 0 {
            parts.append(minutes == 1 ? "1 minute" : "\(minutes) minutes")
        }
        if secs > 0 || parts.isEmpty {
            parts.append(secs == 1 ? "1 second" : "\(secs) seconds")
        }
        return parts.joined(separator: " ")
    }

    static func when(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let locale = calendar.locale ?? .autoupdatingCurrent
        let time = Date.FormatStyle(
            date: .omitted,
            time: .shortened,
            locale: locale,
            calendar: calendar,
            timeZone: calendar.timeZone
        )
        if calendar.isDate(date, inSameDayAs: now) {
            return "Today at \(date.formatted(time))"
        }
        let dated = Date.FormatStyle(
            date: .abbreviated,
            time: .shortened,
            locale: locale,
            calendar: calendar,
            timeZone: calendar.timeZone
        )
        return date.formatted(dated)
    }

    static func range(start: Date, end: Date?, now: Date = Date(), calendar: Calendar = .current) -> String {
        let startText = when(start, now: now, calendar: calendar)
        guard let end else { return startText }
        return "\(startText) – \(when(end, now: now, calendar: calendar))"
    }
}

/// Live is an incremental read. History is a backfill. Rows written before
/// modes were stored have no mode and are history.
enum HealthIngestReadErrorLane: String, Equatable, Hashable {
    case live
    case history

    static func of(_ mode: HealthIngestReadMode?) -> Self {
        switch mode {
        case .incremental:
            return .live
        case .backfill, nil:
            return .history
        }
    }

    var title: String {
        switch self {
        case .live: return "Live"
        case .history: return "History"
        }
    }
}

struct HealthIngestReadErrorAttemptCopy: Equatable, Identifiable {
    var id: UUID
    var failed: String
    var reading: String
    /// Recorded chunk. Nil for a live read, and for a history row that predates the field.
    var window: String?
    var code: String
}

/// One Diagnostics row for every open or resolved failure of a type in one lane.
struct HealthIngestReadErrorGroupCopy: Equatable, Identifiable {
    var id: String
    var recordType: String
    var lane: HealthIngestReadErrorLane
    var title: String
    /// Nil when the group is a single failure.
    var failureCount: String?
    var subtitle: String
    var laneTitle: String
    /// Next history window. Only an open history group sets this.
    var currentWindow: String?
    /// Newest attempt first.
    var attempts: [HealthIngestReadErrorAttemptCopy]
}

enum HealthIngestReadErrorGroups {
    /// Open failures, one group per type and lane. `currentSpan` is the type's
    /// next history window. It is shown only for an open history group.
    static func open(
        _ events: [HealthIngestReadErrorEvent],
        now: Date = Date(),
        calendar: Calendar = .current,
        currentSpan: (String) -> TimeInterval? = { _ in nil }
    ) -> [HealthIngestReadErrorGroupCopy] {
        grouped(events, resolved: false, now: now, calendar: calendar, currentSpan: currentSpan)
    }

    static func resolved(
        _ events: [HealthIngestReadErrorEvent],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [HealthIngestReadErrorGroupCopy] {
        grouped(events, resolved: true, now: now, calendar: calendar, currentSpan: { _ in nil })
    }

    private static func grouped(
        _ events: [HealthIngestReadErrorEvent],
        resolved: Bool,
        now: Date,
        calendar: Calendar,
        currentSpan: (String) -> TimeInterval?
    ) -> [HealthIngestReadErrorGroupCopy] {
        let rows = events.filter { resolved ? $0.resolvedAt != nil : $0.resolvedAt == nil }
        var buckets: [String: [(Int, HealthIngestReadErrorEvent)]] = [:]
        var lanes: [String: HealthIngestReadErrorLane] = [:]
        var types: [String: String] = [:]
        for (index, event) in rows.enumerated() {
            let lane = HealthIngestReadErrorLane.of(event.mode)
            let key = "\(event.recordType)|\(lane.rawValue)"
            buckets[key, default: []].append((index, event))
            lanes[key] = lane
            types[key] = event.recordType
        }
        let built: [(Date, String, HealthIngestReadErrorGroupCopy)] = buckets.map { key, items in
            let lane = lanes[key] ?? .history
            let recordType = types[key] ?? ""
            let ordered = items.sorted { lhs, rhs in
                let left = moment(lhs.1, resolved: resolved)
                let right = moment(rhs.1, resolved: resolved)
                if left != right { return left > right }
                return lhs.0 > rhs.0
            }
            let newest = ordered[0].1
            let latest = moment(newest, resolved: resolved)
            let current: String?
            if !resolved, lane == .history, let span = currentSpan(recordType) {
                current = HealthIngestReadErrorCopy.currentWindowLabel(seconds: Int(span.rounded()))
            } else {
                current = nil
            }
            let copy = HealthIngestReadErrorGroupCopy(
                id: key,
                recordType: recordType,
                lane: lane,
                title: HealthIngestType.displayName(recordType),
                failureCount: HealthIngestReadErrorCopy.failureCount(ordered.count),
                subtitle: HealthIngestReadErrorCopy.groupSubtitle(
                    kind: newest.kind,
                    at: latest,
                    resolved: resolved,
                    now: now,
                    calendar: calendar
                ),
                laneTitle: lane.title,
                currentWindow: current,
                attempts: ordered.map { _, event in
                    HealthIngestReadErrorAttemptCopy(
                        id: event.id,
                        failed: HealthIngestReadErrorCopy.when(event.at, now: now, calendar: calendar),
                        reading: HealthIngestReadErrorCopy.reading(event, now: now, calendar: calendar),
                        window: HealthIngestReadErrorCopy.recordedWindow(event),
                        code: HealthIngestReadErrorCopy.detailCode(kind: event.kind, code: event.code)
                    )
                }
            )
            return (latest, key, copy)
        }
        return built.sorted { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 > rhs.0 }
            if lhs.2.title != rhs.2.title { return lhs.2.title < rhs.2.title }
            return lhs.1 < rhs.1
        }.map(\.2)
    }

    private static func moment(_ event: HealthIngestReadErrorEvent, resolved: Bool) -> Date {
        if resolved {
            return event.resolvedAt ?? event.at
        }
        return event.at
    }
}

/// The Diagnostics row on the Data Upload screen.
enum HealthIngestDiagnosticsLine {
    static func summary(openReadErrors: Int, rejectedCount: Int, queueDepth: Int) -> String {
        if openReadErrors > 0 {
            let reads = openReadErrors == 1 ? "1 read error" : "\(openReadErrors) read errors"
            if rejectedCount > 0 {
                return "\(reads) · \(rejectedCount.formatted()) rejected"
            }
            return reads
        }
        if rejectedCount > 0 {
            return "\(rejectedCount.formatted()) rejected"
        }
        return queueDepth == 0 ? "Nothing waiting" : "\(queueDepth.formatted()) waiting"
    }
}

struct HealthIngestBackfillProgress: Equatable {
    var days: Int
    var day: Int
    var rowsSent: Int
    /// Shown under the state line while a backfill is running.
    var phase: String
    /// 0...1 across the selected day window.
    var fraction: Double

    /// Where this pass has read to. A missing cursor has not advanced, so the window
    /// start is used. Using "now" made a fresh 90-day pass display as day 90 before any row was sent.
    static func frontier(start: Date, cursor: Date?, resume: Date?) -> Date {
        if let cursor, let resume {
            return min(cursor, resume)
        }
        return cursor ?? resume ?? start
    }

    /// `end` is the exclusive end of this pass. A 365-day History request that
    /// stops at the already-uploaded edge uses that edge, so reaching it is complete.
    /// Omitting `end` scales across `days`.
    static func measure(
        start: Date,
        frontier: Date,
        days: Int,
        rowsSent: Int,
        phase: String,
        end: Date? = nil
    ) -> HealthIngestBackfillProgress {
        let elapsed = max(0, frontier.timeIntervalSince(start))
        let nominal = Double(max(days, 1)) * 24 * 3600
        let span = end.flatMap { bound in bound > start ? bound.timeIntervalSince(start) : nil } ?? nominal
        let fraction = min(1, elapsed / span)
        let dayLength = span / Double(max(days, 1))
        let day = fraction >= 1
            ? max(days, 1)
            : min(max(days, 1), max(1, Int(elapsed / dayLength) + 1))
        return HealthIngestBackfillProgress(
            days: days,
            day: day,
            rowsSent: rowsSent,
            phase: phase,
            fraction: fraction
        )
    }

    /// Picker values. A cursor only moves forward from the window start, so its age is a
    /// lower bound on which of these windows could still be in progress.
    static let dayChoices = [1, 3, 7, 14, 30, 90, 365]

    /// Progress for a backfill that resumed with cursors but no saved window. The smallest
    /// choice that still reaches the earliest cursor becomes the window, and that cursor
    /// is the frontier inside it. A 68-day-old cursor can only be a 90-day pass.
    /// A cursor older than 90 days is the year-long pass.
    static func recover(earliestCursor: Date, now: Date, choices: [Int] = dayChoices) -> (days: Int, windowStart: Date) {
        let age = max(0, now.timeIntervalSince(earliestCursor))
        let sorted = choices.sorted()
        let days = sorted.first { Double($0) * 24 * 3600 >= age } ?? sorted.last ?? HealthIngestHorizon.days
        let start = now.addingTimeInterval(-Double(days) * 24 * 3600)
        return (days, start)
    }
}

/// Days, window start, and accepted-row count for the backfill that is running.
/// `chosenDays` is the picker value used once that pass is finished.
struct HealthIngestPersistedBackfill: Codable, Equatable {
    var days: Int
    var windowStart: Date
    var rowsSent: Int
    var chosenDays: Int
    var active: Bool
}

enum HealthIngestBackfillRestore {
    struct State: Equatable {
        var days: Int
        var windowStart: Date
        var rowsSent: Int
        var chosenDays: Int
        var active: Bool
    }

    /// Pending cursors keep a saved pass. With no saved pass, the earliest cursor
    /// supplies the window. A finished pass drops the counts and keeps the picker value.
    static func resolve(
        stored: HealthIngestPersistedBackfill?,
        pending: Bool,
        earliestCursor: Date?,
        now: Date
    ) -> State {
        let savedChoice = stored?.chosenDays
        guard pending else {
            return State(
                days: 0,
                windowStart: Date(timeIntervalSince1970: 0),
                rowsSent: 0,
                chosenDays: savedChoice ?? 7,
                active: false
            )
        }
        if let stored, stored.active, stored.days > 0 {
            return State(
                days: stored.days,
                windowStart: stored.windowStart,
                rowsSent: stored.rowsSent,
                chosenDays: stored.chosenDays,
                active: true
            )
        }
        let cursor = earliestCursor ?? now
        let recovered = HealthIngestBackfillProgress.recover(earliestCursor: cursor, now: now)
        return State(
            days: recovered.days,
            windowStart: recovered.windowStart,
            rowsSent: 0,
            chosenDays: savedChoice ?? recovered.days,
            active: true
        )
    }
}

struct HealthIngestStatus: Equatable {
    var lastSuccess: Date?
    var lastError: String?
    /// Set with `lastError`. Nil when an older status file has a sentence and no kind.
    /// A sentence alone does not classify the card.
    var failureKind: HealthIngestFailureKind? = nil
    /// Trio rows plus Health rows still waiting.
    var queueDepth: Int = 0
    /// Trio rows included in `queueDepth`. These leave the queue before HealthKit backfill.
    var priorityDepth: Int = 0
    /// HealthKit history rows inside the waiting total. Incremental Health rows are the remainder.
    var backfillDepth: Int = 0
    /// Failed upload passes in a row. A network or read error stays off the card until this is 2.
    var failureCount: Int = 0

    var healthDepth: Int { max(0, queueDepth - priorityDepth) }

    /// Incremental Apple Health rows. Together with Trio and backfill this is `queueDepth`.
    var healthLiveDepth: Int { max(0, healthDepth - backfillDepth) }
    var rejectedCount: Int = 0
    var hasToken = false
    var backfillRunning = false
    var latestRejectReason: String?
    var rejectGroups: [HealthIngestRejectGroup] = []
    var backfill: HealthIngestBackfillProgress?
    /// Core Data rewind progress. Shown with the same card as `backfill`.
    /// Nil once `historicalResume` has been cleared.
    var rewrite: HealthIngestBackfillProgress? = nil
    /// Per-type HealthKit read failures still open. Empty when every pending type
    /// last read successfully.
    var typeReadErrors: [HealthIngestTypeReadError] = []
    /// Open and resolved read failures from the on-disk log.
    var readErrorEvents: [HealthIngestReadErrorEvent] = []
    /// Next backfill span per type, in seconds.
    var backfillChunkSeconds: [String: TimeInterval] = [:]

    var openReadErrors: [HealthIngestReadErrorEvent] {
        readErrorEvents.filter { $0.resolvedAt == nil }.sorted { $0.at > $1.at }
    }

    var resolvedReadErrors: [HealthIngestReadErrorEvent] {
        readErrorEvents.filter { $0.resolvedAt != nil }.sorted {
            ($0.resolvedAt ?? $0.at) > ($1.resolvedAt ?? $1.at)
        }
    }

    var openReadErrorCount: Int { openReadErrors.count }

    func chunkSpan(for recordType: String) -> TimeInterval {
        if let stored = backfillChunkSeconds[recordType] {
            return stored
        }
        return typeReadErrors.first { $0.recordType == recordType }?.chunkSeconds
            ?? HealthIngestBackfillRead.spec(for: recordType).chunk
    }

    /// Card line for types whose read has failed at least
    /// `HealthIngestCardPolicy.persistedFailureCount` times in a row.
    /// One timeout is not enough. The number is the stored code, without grouping.
    var readErrorLine: String? {
        let persisted = typeReadErrors.filter {
            $0.consecutiveFailures >= HealthIngestCardPolicy.persistedFailureCount
        }
        guard let first = persisted.first else { return nil }
        let name = HealthIngestType.displayName(first.recordType)
        let code = HealthIngestReadErrorCopy.codeText(first.code)
        if persisted.count == 1 {
            return "\(name) read error \(code)"
        }
        return "\(name) read error \(code) · \(persisted.count) types"
    }

    var diagnosticsSummary: String {
        HealthIngestDiagnosticsLine.summary(
            openReadErrors: openReadErrorCount,
            rejectedCount: rejectedCount,
            queueDepth: queueDepth
        )
    }

    static let rewritingTitle = "Rewriting"
    static let rewritingPhase = "Rewriting stored Trio history"
    /// Appended to the rows-sent line when a rewrite is up and the queue is empty.
    static let liveUploadsCurrent = "Live uploads are current"

    /// Shown on the dot while HealthKit cannot read because the iPhone is locked.
    static let pausedTitle = "Paused"
    /// Stored error text for a locked phone. The card title is `pausedTitle`.
    static let pausedUntilUnlock = "Paused until iPhone is unlocked"
    static let cantReachTitle = "Can't reach the server"
    static let serverErrorTitle = "Server error"
    static let readFailedTitle = "Read failed"
    static let queueOpenTitle = "Can't open the queue"
    static let encodeTitle = "Can't encode a batch"
    static let oversizedTitle = "A record was dropped"
    static let queueOpenError = "Could not open the on-device queue."
    static let encodeError = "Could not encode a batch."
    static let oversizedError = "A record payload was over 128 KiB and was dropped."
    static let unreadableResponseError = "The server response was not a per-record result."

    /// The 401 line `send` stores in `lastError`. The dot title is `tokenRejectedTitle`.
    static let tokenRejectedError = "The server rejected the token (HTTP 401)."
    static let tokenRejectedTitle = "Token rejected"

    /// The 403 line `send` stores in `lastError`. The dot title is `deviceIdRejectedTitle`.
    static let deviceIdRejectedError = "The server returned 403. The device id must match the token's device id."
    static let deviceIdRejectedTitle = "Device id rejected"

    var isPausedUntilUnlock: Bool { failureKind == .paused }

    var isTokenRejected: Bool { failureKind == .tokenRejected }

    var isDeviceIdRejected: Bool { failureKind == .deviceRejected }

    /// A persistent, actionable problem. A first network or read failure stays off the card.
    /// A rejected record never appears here.
    var showsLastError: Bool { cardAction != nil }

    /// Pause, a rejected token, or a rejected device id mean the pass is not reading.
    private var holdsBackfill: Bool {
        isTokenRejected || isDeviceIdRejected || isPausedUntilUnlock
    }

    var isRewriting: Bool { rewrite != nil }

    /// HealthKit backfill owns the card while it is running. Otherwise the rewrite does.
    var progressCard: HealthIngestBackfillProgress? {
        if backfillRunning { return backfill }
        return rewrite
    }

    /// The status-row spinner. Off while the card is a pause or an actionable problem.
    var showsStatusSpinner: Bool {
        (backfillRunning || isRewriting) && !holdsBackfill && !showsLastError
    }

    /// "Reading Health samples", "Waiting to reach the server", or the rewrite phase.
    /// The day counter stays up either way.
    var showsBackfillPhase: Bool {
        backfillRunning && showsStatusSpinner && backfill != nil
    }

    /// Phase line for whichever card is on screen.
    var showsProgressPhase: Bool {
        showsStatusSpinner && progressCard != nil
    }

    /// The single line under the bar. A quiet live note shares that line while a rewrite's queue is empty.
    var rowsSentLine: String? {
        guard let progress = progressCard else { return nil }
        let sent = "\(progress.rowsSent.formatted()) rows sent"
        if isRewriting, !backfillRunning, queueDepth == 0 {
            return "\(sent) · \(Self.liveUploadsCurrent)"
        }
        return sent
    }

    /// The dot's title. A persistent problem takes the card. A locked phone is "Paused".
    /// "Up to date" requires an empty queue and a cleared rewrite cursor.
    var stateTitle: String {
        if let title = HealthIngestCardPolicy.title(for: failureKind, failureCount: failureCount) {
            return title
        }
        if isPausedUntilUnlock { return Self.pausedTitle }
        if backfillRunning { return "Backfilling" }
        if isRewriting { return Self.rewritingTitle }
        if queueDepth > 0 { return "Uploading" }
        return "Up to date"
    }

    /// Red sentence under the title. Nil for a silent first failure and for record rejections.
    var cardAction: String? {
        HealthIngestCardPolicy.action(for: failureKind, message: lastError, failureCount: failureCount)
    }

    func lastSuccessPhrase(now: Date = Date()) -> String {
        Self.lastSuccessPhrase(at: lastSuccess, now: now)
    }

    static func lastSuccessPhrase(at date: Date?, now: Date) -> String {
        guard let date else { return "No successful upload yet" }
        return "Last success · \(relativeSuccess(from: date, now: now))"
    }

    static func relativeSuccess(from date: Date, now: Date) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        if seconds < 45 { return "just now" }
        if seconds < 3_600 {
            return "\(max(1, seconds / 60)) min ago"
        }
        if seconds < 86_400 {
            let hours = seconds / 3_600
            return hours == 1 ? "1 hr ago" : "\(hours) hr ago"
        }
        let days = seconds / 86_400
        return days == 1 ? "1 day ago" : "\(days) days ago"
    }
}

enum HealthIngestCardPolicy {
    /// Network, other HTTP, an unreadable response, and read errors wait for a second failed pass.
    static let persistedFailureCount = 2

    static func title(for kind: HealthIngestFailureKind?, failureCount: Int) -> String? {
        guard let issue = visible(kind, failureCount: failureCount) else { return nil }
        switch issue {
        case .tokenRejected: return HealthIngestStatus.tokenRejectedTitle
        case .deviceRejected: return HealthIngestStatus.deviceIdRejectedTitle
        case .unreachable: return HealthIngestStatus.cantReachTitle
        case .http, .unreadableResponse: return HealthIngestStatus.serverErrorTitle
        case .read: return HealthIngestStatus.readFailedTitle
        case .queueOpen: return HealthIngestStatus.queueOpenTitle
        case .encode: return HealthIngestStatus.encodeTitle
        case .oversized: return HealthIngestStatus.oversizedTitle
        case .recordRejected, .paused: return nil
        }
    }

    static func action(for kind: HealthIngestFailureKind?, message: String?, failureCount: Int) -> String? {
        guard let issue = visible(kind, failureCount: failureCount) else { return nil }
        switch issue {
        case .tokenRejected: return "Replace the token on the Server screen."
        case .deviceRejected: return "The device id has to match the token."
        case .unreachable: return "Still failing after a retry."
        case .http, .unreadableResponse, .read, .queueOpen, .encode, .oversized:
            return message
        case .recordRejected, .paused: return nil
        }
    }

    private enum Issue: Equatable {
        case tokenRejected
        case deviceRejected
        case unreachable
        case http
        case unreadableResponse
        case read
        case queueOpen
        case encode
        case oversized
        case recordRejected
        case paused

        var showsImmediately: Bool {
            switch self {
            case .tokenRejected, .deviceRejected, .queueOpen, .encode, .oversized: return true
            default: return false
            }
        }
    }

    private static func visible(_ kind: HealthIngestFailureKind?, failureCount: Int) -> Issue? {
        guard let issue = classify(kind) else { return nil }
        switch issue {
        case .recordRejected, .paused: return nil
        case _ where issue.showsImmediately: return issue
        case _ where failureCount >= persistedFailureCount: return issue
        default: return nil
        }
    }

    private static func classify(_ kind: HealthIngestFailureKind?) -> Issue? {
        switch kind {
        case .paused: return .paused
        case .tokenRejected: return .tokenRejected
        case .deviceRejected: return .deviceRejected
        case .queueOpen: return .queueOpen
        case .encode: return .encode
        case .oversized: return .oversized
        case .unreadableResponse: return .unreadableResponse
        case .unreachable: return .unreachable
        case .http: return .http
        case .recordRejected: return .recordRejected
        case .read: return .read
        case nil: return nil
        }
    }
}

/// Upload preferences live in UserDefaults. The bearer token lives only in the Keychain.
final class HealthIngestSettingsStore {
    static let tokenKey = "HealthIngest.token"
    private let defaultsKey = "HealthIngest.preferences"
    private let defaults: UserDefaults
    private let keychain: Keychain

    init(defaults: UserDefaults = .standard, keychain: Keychain) {
        self.defaults = defaults
        self.keychain = keychain
    }

    func load() -> HealthIngestPreferences {
        guard let data = defaults.data(forKey: defaultsKey),
              let preferences = try? JSONDecoder().decode(HealthIngestPreferences.self, from: data)
        else { return .initial }
        return preferences
    }

    func save(_ preferences: HealthIngestPreferences) {
        guard let data = try? JSONEncoder().encode(preferences) else { return }
        defaults.set(data, forKey: defaultsKey)
    }

    func hasToken() -> Bool {
        guard case let .success(value) = keychain.getValue(String.self, forKey: Self.tokenKey) else { return false }
        return !(value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func token() -> String? {
        guard case let .success(value) = keychain.getValue(String.self, forKey: Self.tokenKey) else { return nil }
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    func setToken(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            keychain.removeObject(forKey: Self.tokenKey)
        } else {
            keychain.setValue(trimmed, forKey: Self.tokenKey)
        }
    }

    private let tokenRevisionKey = "HealthIngest.tokenRevision"
    private let connectionKey = "HealthIngest.connectionCheck"

    func tokenRevision() -> Int {
        defaults.integer(forKey: tokenRevisionKey)
    }

    @discardableResult  func bumpTokenRevision() -> Int {
        let next = tokenRevision() + 1
        defaults.set(next, forKey: tokenRevisionKey)
        return next
    }

    func loadConnection() -> HealthIngestConnectionCheck? {
        guard let data = defaults.data(forKey: connectionKey) else { return nil }
        return try? JSONDecoder().decode(HealthIngestConnectionCheck.self, from: data)
    }

    func saveConnection(_ check: HealthIngestConnectionCheck?) {
        if let check, let data = try? JSONEncoder().encode(check) {
            defaults.set(data, forKey: connectionKey)
        } else {
            defaults.removeObject(forKey: connectionKey)
        }
    }
}

struct HealthIngestConnectionCheck: Codable, Equatable {
    enum Kind: String, Codable {
        case connected
        case timedOut
        case tokenRejected
        case badURL
        case http
        case unreachable
    }

    var url: String
    var deviceID: String
    var tokenRevision: Int
    var testedAt: Date
    var kind: Kind
    var latencyMS: Int?
    var httpCode: Int?

    /// A successful upload refreshes Connected and keeps a latency only when this
    /// check is already for the same address, device, and token. A transport failure
    /// replaces that with the matching failure. A different address or token does not
    /// keep the old latency.
    static func afterUpload(
        previous: HealthIngestConnectionCheck?,
        outcome: HealthIngestUploadOutcome,
        url: String,
        deviceID: String,
        tokenRevision: Int
    ) -> HealthIngestConnectionCheck {
        let same = previous?.url == url && previous?.deviceID == deviceID && previous?.tokenRevision == tokenRevision
        switch outcome {
        case let .succeeded(at):
            return HealthIngestConnectionCheck(
                url: url,
                deviceID: deviceID,
                tokenRevision: tokenRevision,
                testedAt: at,
                kind: .connected,
                latencyMS: same ? previous?.latencyMS : nil,
                httpCode: nil
            )
        case let .tokenRejected(at):
            return failure(.tokenRejected, at: at, url: url, deviceID: deviceID, tokenRevision: tokenRevision)
        case let .timedOut(at):
            return failure(.timedOut, at: at, url: url, deviceID: deviceID, tokenRevision: tokenRevision)
        case let .unreachable(at):
            return failure(.unreachable, at: at, url: url, deviceID: deviceID, tokenRevision: tokenRevision)
        case let .http(code, at):
            return HealthIngestConnectionCheck(
                url: url,
                deviceID: deviceID,
                tokenRevision: tokenRevision,
                testedAt: at,
                kind: .http,
                latencyMS: nil,
                httpCode: code
            )
        }
    }

    private static func failure(
        _ kind: Kind,
        at: Date,
        url: String,
        deviceID: String,
        tokenRevision: Int
    ) -> HealthIngestConnectionCheck {
        HealthIngestConnectionCheck(
            url: url,
            deviceID: deviceID,
            tokenRevision: tokenRevision,
            testedAt: at,
            kind: kind,
            latencyMS: nil,
            httpCode: nil
        )
    }
}

enum HealthIngestUploadOutcome: Equatable {
    case succeeded(at: Date)
    case tokenRejected(at: Date)
    case timedOut(at: Date)
    case unreachable(at: Date)
    case http(code: Int, at: Date)
}

enum HealthIngestConnectionResolver {
    /// Not tested when the saved check is for a different address, device, or token.
    static func phase(
        check: HealthIngestConnectionCheck?,
        url: String,
        deviceID: String,
        hasToken: Bool,
        tokenRevision: Int,
        testing: Bool
    ) -> HealthIngestConnectionPhase {
        if testing { return .testing }
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = HealthIngestOrigin.parse(trimmed) != nil
        let matches = check?.url == trimmed && check?.deviceID == deviceID && check?.tokenRevision == tokenRevision
        if let check, matches, check.kind == .badURL {
            return .badURL(testedAt: check.testedAt)
        }
        guard parsed, hasToken else { return .notConfigured }
        guard let check, matches else { return .notTested }
        switch check.kind {
        case .connected:
            return .connected(milliseconds: check.latencyMS, testedAt: check.testedAt)
        case .timedOut:
            return .timedOut(testedAt: check.testedAt)
        case .tokenRejected:
            return .tokenRejected(testedAt: check.testedAt)
        case .badURL:
            return .badURL(testedAt: check.testedAt)
        case .http:
            return .http(code: check.httpCode ?? 0, testedAt: check.testedAt)
        case .unreachable:
            return .unreachable(testedAt: check.testedAt)
        }
    }
}

enum HealthIngestProbe: Equatable {
    case badURL
    case missingToken
    case connected(milliseconds: Int)
    case tokenRejected
    case timedOut
    case http(Int)
    case unreachable
}

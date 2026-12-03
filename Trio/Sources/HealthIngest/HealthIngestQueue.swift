import Foundation

enum HealthIngestBackoff {
    /// 30s, 60s, 120s, 240s, 480s, then 15 minutes.
    static func delay(afterFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        let shift = min(failures - 1, 5)
        return min(30 * pow(2.0, Double(shift)), 15 * 60)
    }
}

struct HealthIngestQueuedRecord: Codable, Equatable {
    var record: HealthIngestRecord
    var bytes: Int
    var hash: String
    var failures: Int
    var notBefore: Date
    /// HealthKit history read. Incremental Health samples stay false.
    var fromBackfill: Bool

    init(
        record: HealthIngestRecord,
        bytes: Int,
        hash: String,
        failures: Int,
        notBefore: Date,
        fromBackfill: Bool = false
    ) {
        self.record = record
        self.bytes = bytes
        self.hash = hash
        self.failures = failures
        self.notBefore = notBefore
        self.fromBackfill = fromBackfill
    }

    private enum CodingKeys: String, CodingKey {
        case record
        case bytes
        case hash
        case failures
        case notBefore
        case fromBackfill
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        record = try container.decode(HealthIngestRecord.self, forKey: .record)
        bytes = try container.decode(Int.self, forKey: .bytes)
        hash = try container.decode(String.self, forKey: .hash)
        failures = try container.decode(Int.self, forKey: .failures)
        notBefore = try container.decode(Date.self, forKey: .notBefore)
        fromBackfill = try container.decodeIfPresent(Bool.self, forKey: .fromBackfill) ?? false
    }
}

struct HealthIngestReceipt: Codable, Equatable {
    enum State: String, Codable {
        case accepted
        case rejected
    }

    var key: String
    var hash: String
    var state: State
    var at: Date
}

struct HealthIngestSpillSegment: Codable, Equatable {
    var id: Int
    var count: Int
}

struct HealthIngestSpillManifest: Codable, Equatable {
    /// Oldest first.
    var segments: [HealthIngestSpillSegment] = []
    var nextID = 1

    var count: Int { segments.reduce(0) { $0 + $1.count } }
}

struct HealthIngestEnqueueResult: Equatable {
    var queued: Int
    var oversized: Int
    var succeeded: Bool
}

struct HealthIngestRejectReason: Codable, Equatable {
    var type: String
    var reason: String
    var message: String
    var count: Int
    var lastSeen: Date
}

struct HealthIngestRejectLog: Codable, Equatable {
    static let capacity = 200

    /// Newest last. Only the latest samples; reasons below survive after this rolls.
    var events: [HealthIngestRejectEvent] = []
    /// One row per type and reason. Status and the detail screen both read this.
    var reasons: [HealthIngestRejectReason] = []
    /// True when this value was decoded from the old `counts` map and should be rewritten.
    var didMigrateLegacyCounts = false

    var total: Int { reasons.reduce(0) { $0 + $1.count } }

    var latestReason: String? {
        reasons.max(by: { $0.lastSeen < $1.lastSeen })?.reason
    }

    mutating func append(type: String, reason: String, message: String, at: Date) {
        events.append(HealthIngestRejectEvent(type: type, reason: reason, message: message, at: at))
        if events.count > Self.capacity {
            events.removeFirst(events.count - Self.capacity)
        }
        if let index = reasons.firstIndex(where: { $0.type == type && $0.reason == reason }) {
            reasons[index].count += 1
            reasons[index].message = message
            reasons[index].lastSeen = at
        } else {
            reasons.append(
                HealthIngestRejectReason(type: type, reason: reason, message: message, count: 1, lastSeen: at)
            )
        }
    }

    func groups() -> [HealthIngestRejectGroup] {
        reasons.map {
            HealthIngestRejectGroup(
                type: $0.type,
                reason: $0.reason,
                message: $0.message,
                count: $0.count,
                lastSeen: $0.lastSeen
            )
        }
        .sorted { lhs, rhs in
            if lhs.type != rhs.type { return lhs.type < rhs.type }
            return lhs.lastSeen > rhs.lastSeen
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(events, forKey: .events)
        try container.encode(reasons, forKey: .reasons)
    }

    private enum CodingKeys: String, CodingKey {
        case events
        case reasons
        case counts
    }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        events = try container.decodeIfPresent([HealthIngestRejectEvent].self, forKey: .events) ?? []
        reasons = try container.decodeIfPresent([HealthIngestRejectReason].self, forKey: .reasons) ?? []
        guard reasons.isEmpty, let counts = try container.decodeIfPresent([String: Int].self, forKey: .counts),
              !counts.isEmpty else { return }
        didMigrateLegacyCounts = true
        // A counts map with no samples never appeared in the detail list. Importing it
        // would bring back a stale total such as 15,893. Leave the store empty.
        guard !events.isEmpty else { return }
        for (key, count) in counts {
            let parts = key.split(separator: "\n", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let match = events.last { $0.type == parts[0] && $0.reason == parts[1] }
            reasons.append(
                HealthIngestRejectReason(
                    type: parts[0],
                    reason: parts[1],
                    message: match?.message ?? parts[1],
                    count: count,
                    lastSeen: match?.at ?? .distantPast
                )
            )
        }
    }
}

/// Why a HealthKit read failed. Display copy switches on this and never on a stored sentence.
enum HealthIngestReadErrorKind: String, Codable, Equatable {
    case timedOut
    case databaseInaccessible
    case other

    static func classify(_ code: Int, domain: String? = nil) -> Self {
        if code == HealthIngestProtectedData.databaseInaccessibleCode {
            if let domain, domain != HealthIngestProtectedData.errorDomain {
                return .other
            }
            return .databaseInaccessible
        }
        switch code {
        case HealthIngestBackfillErrorCode.timedOut:
            return .timedOut
        default:
            return .other
        }
    }
}

struct HealthIngestReadErrorEvent: Codable, Equatable, Identifiable {
    var id: UUID
    var recordType: String
    var code: Int
    var kind: HealthIngestReadErrorKind
    var at: Date
    var resolvedAt: Date?
    var chunkStart: Date
    var chunkEnd: Date?
    var timeoutSeconds: TimeInterval
    /// Span the failed read requested, in whole seconds. This is the chunk
    /// setting, not the length of the date window, which can end sooner.
    /// Logs written before this field omit it.
    var chunkSpanSeconds: Int? = nil
    /// Nil on rows written before incremental and backfill failures were stored separately.
    var mode: HealthIngestReadMode? = nil
}

/// On-disk HealthKit read failures, beside the reject log. Newest last. The cap counts
/// open and resolved rows together.
struct HealthIngestReadErrorLog: Codable, Equatable {
    static let capacity = 200

    var events: [HealthIngestReadErrorEvent] = []

    var openEvents: [HealthIngestReadErrorEvent] {
        events.filter { $0.resolvedAt == nil }.sorted { $0.at > $1.at }
    }

    var resolvedEvents: [HealthIngestReadErrorEvent] {
        events.filter { $0.resolvedAt != nil }.sorted {
            ($0.resolvedAt ?? $0.at) > ($1.resolvedAt ?? $1.at)
        }
    }

    mutating func record(
        recordType: String,
        code: Int,
        at: Date,
        chunkStart: Date,
        chunkEnd: Date?,
        timeoutSeconds: TimeInterval,
        chunkSpanSeconds: Int?,
        mode: HealthIngestReadMode? = nil,
        errorDomain: String? = nil,
        id: UUID = UUID()
    ) {
        events.append(
            HealthIngestReadErrorEvent(
                id: id,
                recordType: recordType,
                code: code,
                kind: HealthIngestReadErrorKind.classify(code, domain: errorDomain),
                at: at,
                resolvedAt: nil,
                chunkStart: chunkStart,
                chunkEnd: chunkEnd,
                timeoutSeconds: timeoutSeconds,
                chunkSpanSeconds: chunkSpanSeconds,
                mode: mode
            )
        )
        if events.count > Self.capacity {
            events.removeFirst(events.count - Self.capacity)
        }
    }

    mutating func resolve(recordType: String, at: Date) {
        resolve(recordType: recordType, mode: nil, at: at)
    }

    /// `mode` nil resolves every open row for the type. A named mode leaves the other mode open.
    /// Rows written before modes existed resolve with a backfill success.
    mutating func resolve(recordType: String, mode: HealthIngestReadMode?, at: Date) {
        for index in events.indices where events[index].recordType == recordType && events[index].resolvedAt == nil {
            let stored = events[index].mode
            let matches = mode == nil || stored == mode || (stored == nil && mode == .backfill)
            if matches {
                events[index].resolvedAt = at
            }
        }
    }
}

struct HealthIngestPersistedStatus: Codable, Equatable {
    var lastSuccess: Date?
    var lastError: String?
    /// Absent in status files written before the typed failure kind.
    var failureKind: HealthIngestFailureKind?
}

/// On-disk queue, uploaded-id log, and HealthKit anchors. Writes are atomic and survive relaunch.
final class HealthIngestDisk {
    let directory: URL
    private let lock = NSLock()
    private let encoder = HealthIngestWire.makeEncoder()
    private let decoder = HealthIngestWire.makeDecoder()

    init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    static func makeDefault() throws -> HealthIngestDisk {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return try HealthIngestDisk(directory: base.appendingPathComponent("HealthIngest", isDirectory: true))
    }

    func loadQueue() -> [HealthIngestQueuedRecord] {
        loadQueue(named: "queue.json")
    }

    func loadQueue(named name: String) -> [HealthIngestQueuedRecord] {
        load([HealthIngestQueuedRecord].self, name: name) ?? []
    }

    @discardableResult
    func saveQueue(_ items: [HealthIngestQueuedRecord]) -> Bool {
        saveQueue(items, named: "queue.json")
    }

    @discardableResult
    func saveQueue(_ items: [HealthIngestQueuedRecord], named name: String) -> Bool {
        save(items, name: name)
    }

    /// Records beyond the in-memory window live in small segment files of at most
    /// `HealthIngestQueue.segmentSize` rows each, so memory and every rewrite stay bounded.
    func loadSpillManifest() -> HealthIngestSpillManifest {
        loadSpillManifest(named: "queue-spill.json")
    }

    func loadSpillManifest(named name: String) -> HealthIngestSpillManifest {
        load(HealthIngestSpillManifest.self, name: name) ?? HealthIngestSpillManifest()
    }

    @discardableResult
    func saveSpillManifest(_ manifest: HealthIngestSpillManifest) -> Bool {
        saveSpillManifest(manifest, named: "queue-spill.json")
    }

    @discardableResult
    func saveSpillManifest(_ manifest: HealthIngestSpillManifest, named name: String) -> Bool {
        save(manifest, name: name)
    }

    func loadSpillSegment(_ id: Int) -> [HealthIngestQueuedRecord] {
        loadSpillSegment(prefix: "queue-spill-", id: id)
    }

    func loadSpillSegment(prefix: String, id: Int) -> [HealthIngestQueuedRecord] {
        load([HealthIngestQueuedRecord].self, name: "\(prefix)\(id).json") ?? []
    }

    @discardableResult
    func saveSpillSegment(_ id: Int, _ items: [HealthIngestQueuedRecord]) -> Bool {
        saveSpillSegment(prefix: "queue-spill-", id: id, items)
    }

    @discardableResult
    func saveSpillSegment(prefix: String, id: Int, _ items: [HealthIngestQueuedRecord]) -> Bool {
        save(items, name: "\(prefix)\(id).json")
    }

    func deleteSpillSegment(_ id: Int) {
        deleteSpillSegment(prefix: "queue-spill-", id: id)
    }

    func deleteSpillSegment(prefix: String, id: Int) {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(prefix)\(id).json"))
    }

    func loadReceipts() -> [HealthIngestReceipt] {
        load([HealthIngestReceipt].self, name: "receipts.json") ?? []
    }

    @discardableResult
    func saveReceipts(_ receipts: [HealthIngestReceipt]) -> Bool {
        save(receipts, name: "receipts.json")
    }

    func loadAnchors() -> [String: Data] {
        guard let stored = load([String: String].self, name: "anchors.json") else { return [:] }
        var anchors: [String: Data] = [:]
        for (key, value) in stored {
            if let data = Data(base64Encoded: value) {
                anchors[key] = data
            }
        }
        return anchors
    }

    @discardableResult
    func saveAnchors(_ anchors: [String: Data]) -> Bool {
        let stored = anchors.mapValues { $0.base64EncodedString() }
        return save(stored, name: "anchors.json")
    }

    func loadCursors() -> [String: Date] {
        load([String: Date].self, name: "cursors.json") ?? [:]
    }

    @discardableResult
    func saveCursors(_ cursors: [String: Date]) -> Bool {
        save(cursors, name: "cursors.json")
    }

    func loadBackfillProgress() -> HealthIngestPersistedBackfill? {
        load(HealthIngestPersistedBackfill.self, name: "backfill-progress.json")
    }

    func saveBackfillProgress(_ progress: HealthIngestPersistedBackfill) {
        save(progress, name: "backfill-progress.json")
    }

    func loadStatus() -> HealthIngestPersistedStatus {
        load(HealthIngestPersistedStatus.self, name: "status.json") ?? HealthIngestPersistedStatus()
    }

    func saveStatus(_ status: HealthIngestPersistedStatus) {
        save(status, name: "status.json")
    }

    func loadFirstSeen() -> [String: Date] {
        load([String: Date].self, name: "first-seen.json") ?? [:]
    }

    @discardableResult
    func saveFirstSeen(_ seen: [String: Date]) -> Bool {
        save(seen, name: "first-seen.json")
    }

    func loadSettingsActivations() -> HealthIngestSettingsActivationState {
        load(HealthIngestSettingsActivationState.self, name: HealthIngestSettingsActivationStore.fileName)
            ?? HealthIngestSettingsActivationState()
    }

    @discardableResult
    func saveSettingsActivations(_ state: HealthIngestSettingsActivationState) -> Bool {
        save(state, name: HealthIngestSettingsActivationStore.fileName)
    }

    /// Ids the server has accepted, keyed by record type. Missing keys were not scanned.
    func loadUploadedIDs() -> [String: [String]] {
        load([String: [String]].self, name: "uploaded-ids.json") ?? [:]
    }

    @discardableResult
    func saveUploadedIDs(_ ids: [String: [String]]) -> Bool {
        save(ids, name: "uploaded-ids.json")
    }

    func loadRejectedCount() -> Int {
        load(Int.self, name: "rejected-count.json") ?? 0
    }

    func saveRejectedCount(_ count: Int) {
        save(count, name: "rejected-count.json")
    }

    /// Nil until a build that counts backfill rows has saved the file.
    func loadBackfillWaiting() -> Int? {
        let url = directory.appendingPathComponent("backfill-waiting.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return load(Int.self, name: "backfill-waiting.json")
    }

    func saveBackfillWaiting(_ count: Int) {
        save(count, name: "backfill-waiting.json")
    }

    func loadRejectLog() -> HealthIngestRejectLog {
        load(HealthIngestRejectLog.self, name: "reject-log.json") ?? HealthIngestRejectLog()
    }

    func saveRejectLog(_ log: HealthIngestRejectLog) {
        save(log, name: "reject-log.json")
    }

    func loadReadErrorLog() -> HealthIngestReadErrorLog {
        load(HealthIngestReadErrorLog.self, name: "read-error-log.json") ?? HealthIngestReadErrorLog()
    }

    func saveReadErrorLog(_ log: HealthIngestReadErrorLog) {
        save(log, name: "read-error-log.json")
    }

    func loadTimeZone() -> String? {
        load(String.self, name: "timezone.json")
    }

    func saveTimeZone(_ identifier: String) {
        save(identifier, name: "timezone.json")
    }

    /// Where a long catch-up read stopped, so a relaunch continues instead of skipping the gap.
    func loadDiabetesResume() -> Date? {
        load([String: Date].self, name: "diabetes-resume.json")?["resume"]
    }

    func saveDiabetesResume(_ date: Date?) {
        save(date.map { ["resume": $0] } ?? [:], name: "diabetes-resume.json")
    }

    /// Next Core Data read for a mapping rewind that does not reset HealthKit.
    /// Kept apart from the HealthKit backfill window and from `diabetes-resume.json`.
    func loadHistoricalResume() -> Date? {
        load([String: Date].self, name: "historical-resume.json")?["resume"]
    }

    func saveHistoricalResume(_ date: Date?) {
        save(date.map { ["resume": $0] } ?? [:], name: "historical-resume.json")
    }

    /// Exclusive end of a Core Data gap. Nil means the rewind walks to now.
    func loadHistoricalUntil() -> Date? {
        load([String: Date].self, name: "historical-until.json")?["until"]
    }

    func saveHistoricalUntil(_ date: Date?) {
        save(date.map { ["until": $0] } ?? [:], name: "historical-until.json")
    }

    func loadHorizon() -> HealthIngestHorizon.Record? {
        load(HealthIngestHorizon.Record.self, name: "horizon.json")
    }

    func saveHorizon(_ record: HealthIngestHorizon.Record) {
        save(record, name: "horizon.json")
    }

    /// Written once the automatic year read has been cleared. A later launch does not clear a user pass.
    func loadAutoHorizonCancelled() -> Bool {
        load(Bool.self, name: "auto-horizon-cancelled.json") ?? false
    }

    func saveAutoHorizonCancelled() {
        save(true, name: "auto-horizon-cancelled.json")
    }

    /// Exclusive end of a HealthKit gap, keyed by record type. Missing keys read through now.
    func loadBackfillUntils() -> [String: Date] {
        load([String: Date].self, name: "backfill-until.json") ?? [:]
    }

    func saveBackfillUntils(_ untils: [String: Date]) {
        save(untils, name: "backfill-until.json")
    }

    func loadBackfillState() -> HealthIngestBackfillStateFile? {
        load(HealthIngestBackfillStateFile.self, name: "backfill-state.json")
    }

    func saveBackfillState(_ state: HealthIngestBackfillStateFile) {
        save(state, name: "backfill-state.json")
    }

    /// Accepted rows for the Core Data rewrite card. Cleared when the cursor is cleared.
    func loadRewriteRowsSent() -> Int {
        load(Int.self, name: "rewrite-rows.json") ?? 0
    }

    func saveRewriteRowsSent(_ count: Int) {
        save(count, name: "rewrite-rows.json")
    }

    func loadMappingVersion() -> Int {
        load(Int.self, name: "mapping-version.json") ?? 0
    }

    func saveMappingVersion(_ version: Int) {
        save(version, name: "mapping-version.json")
    }

    /// Set once the pre-priority queue has been split. A crash before this is written retries.
    func loadPriorityMigrated() -> Bool {
        load(Bool.self, name: "priority-migrated.json") ?? false
    }

    @discardableResult
    func savePriorityMigrated() -> Bool {
        save(true, name: "priority-migrated.json")
    }

    private func load<T: Decodable>(_ type: T.Type, name: String) -> T? {
        try? read(type, name: name)
    }

    /// An absent optional file is distinct from an unreadable or malformed file.
    func read<T: Decodable>(_ type: T.Type, name: String) throws -> T? {
        lock.lock()
        defer { lock.unlock() }
        let url = directory.appendingPathComponent(name)
        do {
            return try decoder.decode(type, from: Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    @discardableResult
    private func save(_ value: some Encodable, name: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let url = directory.appendingPathComponent(name)
        do {
            let data = try encoder.encode(value)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            return false
        }
    }
}

/// HealthKit reads pause once this many Health rows are queued. The Trio lane has no such cap.
enum HealthIngestBacklog {
    static let foregroundHighWater = 6000
    static let backgroundHighWater = 1500
}

/// Which reads one pass may start. A HealthKit backlog never blocks Trio records.
enum HealthIngestReadGate {
    struct Decision: Equatable {
        var readDiabetes: Bool
        var readHealthKit: Bool
    }

    /// Trio reads wait only when their own lane holds this many rows. A foreground
    /// catch-up is a two-day chunk, so this fits several chunks, then pauses until
    /// uploads drain the lane.
    static let priorityCap = 2000

    static func decide(
        healthKitDepth: Int,
        priorityDepth: Int,
        highWater: Int,
        throttled: Bool,
        priorityCap: Int = priorityCap
    ) -> Decision {
        Decision(
            readDiabetes: !throttled && priorityDepth < priorityCap,
            readHealthKit: healthKitDepth < highWater
        )
    }
}

/// HealthKit enqueue while the Trio flush cannot reach the server.
/// The Trio lane is not capped and its rows are not dropped. They still leave the queue first.
enum HealthIngestCollectPolicy {
    struct Input: Equatable {
        var trioFlushFailed: Bool
        /// Trio rows are still queued after the drain. Set when the drain stopped for a failure or a backoff.
        var trioRowsWaiting: Bool
        var healthKitDepth: Int
        var highWater: Int
    }

    struct Decision: Equatable {
        var readHealthKit: Bool
        /// Post rows that are already queued. Stays off after a failed flush so Health rows are not sent ahead of Trio.
        var flushQueuedHealth: Bool
    }

    static func decide(_ input: Input) -> Decision {
        let holdForTrio = input.trioRowsWaiting && !input.trioFlushFailed
        let underCap = input.healthKitDepth < input.highWater
        return Decision(
            readHealthKit: underCap && !holdForTrio,
            flushQueuedHealth: !input.trioFlushFailed && !holdForTrio
        )
    }
}

/// Two on-disk lanes. Trio records sit in the priority lane and leave `nextBatch` first.
/// HealthKit backfill stays in the original queue. A queue written before the priority
/// lane is split on open so those rows still upload.
actor HealthIngestQueue {
    /// Rows kept in memory per lane. Anything beyond this goes to spill segments.
    static let windowCap = 1000
    static let segmentSize = 500

    private struct LaneFiles {
        var queueName: String
        var manifestName: String
        var segmentPrefix: String

        static let regular = LaneFiles(
            queueName: "queue.json",
            manifestName: "queue-spill.json",
            segmentPrefix: "queue-spill-"
        )
        static let priority = LaneFiles(
            queueName: "priority.json",
            manifestName: "priority-spill.json",
            segmentPrefix: "priority-spill-"
        )

        func segmentName(_ id: Int) -> String { "\(segmentPrefix)\(id).json" }
    }

    private final class Lane {
        var items: [HealthIngestQueuedRecord]
        var spill: HealthIngestSpillManifest
        /// A key points to its newest segment. Old builds could append the same key
        /// more than once. Keep only the index in memory, not the spilled payloads.
        var spillKeys: [String: Int]
        var spilledBackfillKeys: Set<String>
        var needsWindowRewrite = false
        let files: LaneFiles

        var count: Int { items.count + spillKeys.count }
        var backfillCount: Int { items.reduce(spilledBackfillKeys.count) { $0 + ($1.fromBackfill ? 1 : 0) } }

        init(
            items: [HealthIngestQueuedRecord] = [],
            spill: HealthIngestSpillManifest = HealthIngestSpillManifest(),
            spillKeys: [String: Int] = [:],
            spilledBackfillKeys: Set<String> = [],
            files: LaneFiles
        ) {
            self.items = items
            self.spill = spill
            self.spillKeys = spillKeys
            self.spilledBackfillKeys = spilledBackfillKeys
            self.files = files
        }

        func index(_ row: HealthIngestQueuedRecord, segmentID: Int) {
            let key = HealthIngestQueue.key(row.record)
            spillKeys[key] = segmentID
            if row.fromBackfill {
                spilledBackfillKeys.insert(key)
            } else {
                spilledBackfillKeys.remove(key)
            }
        }
    }

    private let disk: HealthIngestDisk
    private var priority: Lane
    private var regular: Lane
    private var lanesLoaded: Bool
    private var priorityMigrated: Bool
    private var receipts: [HealthIngestReceipt]
    private var receiptByKey: [String: HealthIngestReceipt]
    private var firstSeen: [String: Date]
    /// Accepted receipts stay so deletions can be detected. Rejected receipts
    /// only need to prevent an immediate resend; a large rejected set made
    /// `receipts.json` expensive to decode at launch.
    static let receiptCap = 4000
    static let rejectedReceiptCap = 2000
    private let snapshotInterval: TimeInterval = 24 * 3600
    init(disk: HealthIngestDisk) {
        self.disk = disk
        let regular = try? Self.loadLane(.regular, disk: disk)
        let priority = try? Self.loadLane(.priority, disk: disk)
        self.regular = regular ?? Lane(files: .regular)
        self.priority = priority ?? Lane(files: .priority)
        lanesLoaded = regular != nil && priority != nil
        priorityMigrated = disk.loadPriorityMigrated()
        if let regular, let priority {
            if !priorityMigrated, Self.migrateLegacyPriorityRows(disk: disk, regular: regular, priority: priority) {
                priorityMigrated = disk.savePriorityMigrated()
            }
            Self.refillWindow(regular, disk: disk)
            Self.refillWindow(priority, disk: disk)
            disk.saveBackfillWaiting(regular.backfillCount)
        }
        let stored = disk.loadReceipts()
        receipts = stored
        receiptByKey = Dictionary(stored.map { ($0.key, $0) }, uniquingKeysWith: { _, new in new })
        firstSeen = disk.loadFirstSeen()
    }

    private func prepareLanes() -> Bool {
        if !lanesLoaded {
            guard let regular = try? Self.loadLane(.regular, disk: disk),
                  let priority = try? Self.loadLane(.priority, disk: disk)
            else { return false }
            self.regular = regular
            self.priority = priority
            lanesLoaded = true
        }
        if !priorityMigrated {
            guard Self.migrateLegacyPriorityRows(disk: disk, regular: regular, priority: priority),
                  disk.savePriorityMigrated()
            else { return false }
            priorityMigrated = true
        }
        return true
    }

    private static func uniqueRows(_ rows: [HealthIngestQueuedRecord]) -> [HealthIngestQueuedRecord] {
        var seen = Set<String>()
        return rows.reversed().filter { seen.insert(key($0.record)).inserted }.reversed()
    }

    /// A queue file written before spill segments existed can hold tens of thousands
    /// of rows. Move the excess to segments once so memory is bounded from here on.
    private static func loadLane(_ files: LaneFiles, disk: HealthIngestDisk) throws -> Lane {
        let window = try disk.read([HealthIngestQueuedRecord].self, name: files.queueName) ?? []
        let uniqueWindow = uniqueRows(window)
        let windowByKey = Dictionary(uniqueKeysWithValues: uniqueWindow.map { (key($0.record), $0) })
        let manifest = try disk.read(HealthIngestSpillManifest.self, name: files.manifestName) ?? HealthIngestSpillManifest()
        let lane = Lane(spill: manifest, files: files)
        var stagedWindowKeys = Set<String>()
        for segment in manifest.segments {
            guard let rows = try disk.read([HealthIngestQueuedRecord].self, name: files.segmentName(segment.id)) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            for row in rows {
                let rowKey = key(row.record)
                lane.index(row, segmentID: segment.id)
                if windowByKey[rowKey] == row { stagedWindowKeys.insert(rowKey) }
            }
        }
        // A legacy enqueue could put an updated spilled ID in a partly drained
        // window. Commit that update to the spill owner before hiding the window
        // copy. Identical copies are from a split/refill; use the last spill row.
        var edits: [Int: [String: HealthIngestQueuedRecord]] = [:]
        for (rowKey, row) in windowByKey where !stagedWindowKeys.contains(rowKey) {
            if let id = lane.spillKeys[rowKey] {
                edits[id, default: [:]][rowKey] = row
            }
        }
        for (id, changed) in edits {
            guard let stored = readSegment(id, lane: lane, disk: disk) else { throw CocoaError(.fileReadUnknown) }
            let rows = stored.map { changed[key($0.record)] ?? $0 }
            guard disk.saveSpillSegment(prefix: files.segmentPrefix, id: id, rows) else {
                throw CocoaError(.fileWriteUnknown)
            }
            for row in changed.values { lane.index(row, segmentID: id) }
        }
        lane.items = uniqueWindow.filter { lane.spillKeys[key($0.record)] == nil }
        lane.needsWindowRewrite = lane.items.count != window.count
        if lane.items.count > windowCap {
            let excess = Array(lane.items[windowCap...])
            if writeSpill(excess, lane: lane, disk: disk) {
                // The old file is still safe if shrinking it fails.
                lane.items.removeLast(excess.count)
                lane.needsWindowRewrite = !disk.saveQueue(lane.items, named: files.queueName)
            }
        }
        return lane
    }

    /// Copies Trio rows out of the original queue, then removes them. The copy is saved
    /// first so a crash leaves a duplicate, which the server upserts, rather than a gap.
    private static func migrateLegacyPriorityRows(disk: HealthIngestDisk, regular: Lane, priority: Lane) -> Bool {
        var moved = regular.items.filter { HealthIngestType.isPriorityLane($0.record.type) }
        for segment in regular.spill.segments {
            guard let rows = readSegment(segment.id, lane: regular, disk: disk) else { return false }
            moved.append(contentsOf: rows.filter {
                HealthIngestType.isPriorityLane($0.record.type) && regular.spillKeys[key($0.record)] == segment.id
            })
        }
        guard !moved.isEmpty else { return true }
        let windowKeys = Set(priority.items.map { key($0.record) })
        let fresh = uniqueRows(moved).filter {
            let rowKey = key($0.record)
            return !windowKeys.contains(rowKey) && priority.spillKeys[rowKey] == nil
        }
        let room = max(0, windowCap - priority.items.count)
        guard persistWindow(priority.items + fresh.prefix(room), lane: priority, disk: disk),
              writeSpill(Array(fresh.dropFirst(room)), lane: priority, disk: disk)
        else { return false }
        return removeRows(from: regular, disk: disk) { HealthIngestType.isPriorityLane($0.record.type) }
    }

    /// Same `(type, id)` is reused. A changed payload replaces a pending row and is sent again
    /// after a previous accept. An unchanged snapshot is sent again once a day.
    /// Callers pass at most a few hundred records at a time. Rows beyond the memory window are
    /// written to spill segments, so a large backfill never grows the in-memory queue.
    /// Trio records go to the priority lane. HealthKit records stay on the original lane.
    @discardableResult
    func enqueue(_ records: [HealthIngestRecord], fromBackfill: Bool = false, now: Date = Date()) -> Bool {
        enqueuePage(records, fromBackfill: fromBackfill, now: now).succeeded
    }

    // Keep source compatibility for callers that inspect the original counters.
    @_disfavoredOverload
    func enqueue(_ records: [HealthIngestRecord], fromBackfill: Bool = false, now: Date = Date()) -> HealthIngestEnqueueResult {
        enqueuePage(records, fromBackfill: fromBackfill, now: now)
    }

    /// False means the caller must keep its cursor/anchor and retry the page.
    /// A successful subset is retained and deduplicated on retry. Identical pending
    /// rows (including spill) and matching durable receipts also count as success.
    func enqueuePage(_ records: [HealthIngestRecord], fromBackfill: Bool = false, now: Date = Date()) -> HealthIngestEnqueueResult {
        guard !records.isEmpty else { return HealthIngestEnqueueResult(queued: 0, oversized: 0, succeeded: true) }
        guard prepareLanes() else { return HealthIngestEnqueueResult(queued: 0, oversized: 0, succeeded: false) }
        var oversized = 0
        let priorityEdit = EnqueueEdit(priority)
        let regularEdit = EnqueueEdit(regular)
        var seen = firstSeen
        for incoming in records {
            var record = incoming
            let canonical = HealthIngestCanonicalJSON.string(record.payload)
            let payloadBytes = canonical.utf8.count
            if payloadBytes > HealthIngestWire.maxPayloadBytes {
                oversized += 1
                continue
            }
            if HealthIngestType.contentAddressed.contains(record.type) {
                if let first = seen[record.id] {
                    record.start = first
                } else {
                    seen[record.id] = record.start
                }
            }
            let priorityLane = HealthIngestType.isPriorityLane(record.type)
            let edit = priorityLane ? priorityEdit : regularEdit
            let key = Self.key(record)
            let hash = Self.receiptHash(record, canonical: canonical)
            let row = HealthIngestQueuedRecord(
                record: record,
                bytes: Self.estimatedBytes(record, payloadBytes: payloadBytes),
                hash: hash,
                failures: 0,
                notBefore: now,
                fromBackfill: fromBackfill && !priorityLane
            )
            if let index = edit.windowIndex[key] {
                if Self.shouldReplace(edit.window[index], with: row) {
                    edit.window[index] = row
                    edit.windowChanges.insert(key)
                }
            } else if let segmentID = edit.lane.spillKeys[key] {
                if edit.segments[segmentID] == nil {
                    edit.segments[segmentID] = Self.readSegment(segmentID, lane: edit.lane, disk: disk)
                }
                guard let index = edit.segments[segmentID]?.firstIndex(where: { Self.key($0.record) == key }) else {
                    edit.failed = true
                    continue
                }
                if let old = edit.segments[segmentID]?[index], Self.shouldReplace(old, with: row) {
                    edit.segments[segmentID]?[index] = row
                    edit.segmentChanges[segmentID, default: []].insert(key)
                }
            } else if let index = edit.overflowIndex[key] {
                if Self.shouldReplace(edit.overflow[index], with: row) {
                    edit.overflow[index] = row
                }
            } else if let receipt = receiptByKey[key], receipt.hash == hash,
                      !(record.type == HealthIngestType.deletion && receipt.state == .rejected)
            {
                let daily = Self.isSnapshot(record.type) && receipt.state == .accepted &&
                    now.timeIntervalSince(receipt.at) >= snapshotInterval
                if daily { edit.append(row, key: key) }
            } else {
                edit.append(row, key: key)
            }
        }
        if seen != firstSeen {
            guard disk.saveFirstSeen(seen) else {
                return HealthIngestEnqueueResult(queued: 0, oversized: oversized, succeeded: false)
            }
            firstSeen = seen
        }
        var queued = 0
        var succeeded = oversized == 0
        for edit in [priorityEdit, regularEdit] {
            if edit.failed { succeeded = false }
            if edit.windowChanges.isEmpty || Self.persistWindow(edit.window, lane: edit.lane, disk: disk) {
                queued += edit.windowChanges.count
            } else {
                succeeded = false
            }
            // A failed refill may have left an old copy in the window file.
            // Remove it before overwriting its spill owner, so a restart can
            // never mistake the staged copy for a legacy update.
            if !edit.segmentChanges.isEmpty, !Self.persistWindow(edit.lane.items, lane: edit.lane, disk: disk) {
                succeeded = false
                continue
            }
            for (id, changed) in edit.segmentChanges.sorted(by: { $0.key < $1.key }) {
                guard let rows = edit.segments[id] else { continue }
                if disk.saveSpillSegment(prefix: edit.lane.files.segmentPrefix, id: id, rows) {
                    for row in rows where edit.lane.spillKeys[Self.key(row.record)] == id {
                        edit.lane.index(row, segmentID: id)
                    }
                    queued += changed.count
                } else {
                    succeeded = false
                }
            }
            if Self.writeSpill(edit.overflow, lane: edit.lane, disk: disk) {
                queued += edit.overflow.count
            } else {
                succeeded = false
            }
        }
        disk.saveBackfillWaiting(regular.backfillCount)
        return HealthIngestEnqueueResult(queued: queued, oversized: oversized, succeeded: succeeded)
    }

    private final class EnqueueEdit {
        let lane: Lane
        var window: [HealthIngestQueuedRecord]
        var windowIndex: [String: Int]
        var windowChanges = Set<String>()
        var overflow: [HealthIngestQueuedRecord] = []
        var overflowIndex: [String: Int] = [:]
        var segments: [Int: [HealthIngestQueuedRecord]] = [:]
        var segmentChanges: [Int: Set<String>] = [:]
        var failed = false

        init(_ lane: Lane) {
            self.lane = lane
            window = lane.items
            windowIndex = Dictionary(uniqueKeysWithValues: window.enumerated().map { (HealthIngestQueue.key($1.record), $0) })
        }

        func append(_ row: HealthIngestQueuedRecord, key: String) {
            if window.count < HealthIngestQueue.windowCap {
                windowIndex[key] = window.count
                windowChanges.insert(key)
                window.append(row)
            } else {
                overflowIndex[key] = overflow.count
                overflow.append(row)
            }
        }
    }

    private static func receiptHash(_ record: HealthIngestRecord, canonical: String? = nil) -> String {
        let payload = canonical ?? HealthIngestCanonicalJSON.string(record.payload)
        return HealthIngestCanonicalJSON.digest(canonical: record.receiptCanonical(payloadCanonical: payload))
    }

    private static func shouldReplace(_ old: HealthIngestQueuedRecord, with new: HealthIngestQueuedRecord) -> Bool {
        guard old.hash != new.hash else { return false }
        // A tombstone may be rediscovered while waiting for an acknowledgement.
        // Preserve the original timestamp and retry schedule for the same intent.
        if let oldTarget = deletionTarget(old.record), let newTarget = deletionTarget(new.record),
           oldTarget == newTarget
        {
            return false
        }
        return true
    }

    /// Serialized size is only used to cap a batch, so a cheap estimate is enough.
    private static func estimatedBytes(_ record: HealthIngestRecord, payloadBytes: Int) -> Int {
        payloadBytes
            + record.type.utf8.count
            + record.id.utf8.count
            + record.tz.utf8.count
            + record.provenanceWireUTF8Count()
            + 96
    }

    private static func readSegment(_ id: Int, lane: Lane, disk: HealthIngestDisk) -> [HealthIngestQueuedRecord]? {
        guard let rows = try? disk.read([HealthIngestQueuedRecord].self, name: lane.files.segmentName(id)) else { return nil }
        return uniqueRows(rows)
    }

    private static func persistWindow(_ items: [HealthIngestQueuedRecord], lane: Lane, disk: HealthIngestDisk) -> Bool {
        guard lane.needsWindowRewrite || lane.items != items else { return true }
        guard disk.saveQueue(items, named: lane.files.queueName) else { return false }
        lane.items = items
        lane.needsWindowRewrite = false
        return true
    }

    private static func writeSpill(_ rows: [HealthIngestQueuedRecord], lane: Lane, disk: HealthIngestDisk) -> Bool {
        guard !rows.isEmpty else { return true }
        var manifest = lane.spill
        var written: [Int] = []
        func removeUncommitted() {
            for id in written { disk.deleteSpillSegment(prefix: lane.files.segmentPrefix, id: id) }
        }
        var start = 0
        while start < rows.count {
            let end = min(start + segmentSize, rows.count)
            let chunk = Array(rows[start ..< end])
            let id = manifest.nextID
            guard disk.saveSpillSegment(prefix: lane.files.segmentPrefix, id: id, chunk) else {
                removeUncommitted()
                return false
            }
            written.append(id)
            manifest.segments.append(HealthIngestSpillSegment(id: id, count: chunk.count))
            manifest.nextID += 1
            start = end
        }
        guard disk.saveSpillManifest(manifest, named: lane.files.manifestName) else {
            removeUncommitted()
            return false
        }
        lane.spill = manifest
        for (index, row) in rows.enumerated() { lane.index(row, segmentID: written[index / segmentSize]) }
        return true
    }

    /// Window first, then the manifest, then the file. The manifest owns the
    /// staged copies until it commits, and the window cannot send them earlier.
    private static func refillWindow(_ lane: Lane, disk: HealthIngestDisk) {
        while lane.items.count < windowCap / 2, let first = lane.spill.segments.first {
            guard let stored = readSegment(first.id, lane: lane, disk: disk) else { return }
            let rows = stored.filter { lane.spillKeys[key($0.record)] == first.id }
            let window = lane.items + rows
            var manifest = lane.spill
            manifest.segments.removeFirst()
            if lane.needsWindowRewrite || !rows.isEmpty {
                guard disk.saveQueue(window, named: lane.files.queueName) else { return }
                lane.needsWindowRewrite = !rows.isEmpty
            }
            guard disk.saveSpillManifest(manifest, named: lane.files.manifestName) else { return }
            lane.spill = manifest
            lane.items = window
            lane.needsWindowRewrite = false
            for row in rows {
                let rowKey = key(row.record)
                lane.spillKeys.removeValue(forKey: rowKey)
                lane.spilledBackfillKeys.remove(rowKey)
            }
            disk.deleteSpillSegment(prefix: lane.files.segmentPrefix, id: first.id)
        }
    }

    private static func removeRows(
        from lane: Lane,
        disk: HealthIngestDisk,
        where shouldRemove: (HealthIngestQueuedRecord) -> Bool
    ) -> Bool {
        guard persistWindow(lane.items.filter { !shouldRemove($0) }, lane: lane, disk: disk) else { return false }
        var manifest = lane.spill
        manifest.segments = []
        var empty: [Int] = []
        for segment in lane.spill.segments {
            guard let rows = readSegment(segment.id, lane: lane, disk: disk) else { return false }
            let remaining = rows.filter { !shouldRemove($0) }
            if remaining.count != rows.count {
                guard disk.saveSpillSegment(prefix: lane.files.segmentPrefix, id: segment.id, remaining) else { return false }
                for row in rows where shouldRemove(row) {
                    let rowKey = key(row.record)
                    if lane.spillKeys[rowKey] == segment.id {
                        lane.spillKeys.removeValue(forKey: rowKey)
                        lane.spilledBackfillKeys.remove(rowKey)
                    }
                }
            }
            if remaining.isEmpty {
                empty.append(segment.id)
            } else {
                manifest.segments.append(HealthIngestSpillSegment(id: segment.id, count: remaining.count))
            }
        }
        // The contents already committed. Old counts and empty segments remain
        // safe if manifest cleanup fails; the next refill/migration may retry it.
        if manifest != lane.spill, disk.saveSpillManifest(manifest, named: lane.files.manifestName) {
            lane.spill = manifest
            for id in empty { disk.deleteSpillSegment(prefix: lane.files.segmentPrefix, id: id) }
        }
        return true
    }

    /// Priority lane first, then the HealthKit lane. One batch can hold both when the
    /// priority rows do not fill it. Ids are unchanged.
    func nextBatch(limit: Int, maxBytes: Int) -> [HealthIngestRecord] {
        guard limit > 0, prepareLanes() else { return [] }
        Self.refillWindow(priority, disk: disk)
        Self.refillWindow(regular, disk: disk)
        let now = Date()
        var batch: [HealthIngestRecord] = []
        var bytes = 0
        var seen = Set<String>()
        func take(_ lane: Lane) {
            for item in lane.items where item.notBefore <= now {
                let rowKey = Self.key(item.record)
                if seen.contains(rowKey) { continue }
                if !batch.isEmpty, bytes + item.bytes > maxBytes || batch.count >= limit {
                    break
                }
                batch.append(item.record)
                seen.insert(rowKey)
                bytes += item.bytes
                if batch.count >= limit || bytes >= maxBytes {
                    break
                }
            }
        }
        take(priority)
        take(regular)
        return batch
    }

    func depth() -> Int { priority.count + regular.count }

    /// Trio rows waiting, including their spill segments.
    func priorityDepth() -> Int { priority.count }

    /// HealthKit rows waiting, including their spill segments.
    func regularDepth() -> Int { regular.count }

    /// HealthKit history rows inside `regularDepth`. Incremental Health rows are the rest.
    func backfillDepth() -> Int { regular.backfillCount }

    /// HealthKit rows held in memory. Never above `windowCap` after init or an enqueue.
    func windowCount() -> Int { regular.items.count }

    /// Sum of the per-reason counts. Matches the detail screen, including reasons
    /// whose samples have already rolled off the 200-event buffer.
    func rejectedCount() -> Int { disk.loadRejectLog().total }

    /// The per-reason store is the only source of truth. Phones that already shipped
    /// can still have the old integer file (15,893) with an empty detail list. Rewrite
    /// that file on launch so the stale number is gone without a mapping-version bump.
    func reconcileRejectedCount() {
        let log = disk.loadRejectLog()
        if log.didMigrateLegacyCounts {
            disk.saveRejectLog(log)
        }
        let total = log.total
        if disk.loadRejectedCount() != total {
            disk.saveRejectedCount(total)
        }
    }

    func recordRejection(type: String, reason: String, message: String, at: Date = Date()) {
        var log = disk.loadRejectLog()
        log.append(type: type, reason: reason, message: message, at: at)
        disk.saveRejectLog(log)
        disk.saveRejectedCount(log.total)
    }

    func rejectionSummary() -> (latest: String?, groups: [HealthIngestRejectGroup]) {
        let log = disk.loadRejectLog()
        return (log.latestReason, log.groups())
    }

    func clearRejections() {
        disk.saveRejectLog(HealthIngestRejectLog())
        disk.saveRejectedCount(0)
    }

    /// Forgets rejected receipts so a later backfill can enqueue the same ids again
    /// after a payload or server-contract fix.
    func forgetRejectedReceipts() {
        let remaining = receipts.filter { $0.state != .rejected }
        guard disk.saveReceipts(remaining) else { return }
        receipts = remaining
        rebuildReceiptIndex()
    }

    func dropTypes(_ types: Set<String>) {
        guard prepareLanes() else { return }
        for lane in [priority, regular] {
            _ = Self.removeRows(from: lane, disk: disk) { types.contains($0.record.type) }
            Self.refillWindow(lane, disk: disk)
        }
        disk.saveBackfillWaiting(regular.backfillCount)
    }

    /// Remember ids the server accepted so a later disappearance can become a deletion.
    @discardableResult
    func noteUploaded(_ records: [HealthIngestRecord]) -> Bool {
        let relevant = records.filter { Self.uploadedTypes.contains($0.type) }
        guard !relevant.isEmpty else { return true }
        let existing: [String: [String]]?
        do {
            existing = try disk.read([String: [String]].self, name: "uploaded-ids.json")
        } catch {
            return false
        }
        var stored = existing ?? [:]
        var known: [String: Set<String>] = [:]
        var changed = false
        for record in relevant {
            if known[record.type] == nil { known[record.type] = Set(stored[record.type] ?? []) }
            if known[record.type]?.insert(record.id).inserted == true {
                stored[record.type, default: []].append(record.id)
                changed = true
            }
        }
        return !changed || disk.saveUploadedIDs(stored)
    }

    private static let uploadedTypes: Set<String> = [
        HealthIngestType.glucose,
        HealthIngestType.carbs,
        HealthIngestType.bolus,
        HealthIngestType.smb,
        HealthIngestType.tempBasal,
        HealthIngestType.pumpEvent
    ]

    private struct DeletionTarget: Equatable {
        let type: String
        let id: String
        let reason: HealthIngestJSON?
    }

    private static func deletionTarget(_ record: HealthIngestRecord) -> DeletionTarget? {
        guard record.type == HealthIngestType.deletion,
              case let .object(fields) = record.payload,
              case let .string(type)? = fields["targetType"],
              case let .string(id)? = fields["targetId"]
        else { return nil }
        return DeletionTarget(type: type, id: id, reason: fields["reason"])
    }

    /// Removes queued copies of rows an explicit deletion replaces. The tombstone
    /// is queued by the caller. A failed write leaves those copies in place.
    func discardSuperseded(by tombstones: [HealthIngestRecord]) -> Bool {
        guard prepareLanes() else { return false }
        let targets = Set(tombstones.compactMap { record -> String? in
            guard let target = Self.deletionTarget(record) else { return nil }
            return Self.key(type: target.type, id: target.id)
        })
        guard !targets.isEmpty else { return true }
        let drop: (HealthIngestQueuedRecord) -> Bool = { targets.contains(Self.key($0.record)) }
        guard Self.removeRows(from: priority, disk: disk, where: drop),
              Self.removeRows(from: regular, disk: disk, where: drop)
        else { return false }
        disk.saveBackfillWaiting(regular.backfillCount)
        return true
    }

    func hasReady() -> Bool {
        guard prepareLanes() else { return false }
        Self.refillWindow(priority, disk: disk)
        Self.refillWindow(regular, disk: disk)
        let now = Date()
        return priority.items.contains { $0.notBefore <= now } || regular.items.contains { $0.notBefore <= now }
    }

    /// Accepted and duplicate are done. A rejection is retried a few times, then dropped
    /// except for deletion intents, which need acknowledgement. A stale acknowledgement
    /// never removes or postpones a newer payload queued while the send was in flight.
    func resolve(
        batch: [HealthIngestRecord],
        acks: [HealthIngestAck],
        transportFailed: Bool,
        now: Date = Date()
    ) -> String? {
        guard prepareLanes() else { return nil }
        let sent = Dictionary(batch.map { (Self.key($0), $0) }, uniquingKeysWith: { _, latest in latest })
        let byKey = Dictionary(
            acks.map { (Self.key(type: $0.type, id: $0.id), $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        func sentVersion(of row: HealthIngestQueuedRecord) -> HealthIngestRecord? {
            guard let record = sent[Self.key(row.record)],
                  row.record == record || Self.receiptHash(row.record) == Self.receiptHash(record)
            else { return nil }
            return record
        }
        let transportDelay = transportFailed
            ? HealthIngestBackoff.delay(
                afterFailures: (priority.items + regular.items).lazy.filter { sentVersion(of: $0) != nil }
                    .map(\.failures).max().map { $0 + 1 } ?? 1
            )
            : 0
        let oldReceipts = receipts
        let uploaded = batch.filter {
            guard !transportFailed, let status = byKey[Self.key($0)]?.status else { return false }
            return status == .accepted || status == .duplicate
        }
        let wroteUploadedIDs = noteUploaded(uploaded)
        var lastReject: String?
        func retry(_ row: inout HealthIngestQueuedRecord, after delay: TimeInterval) {
            row.notBefore = now.addingTimeInterval(delay)
        }
        func resolveRow(_ stored: HealthIngestQueuedRecord) -> HealthIngestQueuedRecord? {
            guard sentVersion(of: stored) != nil else { return stored }
            var row = stored
            if transportFailed {
                row.failures += 1
                retry(&row, after: transportDelay)
                return row
            }
            let key = Self.key(row.record)
            guard let ack = byKey[key] else {
                retry(&row, after: HealthIngestBackoff.delay(afterFailures: 1))
                return row
            }

            switch ack.status {
            case .accepted,
                 .duplicate:
                if !wroteUploadedIDs, Self.uploadedTypes.contains(row.record.type) {
                    retry(&row, after: HealthIngestBackoff.delay(afterFailures: 1))
                    return row
                }
                remember(key: key, hash: row.hash, state: .accepted, at: now)
                return nil
            case .rejected:
                let reason = ack.reason ?? "rejected"
                let message = ack.message?.trimmingCharacters(in: .whitespacesAndNewlines)
                let detail = (message?.isEmpty == false) ? message! : reason
                lastReject = "\(ack.type) \(ack.id): \(detail)"
                row.failures += 1
                recordRejection(type: ack.type, reason: reason, message: detail, at: now)
                if row.failures >= 3, row.record.type != HealthIngestType.deletion {
                    remember(key: key, hash: row.hash, state: .rejected, at: now)
                    return nil
                }
                retry(&row, after: HealthIngestBackoff.delay(
                    afterFailures: row.record.type == HealthIngestType.deletion ? row.failures : 1
                ))
                return row
            }
        }
        let nextPriority = priority.items.compactMap(resolveRow)
        let nextRegular = regular.items.compactMap(resolveRow)
        // A crash before removing a pending row can resend it. A crash after
        // removing it must still find its receipt (notably for tombstone retries).
        if receipts != oldReceipts, !disk.saveReceipts(receipts) {
            receipts = oldReceipts
            rebuildReceiptIndex()
            for lane in [priority, regular] {
                let retrying = lane.items.map { stored in
                    var row = stored
                    if sentVersion(of: row) != nil {
                        retry(&row, after: HealthIngestBackoff.delay(afterFailures: 1))
                    }
                    return row
                }
                _ = Self.persistWindow(retrying, lane: lane, disk: disk)
            }
            return lastReject
        }
        _ = Self.persistWindow(nextPriority, lane: priority, disk: disk)
        _ = Self.persistWindow(nextRegular, lane: regular, disk: disk)
        Self.refillWindow(priority, disk: disk)
        Self.refillWindow(regular, disk: disk)
        disk.saveBackfillWaiting(regular.backfillCount)
        return lastReject
    }

    private static func key(_ record: HealthIngestRecord) -> String {
        key(type: record.type, id: record.id)
    }

    private static func key(type: String, id: String) -> String {
        "\(type)\n\(id)"
    }

    private static func isSnapshot(_ type: String) -> Bool {
        HealthIngestType.contentAddressed.contains(type)
    }

    private func remember(key: String, hash: String, state: HealthIngestReceipt.State, at: Date) {
        if receiptByKey[key] != nil {
            receipts.removeAll { $0.key == key }
        }
        let receipt = HealthIngestReceipt(key: key, hash: hash, state: state, at: at)
        receipts.append(receipt)
        receiptByKey[key] = receipt
        pruneReceipts()
    }

    private func rebuildReceiptIndex() {
        receiptByKey = Dictionary(receipts.map { ($0.key, $0) }, uniquingKeysWith: { _, new in new })
    }

    private func pruneReceipts() {
        let rejectedIndexes = receipts.indices.filter { receipts[$0].state == .rejected }
        if rejectedIndexes.count > Self.rejectedReceiptCap {
            let evict = Set(rejectedIndexes.prefix(rejectedIndexes.count - Self.rejectedReceiptCap))
            receipts = receipts.enumerated().compactMap { evict.contains($0.offset) ? nil : $0.element }
        }
        if receipts.count > Self.receiptCap {
            // Drop oldest rejected rows first so accepted ids used for deletions remain.
            var overflow = receipts.count - Self.receiptCap
            receipts.removeAll { item in
                guard overflow > 0, item.state == .rejected else { return false }
                overflow -= 1
                return true
            }
            if receipts.count > Self.receiptCap {
                receipts.removeFirst(receipts.count - Self.receiptCap)
            }
        }
        if receiptByKey.count != receipts.count {
            rebuildReceiptIndex()
        }
    }
}

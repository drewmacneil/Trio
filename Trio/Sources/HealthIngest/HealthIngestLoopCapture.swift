import CoreData
import Foundation

/// Per-loop inputs captured beside `determineBasal` so a later upload can replay the cycle.
enum HealthIngestLoopCapture {
    struct Note: Codable, Sendable {
        var start: Date
        var timeZone: String
        var autosensRaw: Double?
        var effectiveProfileId: String?
        var effectivePayload: HealthIngestJSON?
        var dynamicIsf: HealthIngestJSON?
        var iobBreakdown: HealthIngestJSON?
        var meal: HealthIngestJSON?
        var determination: [String: HealthIngestJSON]?
        /// ISF from the effective profile schedule at the loop time. Not the dynamic ISF.
        var profileISF: Double?
        /// `TempBasalFunctions.getMaxSafeBasalRate` for this profile. Logging only.
        var maxSafeBasal: Double?
        /// True when the engine clamped insulin because IOB was over max IOB. Logging only.
        var iobLimitReached: Bool?
        /// Active therapy profile row at capture. Nil when this loop was stored before profiles had ids.
        var activeProfileId: String? = nil
        /// Stored name of that same row. Nil when the row had no name. Not parsed from `reason`.
        var activeProfileName: String? = nil
    }

    /// Values a Core Data resend cannot read off `OrefDetermination`. The live
    /// upload and the resend both go through `HealthIngestDiabetesAdapter.loopRecord`.
    /// The row has no columns for these, and parsing `reason` is not a source.
    /// `insulinSensitivity` is not `profileISF`: it may be a dynamic ISF.
    ///
    /// Kept for `retentionDays` beside the 40-note ring. A resend with no kept
    /// value omits that key. It does not send null.
    /// `minPredBG` and `minGuardBG` are omitted when the loop had no finite value.
    /// `effectiveProfileId` is omitted when this loop was not captured.
    /// `profileISF` is omitted when the profile schedule had no ISF at that time.
    /// `maxSafeBasal` is omitted when the safe-rate function did not return a number.
    /// `iobLimitReached` is omitted when this loop was not captured. A stored
    /// false is sent as false. False is not used to mean "unknown".
    /// `activeProfileId` and `activeProfileName` are omitted when this loop was
    /// stored before the profile row had an id. A missing field is unknown.
    /// The name is not read out of `reason` or any other display string.
    ///
    /// Still only on the 40-note ring, so a resend after that ring drops them
    /// omits the key: `autosensRaw`, `dynamicIsf`, `iobBreakdown`, `meal`, and
    /// the nested determination's `tdd`, `timestamp`, and note `predBGs`.
    struct KeptFields: Codable, Equatable {
        var start: Date
        var minPredBG: Double?
        var minGuardBG: Double?
        var effectiveProfileId: String?
        var profileISF: Double?
        var maxSafeBasal: Double?
        var iobLimitReached: Bool?
        var activeProfileId: String?
        var activeProfileName: String?

        init(
            start: Date,
            minPredBG: Double? = nil,
            minGuardBG: Double? = nil,
            effectiveProfileId: String? = nil,
            profileISF: Double? = nil,
            maxSafeBasal: Double? = nil,
            iobLimitReached: Bool? = nil,
            activeProfileId: String? = nil,
            activeProfileName: String? = nil
        ) {
            self.start = start
            self.minPredBG = minPredBG
            self.minGuardBG = minGuardBG
            self.effectiveProfileId = effectiveProfileId
            self.profileISF = profileISF
            self.maxSafeBasal = maxSafeBasal
            self.iobLimitReached = iobLimitReached
            self.activeProfileId = activeProfileId
            self.activeProfileName = activeProfileName
        }

        init(note: Note) {
            self.init(
                start: note.start,
                minPredBG: Self.number(note.determination, "minPredBG"),
                minGuardBG: Self.number(note.determination, "minGuardBG"),
                effectiveProfileId: note.effectiveProfileId,
                profileISF: note.profileISF,
                maxSafeBasal: note.maxSafeBasal,
                iobLimitReached: note.iobLimitReached,
                activeProfileId: note.activeProfileId,
                activeProfileName: note.activeProfileName
            )
        }

        private static func number(_ fields: [String: HealthIngestJSON]?, _ key: String) -> Double? {
            guard case .number(let value)? = fields?[key], value.isFinite else { return nil }
            return value
        }
    }

    struct Stat: Codable, Sendable {
        let start: Date
        let end: Date
        let result: String
        let error: String?
        let timeZone: String
    }

    struct Sources: Sendable {
        let identity: HealthIngestActiveProfile.Identity?
        let tddHistory: [HealthIngestJSON]
    }

    /// Only value types cross this boundary. In particular, capture the determination
    /// before OpenAPS updates its timestamp, and capture the timezone before hopping queues.
    private struct LoopValues: Sendable {
        let determination: Determination
        let profile: Profile
        let autosens: Autosens?
        let meal: ComputedCarbs?
        let iob: IobResult?
        let variables: TrioCustomOrefVariables
        let start: Date
        let zone: TimeZone
    }

    private enum Snapshot: Sendable {
        case success(Note)
        case stat(Stat)
    }

    private static let preparation = DispatchQueue(label: "HealthIngestLoopCapture.prepare", qos: .utility)
    private static let writer = DispatchQueue(label: "HealthIngestLoopCapture.write", qos: .utility)

    static func recording(
        profile: Profile,
        autosens: Autosens?,
        meal: ComputedCarbs?,
        iob: [IobResult],
        variables: TrioCustomOrefVariables,
        at: Date,
        enabled: Bool,
        sources: @escaping @Sendable (TimeZone) -> Sources = { loadSources(in: $0) },
        _ body: () throws -> Determination?
    ) throws -> Determination? {
        guard enabled else { return try body() }
        do {
            let determination = try body()
            if let determination {
                let values = LoopValues(
                    determination: determination,
                    profile: profile,
                    autosens: autosens,
                    meal: meal,
                    iob: iob.first,
                    variables: variables,
                    start: determination.deliverAt ?? at,
                    zone: .current
                )
                // Read logging-only Core Data separately from dosing and from the file
                // writer. A slow write or resend must not delay sampling the next loop.
                preparation.async {
                    enqueue(.success(note(from: values, sources: sources(values.zone))))
                }
            } else {
                captureStat(result: "skipped", error: "No determination", start: at, end: at)
            }
            return determination
        } catch {
            captureStat(result: "failed", error: error.localizedDescription, start: at, end: Date())
            throw error
        }
    }

    private static func enqueue(_ snapshot: Snapshot) {
        writer.async {
            withStorage {
                switch snapshot {
                case let .success(note): store(note)
                case let .stat(stat): storeStat(stat)
                }
            }
        }
    }

    /// Called only from the upload/read side (or tests), never from OpenAPS.
    private static func flushPending() {
        preparation.sync {}
        writer.sync {}
    }

    static func lookup(start: Date) -> Note? {
        withReadAccess {
            notes().first { abs($0.start.timeIntervalSince(start)) < 2 }
        }
    }

    /// One decode of the field file and the note ring, shared by every row in
    /// a Core Data read. A note that is not in the file yet is copied in memory
    /// and written once when the read ends.
    final class FieldCache {
        private var buckets: [Int: [KeptFields]]
        private let notes: [Note]
        fileprivate var dirty = false

        fileprivate init(rows: [KeptFields], notes: [Note]) {
            var buckets: [Int: [KeptFields]] = [:]
            buckets.reserveCapacity(rows.count)
            for row in rows {
                buckets[Self.second(row.start), default: []].append(row)
            }
            self.buckets = buckets
            self.notes = notes
        }

        func note(matching start: Date) -> Note? {
            notes.first { abs($0.start.timeIntervalSince(start)) < 2 }
        }

        func kept(matching start: Date) -> KeptFields? {
            if let found = closest(start) { return found }
            guard let note = note(matching: start) else { return nil }
            let kept = KeptFields(note: note)
            if kept.start >= HealthIngestLoopCapture.cutoff {
                insert(kept)
                dirty = true
            }
            return kept
        }

        fileprivate func rows() -> [KeptFields] {
            buckets.values.flatMap { $0 }
        }

        private func closest(_ start: Date) -> KeptFields? {
            let key = Self.second(start)
            var best: KeptFields?
            var bestDelta = 2.0
            for probe in (key - 3) ... (key + 3) {
                for row in buckets[probe] ?? [] {
                    let delta = abs(row.start.timeIntervalSince(start))
                    if delta < bestDelta {
                        best = row
                        bestDelta = delta
                    }
                }
            }
            return best
        }

        private func insert(_ kept: KeptFields) {
            buckets[Self.second(kept.start), default: []].append(kept)
        }

        private static func second(_ date: Date) -> Int {
            Int(date.timeIntervalSince1970.rounded())
        }
    }

    /// Merge backfilled rows before another reader or writer can change the file.
    /// The caller stays on its own Core Data context queue while mapping its rows.
    static func withRead<T>(_ body: (FieldCache) -> T) -> T {
        withReadAccess {
            fieldFileLoads += 1
            noteRingLoads += 1
            let rows = load("loop-fields.json") ?? [KeptFields]()
            let cache = FieldCache(rows: rows, notes: notes())
            let result = body(cache)
            if cache.dirty {
                fieldFileWrites += 1
                save(trimmed(cache.rows()), name: "loop-fields.json")
            }
            return result
        }
    }

    /// Test seam. Saves one note and the same field file `store` writes.
    static func storeNoteForTests(_ note: Note) {
        withReadAccess {
            saveNotes([note])
            remember(KeptFields(note: note))
        }
    }

    /// Test seam. Replaces the note ring and does not touch the field file.
    static func replaceNotesForTests(_ notes: [Note]) {
        withReadAccess { saveNotes(notes) }
    }

    /// Test seam. Replaces the field file in one write.
    static func replaceKeptForTests(_ rows: [KeptFields]) {
        withReadAccess { save(trimmed(rows), name: "loop-fields.json") }
    }

    /// Holds the capture directory so another test cannot point it elsewhere
    /// until `body` returns.
    static func isolatedForTests<T>(_ body: () throws -> T) rethrows -> T {
        isolation.lock()
        defer { isolation.unlock() }
        return try body()
    }

    /// Test seam. Drops the note ring and leaves the field file in place.
    static func dropNotesForTests() {
        withReadAccess { saveNotes([]) }
    }

    static func resetLoadCountsForTests() {
        withStorage {
            fieldFileLoads = 0
            noteRingLoads = 0
            fieldFileWrites = 0
        }
    }

    static var fieldFileLoadsForTests: Int { withStorage { fieldFileLoads } }
    static var noteRingLoadsForTests: Int { withStorage { noteRingLoads } }
    static var fieldFileWritesForTests: Int { withStorage { fieldFileWrites } }

    static func enqueueWriterWorkForTests(_ work: @escaping @Sendable () -> Void) {
        writer.async { withStorage(work) }
    }

    /// How long a resend can still see the typed loop fields. Matches the
    /// Core Data rewind. Older stored determinations omit the keys.
    static let retentionDays = 90

    /// Hard cap beside the date prune. A 5-minute loop for 90 days is about
    /// 26,000 rows; this leaves headroom and drops the oldest past that.
    static let rowCap = 30_000

    static func trimmed(_ rows: [KeptFields], now: Date = Date(), cap: Int = rowCap) -> [KeptFields] {
        let limit = now.addingTimeInterval(-Double(retentionDays) * 24 * 3600)
        var kept = rows.filter { $0.start >= limit }
        if kept.count > cap {
            kept.sort { $0.start < $1.start }
            kept.removeFirst(kept.count - cap)
        }
        return kept
    }

    private static let storageLock = NSLock()
    /// Recursive so a test can hold the capture directory across a batch while
    /// the batch itself locks it again. Another test's directory change waits.
    private static let isolation = NSRecursiveLock()
    private static var directoryOverride: URL?
    private static var fieldFileLoads = 0
    private static var noteRingLoads = 0
    private static var fieldFileWrites = 0
    private static var cutoff: Date { Date().addingTimeInterval(-Double(retentionDays) * 24 * 3600) }

    private static func withStorage<T>(_ body: () -> T) -> T {
        storageLock.lock()
        defer { storageLock.unlock() }
        return body()
    }

    private static func withReadAccess<T>(_ body: () -> T) -> T {
        isolation.lock()
        defer { isolation.unlock() }
        flushPending()
        return withStorage(body)
    }

    static func useTestDirectory(_ url: URL?) {
        // Drain in-flight captures before retargeting the directory. Those queues
        // performAndWait on Core Data, so this sync holds neither lock.
        flushPending()
        isolation.lock()
        defer { isolation.unlock() }
        withStorage { directoryOverride = url }
    }

    private static func remember(_ kept: KeptFields) {
        guard kept.start >= cutoff else { return }
        var rows = (load("loop-fields.json") ?? [KeptFields]()).filter {
            abs($0.start.timeIntervalSince(kept.start)) >= 2
        }
        rows.append(kept)
        save(trimmed(rows), name: "loop-fields.json")
    }

    static func drainStats() -> [HealthIngestRecord] {
        let pending = withReadAccess {
            let pending = stats()
            if !pending.isEmpty { saveStats([]) }
            return pending
        }
        return pending.map { stat in
            HealthIngestRecord(
                type: HealthIngestType.loopStat,
                id: "loop-stat:\(HealthIngestTime.string(from: stat.start))",
                start: stat.start,
                end: stat.end,
                tz: stat.timeZone,
                payload: .object([
                    "result": .string(stat.result),
                    "error": stat.error.map { .string(String($0.prefix(8000))) } ?? .null
                ])
            )
        }
    }

    private static func note(from values: LoopValues, sources: Sources) -> Note {
        let upload = effectiveUpload(values.profile, identity: sources.identity)
        return Note(
            start: values.start,
            timeZone: values.zone.identifier,
            autosensRaw: values.autosens.map { NSDecimalNumber(decimal: $0.ratio).doubleValue },
            effectiveProfileId: upload.id,
            effectivePayload: upload.payload,
            dynamicIsf: dynamicIsf(values.variables, tddHistory: sources.tddHistory),
            iobBreakdown: values.iob.map(breakdown),
            meal: values.meal.map(mealPayload),
            determination: extraDetermination(values.determination),
            profileISF: profileISF(values.profile, at: values.start, in: values.zone),
            maxSafeBasal: maxSafeBasal(values.profile),
            iobLimitReached: values.determination.iobLimitReached,
            activeProfileId: upload.activeProfileId,
            activeProfileName: upload.activeProfileName
        )
    }

    private static func store(_ note: Note) {
        var notes = notes()
        notes.append(note)
        if notes.count > 40 { notes.removeFirst(notes.count - 40) }
        saveNotes(notes)
        remember(KeptFields(note: note))
        guard let profileID = note.effectiveProfileId, let payload = note.effectivePayload else { return }
        var records = pendingProfiles()
        records.append(
            HealthIngestRecord(
                type: HealthIngestType.effectiveProfile,
                id: profileID,
                start: note.start,
                end: nil,
                tz: note.timeZone,
                payload: payload
            )
        )
        if records.count > 40 { records.removeFirst(records.count - 40) }
        saveProfiles(records)
    }

    /// Puts effective profiles still held beside recent loop notes back on the
    /// pending list so a mapping bump can send them again. Notes stay in place.
    static func requeueStoredProfiles() {
        withReadAccess {
            var records = pendingProfiles()
            var known = Set(records.map(\.id))
            for note in notes() {
                guard let payload = note.effectivePayload, let id = note.effectiveProfileId, known.insert(id).inserted else { continue }
                records.append(
                    HealthIngestRecord(
                        type: HealthIngestType.effectiveProfile,
                        id: id,
                        start: note.start,
                        end: nil,
                        tz: note.timeZone,
                        payload: payload
                    )
                )
            }
            saveProfiles(records)
        }
    }

    static func drainProfiles() -> [HealthIngestRecord] {
        withReadAccess {
            let records = pendingProfiles()
            saveProfiles([])
            return records
        }
    }

    private static func extraDetermination(_ determination: Determination) -> [String: HealthIngestJSON] {
        var fields: [String: HealthIngestJSON] = [:]
        if let value = determination.minPredBG, let number = HealthIngestPayload.predictedBG(Double(value)) {
            fields["minPredBG"] = number
        }
        if let value = determination.minGuardBG, let number = HealthIngestPayload.predictedBG(Double(value)) {
            fields["minGuardBG"] = number
        }
        if let value = determination.tdd { fields["tdd"] = .number(NSDecimalNumber(decimal: value).doubleValue) }
        if let stamp = determination.timestamp {
            fields["timestamp"] = .string(HealthIngestTime.string(from: stamp))
        }
        if let curves = determination.predictions {
            fields["predBGs"] = .object([
                "IOB": curves.iob.map { .array($0.map { .number(Double($0)) }) },
                "COB": curves.cob.map { .array($0.map { .number(Double($0)) }) },
                "UAM": curves.uam.map { .array($0.map { .number(Double($0)) }) },
                "ZT": curves.zt.map { .array($0.map { .number(Double($0)) }) }
            ])
        }
        return fields
    }

    /// Schedule ISF at `at`. Empty schedules stay nil. The single `sens` fallback is not used:
    /// that value can be a dynamic ISF, and this field is the profile schedule.
    private static func profileISF(_ profile: Profile, at: Date, in zone: TimeZone) -> Double? {
        // Same wall-clock calculation as Date.minutesSinceMidnight, but without
        // the algorithm's shared offset cache or a second read of TimeZone.current.
        let local = at.timeIntervalSince1970 + Double(zone.secondsFromGMT(for: at))
        let seconds = local.truncatingRemainder(dividingBy: 86400)
        let minute = Int((seconds < 0 ? seconds + 86400 : seconds) / 60)
        guard let value = profile.isfProfile?.sensitivity(atMinute: minute) else { return nil }
        let number = NSDecimalNumber(decimal: value).doubleValue
        return number.isFinite ? number : nil
    }

    private static func maxSafeBasal(_ profile: Profile) -> Double? {
        guard let value = try? TempBasalFunctions.getMaxSafeBasalRate(profile: profile) else { return nil }
        let number = NSDecimalNumber(decimal: value).doubleValue
        return number.isFinite ? number : nil
    }

    /// Schedule hash plus the active profile's id and name. The hash is taken
    /// before those two fields are added, so `effectiveProfileId` stays the
    /// schedule hash. A missing identity omits both fields.
    static func effectiveUpload(
        _ profile: Profile,
        identity: HealthIngestActiveProfile.Identity?
    ) -> (id: String, payload: HealthIngestJSON, activeProfileId: String?, activeProfileName: String?) {
        let schedule = effectivePayload(profile)
        let id = HealthIngestCanonicalJSON.contentID(prefix: HealthIngestWire.effectiveIDPrefix, payload: schedule)
        return (
            id,
            HealthIngestActiveProfile.annotated(schedule, identity: identity),
            identity?.id.uuidString,
            identity?.name
        )
    }

    private static func effectivePayload(_ profile: Profile) -> HealthIngestJSON {
        let basal = (profile.basalprofile ?? []).map { entry in
            HealthIngestJSON.object([
                "start": .string(HealthIngestCanonicalJSON.clock(start: entry.start, seconds: entry.minutes * 60)),
                "rate": .number(NSDecimalNumber(decimal: entry.rate).doubleValue)
            ])
        }
        let ratios = (profile.carbRatios?.schedule ?? []).map { entry in
            HealthIngestJSON.object([
                "start": .string(HealthIngestCanonicalJSON.clock(start: entry.start, seconds: entry.offset * 60)),
                "gramsPerUnit": .number(NSDecimalNumber(decimal: entry.ratio).doubleValue)
            ])
        }
        let isf = (profile.isfProfile?.sensitivities ?? []).map { entry in
            HealthIngestJSON.object([
                "start": .string(HealthIngestCanonicalJSON.clock(start: entry.start, seconds: entry.offset * 60)),
                "mgdlPerUnit": .number(NSDecimalNumber(decimal: entry.sensitivity).doubleValue)
            ])
        }
        let targets = (profile.bgTargets?.targets ?? []).map { entry in
            HealthIngestJSON.object([
                "start": .string(HealthIngestCanonicalJSON.clock(start: entry.start, seconds: entry.offset * 60)),
                "lowMgdl": .number(NSDecimalNumber(decimal: entry.low).doubleValue),
                "highMgdl": .number(NSDecimalNumber(decimal: entry.high).doubleValue)
            ])
        }
        var fields: [String: HealthIngestJSON?] = [
            "basal": basal.isEmpty ? nil : .array(basal),
            "carbRatio": ratios.isEmpty ? nil : .array(ratios),
            "isf": isf.isEmpty ? nil : .array(isf),
            "target": targets.isEmpty ? nil : .array(targets)
        ]
        if let dia = profile.dia {
            fields["diaHours"] = .number(NSDecimalNumber(decimal: dia).doubleValue)
        }
        if fields.values.allSatisfy({ $0 == nil }) {
            fields["basal"] = .array([.object(["start": .string("00:00"), "rate": .number(0)])])
        }
        return .object(fields)
    }

    private static func dynamicIsf(_ variables: TrioCustomOrefVariables, tddHistory: [HealthIngestJSON]) -> HealthIngestJSON {
        .object([
            "tddHistory": .array(tddHistory),
            "weightedAverage": .number(NSDecimalNumber(decimal: variables.weightedAverage).doubleValue),
            "average2h": .number(NSDecimalNumber(decimal: variables.past2hoursAverage).doubleValue)
        ])
    }

    private static func loadSources(in zone: TimeZone) -> Sources {
        let context = CoreDataStack.shared.newTaskContext()
        return context.performAndWait {
            let identity = HealthIngestActiveProfile.identity(in: context)
            let request = TDDStored.fetchRequest()
            request.sortDescriptors = [NSSortDescriptor(key: "date", ascending: true)]
            let fetched = (try? context.fetch(request)) ?? []
            let formatter = DateFormatter()
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = zone
            formatter.dateFormat = "yyyy-MM-dd"
            let rows: [HealthIngestJSON] = fetched.suffix(60).compactMap { row in
                guard let date = row.date, let total = row.total else { return nil }
                return .object([
                    "date": .string(formatter.string(from: date)),
                    "tdd": .number(total.doubleValue)
                ])
            }
            return Sources(identity: identity, tddHistory: rows)
        }
    }

    private static func breakdown(_ iob: IobResult) -> HealthIngestJSON {
        .object([
            "iob": .number(NSDecimalNumber(decimal: iob.iob).doubleValue),
            "activity": .number(NSDecimalNumber(decimal: iob.activity).doubleValue),
            "basaliob": .number(NSDecimalNumber(decimal: iob.basaliob).doubleValue),
            "bolusiob": .number(NSDecimalNumber(decimal: iob.bolusiob).doubleValue),
            "netbasalinsulin": .number(NSDecimalNumber(decimal: iob.netbasalinsulin).doubleValue),
            "iobWithZeroTemp": .number(NSDecimalNumber(decimal: iob.iobWithZeroTemp.iob).doubleValue)
        ])
    }

    private static func mealPayload(_ meal: ComputedCarbs) -> HealthIngestJSON {
        let last = meal.lastCarbTime > 0
            ? HealthIngestTime.string(from: Date(timeIntervalSince1970: meal.lastCarbTime / 1000))
            : nil
        return .object([
            "mealCOB": .number(NSDecimalNumber(decimal: meal.mealCOB).doubleValue),
            "carbs": .number(NSDecimalNumber(decimal: meal.carbs).doubleValue),
            "slopeFromMaxDeviation": .number(NSDecimalNumber(decimal: meal.slopeFromMaxDeviation).doubleValue),
            "slopeFromMinDeviation": .number(NSDecimalNumber(decimal: meal.slopeFromMinDeviation).doubleValue),
            "lastCarbTime": last.map { .string($0) },
            "currentDeviation": meal.currentDeviation.map { .number(NSDecimalNumber(decimal: $0).doubleValue) },
            "maxDeviation": .number(NSDecimalNumber(decimal: meal.maxDeviation).doubleValue),
            "minDeviation": .number(NSDecimalNumber(decimal: meal.minDeviation).doubleValue)
        ])
    }

    private static func captureStat(result: String, error: String?, start: Date, end: Date) {
        let stat = Stat(start: start, end: end, result: result, error: error, timeZone: TimeZone.current.identifier)
        preparation.async { enqueue(.stat(stat)) }
    }

    private static func storeStat(_ stat: Stat) {
        var pending = stats()
        pending.append(stat)
        if pending.count > 40 { pending.removeFirst(pending.count - 40) }
        saveStats(pending)
    }

    private static func notes() -> [Note] { load("loop-notes.json") ?? [] }
    private static func saveNotes(_ notes: [Note]) { save(notes, name: "loop-notes.json") }
    private static func stats() -> [Stat] { load("loop-stats.json") ?? [] }
    private static func saveStats(_ stats: [Stat]) { save(stats, name: "loop-stats.json") }
    private static func pendingProfiles() -> [HealthIngestRecord] { load("effective-profiles.json") ?? [] }
    private static func saveProfiles(_ records: [HealthIngestRecord]) { save(records, name: "effective-profiles.json") }

    private static func load<T: Decodable>(_ name: String) -> T? {
        guard let url = file(name), let data = try? Data(contentsOf: url) else { return nil }
        return try? HealthIngestWire.makeDecoder().decode(T.self, from: data)
    }

    private static func save(_ value: some Encodable, name: String) {
        guard let url = file(name), let data = try? HealthIngestWire.makeEncoder().encode(value) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private static func file(_ name: String) -> URL? {
        if let directoryOverride {
            try? FileManager.default.createDirectory(at: directoryOverride, withIntermediateDirectories: true)
            return directoryOverride.appendingPathComponent(name)
        }
        guard let base = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ) else { return nil }
        let directory = base.appendingPathComponent("HealthIngest", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(name)
    }
}

/// The active therapy profile row, read when a loop is captured. Logging only.
enum HealthIngestActiveProfile {
    struct Identity: Equatable, Sendable {
        var id: UUID
        /// Stored name. Nil when the row has none. Never filled in from other text.
        var name: String?
    }

    /// The active row's id and stored name. An inactive row is not a match, even when its name is the same.
    /// A row with no id is unknown.
    static func identity(in context: NSManagedObjectContext) -> Identity? {
        let request = TherapyProfileStored.fetchRequest()
        request.predicate = NSPredicate(format: "isActive == YES")
        request.fetchLimit = 1
        guard let row = try? context.fetch(request).first, let id = row.id else { return nil }
        let name = row.name.flatMap { $0.isEmpty ? nil : $0 }
        return Identity(id: id, name: name)
    }

    /// Adds `id` and `name` beside the schedule. The caller hashes the schedule first.
    static func annotated(_ schedule: HealthIngestJSON, identity: Identity?) -> HealthIngestJSON {
        guard let identity, case .object(var fields) = schedule else { return schedule }
        fields["id"] = .string(identity.id.uuidString)
        if let name = identity.name, !name.isEmpty {
            fields["name"] = .string(name)
        }
        return .object(fields)
    }
}

import Foundation

/// One meal-time reminder, upserted as its lifecycle advances.
/// The alarm, the carb note, and dosing are unchanged. This only records timestamps.
enum HealthIngestMealReminder {
    static let statusArmed = "armed"
    static let statusRunning = "running"
    static let statusFired = "fired"
    static let statusDismissed = "dismissed"
    static let statusEatingNow = "eatingNow"
    static let statusCancelled = "cancelled"

    static let cancelBolusInterrupted = "bolusInterrupted"
    static let cancelBolusFailed = "bolusFailed"
    static let cancelUserStopped = "userStopped"
    static let cancelReplaced = "replaced"

    static let pathUserNotification = "userNotification"
    static let pathAlarmKit = "alarmKit"

    struct State: Codable, Equatable {
        var id: UUID
        var leadMinutes: Int
        var status: String
        var armedAt: Date
        var timerStartAt: Date?
        var scheduledFireAt: Date?
        var firedAt: Date?
        var dismissedAt: Date?
        var eatingNowAt: Date?
        var cancelledAt: Date?
        var firedObserved: Bool
        var cancelReason: String?
        var alarmPath: String?
        var hasInsulin: Bool
        var carbEntryId: String?
        var bolusDecisionId: String?
    }

    private static let lock = NSLock()
    private static let fileName = "meal-reminder.json"
    private static var cached: State?
    private static var loaded = false
    /// Set when the person stops the bolus. The later failure callback must not
    /// relabel that cancel as a failed bolus.
    private static var bolusWasInterrupted = false

    static func resetForTests() {
        lock.lock()
        cached = nil
        loaded = false
        bolusWasInterrupted = false
        lock.unlock()
    }

    static func current() -> State? {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()
    }

    /// Puts the reminder stored in meal-reminder.json back on the upload queue.
    /// Reset and a HealthKit mapping reset call this so a row the server rejected
    /// is sent again. The carb id is the one that was stored. It is not chosen
    /// by looking at nearby carb times.
    static func requeueCurrent() {
        lock.lock()
        defer { lock.unlock() }
        guard let state = loadLocked() else { return }
        publishLocked(state)
    }

    /// Starts a new reminder. A reminder that is still open is marked replaced first.
    @discardableResult static func begin(
        leadMinutes: Int,
        hasInsulin: Bool,
        carbEntryId: String?,
        bolusDecisionId: String?,
        at: Date
    ) -> UUID {
        let minutes = min(60, max(1, leadMinutes))
        lock.lock()
        if var previous = loadLocked(), !isTerminal(previous.status) {
            previous.status = statusCancelled
            previous.cancelReason = cancelReplaced
            previous.cancelledAt = at
            publishLocked(previous)
        }
        bolusWasInterrupted = false
        let state = State(
            id: UUID(),
            leadMinutes: minutes,
            status: statusArmed,
            armedAt: at,
            timerStartAt: nil,
            scheduledFireAt: nil,
            firedAt: nil,
            dismissedAt: nil,
            eatingNowAt: nil,
            cancelledAt: nil,
            firedObserved: false,
            cancelReason: nil,
            alarmPath: nil,
            hasInsulin: hasInsulin,
            carbEntryId: carbEntryId.flatMap { $0.isEmpty ? nil : $0 },
            bolusDecisionId: bolusDecisionId
        )
        cached = state
        loaded = true
        saveLocked(state)
        publishLocked(state)
        lock.unlock()
        return state.id
    }

    /// The timer has been scheduled. `alarmPath` is known only once AlarmKit or the notification path is chosen.
    static func noteRunning(timerStartAt: Date, scheduledFireAt: Date, alarmPath: String) {
        lock.lock()
        defer { lock.unlock() }
        guard var state = loadLocked(), state.status == statusArmed || state.status == statusRunning else { return }
        state.status = statusRunning
        state.timerStartAt = timerStartAt
        state.scheduledFireAt = scheduledFireAt
        state.alarmPath = alarmPath
        storeLocked(state)
    }

    /// The app saw the reminder fire (banner or notification).
    static func noteFired(observed: Bool, at: Date) {
        lock.lock()
        defer { lock.unlock() }
        guard var state = loadLocked() else { return }
        guard state.status == statusArmed || state.status == statusRunning || state.status == statusFired else { return }
        if state.firedObserved, observed == false { return }
        state.status = statusFired
        state.firedObserved = observed || state.firedObserved
        if observed { state.firedAt = state.firedAt ?? at }
        storeLocked(state)
    }

    /// The scheduled fire time passed and nothing in the app observed it.
    /// `firedAt` stays empty; the server uses `scheduledFireAt`.
    static func noteFireElapsed() {
        lock.lock()
        defer { lock.unlock() }
        guard var state = loadLocked() else { return }
        guard state.status == statusArmed || state.status == statusRunning else { return }
        guard !state.firedObserved else { return }
        state.status = statusFired
        state.firedObserved = false
        state.firedAt = nil
        storeLocked(state)
    }

    static func noteDismissed(at: Date) {
        lock.lock()
        defer { lock.unlock() }
        guard var state = loadLocked(), !isTerminal(state.status) else { return }
        state.status = statusDismissed
        state.dismissedAt = at
        storeLocked(state)
    }

    /// Older Boolean-only messages cannot be safely matched to a reminder.
    static func noteWatchEatingNow(_ payload: [String: Any]) {
        guard let action = WatchMealReminderAction(payload: payload) else { return }
        noteEatingNow(at: action.actionTime, reminderID: action.reminderID)
    }

    /// Records the timestamp only. Does not snooze and does not change a dose.
    static func noteEatingNow(at: Date, reminderID: UUID? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard var state = loadLocked() else { return }
        if let reminderID, state.id != reminderID { return }
        guard state.status != statusCancelled else { return }
        if state.status == statusEatingNow { return }
        state.status = statusEatingNow
        state.eatingNowAt = at
        storeLocked(state)
    }

    static func noteCancelled(reason: String, at: Date) {
        lock.lock()
        defer { lock.unlock() }
        guard var state = loadLocked(), !isTerminal(state.status) else { return }
        state.status = statusCancelled
        state.cancelReason = reason
        state.cancelledAt = at
        storeLocked(state)
    }

    /// The person stopped the bolus. A later "bolus failed" callback keeps this reason.
    static func noteBolusInterrupted(at: Date = Date()) {
        lock.lock()
        bolusWasInterrupted = true
        guard var state = loadLocked(), !isTerminal(state.status) else {
            lock.unlock()
            return
        }
        state.status = statusCancelled
        state.cancelReason = cancelBolusInterrupted
        state.cancelledAt = at
        storeLocked(state)
        lock.unlock()
    }

    /// A bolus that was not delivered. An interrupt already recorded wins.
    static func noteBolusNotDelivered(at: Date = Date()) {
        lock.lock()
        let interrupted = bolusWasInterrupted
        bolusWasInterrupted = false
        guard var state = loadLocked(), !isTerminal(state.status) else {
            lock.unlock()
            return
        }
        state.status = statusCancelled
        state.cancelReason = interrupted ? cancelBolusInterrupted : cancelBolusFailed
        state.cancelledAt = at
        storeLocked(state)
        lock.unlock()
    }

    static func noteCarbReplaced(previousID: UUID?, newID: UUID?) {
        guard let newID else { return }
        lock.lock()
        defer { lock.unlock() }
        guard var state = loadLocked() else { return }
        let previous = previousID?.uuidString
        guard let previous, state.carbEntryId == previous else { return }
        state.carbEntryId = newID.uuidString
        storeLocked(state)
    }

    private static func isTerminal(_ status: String) -> Bool {
        status == statusDismissed || status == statusEatingNow || status == statusCancelled
    }

    private static func loadLocked() -> State? {
        if loaded { return cached }
        loaded = true
        guard let folder = HealthIngestTherapy.ingestDirectory(),
              let data = try? Data(contentsOf: folder.appendingPathComponent(fileName)),
              let state = try? HealthIngestWire.makeDecoder().decode(State.self, from: data)
        else {
            cached = nil
            return nil
        }
        cached = state
        return state
    }

    private static func storeLocked(_ state: State) {
        cached = state
        loaded = true
        saveLocked(state)
        publishLocked(state)
    }

    private static func saveLocked(_ state: State) {
        guard let folder = HealthIngestTherapy.ingestDirectory(create: true),
              let data = try? HealthIngestWire.makeEncoder().encode(state)
        else { return }
        try? data.write(to: folder.appendingPathComponent(fileName), options: .atomic)
    }

    private static func publishLocked(_ state: State) {
        HealthIngestTherapy.storeRecord(record(state))
    }

    static func record(_ state: State) -> HealthIngestRecord {
        let payload = HealthIngestJSON.object([
            "leadMinutes": .number(Double(state.leadMinutes)),
            "status": .string(state.status),
            "armedAt": .string(HealthIngestTime.string(from: state.armedAt)),
            "timerStartAt": state.timerStartAt.map { .string(HealthIngestTime.string(from: $0)) },
            "scheduledFireAt": state.scheduledFireAt.map { .string(HealthIngestTime.string(from: $0)) },
            "firedAt": state.firedAt.map { .string(HealthIngestTime.string(from: $0)) },
            "dismissedAt": state.dismissedAt.map { .string(HealthIngestTime.string(from: $0)) },
            "eatingNowAt": state.eatingNowAt.map { .string(HealthIngestTime.string(from: $0)) },
            "cancelledAt": state.cancelledAt.map { .string(HealthIngestTime.string(from: $0)) },
            "firedObserved": .bool(state.firedObserved),
            "cancelReason": state.cancelReason.map { .string($0) },
            "alarmPath": state.alarmPath.map { .string($0) },
            "hasInsulin": .bool(state.hasInsulin),
            "carbEntryId": carbEntryIdentifier(state.carbEntryId),
            "bolusDecisionId": state.bolusDecisionId.map { .string($0) }
        ])
        return HealthIngestRecord(
            type: HealthIngestType.mealReminder,
            id: state.id.uuidString,
            start: state.armedAt,
            end: nil,
            tz: HealthIngestTime.zoneIdentifier,
            payload: payload
        )
    }

    /// A reminder armed with no saved carb entry omits this key.
    /// Null and "" are rejected, so an empty stored value is left out rather than sent.
    private static func carbEntryIdentifier(_ value: String?) -> HealthIngestJSON? {
        guard let value, !value.isEmpty else { return nil }
        return .string(value)
    }
}

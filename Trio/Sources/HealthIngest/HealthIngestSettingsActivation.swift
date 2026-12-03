import Foundation

/// Persisted activations whose UUIDs must survive a failed queue write and a relaunch.
struct HealthIngestSettingsActivationState: Codable, Equatable {
    /// Snapshot id of the last activation that reached the on-device queue.
    var activeSnapshotID: String?
    /// Observed activations not yet confirmed in the queue, oldest first.
    var outstanding: [Item] = []

    struct Item: Codable, Equatable {
        var id: String
        var snapshotID: String
        var start: Date
        var tz: String
    }
}

/// One `settings_activation` for each time the current settings snapshot becomes active.
///
/// The content-addressed `settings_snapshot` stays the first observation of that payload.
/// A return to an earlier payload (A → B → A) is a new event: a new UUID, `start` at the
/// activation time, and `payload.settingsSnapshotId` set to that snapshot's id. The same
/// UUID is reused until the queue write succeeds.
final class HealthIngestSettingsActivationStore {
    static let fileName = "settings-activations.json"

    private let disk: HealthIngestDisk
    private let lock = NSLock()
    private var state: HealthIngestSettingsActivationState
    private let makeID: () -> String

    init(disk: HealthIngestDisk, makeID: @escaping () -> String = { UUID().uuidString.lowercased() }) {
        self.disk = disk
        self.makeID = makeID
        state = disk.loadSettingsActivations()
    }

    /// Activation records to enqueue with this batch. The snapshot rows themselves are not modified.
    /// A new UUID is written to disk before it is returned. A failed write returns only ids already stored.
    func activations(alongside records: [HealthIngestRecord], now: Date) -> [HealthIngestRecord] {
        lock.lock()
        defer { lock.unlock() }
        let snapshots = records.filter { $0.type == HealthIngestType.settingsSnapshot }
        guard !snapshots.isEmpty else { return [] }

        var next = state
        for snapshot in snapshots {
            if next.outstanding.last?.snapshotID == snapshot.id {
                continue
            }
            if next.outstanding.isEmpty, next.activeSnapshotID == snapshot.id {
                continue
            }
            next.outstanding.append(
                HealthIngestSettingsActivationState.Item(
                    id: makeID(),
                    snapshotID: snapshot.id,
                    start: now,
                    tz: snapshot.tz
                )
            )
        }
        if next != state {
            guard disk.saveSettingsActivations(next) else {
                return state.outstanding.map(Self.record)
            }
            state = next
        }
        return state.outstanding.map(Self.record)
    }

    /// Drops activations that are now in the queue and remembers the latest snapshot id.
    /// A failed save leaves the previous outstanding ids in place so the next pass reuses them.
    @discardableResult
    func noteQueued(_ records: [HealthIngestRecord]) -> Bool {
        let ids = Set(records.filter { $0.type == HealthIngestType.settingsActivation }.map(\.id))
        guard !ids.isEmpty else { return true }
        lock.lock()
        defer { lock.unlock() }
        let queued = state.outstanding.filter { ids.contains($0.id) }
        guard !queued.isEmpty else { return true }
        var next = state
        next.outstanding.removeAll { ids.contains($0.id) }
        if let last = queued.last {
            next.activeSnapshotID = last.snapshotID
        }
        guard disk.saveSettingsActivations(next) else { return false }
        state = next
        return true
    }

    static func record(_ item: HealthIngestSettingsActivationState.Item) -> HealthIngestRecord {
        HealthIngestRecord(
            type: HealthIngestType.settingsActivation,
            id: item.id,
            start: item.start,
            end: nil,
            tz: item.tz,
            payload: .object([
                HealthIngestWire.settingsActivationSnapshotField: .string(item.snapshotID)
            ])
        )
    }
}

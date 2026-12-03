import Foundation
import Testing

@testable import Trio

@Suite("Health ingest settings activation") struct HealthIngestSettingsActivationTests {
    @Test func revertingToAnEarlierSnapshotEmitsThreeActivations() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ingest-activation-\(UUID().uuidString)", isDirectory: true)
        let disk = try HealthIngestDisk(directory: directory)
        let ids = [
            "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
            "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
            "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
        ]
        var issued = 0
        let store = HealthIngestSettingsActivationStore(disk: disk) {
            defer { issued += 1 }
            return ids[issued]
        }
        let first = Date(timeIntervalSince1970: 1_700_000_000)
        let second = first.addingTimeInterval(3600)
        let third = second.addingTimeInterval(3600)
        let snapshotA = snapshot(marker: 1, observed: first)
        let snapshotB = snapshot(marker: 2, observed: first)
        let profile = HealthIngestRecord(
            type: HealthIngestType.profileSnapshot,
            id: "profile:" + String(repeating: "ab", count: 16),
            start: first,
            end: nil,
            tz: "America/Los_Angeles",
            payload: .object(["activeProfileName": .string("weekday")])
        )

        let toA = store.activations(alongside: [profile, snapshotA], now: first)
        #expect(store.noteQueued(toA))
        let toB = store.activations(alongside: [snapshotB], now: second)
        #expect(store.noteQueued(toB))
        let backToA = store.activations(alongside: [snapshotA], now: third)
        #expect(store.noteQueued(backToA))
        let stillA = store.activations(alongside: [snapshotA], now: third.addingTimeInterval(60))

        let events = toA + toB + backToA
        #expect(events.count == 3)
        #expect(stillA.isEmpty)
        #expect(events.map(\.id) == ids)
        #expect(events.map(\.start) == [first, second, third])
        #expect(events.map(\.type) == Array(repeating: HealthIngestType.settingsActivation, count: 3))
        #expect(events.map { activationTarget($0) } == [snapshotA.id, snapshotB.id, snapshotA.id])
        #expect(snapshotA.start == first)
        #expect(snapshotA.type == HealthIngestType.settingsSnapshot)
        #expect(profile.type == HealthIngestType.profileSnapshot)
        #expect(store.activations(alongside: [profile], now: third).isEmpty)

        let reloaded = HealthIngestSettingsActivationStore(disk: disk) { "dddddddd-dddd-4ddd-8ddd-dddddddddddd" }
        #expect(reloaded.activations(alongside: [snapshotA], now: third.addingTimeInterval(120)).isEmpty)
    }

    @Test func aFailedQueueWriteReusesTheActivationId() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ingest-activation-retry-\(UUID().uuidString)", isDirectory: true)
        let disk = try HealthIngestDisk(directory: directory)
        let id = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee"
        var issued = 0
        let store = HealthIngestSettingsActivationStore(disk: disk) {
            issued += 1
            return id
        }
        let when = Date(timeIntervalSince1970: 1_700_100_000)
        let snapshotA = snapshot(marker: 1, observed: when)
        let first = try #require(store.activations(alongside: [snapshotA], now: when).first)
        let retry = try #require(store.activations(alongside: [snapshotA], now: when.addingTimeInterval(30)).first)
        #expect(first.id == id)
        #expect(retry.id == id)
        #expect(retry.start == when)
        #expect(issued == 1)

        let reloaded = HealthIngestSettingsActivationStore(disk: disk) { "ffffffff-ffff-4fff-8fff-ffffffffffff" }
        let afterLaunch = try #require(reloaded.activations(alongside: [snapshotA], now: when.addingTimeInterval(90)).first)
        #expect(afterLaunch.id == id)
        #expect(afterLaunch.start == when)
        #expect(reloaded.noteQueued([afterLaunch]))
        #expect(reloaded.activations(alongside: [snapshotA], now: when.addingTimeInterval(120)).isEmpty)
    }

    private func snapshot(marker: Double, observed: Date) -> HealthIngestRecord {
        let payload = HealthIngestJSON.object([
            "values": .object(["pumpSettings": .object(["maxBolus": .number(marker)])])
        ])
        return HealthIngestRecord(
            type: HealthIngestType.settingsSnapshot,
            id: HealthIngestCanonicalJSON.contentID(prefix: HealthIngestWire.settingsIDPrefix, payload: payload),
            start: observed,
            end: nil,
            tz: "America/Los_Angeles",
            payload: payload
        )
    }

    private func activationTarget(_ record: HealthIngestRecord) -> String? {
        guard case let .object(fields) = record.payload,
              case let .string(value) = fields[HealthIngestWire.settingsActivationSnapshotField]
        else { return nil }
        #expect(fields.count == 1)
        return value
    }
}

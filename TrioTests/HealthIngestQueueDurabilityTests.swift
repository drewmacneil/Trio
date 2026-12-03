import Foundation
import XCTest

@testable import Trio

final class HealthIngestQueueDurabilityTests: XCTestCase {
    private let time = Date(timeIntervalSince1970: 1_700_000_000)

    func testFailedWindowWriteKeepsOnlyTheDurableLaneAndCanBeRetried() async throws {
        let disk = try makeDisk()
        let queue = HealthIngestQueue(disk: disk)
        let blocked = try blockFile("queue.json", in: disk)
        let health = record("health")
        let trio = record("trio", type: HealthIngestType.glucose)

        let first = await queue.enqueuePage([health, trio], fromBackfill: true)
        XCTAssertFalse(first.succeeded)
        XCTAssertEqual(first.queued, 1)
        let backfillBeforeRetry = await queue.backfillDepth()
        XCTAssertEqual(backfillBeforeRetry, 0)
        try FileManager.default.removeItem(at: blocked)

        let reopened = HealthIngestQueue(disk: disk)
        let retry = await reopened.enqueuePage([health, trio], fromBackfill: true)
        XCTAssertTrue(retry.succeeded)
        XCTAssertEqual(retry.queued, 1)
        let backfillAfterRetry = await reopened.backfillDepth()
        XCTAssertEqual(backfillAfterRetry, 1)
        let batch = await reopened.nextBatch(limit: 10, maxBytes: Int.max)
        XCTAssertEqual(batch.map(\.id), [trio.id, health.id])
    }

    func testFailedSpillSegmentOrManifestNeverPublishesTheUncommittedRows() async throws {
        let disk = try makeDisk()
        let queue = HealthIngestQueue(disk: disk)
        let fill = (0 ..< HealthIngestQueue.windowCap).map { record("fill-\($0)") }
        let filled = await queue.enqueue(fill)
        XCTAssertTrue(filled)
        let rows = (0 ... HealthIngestQueue.segmentSize).map { record("spill-\($0)") }
        let segmentBlock = try blockFile("queue-spill-2.json", in: disk)
        let segmentAccepted = await queue.enqueue(rows, fromBackfill: true)
        XCTAssertFalse(segmentAccepted)
        XCTAssertTrue(disk.loadSpillManifest().segments.isEmpty)
        let afterSegmentFailure = await queue.depth()
        XCTAssertEqual(afterSegmentFailure, fill.count)
        try FileManager.default.removeItem(at: segmentBlock)

        let manifestBlock = try blockFile("queue-spill.json", in: disk)
        let manifestAccepted = await queue.enqueue(rows, fromBackfill: true)
        XCTAssertFalse(manifestAccepted)
        let afterManifestFailure = await queue.backfillDepth()
        XCTAssertEqual(afterManifestFailure, 0)
        try FileManager.default.removeItem(at: manifestBlock)

        let retry = await queue.enqueue(rows, fromBackfill: true)
        XCTAssertTrue(retry)
        let reopened = HealthIngestQueue(disk: disk)
        let depth = await reopened.depth()
        let backfill = await reopened.backfillDepth()
        XCTAssertEqual(depth, fill.count + rows.count)
        XCTAssertEqual(backfill, rows.count)
    }

    func testUpdatingASpilledRecordDoesNotAppendAnOlderVersionOrInflateDepth() async throws {
        let disk = try makeDisk()
        let queue = HealthIngestQueue(disk: disk)
        let fill = (0 ..< HealthIngestQueue.windowCap).map { record("fill-\($0)") }
        let original = record("repeat", value: 71)
        let replacement = record("repeat", value: 95)
        let added = await queue.enqueuePage(fill + [original, original], fromBackfill: true, now: time)
        XCTAssertEqual(added.queued, fill.count + 1)
        let duplicate = await queue.enqueuePage([original], fromBackfill: true, now: time)
        XCTAssertTrue(duplicate.succeeded)
        XCTAssertEqual(duplicate.queued, 0)
        let changed = await queue.enqueue([replacement], now: time)
        XCTAssertTrue(changed)
        let reopened = HealthIngestQueue(disk: disk)
        let depth = await reopened.depth()
        let backfill = await reopened.backfillDepth()
        XCTAssertEqual(depth, fill.count + 1)
        XCTAssertEqual(backfill, fill.count)

        for _ in 0 ..< 2 {
            let batch = await reopened.nextBatch(limit: 500, maxBytes: Int.max)
            XCTAssertFalse(batch.contains { $0.id == original.id })
            await acknowledge(batch, in: reopened)
        }
        let batch = await reopened.nextBatch(limit: 10, maxBytes: Int.max)
        XCTAssertEqual(batch.map(\.payload), [replacement.payload])
        await acknowledge(batch, in: reopened)
        let final = HealthIngestQueue(disk: disk)
        let remaining = await final.depth()
        XCTAssertEqual(remaining, 0)
    }

    func testLegacyWindowUpdateWinsOverSpilledPayloadAndCannotResurfaceAfterAck() async throws {
        let disk = try makeDisk()
        let original = record("legacy", value: 70)
        let update = record("legacy", value: 82)
        XCTAssertTrue(disk.saveQueue([queued(update)]))
        XCTAssertTrue(disk.saveSpillSegment(1, [queued(original)]))
        XCTAssertTrue(disk.saveSpillSegment(2, [queued(original)]))
        XCTAssertTrue(disk.saveSpillManifest(
            HealthIngestSpillManifest(
                segments: [HealthIngestSpillSegment(id: 1, count: 1), HealthIngestSpillSegment(id: 2, count: 1)],
                nextID: 3
            )
        ))

        let queue = HealthIngestQueue(disk: disk)
        let batch = await queue.nextBatch(limit: 10, maxBytes: Int.max)
        XCTAssertEqual(batch.map(\.payload), [update.payload])
        await acknowledge(batch, in: queue)
        let reopened = HealthIngestQueue(disk: disk)
        let remaining = await reopened.depth()
        XCTAssertEqual(remaining, 0)
    }

    func testDelayedAckDoesNotRemoveAnUpdatedPayload() async throws {
        let disk = try makeDisk()
        let queue = HealthIngestQueue(disk: disk)
        let old = record("pending", value: 74)
        let new = record("pending", value: 91)
        await queue.enqueue([old])
        let sent = await queue.nextBatch(limit: 10, maxBytes: Int.max)
        await queue.enqueue([new])
        await acknowledge(sent, in: queue)
        let reopened = HealthIngestQueue(disk: disk)
        let remaining = await reopened.nextBatch(limit: 10, maxBytes: Int.max)
        XCTAssertEqual(remaining.map(\.payload), [new.payload])
    }

    func testTombstoneKeepsRetryStateUntilAcceptedOrDuplicate() async throws {
        let disk = try makeDisk()
        let queue = HealthIngestQueue(disk: disk)
        let original = tombstone(at: time)
        await queue.enqueue([original], now: time)
        for offset in 0 ..< 4 {
            _ = await queue.resolve(
                batch: [original],
                acks: [HealthIngestAck(type: original.type, id: original.id, status: .rejected)],
                transportFailed: false,
                now: time.addingTimeInterval(Double(offset) * 1000)
            )
        }
        let stored = try XCTUnwrap(disk.loadQueue(named: "priority.json").first)
        let rediscovered = await queue.enqueuePage([tombstone(at: time.addingTimeInterval(4000))])
        XCTAssertTrue(rediscovered.succeeded)
        XCTAssertEqual(rediscovered.queued, 0)
        XCTAssertEqual(stored.failures, 4)
        XCTAssertEqual(disk.loadQueue(named: "priority.json"), [stored])

        let reopened = HealthIngestQueue(disk: disk)
        await acknowledge([original], in: reopened, status: .duplicate)
        let depth = await reopened.depth()
        XCTAssertEqual(depth, 0)
    }

    private func makeDisk() throws -> HealthIngestDisk {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let disk = try HealthIngestDisk(directory: directory)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return disk
    }

    private func blockFile(_ name: String, in disk: HealthIngestDisk) throws -> URL {
        let url = disk.directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func record(_ id: String, type: String = HealthIngestType.heartRate, value: Double = 80) -> HealthIngestRecord {
        HealthIngestRecord(type: type, id: id, start: time, tz: "UTC", payload: .object(["value": .number(value)]))
    }

    private func queued(_ record: HealthIngestRecord) -> HealthIngestQueuedRecord {
        HealthIngestQueuedRecord(
            record: record,
            bytes: 200,
            hash: HealthIngestWire.payloadHash(record.payload),
            failures: 0,
            notBefore: time
        )
    }

    private func tombstone(at date: Date) -> HealthIngestRecord {
        HealthIngestRecord(
            type: HealthIngestType.deletion,
            id: "deletion:carbs:target",
            start: date,
            tz: "UTC",
            payload: .object([
                "targetType": .string(HealthIngestType.carbs),
                "targetId": .string("target"),
                "detectedAt": .string(HealthIngestTime.string(from: date)),
                "reason": .string("removed")
            ])
        )
    }

    private func acknowledge(
        _ batch: [HealthIngestRecord],
        in queue: HealthIngestQueue,
        status: HealthIngestAck.Status = .accepted
    ) async {
        _ = await queue.resolve(
            batch: batch,
            acks: batch.map { HealthIngestAck(type: $0.type, id: $0.id, status: status) },
            transportFailed: false
        )
    }
}

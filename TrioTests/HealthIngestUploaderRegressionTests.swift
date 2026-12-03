import Foundation
import XCTest
@testable import Trio

final class HealthIngestUploaderRegressionTests: XCTestCase {
    func testMissingLocalRowsDoNotCreateTombstonesFromLegacyLedger() async throws {
        let disk = try scratchDisk()
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let previous = [
            HealthIngestType.carbs: ["expired"],
            HealthIngestType.glucose: ["pruned"],
            HealthIngestType.loopCycle: ["old-loop"],
            HealthIngestType.profileSwitch: ["old-profile"]
        ]
        XCTAssertTrue(disk.saveUploadedIDs(previous))
        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        let queue = HealthIngestQueue(disk: disk)

        let failure = await uploader.prepareExplicitDeletions(queue: queue, disk: disk)
        let batch = await queue.nextBatch(limit: 10, maxBytes: 1_000_000)
        XCTAssertNil(failure)
        XCTAssertTrue(batch.isEmpty)
        XCTAssertEqual(disk.loadUploadedIDs(), previous)
    }

    func testExplicitDeletionReplacesQueuedOldPayloadAndWaitsForItsOwnAck() async throws {
        let disk = try scratchDisk()
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        let target = HealthIngestDeletionOutbox.Target(type: HealthIngestType.carbs, id: "original")
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let original = HealthIngestRecord(type: target.type, id: target.id, start: at, end: nil, tz: "UTC", payload: .object(["grams": .number(18)]))
        let queue = HealthIngestQueue(disk: disk)
        let queuedOriginal: Bool = await queue.enqueue([original])
        XCTAssertTrue(queuedOriginal)
        try HealthIngestDeletionOutbox.record([target, target], in: disk.directory, at: at)
        try HealthIngestDeletionOutbox.record([target], in: disk.directory, at: at.addingTimeInterval(10))

        let first = try XCTUnwrap(HealthIngestDeletionOutbox.pending(in: disk.directory).first)
        XCTAssertEqual(first.type, "deletion")
        XCTAssertEqual(first.id, "deletion:carbs:original")
        XCTAssertEqual(first.payload, .object([
            "targetType": .string("carbs"),
            "targetId": .string("original"),
            "detectedAt": .string(HealthIngestTime.string(from: at)),
            "reason": .string("removed")
        ]))
        XCTAssertEqual(HealthIngestDeletionOutbox.excludingTargets(of: [first], from: [original, first]), [first])

        let failure = await uploader.prepareExplicitDeletions(queue: queue, disk: disk)
        let batch = await queue.nextBatch(limit: 10, maxBytes: 1_000_000)
        XCTAssertNil(failure)
        XCTAssertEqual(batch, [first])
        XCTAssertEqual(try HealthIngestDeletionOutbox.pending(in: disk.directory), [first])

        let unrelated = HealthIngestAck(type: target.type, id: target.id, status: .accepted)
        let rejected = HealthIngestAck(type: first.type, id: first.id, status: .rejected)
        let duplicate = HealthIngestAck(type: first.type, id: first.id, status: .duplicate)
        for acks in [[], [unrelated], [rejected]] {
            try HealthIngestDeletionOutbox.acknowledge(batch: batch, acks: acks, in: disk.directory)
            XCTAssertEqual(try HealthIngestDeletionOutbox.pending(in: disk.directory), [first])
        }
        try HealthIngestDeletionOutbox.acknowledge(batch: [original], acks: [duplicate], in: disk.directory)
        XCTAssertEqual(try HealthIngestDeletionOutbox.pending(in: disk.directory), [first])
        try HealthIngestDeletionOutbox.acknowledge(batch: batch, acks: [duplicate], in: disk.directory)
        XCTAssertTrue(try HealthIngestDeletionOutbox.pending(in: disk.directory).isEmpty)
    }

    func testRewindRetriesSameWindowAfterPartialReadAndFailedEnqueue() async throws {
        let disk = try scratchDisk()
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let chunk: TimeInterval = 2 * 24 * 3600
        let start = now.addingTimeInterval(-3600) // Final chunk would clear the rewind.
        disk.saveHistoricalResume(start)
        disk.saveRewriteRowsSent(42)
        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        let recovered = HealthIngestRecord(
            type: HealthIngestType.carbs, id: "recovered", start: start, end: nil, tz: "UTC", payload: .object(["grams": .number(18)])
        )
        let readError = HealthIngestFailure(kind: .read, message: "Failed to fetch one source")

        for attempt in 0 ..< 3 {
            var replayed: [Date] = []
            var enqueued: [HealthIngestRecord] = []
            let errors = await uploader.runScheduledDiabetesPass(
                now: now,
                chunk: chunk,
                read: { spec in
                    guard spec.role == .historical else { return ([], []) }
                    replayed.append(spec.since)
                    return ([recovered], attempt == 0 ? [readError] : [])
                },
                onHealthKitBackfill: { _ in XCTFail("Core Data rewind must not start a HealthKit backfill") },
                enqueueDurably: { rows in
                    enqueued.append(contentsOf: rows)
                    return rows.isEmpty || attempt != 1
                }
            )
            XCTAssertEqual(replayed, [start])
            XCTAssertEqual(enqueued, [recovered])
            if attempt < 2 {
                XCTAssertEqual(errors.first?.kind, attempt == 0 ? .read : .queueOpen)
                XCTAssertEqual(disk.loadHistoricalResume(), start)
                XCTAssertEqual(disk.loadRewriteRowsSent(), 42)
                XCTAssertNotNil(uploader.currentSnapshot().rewrite)
            } else {
                XCTAssertTrue(errors.isEmpty)
                XCTAssertNil(disk.loadHistoricalResume())
                XCTAssertNil(uploader.currentSnapshot().rewrite)
            }
        }
    }

    func testFailedDeletionQueueWriteKeepsTheOriginalIntentAcrossRelaunch() async throws {
        let disk = try scratchDisk()
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let target = HealthIngestDeletionOutbox.Target(type: HealthIngestType.bolus, id: "removed-bolus")
        try HealthIngestDeletionOutbox.record([target], in: disk.directory, at: now)
        let pending = try HealthIngestDeletionOutbox.pending(in: disk.directory)
        let obstacle = disk.directory.appendingPathComponent("priority.json", isDirectory: true)
        let first = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        let firstQueue = HealthIngestQueue(disk: disk)
        // Make an atomic file write fail without relying on process privileges.
        if FileManager.default.fileExists(atPath: obstacle.path) {
            try FileManager.default.removeItem(at: obstacle)
        }
        try FileManager.default.createDirectory(at: obstacle, withIntermediateDirectories: false)
        let firstFailure = await first.prepareExplicitDeletions(queue: firstQueue, disk: disk)
        XCTAssertEqual(firstFailure?.kind, .queueOpen)
        XCTAssertEqual(try HealthIngestDeletionOutbox.pending(in: disk.directory), pending)

        try FileManager.default.removeItem(at: obstacle)
        let relaunched = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        let relaunchedQueue = HealthIngestQueue(disk: disk)
        let retry = await relaunched.prepareExplicitDeletions(queue: relaunchedQueue, disk: disk)
        let batch = await relaunchedQueue.nextBatch(limit: 10, maxBytes: 1_000_000)
        XCTAssertNil(retry)
        XCTAssertEqual(batch, pending)
        let tombstone = try XCTUnwrap(batch.first)
        let ack = HealthIngestAck(type: tombstone.type, id: tombstone.id, status: .accepted)
        try HealthIngestDeletionOutbox.acknowledge(batch: batch, acks: [ack], in: disk.directory)
        XCTAssertTrue(try HealthIngestDeletionOutbox.pending(in: disk.directory).isEmpty)
    }

    private func scratchDisk() throws -> HealthIngestDisk {
        try HealthIngestDisk(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent("ingest-uploader-tests-\(UUID().uuidString)")
        )
    }
}

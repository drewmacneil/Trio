import HealthKit
import XCTest
@testable import Trio

final class HealthIngestHealthKitPagingTests: XCTestCase {
    func testEqualTimestampsAndShortPagesSurviveRelaunchWithoutMovingWindow() async throws {
        let disk = try makeDisk()
        let start = Date(timeIntervalSinceReferenceDate: 750_000_000.000789)
        let end = start.addingTimeInterval(400.000399)
        let timestamp = start.addingTimeInterval(20)
        let samples = try (0 ..< 7).map { _ in try sleepSample(at: timestamp) }
        let boundary = try sleepSample(at: end)
        let first = HKQueryAnchor(fromValue: 1)
        let second = HKQueryAnchor(fromValue: 2)
        let third = HKQueryAnchor(fromValue: 3)
        let fourth = HKQueryAnchor(fromValue: 4)
        let script = QueryScript { _, anchor in
            if anchor == nil { return .init(samples: Array(samples[0 ... 1]), anchor: first, deletedCount: 0) }
            if anchor == first { return .init(samples: [], anchor: second, deletedCount: 2) }
            if anchor == second { return .init(samples: [samples[2]], anchor: third, deletedCount: 0) }
            if anchor == third { return .init(samples: Array(samples[3...]) + [boundary], anchor: fourth, deletedCount: 0) }
            return .init(samples: [], anchor: fourth, deletedCount: 0)
        }
        let reader = makeReader(disk: disk, queries: script, at: end.addingTimeInterval(1))
        reader.beginBackfill(since: start, until: end, preferences: sleepOnly)

        var records: [HealthIngestRecord] = []
        let sink: HealthIngestHealthKitReader.PageSink = { records.append(contentsOf: $0); return true }
        await backfill(reader, sink: sink)
        XCTAssertEqual(reader.oldestPendingCursor(preferences: sleepOnly), start)
        XCTAssertEqual(records.count, 2)

        let relaunched = makeReader(disk: disk, queries: script, at: end.addingTimeInterval(90_000))
        for _ in 0 ..< 4 {
            await backfill(relaunched, sink: sink)
        }
        XCTAssertEqual(records.map(\.id), samples.map { $0.uuid.uuidString })
        XCTAssertEqual(Set(script.calls.compactMap(\.predicate)).count, 1)
        XCTAssertEqual(script.calls.map(\.anchor), [nil, first, second, third, fourth])
        XCTAssertFalse(relaunched.hasPendingBackfill(preferences: sleepOnly))
    }

    func testUndurableHistoricalPageDoesNotConsumeAnchorOrAdvanceCoverage() async throws {
        let disk = try makeDisk()
        let start = Date(timeIntervalSinceReferenceDate: 750_000_000)
        let sample = try sleepSample(at: start)
        let next = HKQueryAnchor(fromValue: 1)
        let script = QueryScript { _, _ in .init(samples: [sample], anchor: next, deletedCount: 0) }
        let reader = makeReader(disk: disk, queries: script, at: start.addingTimeInterval(3600))
        reader.beginBackfill(since: start, preferences: sleepOnly)
        let failures = await reader.backfill(preferences: sleepOnly, pageLimit: 4, maxPages: 1, durableSink: { _ in false })
        XCTAssertEqual(failures.map(\.kind), [.queueOpen])
        XCTAssertEqual(reader.oldestPendingCursor(preferences: sleepOnly), start)
        XCTAssertNil(disk.loadBackfillState()?.types[HealthIngestType.sleepStage]?.activeChunk?.anchor)

        let relaunched = makeReader(disk: disk, queries: script, at: start.addingTimeInterval(7200))
        await backfill(relaunched) { records in
            XCTAssertEqual(records.map(\.id), [sample.uuid.uuidString])
            return true
        }
        XCTAssertEqual(script.calls.map(\.anchor), [nil, nil])
        XCTAssertEqual(script.calls.first?.predicate, script.calls.last?.predicate)
        XCTAssertNotNil(disk.loadBackfillState()?.types[HealthIngestType.sleepStage]?.activeChunk?.anchor)
    }

    func testUndurableIncrementalPageDoesNotAdvanceAnchor() async throws {
        let disk = try makeDisk()
        let now = Date(timeIntervalSinceReferenceDate: 750_000_000)
        let sample = try sleepSample(at: now)
        let anchor = HKQueryAnchor(fromValue: 1)
        let script = QueryScript { _, _ in .init(samples: [sample], anchor: anchor, deletedCount: 0) }
        let reader = makeReader(disk: disk, queries: script, at: now)
        let failures = await incremental(reader, sink: { _ in false })
        XCTAssertEqual(failures.map(\.kind), [.queueOpen])
        XCTAssertTrue(disk.loadAnchors().isEmpty)

        let relaunched = makeReader(disk: disk, queries: script, at: now.addingTimeInterval(60))
        let retried = await incremental(relaunched) { records in
            XCTAssertEqual(records.map(\.id), [sample.uuid.uuidString])
            return true
        }
        XCTAssertTrue(retried.isEmpty)
        XCTAssertEqual(script.calls.map(\.anchor), [nil, nil])
        XCTAssertEqual(script.calls.first?.predicate, script.calls.last?.predicate)
        XCTAssertNotNil(disk.loadAnchors()[HealthIngestType.sleepStage])
    }

    func testBackoffPersistsAndSuccessOnlyResolvesItsOwnMode() async throws {
        let disk = try makeDisk()
        let now = Date(timeIntervalSinceReferenceDate: 750_000_000)
        let script = QueryScript { _, _ in throw HealthIngestQueryTimeout() }
        let reader = makeReader(disk: disk, queries: script, at: now)
        reader.beginBackfill(since: now.addingTimeInterval(-3600), preferences: sleepOnly)
        await backfill(reader, expectFailure: true)
        let incrementalFailure = await incremental(reader)
        XCTAssertEqual(incrementalFailure.map(\.kind), [.read])
        XCTAssertEqual(Set(disk.loadReadErrorLog().openEvents.compactMap(\.mode)), [.backfill, .incremental])

        let relaunched = makeReader(disk: disk, queries: script, at: now.addingTimeInterval(1))
        await backfill(relaunched)
        let skipped = await incremental(relaunched)
        XCTAssertTrue(skipped.isEmpty)
        XCTAssertEqual(script.calls.count, 2)

        relaunched.retryHealthKitReadsNow()
        script.result = { _, _ in .init(samples: [], anchor: nil, deletedCount: 0) }
        await backfill(relaunched)
        XCTAssertEqual(disk.loadReadErrorLog().openEvents.compactMap(\.mode), [.incremental])
        XCTAssertEqual(disk.loadReadErrorLog().resolvedEvents.compactMap(\.mode), [.backfill])
        let incremented = await incremental(relaunched)
        XCTAssertTrue(incremented.isEmpty)
        XCTAssertTrue(disk.loadReadErrorLog().openEvents.isEmpty)
        XCTAssertEqual(script.calls.count, 4)
        let capped = HealthIngestReadRetry.failed(after: .max, at: now, locked: false)
        XCTAssertEqual(capped.notBefore, now.addingTimeInterval(900))
    }

    func testLockFailureIsNotClassifiedFromAnUnrelatedDomainOrDelayedAfterUnlock() async throws {
        let disk = try makeDisk()
        let now = Date(timeIntervalSinceReferenceDate: 750_000_000)
        let script = QueryScript { _, _ in
            throw NSError(domain: HKErrorDomain, code: HealthIngestProtectedData.databaseInaccessibleCode)
        }
        let reader = makeReader(disk: disk, queries: script, at: now)
        let first = await incremental(reader)
        XCTAssertEqual(first.map(\.kind), [.paused])
        XCTAssertEqual(disk.loadReadErrorLog().openEvents.first?.kind, .databaseInaccessible)
        script.result = { _, _ in
            throw NSError(domain: "UnrelatedDomain", code: HealthIngestProtectedData.databaseInaccessibleCode)
        }
        let second = await incremental(reader)
        XCTAssertEqual(second.map(\.kind), [.read])
        XCTAssertTrue(disk.loadReadErrorLog().openEvents.contains { $0.kind == .other })
    }

    private var sleepOnly: HealthIngestPreferences {
        var preferences = HealthIngestPreferences.initial
        preferences.enabled = true
        preferences.categories = Dictionary(uniqueKeysWithValues: HealthIngestCategory.allCases.map { ($0.rawValue, $0 == .sleep) })
        return preferences
    }

    private func makeDisk() throws -> HealthIngestDisk {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return try HealthIngestDisk(directory: directory)
    }

    private func makeReader(disk: HealthIngestDisk, queries: QueryScript, at: Date) -> HealthIngestHealthKitReader {
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.backfillStateNow = at
        reader.protectedDataOverride = true
        return reader
    }

    private func sleepSample(at date: Date) throws -> HKCategorySample {
        let type = try XCTUnwrap(HKCategoryType.categoryType(forIdentifier: .sleepAnalysis))
        return HKCategorySample(type: type, value: HKCategoryValueSleepAnalysis.asleepCore.rawValue, start: date, end: date)
    }

    private func backfill(
        _ reader: HealthIngestHealthKitReader,
        expectFailure: Bool = false,
        sink: HealthIngestHealthKitReader.PageSink = { _ in true }
    ) async {
        let failures = await reader.backfill(preferences: sleepOnly, pageLimit: 6, maxPages: 1, durableSink: sink)
        XCTAssertEqual(failures.map(\.kind), expectFailure ? [.read] : [])
    }

    private func incremental(
        _ reader: HealthIngestHealthKitReader,
        sink: HealthIngestHealthKitReader.PageSink = { _ in true }
    ) async -> [HealthIngestFailure] {
        await reader.incremental(preferences: sleepOnly, pageLimit: 4, maxPagesPerKind: 1, durableSink: sink)
    }
}

private final class QueryScript: HealthIngestHealthKitQuerying {
    typealias Result = (NSPredicate?, HKQueryAnchor?) throws -> HealthIngestAnchoredPage
    var result: Result
    private(set) var calls: [(predicate: String?, anchor: HKQueryAnchor?)] = []

    init(_ result: @escaping Result) {
        self.result = result
    }

    func anchoredPage(
        type _: HKSampleType,
        predicate: NSPredicate?,
        anchor: HKQueryAnchor?,
        limit _: Int,
        timeout _: TimeInterval
    ) async throws -> HealthIngestAnchoredPage {
        calls.append((predicate?.predicateFormat, anchor))
        return try result(predicate, anchor)
    }

}

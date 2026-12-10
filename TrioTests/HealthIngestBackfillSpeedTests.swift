import Foundation
import HealthKit
import Testing

@testable import Trio

@Suite("HealthKit backfill speed", .serialized, .healthIngestReminderIsolation)
struct HealthIngestBackfillSpeedTests {
    @Test func advanceInsideTheWindowGrowsTheChunk() async throws {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let now = since.addingTimeInterval(10 * 24 * 3600)
        let floor = HealthIngestBackfillChunk.floor
        let disk = try makeDisk()
        disk.saveBackfillState(
            HealthIngestBackfillStateFile(
                version: HealthIngestBackfillStateMigration.currentVersion,
                types: [
                    HealthIngestType.heartRate: pending(cursor: since, chunk: floor)
                ]
            )
        )
        disk.saveCursors([HealthIngestType.heartRate: since])
        let first = try heartSample(at: since.addingTimeInterval(60))
        let second = try heartSample(at: since.addingTimeInterval(floor + 30))
        let queries = ScriptedSamples()
        let heart = try #require(HKQuantityType.quantityType(forIdentifier: .heartRate))
        queries.samples[heart.identifier] = [first, second]
        let reader = makeReader(disk: disk, queries: queries, now: now)
        let selected = preferences([.heart])

        var sunk: [String] = []
        let firstPass = await reader.backfill(preferences: selected, pageLimit: 10, maxPages: 1, sink: { records in
            sunk.append(contentsOf: records.map(\.type))
        })
        #expect(firstPass.isEmpty)
        #expect(sunk == [HealthIngestType.heartRate])
        let stayed = try #require(disk.loadBackfillState()?.types[HealthIngestType.heartRate])
        #expect(stayed.chunkSeconds == floor)
        #expect(stayed.consecutiveSuccesses == 1)
        #expect(stayed.exactCursor == Date(timeIntervalSinceReferenceDate: first.startDate.timeIntervalSinceReferenceDate.nextUp))
        #expect(stayed.exactCursor != since.addingTimeInterval(floor))
        let firstLog = try #require(reader.drainBackfillPageLogs().first)
        let firstPayload = try payloadObject(firstLog.payload)
        #expect(firstLog.type == HealthIngestType.hkBackfillPage)
        #expect(firstPayload[HealthIngestBackfillPageRecord.Field.step] as? String == HealthIngestBackfillPageRecord.Step.advance.rawValue)
        #expect(firstPayload[HealthIngestBackfillPageRecord.Field.outcome] as? String == HealthIngestBackfillPageRecord.Outcome.ok.rawValue)
        #expect(firstPayload[HealthIngestBackfillPageRecord.Field.recordType] as? String == HealthIngestType.heartRate)
        #expect((firstPayload[HealthIngestBackfillPageRecord.Field.chunkSeconds] as? NSNumber)?.doubleValue == floor)
        #expect((firstPayload[HealthIngestBackfillPageRecord.Field.rows] as? NSNumber)?.intValue == 1)
        #expect((firstPayload[HealthIngestBackfillPageRecord.Field.pagesThisPass] as? NSNumber)?.intValue == 1)
        #expect(firstPayload[HealthIngestBackfillPageRecord.Field.appState] as? String == HealthIngestBackfillPageRecord.AppState.foreground.rawValue)

        _ = await reader.backfill(preferences: selected, pageLimit: 10, maxPages: 1, sink: { records in
            sunk.append(contentsOf: records.map(\.type))
        })
        let grown = try #require(disk.loadBackfillState()?.types[HealthIngestType.heartRate])
        #expect(grown.chunkSeconds == floor * 2)
        #expect(grown.consecutiveSuccesses == nil)
        #expect(grown.exactCursor == Date(timeIntervalSinceReferenceDate: second.startDate.timeIntervalSinceReferenceDate.nextUp))
        let secondLog = try #require(reader.drainBackfillPageLogs().first)
        let secondPayload = try payloadObject(secondLog.payload)
        #expect(secondPayload[HealthIngestBackfillPageRecord.Field.step] as? String == HealthIngestBackfillPageRecord.Step.advance.rawValue)
        #expect((secondPayload[HealthIngestBackfillPageRecord.Field.pagesThisPass] as? NSNumber)?.intValue == 1)
        #expect(sunk.allSatisfy { $0 == HealthIngestType.heartRate })

        let cursor = try #require(grown.exactCursor)
        _ = await reader.backfill(preferences: selected, pageLimit: 10, maxPages: 1, sink: { _ in })
        let expected = HKQuery.predicateForSamples(
            withStart: cursor,
            end: cursor.addingTimeInterval(floor * 2),
            options: .strictStartDate
        )
        #expect(queries.predicates.last?.predicateFormat == expected.predicateFormat)
    }

    @Test func cappedPageResumesAtTheLastSampleWithoutGrowing() async throws {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let now = since.addingTimeInterval(2 * 24 * 3600)
        let floor = HealthIngestBackfillChunk.floor
        let disk = try makeDisk()
        disk.saveBackfillState(
            HealthIngestBackfillStateFile(
                version: HealthIngestBackfillStateMigration.currentVersion,
                types: [HealthIngestType.heartRate: pending(cursor: since, chunk: floor)]
            )
        )
        let earlier = try heartSample(at: since.addingTimeInterval(60))
        let later = try heartSample(at: since.addingTimeInterval(120))
        let queries = ScriptedSamples()
        let heart = try #require(HKQuantityType.quantityType(forIdentifier: .heartRate))
        queries.samples[heart.identifier] = [earlier, later]
        let reader = makeReader(disk: disk, queries: queries, now: now)
        _ = await reader.backfill(preferences: preferences([.heart]), pageLimit: 2, maxPages: 1, sink: { _ in })
        let state = try #require(disk.loadBackfillState()?.types[HealthIngestType.heartRate])
        #expect(state.exactCursor == later.startDate)
        #expect(state.chunkSeconds == floor)
        #expect(state.consecutiveSuccesses == nil)
        #expect(state.boundarySampleIDs == [later.uuid.uuidString])
        let payload = try payloadObject(try #require(reader.drainBackfillPageLogs().first).payload)
        #expect(payload[HealthIngestBackfillPageRecord.Field.step] as? String == HealthIngestBackfillPageRecord.Step.reread.rawValue)
        #expect(payload[HealthIngestBackfillPageRecord.Field.outcome] as? String == HealthIngestBackfillPageRecord.Outcome.ok.rawValue)
    }

    @Test func cappedPageKeepsASampleThatSharesTheLastTimestamp() async throws {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let now = since.addingTimeInterval(3 * 24 * 3600)
        let heart = try #require(HKQuantityType.quantityType(forIdentifier: .heartRate))
        let early = try heartSample(at: since.addingTimeInterval(60))
        let tieA = try heartSample(at: since.addingTimeInterval(120))
        let tieB = try heartSample(at: since.addingTimeInterval(120))
        let tieC = try heartSample(at: since.addingTimeInterval(120))
        let later = try heartSample(at: since.addingTimeInterval(240))
        let queries = WindowedSamples()
        queries.samples[heart.identifier] = [early, tieA, tieB, tieC, later]
        let disk = try makeDisk()
        // Heart rate, resting heart rate, and HRV share a category. Seed only
        // heart rate so the later pages are not spent on the other two.
        disk.saveBackfillState(
            HealthIngestBackfillStateFile(
                version: HealthIngestBackfillStateMigration.currentVersion,
                types: [HealthIngestType.heartRate: pending(cursor: since)]
            )
        )
        disk.saveCursors([HealthIngestType.heartRate: since])
        let reader = makeReader(disk: disk, queries: queries, now: now)
        let selected = preferences([.heart])
        var uploaded: [String] = []
        _ = await reader.backfill(preferences: selected, pageLimit: 3, maxPages: 1, sink: { records in
            uploaded.append(contentsOf: records.map(\.id))
        })
        let afterFirst = try #require(disk.loadBackfillState()?.types[HealthIngestType.heartRate])
        #expect(afterFirst.exactCursor == tieA.startDate)
        #expect(afterFirst.boundarySampleIDs == [tieA.uuid.uuidString, tieB.uuid.uuidString].sorted())
        let heartDefault = HealthIngestBackfillRead.spec(for: HealthIngestType.heartRate).chunk
        #expect(afterFirst.chunkSeconds == heartDefault / 2)
        #expect(uploaded == [early.uuid.uuidString, tieA.uuid.uuidString, tieB.uuid.uuidString])

        let resumed = makeReader(disk: disk, queries: queries, now: now)
        _ = await resumed.backfill(preferences: selected, pageLimit: 3, maxPages: 1, sink: { records in
            uploaded.append(contentsOf: records.map(\.id))
        })
        _ = await resumed.backfill(preferences: selected, pageLimit: 3, maxPages: 1, sink: { records in
            uploaded.append(contentsOf: records.map(\.id))
        })
        #expect(uploaded == [
            early.uuid.uuidString,
            tieA.uuid.uuidString,
            tieB.uuid.uuidString,
            tieC.uuid.uuidString,
            later.uuid.uuidString
        ])
        let resumedCursor = try #require(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.exactCursor)
        #expect(resumedCursor > later.startDate)
    }

    @Test func suspendedTimeoutDoesNotShrinkTheChunk() async throws {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let now = since.addingTimeInterval(3 * 24 * 3600)
        let disk = try makeDisk()
        let queries = ScriptedSamples()
        queries.timeout = HealthIngestQueryTimeout(shrinksChunk: false)
        let reader = makeReader(disk: disk, queries: queries, now: now)
        let selected = preferences([.heart])
        reader.beginBackfill(since: since, until: now, preferences: selected)
        let failures = await reader.backfill(preferences: selected, pageLimit: 10, maxPages: 1, sink: { _ in
            Issue.record("A timed-out page is not uploaded")
        })
        #expect(failures.isEmpty)
        let state = try #require(disk.loadBackfillState()?.types[HealthIngestType.heartRate])
        #expect(state.chunkSeconds == nil)
        #expect(state.exactCursor == since)
        #expect(state.lastErrorCode == nil)
        #expect(state.consecutiveFailures == nil)
        let payload = try payloadObject(try #require(reader.drainBackfillPageLogs().first).payload)
        #expect(payload[HealthIngestBackfillPageRecord.Field.outcome] as? String == HealthIngestBackfillPageRecord.Outcome.timeout.rawValue)
        #expect(payload[HealthIngestBackfillPageRecord.Field.step] is NSNull)
        #expect((payload[HealthIngestBackfillPageRecord.Field.rows] as? NSNumber)?.intValue == 0)
        let heart = HealthIngestBackfillRead.spec(for: HealthIngestType.heartRate).chunk
        #expect((payload[HealthIngestBackfillPageRecord.Field.chunkSeconds] as? NSNumber)?.doubleValue == heart)
    }

    @Test func foregroundTimeoutStillShrinksTheChunk() async throws {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let now = since.addingTimeInterval(3 * 24 * 3600)
        let disk = try makeDisk()
        disk.saveBackfillState(
            HealthIngestBackfillStateFile(
                version: HealthIngestBackfillStateMigration.currentVersion,
                types: [HealthIngestType.heartRate: pending(cursor: since)]
            )
        )
        disk.saveCursors([HealthIngestType.heartRate: since])
        let queries = ScriptedSamples()
        queries.timeout = HealthIngestQueryTimeout(shrinksChunk: true)
        let reader = makeReader(disk: disk, queries: queries, now: now)
        let selected = preferences([.heart])
        let failures = await reader.backfill(preferences: selected, pageLimit: 10, maxPages: 1, sink: { _ in })
        #expect(failures.map(\.kind) == [.read])
        let heart = HealthIngestBackfillRead.spec(for: HealthIngestType.heartRate).chunk
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.chunkSeconds == heart / 2)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.exactCursor == since)
        let payload = try payloadObject(try #require(reader.drainBackfillPageLogs().first).payload)
        #expect(payload[HealthIngestBackfillPageRecord.Field.outcome] as? String == HealthIngestBackfillPageRecord.Outcome.timeout.rawValue)
        #expect((payload[HealthIngestBackfillPageRecord.Field.chunkSeconds] as? NSNumber)?.doubleValue == heart)
    }

    @Test func lockedPageDoesNotShrinkAndKeepsThePause() async throws {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let now = since.addingTimeInterval(2 * 24 * 3600)
        let disk = try makeDisk()
        let queries = ScriptedSamples()
        let reader = makeReader(disk: disk, queries: queries, now: now)
        queries.lockDuringQuery = { reader.protectedDataOverride = false }
        let selected = preferences([.heart])
        reader.beginBackfill(since: since, until: now, preferences: selected)
        let failures = await reader.backfill(preferences: selected, pageLimit: 10, maxPages: 1, sink: { _ in })
        #expect(failures.map(\.kind) == [.paused])
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.chunkSeconds == nil)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.exactCursor == since)
        let payload = try payloadObject(try #require(reader.drainBackfillPageLogs().first).payload)
        #expect(payload[HealthIngestBackfillPageRecord.Field.outcome] as? String == HealthIngestBackfillPageRecord.Outcome.locked.rawValue)
    }

    @Test func queueWriteLogsTheStepAndLeavesTheCursor() async throws {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let now = since.addingTimeInterval(2 * 24 * 3600)
        let disk = try makeDisk()
        let sample = try heartSample(at: since.addingTimeInterval(60))
        let queries = ScriptedSamples()
        let heart = try #require(HKQuantityType.quantityType(forIdentifier: .heartRate))
        queries.samples[heart.identifier] = [sample]
        let reader = makeReader(disk: disk, queries: queries, now: now)
        let selected = preferences([.heart])
        reader.beginBackfill(since: since, until: now, preferences: selected)
        let failures = await reader.backfill(preferences: selected, pageLimit: 10, maxPages: 1, durableSink: { _ in false })
        #expect(failures.map(\.kind) == [.queueOpen])
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.exactCursor == since)
        let payload = try payloadObject(try #require(reader.drainBackfillPageLogs().first).payload)
        #expect(payload[HealthIngestBackfillPageRecord.Field.outcome] as? String == HealthIngestBackfillPageRecord.Outcome.queueWrite.rawValue)
        #expect(payload[HealthIngestBackfillPageRecord.Field.step] as? String == HealthIngestBackfillPageRecord.Step.advance.rawValue)
        #expect((payload[HealthIngestBackfillPageRecord.Field.rows] as? NSNumber)?.intValue == 1)
    }

    @Test func backgroundPassReadsOldestTypesOnceEachUpToTheCap() async throws {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let now = since.addingTimeInterval(30 * 24 * 3600)
        let disk = try makeDisk()
        let heart = try #require(HKQuantityType.quantityType(forIdentifier: .heartRate))
        let resting = try #require(HKQuantityType.quantityType(forIdentifier: .restingHeartRate))
        let hrv = try #require(HKQuantityType.quantityType(forIdentifier: .heartRateVariabilitySDNN))
        let energy = try #require(HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned))
        disk.saveBackfillState(
            HealthIngestBackfillStateFile(
                version: HealthIngestBackfillStateMigration.currentVersion,
                types: [
                    HealthIngestType.heartRate: pending(cursor: since.addingTimeInterval(2 * 24 * 3600)),
                    HealthIngestType.restingHR: pending(cursor: since),
                    HealthIngestType.hrv: pending(cursor: since.addingTimeInterval(24 * 3600)),
                    HealthIngestType.activeEnergy: pending(cursor: since.addingTimeInterval(3 * 24 * 3600))
                ]
            )
        )
        let queries = ScriptedSamples()
        let reader = makeReader(disk: disk, queries: queries, now: now)
        reader.backfillAppState = .background
        reader.backgroundTimeRemaining = { 60 }
        let failures = await reader.backfill(
            preferences: preferences([.heart, .activity]),
            pageLimit: HealthIngestPassBudget.backgroundPageRowCap,
            maxPages: HealthIngestPassBudget.backgroundBackfillPages,
            sink: { _ in }
        )
        #expect(failures.isEmpty)
        #expect(queries.identifiers == [resting.identifier, hrv.identifier, heart.identifier, energy.identifier])
        #expect(Set(queries.identifiers).count == queries.identifiers.count)
        let logs = reader.drainBackfillPageLogs()
        #expect(logs.count == 4)
        let pages = try logs.map { try payloadObject($0.payload) }
        #expect(pages.map { $0[HealthIngestBackfillPageRecord.Field.appState] as? String } == Array(repeating: HealthIngestBackfillPageRecord.AppState.background.rawValue, count: 4))
        #expect(pages.compactMap { ($0[HealthIngestBackfillPageRecord.Field.pagesThisPass] as? NSNumber)?.intValue } == [1, 2, 3, 4])
        #expect(HealthIngestPassBudget.backgroundBackfillPages == 5)
        #expect(HealthIngestPassBudget.backgroundPageRowCap == 250)
        #expect(
            HealthIngestPassBudget.backgroundBackfillPages * HealthIngestPassBudget.backgroundPageRowCap
                <= HealthIngestBacklog.backgroundHighWater
        )
        #expect(HealthIngestPassBudget.foregroundBackfillPages == 4)
    }

    @Test func backgroundPassStopsWhenTimeIsShortAndForegroundDoesNot() async throws {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let now = since.addingTimeInterval(30 * 24 * 3600)
        let resting = try #require(HKQuantityType.quantityType(forIdentifier: .restingHeartRate))
        let hrv = try #require(HKQuantityType.quantityType(forIdentifier: .heartRateVariabilitySDNN))

        let short = try makeDisk()
        short.saveBackfillState(threeHeartTypes(since: since))
        let shortQueries = ScriptedSamples()
        let shortReader = makeReader(disk: short, queries: shortQueries, now: now)
        shortReader.backfillAppState = .background
        shortReader.backgroundTimeRemaining = { 1 }
        _ = await shortReader.backfill(
            preferences: preferences([.heart]),
            pageLimit: 250,
            maxPages: 3,
            sink: { _ in }
        )
        #expect(shortQueries.identifiers == [resting.identifier])

        let foreground = try makeDisk()
        foreground.saveBackfillState(threeHeartTypes(since: since))
        let foregroundQueries = ScriptedSamples()
        let foregroundReader = makeReader(disk: foreground, queries: foregroundQueries, now: now)
        foregroundReader.backfillAppState = .foreground
        foregroundReader.backgroundTimeRemaining = { 0 }
        _ = await foregroundReader.backfill(
            preferences: preferences([.heart]),
            pageLimit: 250,
            maxPages: 3,
            sink: { _ in }
        )
        let heartId = try heartIdentifier()
        #expect(foregroundQueries.identifiers == [resting.identifier, hrv.identifier, heartId])
    }

    @Test func passBudgetAndQueryTimingAreExact() {
        #expect(HealthIngestPassBudget.allowsAnotherHistoricalPage(appState: .background, pagesStarted: 0, remaining: 0))
        #expect(HealthIngestPassBudget.allowsAnotherHistoricalPage(
            appState: .background,
            pagesStarted: 1,
            remaining: HealthIngestPassBudget.backgroundTimeReserve
        ))
        #expect(!HealthIngestPassBudget.allowsAnotherHistoricalPage(
            appState: .background,
            pagesStarted: 1,
            remaining: HealthIngestPassBudget.backgroundTimeReserve - 0.1
        ))
        #expect(HealthIngestPassBudget.allowsAnotherHistoricalPage(appState: .foreground, pagesStarted: 2, remaining: 0))

        let slice = HealthIngestQueryTiming.slice
        let running = HealthIngestQueryTiming.Slice(intended: slice, wall: slice, backgrounded: false)
        var budget = HealthIngestQueryTiming.Budget()
        for _ in 0 ..< Int(30 / slice) {
            budget = HealthIngestQueryTiming.fold(budget, running)
        }
        #expect(budget.active == 30)
        #expect(HealthIngestQueryTiming.shouldStop(budget, limit: 30))
        #expect(HealthIngestQueryTiming.shouldShrink(budget, limit: 30))

        let frozen = HealthIngestQueryTiming.fold(
            HealthIngestQueryTiming.Budget(),
            HealthIngestQueryTiming.Slice(intended: slice, wall: 40, backgrounded: false)
        )
        #expect(frozen.suspended)
        #expect(frozen.active == 0)
        #expect(!HealthIngestQueryTiming.shouldShrink(frozen, limit: 30))

        var afterSuspension = frozen
        for _ in 0 ..< Int(30 / slice) {
            afterSuspension = HealthIngestQueryTiming.fold(afterSuspension, running)
        }
        #expect(HealthIngestQueryTiming.shouldStop(afterSuspension, limit: 30))
        #expect(!HealthIngestQueryTiming.shouldShrink(afterSuspension, limit: 30))

        var backgrounded = HealthIngestQueryTiming.Budget()
        let backgroundSlice = HealthIngestQueryTiming.Slice(intended: slice, wall: slice, backgrounded: true)
        for _ in 0 ..< Int(30 / slice) {
            backgrounded = HealthIngestQueryTiming.fold(backgrounded, backgroundSlice)
        }
        #expect(backgrounded.backgrounded)
        #expect(HealthIngestQueryTiming.shouldStop(backgrounded, limit: 30))
        #expect(!HealthIngestQueryTiming.shouldShrink(backgrounded, limit: 30))
    }

    @Test func backfillPageRecordMatchesTheWireContract() throws {
        #expect(HealthIngestType.hkBackfillPage == "hk_backfill_page")
        #expect(HealthIngestBackfillPageRecord.Field.recordType == "recordType")
        #expect(HealthIngestBackfillPageRecord.Field.chunkSeconds == "chunkSeconds")
        #expect(HealthIngestBackfillPageRecord.Field.windowStart == "windowStart")
        #expect(HealthIngestBackfillPageRecord.Field.windowEnd == "windowEnd")
        #expect(HealthIngestBackfillPageRecord.Field.rows == "rows")
        #expect(HealthIngestBackfillPageRecord.Field.step == "step")
        #expect(HealthIngestBackfillPageRecord.Field.outcome == "outcome")
        #expect(HealthIngestBackfillPageRecord.Field.queryMs == "queryMs")
        #expect(HealthIngestBackfillPageRecord.Field.appState == "appState")
        #expect(HealthIngestBackfillPageRecord.Field.pagesThisPass == "pagesThisPass")
        #expect(HealthIngestBackfillPageRecord.Step.finishedWindow.rawValue == "finishedWindow")
        #expect(HealthIngestBackfillPageRecord.Step.advance.rawValue == "advance")
        #expect(HealthIngestBackfillPageRecord.Step.reread.rawValue == "reread")
        #expect(HealthIngestBackfillPageRecord.Step.largerPage.rawValue == "largerPage")
        #expect(HealthIngestBackfillPageRecord.Outcome.ok.rawValue == "ok")
        #expect(HealthIngestBackfillPageRecord.Outcome.timeout.rawValue == "timeout")
        #expect(HealthIngestBackfillPageRecord.Outcome.locked.rawValue == "locked")
        #expect(HealthIngestBackfillPageRecord.Outcome.queueWrite.rawValue == "queueWrite")
        #expect(HealthIngestBackfillPageRecord.AppState.foreground.rawValue == "foreground")
        #expect(HealthIngestBackfillPageRecord.AppState.background.rawValue == "background")
        #expect(Set(HealthIngestBackfillPageRecord.Step.allCases.map(\.rawValue)) == Set([
            "finishedWindow", "advance", "reread", "largerPage"
        ]))
        #expect(Set(HealthIngestBackfillPageRecord.Outcome.allCases.map(\.rawValue)) == Set([
            "ok", "timeout", "locked", "queueWrite"
        ]))
        #expect(HealthIngestType.all.contains(HealthIngestType.hkBackfillPage))
        #expect(!HealthIngestType.healthKitTypes.contains(HealthIngestType.hkBackfillPage))
        #expect(HealthIngestType.isPriorityLane(HealthIngestType.hkBackfillPage))
        #expect(HealthIngestCategory.loopCycles.recordTypes.contains(HealthIngestType.hkBackfillPage))

        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let end = start.addingTimeInterval(2700)
        let id = try #require(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        let event = HealthIngestBackfillPageRecord.Event(
            sampleType: HealthIngestType.activeEnergy,
            chunkSeconds: 2700,
            windowStart: start,
            windowEnd: end,
            rows: 12,
            step: .advance,
            outcome: .ok,
            queryMs: 840,
            appState: .background,
            pagesThisPass: 2,
            id: id
        )
        let record = HealthIngestBackfillPageRecord.make(event)
        #expect(record.type == HealthIngestType.hkBackfillPage)
        #expect(record.id == "hk-backfill-page:active_energy:\(HealthIngestTime.string(from: start)):\(id.uuidString)")
        #expect(record.start == start)
        #expect(record.end == end)
        let payload = try payloadObject(record.payload)
        #expect(Set(payload.keys) == Set([
            HealthIngestBackfillPageRecord.Field.recordType,
            HealthIngestBackfillPageRecord.Field.chunkSeconds,
            HealthIngestBackfillPageRecord.Field.windowStart,
            HealthIngestBackfillPageRecord.Field.windowEnd,
            HealthIngestBackfillPageRecord.Field.rows,
            HealthIngestBackfillPageRecord.Field.step,
            HealthIngestBackfillPageRecord.Field.outcome,
            HealthIngestBackfillPageRecord.Field.queryMs,
            HealthIngestBackfillPageRecord.Field.appState,
            HealthIngestBackfillPageRecord.Field.pagesThisPass
        ]))
        #expect(payload[HealthIngestBackfillPageRecord.Field.recordType] as? String == HealthIngestType.activeEnergy)
        #expect((payload[HealthIngestBackfillPageRecord.Field.chunkSeconds] as? NSNumber)?.doubleValue == 2700)
        #expect(payload[HealthIngestBackfillPageRecord.Field.windowStart] as? String == HealthIngestTime.string(from: start))
        #expect(payload[HealthIngestBackfillPageRecord.Field.windowEnd] as? String == HealthIngestTime.string(from: end))
        #expect((payload[HealthIngestBackfillPageRecord.Field.rows] as? NSNumber)?.intValue == 12)
        #expect(payload[HealthIngestBackfillPageRecord.Field.step] as? String == HealthIngestBackfillPageRecord.Step.advance.rawValue)
        #expect(payload[HealthIngestBackfillPageRecord.Field.outcome] as? String == HealthIngestBackfillPageRecord.Outcome.ok.rawValue)
        #expect((payload[HealthIngestBackfillPageRecord.Field.queryMs] as? NSNumber)?.intValue == 840)
        #expect(payload[HealthIngestBackfillPageRecord.Field.appState] as? String == HealthIngestBackfillPageRecord.AppState.background.rawValue)
        #expect((payload[HealthIngestBackfillPageRecord.Field.pagesThisPass] as? NSNumber)?.intValue == 2)

        let timedOut = HealthIngestBackfillPageRecord.make(
            HealthIngestBackfillPageRecord.Event(
                sampleType: HealthIngestType.heartRate,
                chunkSeconds: 6 * 3600,
                windowStart: start,
                windowEnd: start.addingTimeInterval(6 * 3600),
                rows: 0,
                step: nil,
                outcome: .timeout,
                queryMs: 30_000,
                appState: .foreground,
                pagesThisPass: 1,
                id: id
            )
        )
        let timeoutPayload = try payloadObject(timedOut.payload)
        #expect(timeoutPayload.keys.contains(HealthIngestBackfillPageRecord.Field.step))
        #expect(timeoutPayload[HealthIngestBackfillPageRecord.Field.step] is NSNull)
        #expect(timeoutPayload[HealthIngestBackfillPageRecord.Field.outcome] as? String == "timeout")
        #expect((timeoutPayload[HealthIngestBackfillPageRecord.Field.rows] as? NSNumber)?.intValue == 0)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hk-backfill-page-\(UUID().uuidString)", isDirectory: true)
        HealthIngestBackfillPageRecord.storeOnDevice([record], directory: directory)
        let stored = try Data(contentsOf: directory.appendingPathComponent(HealthIngestBackfillPageRecord.deviceFileName))
        let rows = try #require(JSONSerialization.jsonObject(with: stored) as? [[String: Any]])
        let storedPayload = try #require(rows.first?["payload"] as? [String: Any])
        #expect(rows.first?["type"] as? String == HealthIngestType.hkBackfillPage)
        #expect(storedPayload[HealthIngestBackfillPageRecord.Field.step] as? String == "advance")
        #expect((storedPayload[HealthIngestBackfillPageRecord.Field.queryMs] as? NSNumber)?.intValue == 840)
    }

    private func threeHeartTypes(since: Date) -> HealthIngestBackfillStateFile {
        HealthIngestBackfillStateFile(
            version: HealthIngestBackfillStateMigration.currentVersion,
            types: [
                HealthIngestType.heartRate: pending(cursor: since.addingTimeInterval(2 * 24 * 3600)),
                HealthIngestType.restingHR: pending(cursor: since),
                HealthIngestType.hrv: pending(cursor: since.addingTimeInterval(24 * 3600))
            ]
        )
    }

    private func heartIdentifier() throws -> String {
        try #require(HKQuantityType.quantityType(forIdentifier: .heartRate)).identifier
    }

    private func pending(cursor: Date, chunk: TimeInterval? = nil) -> HealthIngestTypeBackfillState {
        HealthIngestTypeBackfillState(
            cursor: cursor,
            lastPageSize: nil,
            lastErrorCode: nil,
            completed: false,
            chunkSeconds: chunk,
            cursorSeconds: cursor.timeIntervalSinceReferenceDate
        )
    }

    private func makeReader(
        disk: HealthIngestDisk,
        queries: HealthIngestHealthKitQuerying,
        now: Date
    ) -> HealthIngestHealthKitReader {
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.protectedDataOverride = true
        reader.backfillStateNow = now
        reader.backfillAppState = .foreground
        return reader
    }

    private func makeDisk() throws -> HealthIngestDisk {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ingest-\(UUID().uuidString)", isDirectory: true)
        return try HealthIngestDisk(directory: directory)
    }

    private func preferences(_ enabled: Set<HealthIngestCategory>) -> HealthIngestPreferences {
        var categories: [String: Bool] = [:]
        for item in HealthIngestCategory.allCases {
            categories[item.rawValue] = enabled.contains(item)
        }
        return HealthIngestPreferences(
            enabled: true,
            baseURL: "",
            deviceID: HealthIngestWire.defaultDeviceID,
            categories: categories
        )
    }

    private func heartSample(at date: Date) throws -> HKQuantitySample {
        let heart = try #require(HKQuantityType.quantityType(forIdentifier: .heartRate))
        return HKQuantitySample(
            type: heart,
            quantity: HKQuantity(unit: HKUnit.count().unitDivided(by: .minute()), doubleValue: 70),
            start: date,
            end: date
        )
    }

    private func payloadObject(_ payload: HealthIngestJSON) throws -> [String: Any] {
        let data = Data(HealthIngestCanonicalJSON.string(payload).utf8)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

private extension HealthIngestHealthKitReader {
    func backfill(
        preferences: HealthIngestPreferences,
        pageLimit: Int,
        maxPages: Int,
        sink: ([HealthIngestRecord]) async -> Void
    ) async -> [HealthIngestFailure] {
        await backfill(preferences: preferences, pageLimit: pageLimit, maxPages: maxPages, durableSink: { records in
            await sink(records)
            return true
        })
    }
}

private final class WindowedSamples: HealthIngestHealthKitQuerying, @unchecked Sendable {
    var samples: [String: [HKSample]] = [:]

    func historicalSamples(
        type: HKSampleType,
        predicate: NSPredicate,
        limit: Int,
        timeout _: TimeInterval
    ) async throws -> [HKSample] {
        let matched = (samples[type.identifier] ?? []).filter { sample in
            guard let bounds = HealthIngestSampleWindowBounds.bounds(predicate) else { return false }
            return sample.startDate >= bounds.start && sample.startDate < bounds.end
        }.sorted { $0.startDate < $1.startDate }
        return Array(matched.prefix(max(limit, 0)))
    }

    func anchoredPage(
        type _: HKSampleType,
        predicate _: NSPredicate?,
        anchor _: HKQueryAnchor?,
        limit _: Int,
        timeout _: TimeInterval
    ) async throws -> HealthIngestAnchoredPage {
        HealthIngestAnchoredPage(samples: [], anchor: nil, deletedCount: 0)
    }
}

private enum HealthIngestSampleWindowBounds {
    static func bounds(_ predicate: NSPredicate) -> (start: Date, end: Date)? {
        let pattern = #"CAST\(([0-9.]+), "NSDate"\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let text = predicate.predicateFormat
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard matches.count >= 2,
              let startRange = Range(matches[0].range(at: 1), in: text),
              let endRange = Range(matches[1].range(at: 1), in: text),
              let start = Double(text[startRange]),
              let end = Double(text[endRange])
        else { return nil }
        return (
            Date(timeIntervalSinceReferenceDate: start),
            Date(timeIntervalSinceReferenceDate: end)
        )
    }
}

private final class ScriptedSamples: HealthIngestHealthKitQuerying, @unchecked Sendable {
    var samples: [String: [HKSample]] = [:]
    var identifiers: [String] = []
    var predicates: [NSPredicate] = []
    var timeout: HealthIngestQueryTimeout?
        var lockDuringQuery: (() -> Void)?

    func historicalSamples(
        type: HKSampleType,
        predicate: NSPredicate,
        limit _: Int,
        timeout _: TimeInterval
    ) async throws -> [HKSample] {
        identifiers.append(type.identifier)
        predicates.append(predicate)
        lockDuringQuery?()
        if let timeout { throw timeout }
        return samples[type.identifier] ?? []
    }

    func anchoredPage(
        type _: HKSampleType,
        predicate _: NSPredicate?,
        anchor _: HKQueryAnchor?,
        limit _: Int,
        timeout _: TimeInterval
    ) async throws -> HealthIngestAnchoredPage {
        HealthIngestAnchoredPage(samples: [], anchor: nil, deletedCount: 0)
    }
}

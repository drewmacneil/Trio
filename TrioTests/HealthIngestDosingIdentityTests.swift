import CoreData
import Foundation
import Swinject
import Testing

@testable import Trio

/// Logging and an armed meal reminder must not change carb storage, FPU rows, or bolus math.
@Suite("Health ingest dosing identity", .serialized) struct HealthIngestDosingIdentityTests: Injectable {
    @Injected() var storage: CarbsStorage!
    @Injected() var calculator: BolusCalculationManager!
    let resolver: Resolver
    var coreDataStack: CoreDataStack!
    var testContext: NSManagedObjectContext!

    init() async throws {
        coreDataStack = try await CoreDataStack.createForTests()
        testContext = coreDataStack.newTaskContext()
        let assembler = Assembler([
            StorageAssembly(),
            ServiceAssembly(),
            APSAssembly(),
            NetworkAssembly(),
            UIAssembly(),
            SecurityAssembly(),
            TestAssembly(testContext: testContext)
        ])
        resolver = assembler.resolver
        injectServices(resolver)
    }

    @Test func savedCarbsAndFPUMatchWithLoggingAndReminderArming() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ingest-dosing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        HealthIngestTherapy.useTestDirectory(directory)
        defer { HealthIngestTherapy.useTestDirectory(nil) }

        let plain = try await storeMeal(note: "lunch", armReminder: false)
        let plainLogged = try await storeMeal(note: "lunch", armReminder: true)
        #expect(plain == plainLogged)

        let prefix = String(localized: "Meal-time reminder: 15 min")
        let armedNote = "\(prefix). lunch"
        let armed = try await storeMeal(note: armedNote, armReminder: false)
        let armedLogged = try await storeMeal(note: armedNote, armReminder: true)
        #expect(armed == armedLogged)

        #expect(carbShape(plain) == carbShape(armed))
        #expect(plain.contains { $0.isFPU })
        let plainRoot = try #require(plain.first { !$0.isFPU })
        let armedRoot = try #require(armed.first { !$0.isFPU })
        #expect(plainRoot.note == "lunch")
        #expect(armedRoot.note == armedNote)
        #expect(armed.filter(\.isFPU).allSatisfy { $0.note == nil })
        #expect(armed.filter(\.isFPU).allSatisfy { $0.fat == 0 && $0.protein == 0 })
    }

    @Test func bolusMathIsUnchangedWhenADecisionAndReminderAreLogged() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ingest-bolus-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        HealthIngestTherapy.useTestDirectory(directory)
        defer { HealthIngestTherapy.useTestDirectory(nil) }

        let input = CalculationInput(
            carbs: 40,
            currentBG: 160,
            deltaBG: 5,
            target: 100,
            isf: 50,
            carbRatio: 10,
            iob: 1,
            cob: 0,
            useFattyMealCorrectionFactor: true,
            fattyMealFactor: 0.5,
            useSuperBolus: false,
            sweetMealFactor: 0,
            basal: 1,
            fraction: 0.5,
            maxBolus: 10,
            maxIOB: 8,
            maxCOB: 120,
            minPredBG: 90,
            lastLoopDate: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let first = await calculator.calculateInsulin(input: input)
        let report = BolusCalculationReport(
            input: input,
            result: first,
            loopCob: input.cob,
            simulatedCob: nil,
            enteredCarbs: input.carbs,
            backdated: false
        )
        HealthIngestTherapy.storeDecision(
            decisionId: UUID(),
            at: Date(timeIntervalSince1970: 1_700_000_100),
            source: "phone",
            report: report,
            fat: 10,
            protein: 10,
            enteredUnits: first.insulinCalculated,
            external: false,
            skipped: false,
            carbEntryId: nil,
            carbEntryEatenAt: nil
        )
        HealthIngestMealReminder.begin(
            leadMinutes: 15,
            hasInsulin: true,
            carbEntryId: nil,
            bolusDecisionId: nil,
            at: Date(timeIntervalSince1970: 1_700_000_100)
        )
        let second = await calculator.calculateInsulin(input: input)
        #expect(first.insulinCalculated == second.insulinCalculated)
        #expect(first.factoredInsulin == second.factoredInsulin)
        #expect(first.wholeCalc == second.wholeCalc)
        #expect(first.iobInsulinReduction == second.iobInsulinReduction)
        #expect(first.superBolusInsulin == second.superBolusInsulin)
        #expect(first.targetDifferenceInsulin == second.targetDifferenceInsulin)
        #expect(first.fifteenMinutesInsulin == second.fifteenMinutesInsulin)
        #expect(first.wholeCobInsulin == second.wholeCobInsulin)
    }

    @Test func insulinRequiredIsUnchangedWhenTheIOBLimitFlagIsSet() {
        let open = Determination(
            id: nil,
            reason: "",
            units: nil,
            insulinReq: nil,
            eventualBG: nil,
            sensitivityRatio: nil,
            rate: nil,
            duration: nil,
            iob: nil,
            cob: nil,
            predictions: nil,
            deliverAt: nil,
            carbsReq: nil,
            temp: .absolute,
            bg: nil,
            reservoir: nil,
            isf: nil,
            timestamp: nil,
            tdd: nil,
            current_target: nil,
            minDelta: nil,
            expectedDelta: nil,
            minGuardBG: nil,
            minPredBG: nil,
            threshold: nil,
            carbRatio: nil,
            received: false
        )
        let (unclamped, openResult) = DosingEngine.calculateInsulinRequired(
            minForecastGlucose: 180,
            eventualGlucose: 160,
            targetGlucose: 100,
            adjustedSensitivity: 50,
            maxIob: 10,
            currentIob: 1,
            determination: open
        )
        let (again, againResult) = DosingEngine.calculateInsulinRequired(
            minForecastGlucose: 180,
            eventualGlucose: 160,
            targetGlucose: 100,
            adjustedSensitivity: 50,
            maxIob: 10,
            currentIob: 1,
            determination: open
        )
        #expect(unclamped == again)
        #expect(openResult.insulinReq == againResult.insulinReq)
        #expect(openResult.iobLimitReached == false)
        #expect(againResult.iobLimitReached == false)

        let (clamped, clampedResult) = DosingEngine.calculateInsulinRequired(
            minForecastGlucose: 180,
            eventualGlucose: 160,
            targetGlucose: 100,
            adjustedSensitivity: 50,
            maxIob: 1,
            currentIob: 0.5,
            determination: open
        )
        let (clampedAgain, clampedAgainResult) = DosingEngine.calculateInsulinRequired(
            minForecastGlucose: 180,
            eventualGlucose: 160,
            targetGlucose: 100,
            adjustedSensitivity: 50,
            maxIob: 1,
            currentIob: 0.5,
            determination: open
        )
        #expect(clamped == clampedAgain)
        #expect(clampedResult.insulinReq == clamped)
        #expect(clampedResult.iobLimitReached)
        #expect(clampedAgainResult.iobLimitReached)
        #expect(clampedResult.reason == clampedAgainResult.reason)
    }

    @Test func capturingLoopFieldsDoesNotChangeInsulinRequired() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ingest-loop-fields-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        HealthIngestTherapy.useTestDirectory(directory)
        defer { HealthIngestTherapy.useTestDirectory(nil) }

        let open = Determination(
            id: nil,
            reason: "",
            units: nil,
            insulinReq: nil,
            eventualBG: nil,
            sensitivityRatio: nil,
            rate: nil,
            duration: nil,
            iob: nil,
            cob: nil,
            predictions: nil,
            deliverAt: nil,
            carbsReq: nil,
            temp: .absolute,
            bg: nil,
            reservoir: nil,
            isf: nil,
            timestamp: nil,
            tdd: nil,
            current_target: nil,
            minDelta: nil,
            expectedDelta: nil,
            minGuardBG: nil,
            minPredBG: nil,
            threshold: nil,
            carbRatio: nil,
            received: false
        )
        let (before, beforeResult) = DosingEngine.calculateInsulinRequired(
            minForecastGlucose: 180,
            eventualGlucose: 160,
            targetGlucose: 100,
            adjustedSensitivity: 50,
            maxIob: 10,
            currentIob: 1,
            determination: open
        )
        HealthIngestLoopCapture.storeNoteForTests(
            HealthIngestLoopCapture.Note(
                start: Date(),
                timeZone: HealthIngestTime.zoneIdentifier,
                autosensRaw: nil,
                effectiveProfileId: "profile-1",
                effectivePayload: nil,
                dynamicIsf: nil,
                iobBreakdown: nil,
                meal: nil,
                determination: ["minPredBG": .number(88), "minGuardBG": .number(90)],
                profileISF: 40,
                maxSafeBasal: 3.5,
                iobLimitReached: false
            )
        )
        let (after, afterResult) = DosingEngine.calculateInsulinRequired(
            minForecastGlucose: 180,
            eventualGlucose: 160,
            targetGlucose: 100,
            adjustedSensitivity: 50,
            maxIob: 10,
            currentIob: 1,
            determination: open
        )
        #expect(before == after)
        #expect(beforeResult.insulinReq == afterResult.insulinReq)
        #expect(beforeResult.rate == afterResult.rate)
        #expect(beforeResult.duration == afterResult.duration)
        #expect(beforeResult.units == afterResult.units)
        #expect(beforeResult.reason == afterResult.reason)
        #expect(beforeResult.minPredBG == afterResult.minPredBG)
        #expect(beforeResult.minGuardBG == afterResult.minGuardBG)
    }

    /// Notes are excluded: an armed reminder keeps the upstream prefix, and the rest of the row must match.
    private func carbShape(_ rows: [StoredCarb]) -> [StoredCarb] {
        rows.map { row in
            StoredCarb(
                carbs: row.carbs,
                fat: row.fat,
                protein: row.protein,
                isFPU: row.isFPU,
                offset: row.offset,
                note: nil,
                groupMatchesInput: row.groupMatchesInput
            )
        }
    }

    private struct StoredCarb: Equatable {
        var carbs: Double
        var fat: Double
        var protein: Double
        var isFPU: Bool
        var offset: TimeInterval
        var note: String?
        var groupMatchesInput: Bool
    }

    private func storeMeal(note: String, armReminder: Bool) async throws -> [StoredCarb] {
        let group = UUID()
        let when = Date(timeIntervalSince1970: 1_700_000_000 + Double(Int.random(in: 0 ... 10_000)))
        if armReminder {
            HealthIngestMealReminder.begin(
                leadMinutes: 15,
                hasInsulin: false,
                carbEntryId: nil,
                bolusDecisionId: nil,
                at: when
            )
        }
        let entry = CarbsEntry(
            id: UUID().uuidString,
            createdAt: when,
            actualDate: when,
            carbs: 40,
            fat: 20,
            protein: 20,
            note: note,
            enteredBy: CarbsEntry.local,
            isFPU: false,
            fpuID: group.uuidString
        )
        try await storage.storeCarbs([entry], areFetchedFromRemote: false)
        let rows = try await coreDataStack.fetchEntitiesAsync(
            ofType: CarbEntryStored.self,
            onContext: testContext,
            predicate: NSPredicate(format: "fpuID == %@", group as CVarArg),
            key: "date",
            ascending: true
        ) as? [CarbEntryStored] ?? []
        return rows.map { row in
            StoredCarb(
                carbs: row.carbs,
                fat: row.fat,
                protein: row.protein,
                isFPU: row.isFPU,
                offset: (row.date ?? when).timeIntervalSince(when),
                note: row.note,
                groupMatchesInput: row.fpuID == group
            )
        }
    }
}

import CoreData
import Foundation
import Swinject
import Testing

@testable import Trio

/// Logging and an armed meal reminder must not change carb storage, FPU rows, or bolus math.
@Suite("Health ingest dosing identity", .serialized, .healthIngestReminderIsolation) struct HealthIngestDosingIdentityTests: Injectable {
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

    @Test func determinationIsUnchangedByProfileMigrationAndIDAssignment() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let before = try determination(from: TherapyProfileMigrationHarness.weekday, at: now)
        let (insulinBefore, limitedBefore) = DosingEngine.calculateInsulinRequired(
            minForecastGlucose: 180,
            eventualGlucose: 160,
            targetGlucose: 100,
            adjustedSensitivity: 50,
            maxIob: 1,
            currentIob: 0.5,
            determination: openDetermination()
        )
        #expect((before.units ?? 0) > 0)
        #expect(before.predictions != nil)
        #expect(before.current_target != nil)

        let migrated = try await TherapyProfileMigrationHarness.readBack()
        let weekday = try #require(migrated.first { $0.name == "Weekday" })
        #expect(weekday == TherapyProfileMigrationHarness.weekday)
        #expect(weekday.storedID != nil)
        let after = try determination(from: weekday, at: now)
        #expect(dosingShape(before) == dosingShape(after))

        let (insulinAfter, limitedAfter) = DosingEngine.calculateInsulinRequired(
            minForecastGlucose: 180,
            eventualGlucose: 160,
            targetGlucose: 100,
            adjustedSensitivity: 50,
            maxIob: 1,
            currentIob: 0.5,
            determination: openDetermination()
        )
        #expect(insulinBefore == insulinAfter)
        #expect(limitedBefore.insulinReq == limitedAfter.insulinReq)
        #expect(limitedBefore.rate == limitedAfter.rate)
        #expect(limitedBefore.iobLimitReached)
        #expect(limitedAfter.iobLimitReached)
        #expect(limitedBefore.reason == limitedAfter.reason)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("profile-id-dose-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        HealthIngestTherapy.useTestDirectory(directory)
        defer { HealthIngestTherapy.useTestDirectory(nil) }
        HealthIngestLoopCapture.storeNoteForTests(
            HealthIngestLoopCapture.Note(
                start: now,
                timeZone: HealthIngestTime.zoneIdentifier,
                autosensRaw: nil,
                effectiveProfileId: "effective:schedule",
                effectivePayload: nil,
                dynamicIsf: nil,
                iobBreakdown: nil,
                meal: nil,
                determination: ["minPredBG": .number(88)],
                profileISF: 40,
                maxSafeBasal: 3,
                iobLimitReached: false,
                activeProfileId: weekday.storedID?.uuidString,
                activeProfileName: weekday.name
            )
        )
        let logged = try determination(from: weekday, at: now)
        #expect(dosingShape(before) == dosingShape(logged))
    }

    @Test func dosingDoesNotReadTheProfileName() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let alpha = TherapyProfileMigrationHarness.weekday.renamed("Alpha")
        let beta = TherapyProfileMigrationHarness.weekday.renamed("Beta")
        let alphaProfile = dosingProfile(from: alpha)
        let betaProfile = dosingProfile(from: beta)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let alphaJSON = try encoder.encode(alphaProfile)
        let betaJSON = try encoder.encode(betaProfile)
        #expect(alphaJSON == betaJSON)
        let text = try #require(String(data: alphaJSON, encoding: .utf8))
        #expect(!text.contains("Alpha"))
        #expect(!text.contains("Beta"))
        #expect(!text.contains("Weekday"))

        let alphaDose = try determination(from: alpha, at: now)
        let betaDose = try determination(from: beta, at: now)
        #expect(dosingShape(alphaDose) == dosingShape(betaDose))

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let directories = [
            root.appendingPathComponent("Trio/Sources/APS/OpenAPSSwift"),
            root.appendingPathComponent("Trio/Sources/APS/OpenAPS")
        ]
        let forbidden = [
            "activeProfileName",
            "TherapyProfileStored",
            "TrioTherapyProfile",
            "storedID",
            "HealthIngestActiveProfile"
        ]
        var hits: [String] = []
        for directory in directories {
            let files = try FileManager.default.subpathsOfDirectory(atPath: directory.path)
            for file in files where file.hasSuffix(".swift") {
                let source = try String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8)
                for word in forbidden where source.contains(word) {
                    hits.append("\(file) contains \(word)")
                }
            }
        }
        #expect(hits.isEmpty)
    }

    @Test func healthKitIngestDoesNotParseMetadataText() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let directory = root.appendingPathComponent("Trio/Sources/HealthIngest")
        let files = try FileManager.default.subpathsOfDirectory(atPath: directory.path)
        var trioKeyHits: [String] = []
        for file in files where file.hasSuffix(".swift") {
            let source = try String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8)
            if source.contains("Trio Insulin Type") {
                trioKeyHits.append(file)
            }
        }
        #expect(trioKeyHits.isEmpty)

        let reader = try String(
            contentsOf: directory.appendingPathComponent("HealthIngestHealthKit.swift"),
            encoding: .utf8
        )
        let forbidden = [
            "HKUnit(from:",
            "components(separatedBy:",
            "NSRegularExpression",
            ".split(",
            "com.dexcom",
            "Dexcom"
        ]
        var hits: [String] = []
        for word in forbidden where reader.contains(word) {
            hits.append(word)
        }
        #expect(hits.isEmpty)
        #expect(reader.contains("HKMetadataKeyInsulinDeliveryReason"))
        #expect(reader.contains("HKMetadataKeyWasUserEntered"))
        #expect(reader.contains(".bloodGlucose"))
        #expect(reader.contains(".insulinDelivery"))
        #expect(reader.contains(".dietaryCarbohydrates"))
        #expect(reader.contains("gramUnit(with: .milli)"))
        #expect(reader.contains("internationalUnit()"))
    }

    /// Notes are excluded: an armed reminder keeps the upstream prefix, and the rest of the row must match.
    private func dosingProfile(from therapy: TrioTherapyProfile) -> Profile {
        var profile = Profile()
        let basal = therapy.basal.first?.value ?? 1
        profile.currentBasal = basal
        profile.maxDailyBasal = basal
        profile.maxBasal = 3
        profile.basalprofile = therapy.basalProfileEntries
        profile.carbRatio = therapy.carbRatio.first?.value ?? 10
        profile.carbRatios = therapy.carbRatios
        profile.sens = therapy.sensitivity.first?.value ?? 40
        let low = therapy.target.first?.low ?? 100
        let high = therapy.target.first?.high ?? low
        profile.minBg = low
        profile.maxBg = max(high, low + 60)
        profile.targetBg = low
        profile.thresholdSetting = 70
        profile.maxIob = 6
        profile.enableSMBAlways = true
        profile.bolusIncrement = 0.1
        profile.enableSMBHighBg = true
        profile.enableSMBHighBgTarget = 140
        profile.dia = 6
        return profile
    }

    private func determination(from therapy: TrioTherapyProfile, at now: Date) throws -> Determination {
        var preferences = Preferences()
        preferences.curve = .rapidActing
        preferences.useCustomPeakTime = false
        let currentTemp = TempBasal(duration: 0, rate: 0, temp: .absolute, timestamp: now)
        let lastBolusTime = UInt64(now.addingTimeInterval(-600).timeIntervalSince1970 * 1000)
        let iobData = [IobResult(
            iob: 0.2,
            activity: 0,
            basaliob: 0.2,
            bolusiob: 0,
            netbasalinsulin: 0,
            bolusinsulin: 0,
            time: now,
            iobWithZeroTemp: IobResult.IobWithZeroTemp(
                iob: 0.2,
                activity: 0,
                basaliob: 0.2,
                bolusiob: 0,
                netbasalinsulin: 0,
                bolusinsulin: 0,
                time: now
            ),
            lastBolusTime: lastBolusTime,
            lastTemp: IobResult.LastTemp(
                rate: 0,
                timestamp: now,
                started_at: now,
                date: UInt64(now.timeIntervalSince1970 * 1000),
                duration: 30
            )
        )]
        let mealData = ComputedCarbs(
            carbs: 0,
            mealCOB: 0,
            currentDeviation: 0,
            maxDeviation: 0,
            minDeviation: 0,
            slopeFromMaxDeviation: 0,
            slopeFromMinDeviation: 0,
            allDeviations: [0, 0, 0, 0, 0],
            lastCarbTime: 0
        )
        let glucoseStatus = GlucoseStatus(
            delta: 5,
            glucose: 190,
            noise: 1,
            shortAvgDelta: 5,
            longAvgDelta: 5,
            date: now,
            lastCalIndex: nil,
            device: "test"
        )
        let variables = TrioCustomOrefVariables(
            average_total_data: 0,
            weightedAverage: 0,
            currentTDD: 0,
            past2hoursAverage: 0,
            date: now,
            overridePercentage: 100,
            useOverride: false,
            duration: 0,
            unlimited: false,
            overrideTarget: 0,
            smbIsOff: false,
            advancedSettings: false,
            isfAndCr: false,
            isf: false,
            cr: false,
            smbIsScheduledOff: false,
            start: 0,
            end: 0,
            smbMinutes: 30,
            uamMinutes: 30
        )
        let determination = try DeterminationGenerator.determineBasal(
            profile: dosingProfile(from: therapy),
            preferences: preferences,
            currentTemp: currentTemp,
            iobData: iobData,
            mealData: mealData,
            autosensData: Autosens(ratio: 1, newisf: nil),
            glucoseStatus: glucoseStatus,
            microBolusAllowed: true,
            trioCustomOrefVariables: variables,
            currentTime: now
        )
        return try #require(determination)
    }

    private struct DosingShape: Equatable {
        var rate: Decimal?
        var duration: Decimal?
        var units: Decimal?
        var insulinReq: Decimal?
        var iobLimitReached: Bool
        var currentTarget: Decimal?
        var threshold: Decimal?
        var isf: Decimal?
        var minPredBG: Decimal?
        var minGuardBG: Decimal?
        var predictions: Predictions?
        var reason: String
    }

    private func dosingShape(_ determination: Determination) -> DosingShape {
        DosingShape(
            rate: determination.rate,
            duration: determination.duration,
            units: determination.units,
            insulinReq: determination.insulinReq,
            iobLimitReached: determination.iobLimitReached,
            currentTarget: determination.current_target,
            threshold: determination.threshold,
            isf: determination.isf,
            minPredBG: determination.minPredBG,
            minGuardBG: determination.minGuardBG,
            predictions: determination.predictions,
            reason: determination.reason
        )
    }

    private func openDetermination() -> Determination {
        Determination(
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
    }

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

import CoreData
import Foundation
import HealthKit
import Testing

@testable import Trio

@Suite("Health ingest wire contract", .serialized, .healthIngestReminderIsolation) struct HealthIngestContractTests {
    @Test func queuedWatchEatingNowRequiresMatchingReminderAndPreservesTapTime() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ingest-watch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        HealthIngestTherapy.useTestDirectory(directory)
        defer { HealthIngestTherapy.useTestDirectory(nil) }

        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let oldID = HealthIngestMealReminder.begin(
            leadMinutes: 15, hasInsulin: false, carbEntryId: nil, bolusDecisionId: nil, at: start
        )
        let id = HealthIngestMealReminder.begin(
            leadMinutes: 15, hasInsulin: false, carbEntryId: nil, bolusDecisionId: nil, at: start.addingTimeInterval(60)
        )
        let tap = start.addingTimeInterval(16 * 60)
        HealthIngestMealReminder.noteWatchEatingNow(WatchMealReminderAction(reminderID: oldID, actionTime: tap).payload)
        HealthIngestMealReminder.noteWatchEatingNow(["mealReminderEatingNow": true])
        HealthIngestMealReminder.noteWatchEatingNow(["mealReminderEatingNow": true, "mealReminderID": id.uuidString])
        #expect(HealthIngestMealReminder.current()?.eatingNowAt == nil)

        let action = WatchMealReminderAction(reminderID: id, actionTime: tap)
        let data = try PropertyListSerialization.data(fromPropertyList: action.payload, format: .binary, options: 0)
        let queued = try #require(
            try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        #expect(WatchMealReminderAction(payload: queued) == action)
        HealthIngestMealReminder.noteWatchEatingNow(queued)
        HealthIngestMealReminder.noteWatchEatingNow(
            WatchMealReminderAction(reminderID: id, actionTime: tap.addingTimeInterval(30)).payload
        )
        #expect(HealthIngestMealReminder.current()?.id == id)
        #expect(HealthIngestMealReminder.current()?.eatingNowAt == tap)
    }

    @Test func phoneEatingNowActionStampsOnlyTheReminderOnTheNotification() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ingest-phone-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        HealthIngestTherapy.useTestDirectory(directory)
        defer { HealthIngestTherapy.useTestDirectory(nil) }

        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let oldID = HealthIngestMealReminder.begin(
            leadMinutes: 15, hasInsulin: false, carbEntryId: nil, bolusDecisionId: nil, at: start
        )
        let id = HealthIngestMealReminder.begin(
            leadMinutes: 15, hasInsulin: false, carbEntryId: nil, bolusDecisionId: nil, at: start.addingTimeInterval(60)
        )
        let tap = start.addingTimeInterval(16 * 60)
        #expect(BaseTrioAlertManager.mealEatingNowReminderID(in: ["mealReminderEatingNow": true]) == nil)
        #expect(BaseTrioAlertManager.mealEatingNowReminderID(in: [WatchMessageKeys.mealReminderID: "not-a-uuid"]) == nil)

        let oldInfo: [AnyHashable: Any] = [WatchMessageKeys.mealReminderID: oldID.uuidString]
        let parsedOld = try #require(BaseTrioAlertManager.mealEatingNowReminderID(in: oldInfo))
        HealthIngestMealReminder.noteEatingNow(at: tap, reminderID: parsedOld)
        #expect(HealthIngestMealReminder.current()?.eatingNowAt == nil)

        let info: [AnyHashable: Any] = [WatchMessageKeys.mealReminderID: id.uuidString]
        let parsed = try #require(BaseTrioAlertManager.mealEatingNowReminderID(in: info))
        HealthIngestMealReminder.noteEatingNow(at: tap, reminderID: parsed)
        #expect(HealthIngestMealReminder.current()?.id == id)
        #expect(HealthIngestMealReminder.current()?.eatingNowAt == tap)
    }

    @Test func mealReminderPinsEveryWireFieldAndEnum() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ingest-contract-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        HealthIngestTherapy.useTestDirectory(directory)
        defer { HealthIngestTherapy.useTestDirectory(nil) }

        let armedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let id = HealthIngestMealReminder.begin(
            leadMinutes: 15,
            hasInsulin: true,
            carbEntryId: "carb-1",
            bolusDecisionId: "decision-1",
            at: armedAt
        )
        let start = armedAt.addingTimeInterval(1)
        let fire = start.addingTimeInterval(15 * 60)
        HealthIngestMealReminder.noteRunning(
            timerStartAt: start,
            scheduledFireAt: fire,
            alarmPath: HealthIngestMealReminder.pathAlarmKit
        )
        HealthIngestMealReminder.noteFired(observed: true, at: fire)
        HealthIngestMealReminder.noteEatingNow(at: fire.addingTimeInterval(30), reminderID: id)

        let state = try #require(HealthIngestMealReminder.current())
        let payload = try jsonObject(HealthIngestMealReminder.record(state))
        let keys = Set(payload.keys)
        #expect(keys.isSuperset(of: [
            "leadMinutes", "status", "armedAt", "timerStartAt", "scheduledFireAt", "firedAt",
            "eatingNowAt", "firedObserved", "alarmPath", "hasInsulin", "carbEntryId", "bolusDecisionId"
        ]))
        #expect(payload["leadMinutes"] as? NSNumber == 15)
        #expect(payload["status"] as? String == "eatingNow")
        #expect((payload["firedObserved"] as? NSNumber)?.boolValue == true)
        #expect(payload["alarmPath"] as? String == "alarmKit")
        #expect((payload["hasInsulin"] as? NSNumber)?.boolValue == true)
        #expect(payload["carbEntryId"] as? String == "carb-1")
        #expect(payload["bolusDecisionId"] as? String == "decision-1")
        #expect(payload["firedAt"] != nil)
        #expect(payload["eatingNowAt"] != nil)
        #expect(payload["dismissedAt"] == nil)
        #expect(payload["cancelledAt"] == nil)
        #expect(payload["cancelReason"] == nil)
        #expect(HealthIngestMealReminder.record(state).type == "meal_reminder")

        #expect(HealthIngestMealReminder.statusArmed == "armed")
        #expect(HealthIngestMealReminder.statusRunning == "running")
        #expect(HealthIngestMealReminder.statusFired == "fired")
        #expect(HealthIngestMealReminder.statusDismissed == "dismissed")
        #expect(HealthIngestMealReminder.statusEatingNow == "eatingNow")
        #expect(HealthIngestMealReminder.statusCancelled == "cancelled")
        #expect(HealthIngestMealReminder.cancelBolusInterrupted == "bolusInterrupted")
        #expect(HealthIngestMealReminder.cancelBolusFailed == "bolusFailed")
        #expect(HealthIngestMealReminder.cancelUserStopped == "userStopped")
        #expect(HealthIngestMealReminder.cancelReplaced == "replaced")
        #expect(HealthIngestMealReminder.pathUserNotification == "userNotification")
        #expect(HealthIngestMealReminder.pathAlarmKit == "alarmKit")
        #expect(MealTimeReminderNotification.eatingNow == "Trio.mealTimeReminder.eatingNow")
        #expect(NotificationCategoryIdentifier.mealTimeReminder.rawValue == "Trio.mealTimeReminder")
    }

    @Test func mealReminderRecordsMatchTheContractFixtures() throws {
        let armedAt = Date(timeIntervalSince1970: 1_772_379_000)
        let noCarb = armedReminder(id: "11111111-1111-4111-8111-111111111111", carbEntryId: nil, at: armedAt)
        let withCarb = armedReminder(
            id: "33333333-3333-4333-8333-333333333333",
            carbEntryId: "22222222-2222-4222-8222-222222222222",
            at: armedAt
        )
        let noCarbRecord = HealthIngestMealReminder.record(noCarb)
        let withCarbRecord = HealthIngestMealReminder.record(withCarb)
        let noCarbFixture = try contractFixtureText("meal_reminder_no_carb.json")
        let withCarbFixture = try contractFixtureText("meal_reminder_with_carb.json")
        let noCarbCanonical = try canonicalJSON(noCarbFixture)
        let withCarbCanonical = try canonicalJSON(withCarbFixture)

        // The Trio Tests scheme pins TZ to Europe/Berlin, which is the zone record() stamps.
        #expect(TimeZone.current.identifier == "Europe/Berlin")
        #expect(canonical(noCarbRecord) == noCarbCanonical)
        #expect(canonical(withCarbRecord) == withCarbCanonical)
        #expect(!noCarbFixture.contains("carbEntryId"))
        #expect(!noCarbFixture.contains("null"))
        #expect(withCarbFixture.contains("\"carbEntryId\": \"22222222-2222-4222-8222-222222222222\""))
        #expect(!withCarbFixture.contains("null"))
        #expect(!withCarbFixture.contains("\"carbEntryId\": \"\""))

        var blank = noCarb
        blank.carbEntryId = ""
        #expect(canonical(HealthIngestMealReminder.record(blank)) == canonical(noCarbRecord))
    }

    @Test func requeueCurrentSendsTheStoredReminderWithoutInventingACarbLink() throws {
        let armedAt = Date(timeIntervalSince1970: 1_772_379_000)
        let missing = armedReminder(id: "11111111-1111-4111-8111-111111111111", carbEntryId: nil, at: armedAt)
        let expected = canonical(HealthIngestMealReminder.record(missing))

        try requeueCase { directory in
            try writeReminder(missing, to: directory)
            return expected
        }
        try requeueCase { directory in
            var empty = missing
            empty.carbEntryId = ""
            try writeReminder(empty, to: directory)
            return expected
        }
        try requeueCase { directory in
            try writeReminder(missing, to: directory, carbNull: true)
            return expected
        }

        let linked = armedReminder(
            id: "33333333-3333-4333-8333-333333333333",
            carbEntryId: "22222222-2222-4222-8222-222222222222",
            at: armedAt
        )
        try requeueCase { directory in
            try writeReminder(linked, to: directory)
            return canonical(HealthIngestMealReminder.record(linked))
        }

        let emptyDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ingest-requeue-empty-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyDirectory, withIntermediateDirectories: true)
        HealthIngestTherapy.useTestDirectory(emptyDirectory)
        defer {
            HealthIngestTherapy.useTestDirectory(nil)
            try? FileManager.default.removeItem(at: emptyDirectory)
        }
        HealthIngestMealReminder.resetForTests()
        HealthIngestMealReminder.requeueCurrent()
        #expect(HealthIngestTherapy.drain(preferences: .initial).isEmpty)
    }

    @Test func mappingUpgradeRequeuesTheStoredMealReminder() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ingest-upgrade-reminder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        HealthIngestTherapy.useTestDirectory(directory)
        defer {
            HealthIngestTherapy.useTestDirectory(nil)
            try? FileManager.default.removeItem(at: directory)
        }

        let armedAt = Date(timeIntervalSince1970: 1_772_379_000)
        let linked = armedReminder(
            id: "33333333-3333-4333-8333-333333333333",
            carbEntryId: "22222222-2222-4222-8222-222222222222",
            at: armedAt
        )
        try writeReminder(linked, to: directory)
        HealthIngestMealReminder.resetForTests()

        let disk = try HealthIngestDisk(directory: directory.appendingPathComponent("uploader", isDirectory: true))
        disk.saveMappingVersion(9)
        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        await uploader.applyMappingUpgradeIfNeeded()

        try expectReminders(
            canonical(HealthIngestMealReminder.record(linked)),
            from: HealthIngestTherapy.drain(preferences: .initial)
        )
        #expect(disk.loadMappingVersion() == HealthIngestWire.mappingVersion)
    }

    @Test func mealReminderDoesNotParseADisplaySentence() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ingest-contract-status-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let status = HealthIngestStatus(
            lastError: "Could not reach the server (code -1009).",
            failureKind: .read,
            failureCount: 2
        )
        #expect(status.stateTitle == HealthIngestStatus.readFailedTitle)
        #expect(!HealthIngestBackfillPhase.uploadsAreFailing(kind: status.failureKind))
        let unlabeled = HealthIngestStatus(lastError: "Could not reach the server.", failureCount: 2)
        #expect(unlabeled.stateTitle == "Up to date")
        #expect(unlabeled.failureKind == nil)
    }

    @Test func readErrorKindStringsAreStable() {
        #expect(HealthIngestReadErrorKind.timedOut.rawValue == "timedOut")
        #expect(HealthIngestReadErrorKind.databaseInaccessible.rawValue == "databaseInaccessible")
        #expect(HealthIngestReadErrorKind.other.rawValue == "other")
        #expect(HealthIngestReadErrorKind.classify(HealthIngestBackfillErrorCode.timedOut) == .timedOut)
        #expect(HealthIngestReadErrorKind.classify(HealthIngestProtectedData.databaseInaccessibleCode) == .databaseInaccessible)
        #expect(HealthIngestReadErrorKind.classify(42) == .other)
    }

    @Test func carbWireAlwaysSendsIsFPU() async throws {
        let stack = try await CoreDataStack.createForTests()
        let context = stack.newTaskContext()
        let meal = UUID()
        let equivalent = UUID()
        let group = UUID()
        let when = Date(timeIntervalSince1970: 1_700_000_000)
        let mapped: [HealthIngestRecord?] = await context.perform {
            let root = CarbEntryStored(context: context)
            root.id = meal
            root.date = when
            root.carbs = 30
            root.fat = 12
            root.protein = 8
            root.isFPU = false
            root.fpuID = group
            root.note = "Meal-time reminder: 15 min. lunch"
            let extra = CarbEntryStored(context: context)
            extra.id = equivalent
            extra.date = when.addingTimeInterval(3600)
            extra.carbs = 11
            extra.fat = 0
            extra.protein = 0
            extra.isFPU = true
            extra.fpuID = group
            extra.note = nil
            return [HealthIngestDiabetesAdapter.mapCarb(root), HealthIngestDiabetesAdapter.mapCarb(extra)]
        }
        let records = try mapped.map { try #require($0) }
        let rootPayload = try jsonObject(records[0])
        let extraPayload = try jsonObject(records[1])
        #expect((rootPayload["isFPU"] as? NSNumber)?.boolValue == false)
        #expect(rootPayload["fpuID"] as? String == group.uuidString)
        #expect(rootPayload["fatGrams"] != nil)
        #expect(rootPayload["proteinGrams"] != nil)
        #expect((extraPayload["isFPU"] as? NSNumber)?.boolValue == true)
        #expect(extraPayload["fpuID"] as? String == group.uuidString)
        #expect((extraPayload["fatGrams"] as? NSNumber)?.doubleValue == 0)
        #expect((extraPayload["proteinGrams"] as? NSNumber)?.doubleValue == 0)
    }

    @Test func loopWireNamesAndCaptureOnlyFields() {
        #expect(HealthIngestType.loopCycle == "loop_cycle")
        let names = [
            "minPredBG", "minGuardBG", "insulinReq", "smbUnits", "rate", "duration",
            "scheduledBasal", "effectiveProfileId", "profileISF", "appGitSha",
            "maxSafeBasal", "iobLimitReached"
        ]
        #expect(names.count == 12)
        let determination = Determination(
            id: UUID(),
            reason: "max_iob 1, unchanged",
            units: 0,
            insulinReq: 0.4,
            eventualBG: 120,
            sensitivityRatio: 1,
            rate: 1.1,
            duration: 30,
            iob: 2,
            cob: 10,
            predictions: nil,
            deliverAt: Date(timeIntervalSince1970: 1_700_000_000),
            carbsReq: nil,
            temp: .absolute,
            bg: 140,
            reservoir: nil,
            isf: 50,
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            tdd: nil,
            current_target: 100,
            minDelta: nil,
            expectedDelta: nil,
            minGuardBG: 90,
            minPredBG: 88,
            threshold: 70,
            carbRatio: 10,
            received: false
        )
        var flagged = determination
        flagged.iobLimitReached = true
        let data = try? JSONEncoder().encode(flagged)
        let object = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        #expect(object?["iobLimitReached"] == nil)
        #expect(object?["reason"] as? String == "max_iob 1, unchanged")
    }

    @Test func cgmKindsComeFromTheTypedEnums() {
        let algorithms: [String: String] = [
            "stopped": "other",
            "warmup": "warmup_start",
            "excessNoise": "temporary_issue",
            "firstOfTwoBGsNeeded": "other",
            "secondOfTwoBGsNeeded": "other",
            "ok": "other",
            "needsCalibration": "other",
            "calibrationError1": "other",
            "calibrationError2": "other",
            "calibrationLinearityFitFailure": "other",
            "sensorFailedDuetoCountsAberration": "sensor_failed",
            "sensorFailedDuetoResidualAberration": "sensor_failed",
            "outOfCalibrationDueToOutlier": "other",
            "outlierCalibrationRequest": "other",
            "sessionExpired": "sensor_expired",
            "sessionFailedDueToUnrecoverableError": "sensor_failed",
            "sessionFailedDueToTransmitterError": "sensor_failed",
            "temporarySensorIssue": "temporary_issue",
            "sensorFailedDueToProgressiveSensorDecline": "sensor_failed",
            "sensorFailedDueToHighCountsAberration": "sensor_failed",
            "sensorFailedDueToLowCountsAberration": "sensor_failed",
            "sensorFailedDueToRestart": "sensor_failed",
            "expired": "sensor_expired",
            "sensorFailed": "sensor_failed",
            "sessionEnded": "sensor_end",
            "transmitterFailed": "sensor_failed",
            "sivFailed": "sensor_failed",
            "sessionFailedOutOfRange": "sensor_failed"
        ]
        let seen = HealthIngestCGM.describedAlgorithmKinds()
        #expect(seen == algorithms)
        for (name, kind) in algorithms {
            #expect(HealthIngestCGM.issueKind(code: name, fatal: false) == kind)
        }

        let calibrations: [String: String] = [
            "stopped": "other",
            "warmup": "warmup_start",
            "needFirstInitialCalibration": "other",
            "needSecondInitialCalibration": "other",
            "ok": "other",
            "needCalibration7": "other",
            "calibrationError8": "other",
            "calibrationError9": "other",
            "calibrationError10": "other",
            "sensorFailure11": "sensor_failed",
            "sensorFailure12": "sensor_failed",
            "calibrationError13": "other",
            "needCalibration14": "other",
            "sessionFailure15": "sensor_failed",
            "sessionFailure16": "sensor_failed",
            "sessionFailure17": "sensor_failed",
            "questionMarks": "temporary_issue"
        ]
        #expect(HealthIngestCGM.describedCalibrationKinds() == calibrations)
        #expect(HealthIngestCGM.issueKind(code: "libre-noise", fatal: true) == "sensor_failed")
        #expect(HealthIngestCGM.issueKind(code: "libre-noise", fatal: false) == "other")
        #expect(HealthIngestCGM.kind(type: "calibration", errorCode: nil, fatal: false) == "calibration")
        #expect(HealthIngestCGM.kind(type: "sensorEnd", errorCode: nil, fatal: false) == "sensor_end")
    }

    @Test func productTypeWorkoutAndStoredEventEnums() throws {
        let payload = try #require(HealthIngestHealthMapping.quantityPayload(
            recordType: HealthIngestType.heartRate,
            value: 70
        ))
        let record = HealthIngestRecord(
            type: HealthIngestType.heartRate,
            id: "hr-product",
            start: Date(timeIntervalSince1970: 1_700_000_000),
            end: nil,
            tz: "Etc/UTC",
            payload: payload,
            sourceName: "Apple Watch",
            productType: "Watch6,1"
        )
        let wire = try recordJSON(record)
        #expect(wire["productType"] as? String == "Watch6,1")
        let body = try #require(wire["payload"] as? [String: Any])
        #expect(body["productType"] == nil)

        let workout = try #require(HealthIngestHealthMapping.workoutPayload(
            activity: "running",
            durationSeconds: 60,
            energyKcal: nil,
            distanceMeters: nil,
            avgHeartRate: nil,
            workoutActivityType: Int(HKWorkoutActivityType.running.rawValue)
        ))
        let workoutWire = try json(workout)
        #expect(workoutWire["workoutActivityType"] as? NSNumber == NSNumber(value: HKWorkoutActivityType.running.rawValue))
        #expect(workoutWire["activityType"] == nil)

        #expect(EventType.pumpSuspend.rawValue == "PumpSuspend")
        #expect(EventType.pumpResume.rawValue == "PumpResume")
        #expect(PumpEventStored.EventType.pumpSuspend.rawValue == "PumpSuspend")
        #expect(PumpEventStored.EventType.pumpResume.rawValue == "PumpResume")
        // The uploader sends the stored pump-event type. A site change is SiteChange.
        // Nightscout spells that event "Site Change"; that string is not the uploaded type.
        #expect(PumpEventStored.EventType.siteChange.rawValue == "SiteChange")
        #expect(HealthIngestDiabetesAdapter.bolusSource(linked: nil, isSMB: true) == "automatic")
        #expect(HealthIngestDiabetesAdapter.bolusSource(linked: "phone", isSMB: true) == "phone")
        #expect(HealthIngestDiabetesAdapter.bolusSource(linked: "watch", isSMB: false) == "watch")
        #expect(HealthIngestDiabetesAdapter.bolusSource(linked: "remote", isSMB: false) == "remote")
        #expect(HealthIngestDiabetesAdapter.bolusSource(linked: nil, isSMB: false) == nil)

        #expect(InsulinCurve.rapidActing.rawValue == "rapid-acting")
        #expect(InsulinCurve.ultraRapid.rawValue == "ultra-rapid")
        #expect(InsulinCurve.bilinear.rawValue == "bilinear")
        #expect(HealthIngestSleep.stage(hkValue: HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue) == "asleep")
        #expect(HealthIngestSleep.stage(hkValue: HKCategoryValueSleepAnalysis.asleepCore.rawValue) == "core")
        #expect(HealthIngestSleep.stage(hkValue: HKCategoryValueSleepAnalysis.asleepDeep.rawValue) == "deep")
        #expect(HealthIngestSleep.stage(hkValue: HKCategoryValueSleepAnalysis.asleepREM.rawValue) == "rem")
        #expect(HealthIngestSleep.stage(hkValue: HKCategoryValueSleepAnalysis.awake.rawValue) == "awake")
        #expect(HealthIngestSleep.stage(hkValue: HKCategoryValueSleepAnalysis.inBed.rawValue) == "inBed")

        let sleep = HealthIngestHealthMapping.sleepPayload(
            hkValue: HKCategoryValueSleepAnalysis.asleepCore.rawValue,
            sourceBundleIdentifier: "com.apple.health",
            productType: "Watch6,1"
        )
        let sleepWire = try json(sleep)
        #expect(sleepWire["stage"] as? String == "core")
        #expect(sleepWire["sourceBundleIdentifier"] as? String == "com.apple.health")
        #expect(sleepWire["productType"] as? String == "Watch6,1")
    }

    @Test func uploaderSendsSiteChangeWithoutASpace() async throws {
        let stack = try await CoreDataStack.createForTests()
        let context = stack.newTaskContext()
        let mapped = await context.perform {
            let event = PumpEventStored(context: context)
            event.id = "site-1"
            event.timestamp = Date(timeIntervalSince1970: 1_700_000_000)
            event.type = PumpEventStored.EventType.siteChange.rawValue
            return HealthIngestDiabetesAdapter.mapPump(event, includeInsulin: true, includeEvents: true)
        }
        let record = try #require(mapped)
        let payload = try jsonObject(record)
        #expect(payload["event"] as? String == "SiteChange")
        #expect(record.type == HealthIngestType.pumpEvent)
    }

    @Test func resendKeepsTheLoopFieldsTheFirstSendWrote() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("loop-resend-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        HealthIngestTherapy.useTestDirectory(directory)
        defer { HealthIngestTherapy.useTestDirectory(nil) }

        let start = Date().addingTimeInterval(-3600)
        let note = HealthIngestLoopCapture.Note(
            start: start,
            timeZone: HealthIngestTime.zoneIdentifier,
            autosensRaw: nil,
            effectiveProfileId: "profile-1",
            effectivePayload: nil,
            dynamicIsf: nil,
            iobBreakdown: nil,
            meal: nil,
            determination: [
                "minPredBG": .number(88),
                "minGuardBG": .number(90)
            ],
            profileISF: 40,
            maxSafeBasal: 3.5,
            iobLimitReached: false
        )
        let stack = try await CoreDataStack.createForTests()
        let context = stack.newTaskContext()
        let (first, resend) = await context.perform { () -> (HealthIngestRecord?, HealthIngestRecord?) in
            HealthIngestLoopCapture.isolatedForTests {
                HealthIngestTherapy.useTestDirectory(directory)
                HealthIngestLoopCapture.storeNoteForTests(note)
                let row = Self.loopRow(in: context, at: start, insulinSensitivity: 99)
                let first = HealthIngestDiabetesAdapter.loopRecord(from: row)
                HealthIngestLoopCapture.dropNotesForTests()
                let resend = HealthIngestDiabetesAdapter.loopRecord(from: row)
                return (first, resend)
            }
        }
        let firstRecord = try #require(first)
        let resendRecord = try #require(resend)
        let firstPayload = try json(firstRecord.payload)
        let resendPayload = try json(resendRecord.payload)
        #expect(Set(firstPayload.keys) == Set(resendPayload.keys))
        #expect(HealthIngestCanonicalJSON.string(firstRecord.payload) == HealthIngestCanonicalJSON.string(resendRecord.payload))
        for key in ["minPredBG", "minGuardBG", "effectiveProfileId", "profileISF"] {
            #expect(firstPayload[key] != nil)
            #expect(resendPayload[key] != nil)
        }
        #expect((resendPayload["profileISF"] as? NSNumber)?.doubleValue == 40)
        #expect((resendPayload["minPredBG"] as? NSNumber)?.doubleValue == 88)
        #expect((resendPayload["minGuardBG"] as? NSNumber)?.doubleValue == 90)
        #expect(resendPayload["effectiveProfileId"] as? String == "profile-1")
        #expect((resendPayload["iobLimitReached"] as? NSNumber)?.boolValue == false)
        #expect(resendPayload["activeProfileId"] == nil)
        #expect(resendPayload["activeProfileName"] == nil)
        #expect(!HealthIngestCanonicalJSON.string(resendRecord.payload).contains("\"activeProfileId\":null"))

        let stale = start.addingTimeInterval(-Double(HealthIngestLoopCapture.retentionDays + 2) * 24 * 3600)
        let omitted = await context.perform { () -> HealthIngestRecord? in
            HealthIngestLoopCapture.isolatedForTests {
                HealthIngestTherapy.useTestDirectory(directory)
                HealthIngestLoopCapture.storeNoteForTests(
                    HealthIngestLoopCapture.Note(
                        start: stale,
                        timeZone: HealthIngestTime.zoneIdentifier,
                        autosensRaw: nil,
                        effectiveProfileId: "old-profile",
                        effectivePayload: nil,
                        dynamicIsf: nil,
                        iobBreakdown: nil,
                        meal: nil,
                        determination: ["minPredBG": .number(70), "minGuardBG": .number(72)],
                        profileISF: 55,
                        maxSafeBasal: 2,
                        iobLimitReached: true
                    )
                )
                HealthIngestLoopCapture.dropNotesForTests()
                let row = Self.loopRow(in: context, at: stale, insulinSensitivity: 99)
                return HealthIngestDiabetesAdapter.loopRecord(from: row)
            }
        }
        let omittedRecord = try #require(omitted)
        let omittedPayload = try json(omittedRecord.payload)
        let wire = HealthIngestCanonicalJSON.string(omittedRecord.payload)
        for key in ["minPredBG", "minGuardBG", "effectiveProfileId", "profileISF", "maxSafeBasal", "iobLimitReached"] {
            #expect(omittedPayload[key] == nil)
            #expect(!wire.contains("\"\(key)\":null"))
        }
        #expect(omittedPayload["isf"] != nil)
    }

    @Test func loopBatchLoadsTheFieldFileOnce() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("loop-batch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        HealthIngestTherapy.useTestDirectory(directory)
        defer { HealthIngestTherapy.useTestDirectory(nil) }

        let base = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 7200)
        let seededCount = 8
        let notedCount = 4
        let stack = try await CoreDataStack.createForTests()
        let context = stack.newTaskContext()
        let total = seededCount + notedCount
        let records = await context.perform {
            HealthIngestLoopCapture.isolatedForTests { () -> [HealthIngestRecord] in
                HealthIngestTherapy.useTestDirectory(directory)
                HealthIngestLoopCapture.replaceKeptForTests((0 ..< seededCount).map { index in
                    HealthIngestLoopCapture.KeptFields(
                        start: base.addingTimeInterval(Double(index) * 300),
                        effectiveProfileId: "seed-\(index)",
                        profileISF: 40
                    )
                })
                HealthIngestLoopCapture.replaceNotesForTests((0 ..< notedCount).map { index in
                    HealthIngestLoopCapture.Note(
                        start: base.addingTimeInterval(Double(seededCount + index) * 300),
                        timeZone: HealthIngestTime.zoneIdentifier,
                        autosensRaw: nil,
                        effectiveProfileId: "note-\(index)",
                        effectivePayload: nil,
                        dynamicIsf: nil,
                        iobBreakdown: nil,
                        meal: nil,
                        determination: ["minPredBG": .number(80)],
                        profileISF: 41,
                        maxSafeBasal: nil,
                        iobLimitReached: false
                    )
                })
                let rows = (0 ..< total).map { index in
                    Self.loopRow(
                        in: context,
                        at: base.addingTimeInterval(Double(index) * 300),
                        insulinSensitivity: 99
                    )
                }
                HealthIngestLoopCapture.resetLoadCountsForTests()
                return HealthIngestDiabetesAdapter.loopRecords(from: rows)
            }
        }
        #expect(records.count == total)
        #expect(HealthIngestLoopCapture.fieldFileLoadsForTests == 1)
        #expect(HealthIngestLoopCapture.noteRingLoadsForTests == 1)
        #expect(HealthIngestLoopCapture.fieldFileWritesForTests == 1)
        let payloads = try records.map { try json($0.payload) }
        for index in 0 ..< seededCount {
            #expect(payloads.contains { $0["effectiveProfileId"] as? String == "seed-\(index)" })
        }
        for index in 0 ..< notedCount {
            #expect(payloads.contains { $0["effectiveProfileId"] as? String == "note-\(index)" })
        }
    }

    @Test func keptFieldFileDropsRowsPastTheCapAndTheRetentionWindow() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let recent = (0 ..< 5).map { index in
            HealthIngestLoopCapture.KeptFields(
                start: now.addingTimeInterval(Double(-index) * 3600),
                effectiveProfileId: "\(index)"
            )
        }
        let expired = HealthIngestLoopCapture.KeptFields(
            start: now.addingTimeInterval(-Double(HealthIngestLoopCapture.retentionDays + 5) * 24 * 3600),
            effectiveProfileId: "old"
        )
        let kept = HealthIngestLoopCapture.trimmed([expired] + recent, now: now, cap: 3)
        #expect(kept.count == 3)
        #expect(Set(kept.map(\.effectiveProfileId)) == ["0", "1", "2"])
    }

    private static func loopRow(in context: NSManagedObjectContext, at start: Date, insulinSensitivity: Double) -> OrefDetermination {
        let row = OrefDetermination(context: context)
        row.id = UUID()
        row.deliverAt = start
        row.timestamp = start
        row.enacted = false
        row.insulinReq = NSDecimalNumber(value: 0.4)
        row.rate = NSDecimalNumber(value: 1.1)
        row.duration = 30
        row.smbToDeliver = NSDecimalNumber(value: 0)
        row.scheduledBasal = NSDecimalNumber(value: 0.8)
        row.insulinSensitivity = NSDecimalNumber(value: insulinSensitivity)
        row.iob = NSDecimalNumber(value: 1)
        row.cob = 0
        row.reason = "unchanged"
        return row
    }

    @Test func profileIdentityKeysAreTypedAndOmittedWhenUnknown() async throws {
        let profileID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let otherID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        var weekday = TherapyProfileFixtures.profile(
            "Weekday",
            basal: [(0, 1), (21600, 1.2)],
            carbratio: [(0, 10)],
            sens: [(0, 40)],
            target: [(0, 100, 100)]
        )
        weekday.storedID = profileID
        var sport = TherapyProfileFixtures.profile("Sport", basal: [(0, 0.5)])
        sport.storedID = otherID
        let stored = StoredTherapyProfiles(
            activeProfileName: "Weekday",
            inactiveProfiles: [sport],
            activeProfileValues: weekday,
            activeProfileID: profileID
        )
        let snapshot = try json(HealthIngestDiabetesAdapter.profilePayload(stored, live: nil))
        #expect(snapshot["activeProfileId"] as? String == profileID.uuidString)
        #expect(snapshot["activeProfileName"] as? String == "Weekday")
        let listed = try #require(snapshot["profiles"] as? [[String: Any]])
        let ids = Set(listed.compactMap { $0["id"] as? String })
        #expect(ids == [profileID.uuidString, otherID.uuidString])
        #expect(listed.allSatisfy { $0["id"] is String && $0["name"] is String })

        let unnamed = StoredTherapyProfiles(
            activeProfileName: "Weekday",
            inactiveProfiles: [TherapyProfileFixtures.profile("Sport", basal: [(0, 0.5)])],
            activeProfileValues: TherapyProfileFixtures.profile("Weekday", basal: [(0, 1)])
        )
        let withoutIDs = try json(HealthIngestDiabetesAdapter.profilePayload(unnamed, live: nil))
        #expect(withoutIDs["activeProfileId"] == nil)
        let unnamedRows = try #require(withoutIDs["profiles"] as? [[String: Any]])
        #expect(unnamedRows.allSatisfy { $0["id"] == nil })
        #expect(!HealthIngestCanonicalJSON.string(HealthIngestDiabetesAdapter.profilePayload(unnamed, live: nil)).contains("\"id\""))

        var preferences = Preferences()
        preferences.maxIOB = 8
        let version = HealthIngestSettingsVersion.object(
            HealthIngestSettingsVersion.Input(
                preferences: preferences,
                profile: weekday,
                activeProfileName: "Weekday",
                activeProfileID: profileID,
                diaHours: 6,
                maxBolus: 10,
                maxBasal: 3
            )
        )
        let versionJSON = try json(version)
        #expect(versionJSON["activeProfileId"] as? String == profileID.uuidString)
        #expect(versionJSON["activeProfileName"] as? String == "Weekday")
        let versionWithoutID = HealthIngestSettingsVersion.object(
            HealthIngestSettingsVersion.Input(
                preferences: preferences,
                profile: weekday,
                activeProfileName: "Weekday",
                diaHours: 6,
                maxBolus: 10,
                maxBasal: 3
            )
        )
        #expect(try json(versionWithoutID)["activeProfileId"] == nil)
        #expect(try json(versionWithoutID)["activeProfileName"] as? String == "Weekday")

        let when = Date(timeIntervalSince1970: 1_700_000_000)
        let switched = HealthIngestDiabetesAdapter.profileSwitchRecord(
            name: "Weekday",
            date: when,
            trigger: TherapyProfileSwitch.Trigger.local.rawValue,
            profileID: profileID
        )
        let switchPayload = try jsonObject(switched)
        #expect(switched.type == HealthIngestType.profileSwitch)
        #expect(switchPayload["id"] as? String == profileID.uuidString)
        #expect(switchPayload["name"] as? String == "Weekday")
        #expect(switchPayload["trigger"] as? String == "local")
        #expect(switched.id == "profile-switch:\(HealthIngestTime.string(from: when)):Weekday")
        let oldSwitch = HealthIngestDiabetesAdapter.profileSwitchRecord(
            name: "Weekday",
            date: when,
            trigger: "local",
            profileID: nil
        )
        let oldPayload = try jsonObject(oldSwitch)
        #expect(oldPayload["id"] == nil)
        #expect(oldPayload["name"] as? String == "Weekday")
        #expect(oldSwitch.id == switched.id)
        #expect(!HealthIngestCanonicalJSON.string(oldSwitch.payload).contains("\"id\""))

        var oref = Profile()
        oref.dia = 6
        oref.basalprofile = [BasalProfileEntry(start: "00:00:00", minutes: 0, rate: 1)]
        let plain = HealthIngestLoopCapture.effectiveUpload(oref, identity: nil)
        let identified = HealthIngestLoopCapture.effectiveUpload(
            oref,
            identity: HealthIngestActiveProfile.Identity(id: profileID, name: "Weekday")
        )
        #expect(plain.id == identified.id)
        #expect(plain.id.hasPrefix("effective:"))
        #expect(plain.id == HealthIngestCanonicalJSON.contentID(prefix: HealthIngestWire.effectiveIDPrefix, payload: plain.payload))
        let identifiedPayload = try json(identified.payload)
        #expect(identifiedPayload["id"] as? String == profileID.uuidString)
        #expect(identifiedPayload["name"] as? String == "Weekday")
        #expect((identifiedPayload["diaHours"] as? NSNumber)?.doubleValue == 6)
        #expect(try json(plain.payload)["id"] == nil)
        #expect(try json(plain.payload)["name"] == nil)
        #expect(try json(plain.payload)["diaHours"] != nil)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("profile-id-contract-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { HealthIngestTherapy.useTestDirectory(nil) }
        let start = Date().addingTimeInterval(-600)
        let stack = try await CoreDataStack.createForTests()
        let context = stack.newTaskContext()
        let record = await context.perform { () -> HealthIngestRecord? in
            HealthIngestLoopCapture.isolatedForTests {
                HealthIngestTherapy.useTestDirectory(directory)
                HealthIngestLoopCapture.storeNoteForTests(
                    HealthIngestLoopCapture.Note(
                        start: start,
                        timeZone: HealthIngestTime.zoneIdentifier,
                        autosensRaw: nil,
                        effectiveProfileId: "effective:abc",
                        effectivePayload: nil,
                        dynamicIsf: nil,
                        iobBreakdown: nil,
                        meal: nil,
                        determination: nil,
                        profileISF: nil,
                        maxSafeBasal: nil,
                        iobLimitReached: nil,
                        activeProfileId: profileID.uuidString,
                        activeProfileName: "Weekday"
                    )
                )
                HealthIngestLoopCapture.dropNotesForTests()
                let row = Self.loopRow(in: context, at: start, insulinSensitivity: 40)
                row.reason = "Weekday is active"
                return HealthIngestDiabetesAdapter.loopRecord(from: row)
            }
        }
        let loopPayload = try json(try #require(record).payload)
        #expect(loopPayload["activeProfileId"] as? String == profileID.uuidString)
        #expect(loopPayload["activeProfileName"] as? String == "Weekday")
        #expect(UUID(uuidString: loopPayload["activeProfileId"] as? String ?? "") == profileID)

        let unnamedLoop = await context.perform { () -> HealthIngestRecord? in
            HealthIngestLoopCapture.isolatedForTests {
                HealthIngestTherapy.useTestDirectory(directory)
                HealthIngestLoopCapture.replaceKeptForTests([])
                HealthIngestLoopCapture.dropNotesForTests()
                let row = Self.loopRow(in: context, at: start.addingTimeInterval(300), insulinSensitivity: 40)
                row.reason = "profile Weekday, unchanged"
                return HealthIngestDiabetesAdapter.loopRecord(from: row)
            }
        }
        let unnamedPayload = try json(try #require(unnamedLoop).payload)
        #expect(unnamedPayload["activeProfileId"] == nil)
        #expect(unnamedPayload["activeProfileName"] == nil)
        #expect(unnamedPayload["reason"] as? String == "profile Weekday, unchanged")

        let found = await context.perform { () -> HealthIngestActiveProfile.Identity? in
            let active = TherapyProfileStored.insert(weekday, into: context)
            active.isActive = true
            let inactive = TherapyProfileStored.insert(sport.renamed("Weekday"), into: context)
            inactive.isActive = false
            return HealthIngestActiveProfile.identity(in: context)
        }
        #expect(found?.id == profileID)
        #expect(found?.name == "Weekday")
        #expect(found?.id != otherID)
    }

    @Test func settingsActivationUsesTheServerWireNames() throws {
        #expect(HealthIngestType.settingsActivation == "settings_activation")
        #expect(HealthIngestWire.settingsActivationSnapshotField == "settingsSnapshotId")
        let field = HealthIngestWire.settingsActivationSnapshotField
        let payload = HealthIngestJSON.object([
            "values": .object(["pumpSettings": .object(["maxBolus": .number(10)])])
        ])
        let snapshotID = HealthIngestCanonicalJSON.contentID(prefix: HealthIngestWire.settingsIDPrefix, payload: payload)
        #expect(snapshotID.range(of: #"^settings:[0-9a-f]{32}$"#, options: .regularExpression) != nil)
        let snapshot = HealthIngestRecord(
            type: HealthIngestType.settingsSnapshot,
            id: snapshotID,
            start: Date(timeIntervalSince1970: 1_700_000_000),
            end: nil,
            tz: "America/Los_Angeles",
            payload: payload
        )
        let originalStart = snapshot.start
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ingest-activation-wire-\(UUID().uuidString)", isDirectory: true)
        let disk = try HealthIngestDisk(directory: directory)
        let store = HealthIngestSettingsActivationStore(disk: disk) {
            "fd310370-27ea-4d7e-b085-9c60f3715c37"
        }
        let activation = try #require(store.activations(alongside: [snapshot], now: Date(timeIntervalSince1970: 1_700_003_600)).first)
        #expect(snapshot.id == snapshotID)
        #expect(snapshot.start == originalStart)
        #expect(snapshot.type == HealthIngestType.settingsSnapshot)
        let wire = try recordJSON(activation)
        #expect(wire["type"] as? String == HealthIngestType.settingsActivation)
        #expect(wire["id"] as? String == "fd310370-27ea-4d7e-b085-9c60f3715c37")
        #expect(wire["end"] == nil)
        #expect(wire["tz"] as? String == "America/Los_Angeles")
        let body = try #require(wire["payload"] as? [String: Any])
        #expect(Set(body.keys) == [field])
        #expect(body[field] as? String == snapshotID)
    }

    @Test func appleHealthPayloadsUseContractKeys() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let glucoseType = try #require(HKQuantityType.quantityType(forIdentifier: .bloodGlucose))
        let insulinType = try #require(HKQuantityType.quantityType(forIdentifier: .insulinDelivery))
        let carbType = try #require(HKQuantityType.quantityType(forIdentifier: .dietaryCarbohydrates))
        let mgdl = HealthIngestHealthMapping.milligramsPerDeciliter
        let mmol = HKUnit.moleUnit(with: .milli, molarMass: HKUnitMolarMassBloodGlucose).unitDivided(by: .liter())

        let glucose = HKQuantitySample(
            type: glucoseType,
            quantity: HKQuantity(unit: mgdl, doubleValue: 101),
            start: start,
            end: start
        )
        let mmolQuantity = HKQuantity(unit: mmol, doubleValue: 5)
        let converted = HKQuantitySample(
            type: glucoseType,
            quantity: mmolQuantity,
            start: start.addingTimeInterval(300),
            end: start.addingTimeInterval(300)
        )
        let glucoseRecord = try #require(
            HealthIngestHealthKitReader.record(forQuantity: glucose, recordType: HealthIngestType.hkGlucose)
        )
        let convertedRecord = try #require(
            HealthIngestHealthKitReader.record(forQuantity: converted, recordType: HealthIngestType.hkGlucose)
        )
        #expect(glucoseRecord.type == "hk_glucose")
        #expect(glucoseRecord.id == glucose.uuid.uuidString)
        #expect(glucoseRecord.start == glucose.startDate)
        #expect(glucoseRecord.end == glucose.endDate)
        #expect(glucoseRecord.sourceName == glucose.sourceRevision.source.name)
        #expect(glucoseRecord.sourceBundleIdentifier == glucose.sourceRevision.source.bundleIdentifier)
        #expect(convertedRecord.id == converted.uuid.uuidString)
        #expect(convertedRecord.sourceBundleIdentifier == converted.sourceRevision.source.bundleIdentifier)
        let glucosePayload = try json(glucoseRecord.payload)
        let convertedPayload = try json(convertedRecord.payload)
        #expect(Set(glucosePayload.keys) == ["mgdl", "source"])
        #expect((glucosePayload["mgdl"] as? NSNumber)?.doubleValue == 101)
        #expect(glucosePayload["source"] as? String == "healthkit")
        let expectedMgdl = mmolQuantity.doubleValue(for: mgdl)
        #expect(abs(((convertedPayload["mgdl"] as? NSNumber)?.doubleValue ?? -1) - expectedMgdl) < 0.000_001)
        #expect(HealthIngestHealthMapping.glucosePayload(mgdl: .nan) == nil)
        #expect(HealthIngestHealthMapping.glucosePayload(mgdl: .infinity) == nil)
        #expect(HealthIngestHealthMapping.glucosePayload(mgdl: 0) != nil)

        let bolus = HKQuantitySample(
            type: insulinType,
            quantity: HKQuantity(unit: .internationalUnit(), doubleValue: 1.25),
            start: start,
            end: start.addingTimeInterval(30),
            metadata: [
                HKMetadataKeyInsulinDeliveryReason: NSNumber(value: HKInsulinDeliveryReason.bolus.rawValue),
                HKMetadataKeyWasUserEntered: NSNumber(value: false)
            ]
        )
        let basal = HKQuantitySample(
            type: insulinType,
            quantity: HKQuantity(unit: .internationalUnit(), doubleValue: 0.8),
            start: start.addingTimeInterval(60),
            end: start.addingTimeInterval(3600),
            metadata: [
                HKMetadataKeyInsulinDeliveryReason: NSNumber(value: HKInsulinDeliveryReason.basal.rawValue),
                HKMetadataKeyWasUserEntered: NSNumber(value: true)
            ]
        )
        // HealthKit throws if an insulin sample is created without
        // HKMetadataKeyInsulinDeliveryReason. A stored sample can still omit
        // HKMetadataKeyWasUserEntered, and a query result with no reason is
        // mapped by the function below.
        let reasonOnly = HKQuantitySample(
            type: insulinType,
            quantity: HKQuantity(unit: .internationalUnit(), doubleValue: 2),
            start: start.addingTimeInterval(120),
            end: start.addingTimeInterval(150),
            metadata: [
                HKMetadataKeyInsulinDeliveryReason: NSNumber(value: HKInsulinDeliveryReason.bolus.rawValue)
            ]
        )
        let withTrioText = HKQuantitySample(
            type: insulinType,
            quantity: HKQuantity(unit: .internationalUnit(), doubleValue: 0.5),
            start: start.addingTimeInterval(180),
            end: start.addingTimeInterval(200),
            metadata: [
                HKMetadataKeyInsulinDeliveryReason: NSNumber(value: HKInsulinDeliveryReason.bolus.rawValue),
                "Trio Insulin Type": "bolus"
            ]
        )
        let bolusRecord = try #require(
            HealthIngestHealthKitReader.record(forQuantity: bolus, recordType: HealthIngestType.hkInsulin)
        )
        let basalRecord = try #require(
            HealthIngestHealthKitReader.record(forQuantity: basal, recordType: HealthIngestType.hkInsulin)
        )
        let reasonOnlyRecord = try #require(
            HealthIngestHealthKitReader.record(forQuantity: reasonOnly, recordType: HealthIngestType.hkInsulin)
        )
        let trioTextRecord = try #require(
            HealthIngestHealthKitReader.record(forQuantity: withTrioText, recordType: HealthIngestType.hkInsulin)
        )
        #expect(bolusRecord.id == bolus.uuid.uuidString)
        #expect(bolusRecord.start == bolus.startDate)
        #expect(bolusRecord.end == bolus.endDate)
        #expect(basalRecord.end == basal.endDate)
        let bolusPayload = try json(bolusRecord.payload)
        let basalPayload = try json(basalRecord.payload)
        let reasonOnlyPayload = try json(reasonOnlyRecord.payload)
        let trioTextPayload = try json(trioTextRecord.payload)
        let absentPayload = try json(
            try #require(HealthIngestHealthMapping.insulinPayload(units: 2, deliveryReason: nil, wasUserEntered: nil))
        )
        #expect(Set(bolusPayload.keys) == ["deliveryReason", "source", "units", "wasUserEntered"])
        #expect((bolusPayload["units"] as? NSNumber)?.doubleValue == 1.25)
        #expect(bolusPayload["deliveryReason"] as? String == "bolus")
        #expect((bolusPayload["wasUserEntered"] as? NSNumber)?.boolValue == false)
        #expect(bolusPayload["source"] as? String == "healthkit")
        #expect(basalPayload["deliveryReason"] as? String == "basal")
        #expect((basalPayload["wasUserEntered"] as? NSNumber)?.boolValue == true)
        #expect(reasonOnlyPayload["deliveryReason"] as? String == "bolus")
        #expect(reasonOnlyPayload["wasUserEntered"] is NSNull)
        #expect((reasonOnlyPayload["units"] as? NSNumber)?.doubleValue == 2)
        #expect(absentPayload["deliveryReason"] is NSNull)
        #expect(absentPayload["wasUserEntered"] is NSNull)
        #expect((absentPayload["units"] as? NSNumber)?.doubleValue == 2)
        #expect(trioTextPayload["deliveryReason"] as? String == "bolus")
        #expect(trioTextPayload["wasUserEntered"] is NSNull)
        #expect(!HealthIngestCanonicalJSON.string(trioTextRecord.payload).contains("Trio"))
        #expect(HealthIngestHealthMapping.insulinDeliveryReason(metadata: nil) == nil)
        #expect(HealthIngestHealthMapping.insulinDeliveryReason(metadata: [:]) == nil)
        #expect(HealthIngestHealthMapping.wasUserEntered(metadata: nil) == nil)
        #expect(HealthIngestHealthMapping.insulinDeliveryReason(
            metadata: [HKMetadataKeyInsulinDeliveryReason: NSNumber(value: 99)]
        ) == nil)
        #expect(HealthIngestHealthMapping.insulinDeliveryReason(metadata: ["Trio Insulin Type": "bolus"]) == nil)
        #expect(HealthIngestHealthMapping.insulinDeliveryReason(
            metadata: [HKMetadataKeyInsulinDeliveryReason: "bolus"]
        ) == nil)
        #expect(HealthIngestHealthMapping.insulinDeliveryReason(
            metadata: [HKMetadataKeyInsulinDeliveryReason: NSNumber(value: true)]
        ) == nil)
        #expect(HealthIngestHealthMapping.insulinDeliveryReason(
            metadata: [HKMetadataKeyInsulinDeliveryReason: NSNumber(value: HKInsulinDeliveryReason.basal.rawValue)]
        ) == .basal)
        #expect(HealthIngestHealthMapping.wasUserEntered(metadata: [HKMetadataKeyWasUserEntered: "false"]) == nil)
        #expect(HealthIngestHealthMapping.insulinPayload(units: .nan, deliveryReason: nil, wasUserEntered: nil) == nil)

        let carbs = HKQuantitySample(
            type: carbType,
            quantity: HKQuantity(unit: .gram(), doubleValue: 30),
            start: start,
            end: start.addingTimeInterval(1),
            metadata: [HKMetadataKeyWasUserEntered: NSNumber(value: true)]
        )
        let plainCarbs = HKQuantitySample(
            type: carbType,
            quantity: HKQuantity(unit: .gram(), doubleValue: 12),
            start: start.addingTimeInterval(60),
            end: start.addingTimeInterval(60)
        )
        let carbRecord = try #require(
            HealthIngestHealthKitReader.record(forQuantity: carbs, recordType: HealthIngestType.hkCarbs)
        )
        let plainCarbRecord = try #require(
            HealthIngestHealthKitReader.record(forQuantity: plainCarbs, recordType: HealthIngestType.hkCarbs)
        )
        #expect(carbRecord.type == "hk_carbs")
        #expect(carbRecord.id == carbs.uuid.uuidString)
        #expect(carbRecord.start == carbs.startDate)
        #expect(carbRecord.end == carbs.endDate)
        #expect(plainCarbRecord.end == plainCarbs.endDate)
        let carbPayload = try json(carbRecord.payload)
        let plainCarbPayload = try json(plainCarbRecord.payload)
        #expect(Set(carbPayload.keys) == ["grams", "source", "wasUserEntered"])
        #expect((carbPayload["grams"] as? NSNumber)?.doubleValue == 30)
        #expect((carbPayload["wasUserEntered"] as? NSNumber)?.boolValue == true)
        #expect(carbPayload["source"] as? String == "healthkit")
        #expect((plainCarbPayload["grams"] as? NSNumber)?.doubleValue == 12)
        #expect(plainCarbPayload["wasUserEntered"] is NSNull)
        #expect(HealthIngestHealthMapping.carbPayload(grams: .infinity, wasUserEntered: false) == nil)
        #expect(HealthIngestType.hkGlucose != HealthIngestType.glucose)
        #expect(HealthIngestType.hkInsulin != HealthIngestType.bolus)
        #expect(HealthIngestType.hkInsulin != HealthIngestType.tempBasal)
        #expect(HealthIngestType.hkInsulin != HealthIngestType.smb)
        #expect(HealthIngestType.hkCarbs != HealthIngestType.carbs)
        #expect(HealthIngestType.healthKitTypes.contains(HealthIngestType.hkGlucose))
        #expect(HealthIngestType.healthKitTypes.contains(HealthIngestType.hkInsulin))
        #expect(HealthIngestType.healthKitTypes.contains(HealthIngestType.hkCarbs))
        #expect(!HealthIngestType.isPriorityLane(HealthIngestType.hkGlucose))
        #expect(HealthIngestType.isPriorityLane(HealthIngestType.glucose))
    }

    private func armedReminder(id: String, carbEntryId: String?, at: Date) -> HealthIngestMealReminder.State {
        HealthIngestMealReminder.State(
            id: UUID(uuidString: id)!,
            leadMinutes: 15,
            status: HealthIngestMealReminder.statusArmed,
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
            hasInsulin: false,
            carbEntryId: carbEntryId,
            bolusDecisionId: nil
        )
    }

    private func contractFixtureText(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("HealthIngest/ContractFixtures/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func canonical(_ record: HealthIngestRecord) -> String {
        HealthIngestCanonicalJSON.string(record.asJSON())
    }

    private func canonicalJSON(_ text: String) throws -> String {
        let object = try JSONSerialization.jsonObject(with: Data(text.utf8))
        return HealthIngestCanonicalJSON.string(HealthIngestJSON(jsonObject: object))
    }

    private func writeReminder(
        _ state: HealthIngestMealReminder.State,
        to directory: URL,
        carbNull: Bool = false
    ) throws {
        var data = try HealthIngestWire.makeEncoder().encode(state)
        if carbNull {
            let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            var copy = object
            copy["carbEntryId"] = NSNull()
            data = try JSONSerialization.data(withJSONObject: copy)
        }
        try data.write(to: directory.appendingPathComponent("meal-reminder.json"), options: .atomic)
    }

    private func expectReminders(_ expected: String, from records: [HealthIngestRecord]) throws {
        let reminders = records.filter { $0.type == HealthIngestType.mealReminder }
        #expect(!reminders.isEmpty)
        for reminder in reminders {
            #expect(canonical(reminder) == expected)
        }
    }

    /// Writes one stored reminder, drops the in-memory copy, and checks the requeued row.
    private func requeueCase(_ prepare: (URL) throws -> String) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ingest-requeue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        HealthIngestTherapy.useTestDirectory(directory)
        defer {
            HealthIngestTherapy.useTestDirectory(nil)
            try? FileManager.default.removeItem(at: directory)
        }
        let expected = try prepare(directory)
        HealthIngestMealReminder.resetForTests()
        HealthIngestMealReminder.requeueCurrent()
        try expectReminders(expected, from: HealthIngestTherapy.drain(preferences: .initial))
    }

    private func jsonObject(_ record: HealthIngestRecord) throws -> [String: Any] {
        let wire = try recordJSON(record)
        return try #require(wire["payload"] as? [String: Any])
    }

    private func recordJSON(_ record: HealthIngestRecord) throws -> [String: Any] {
        let data = try JSONEncoder().encode(record)
        let object = try JSONSerialization.jsonObject(with: data)
        return try #require(object as? [String: Any])
    }

    private func json(_ value: HealthIngestJSON) throws -> [String: Any] {
        let data = Data(HealthIngestCanonicalJSON.string(value).utf8)
        let object = try JSONSerialization.jsonObject(with: data)
        return try #require(object as? [String: Any])
    }
}

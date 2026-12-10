import Foundation
import HealthKit
import LocalAuthentication
import Network
import Testing

@testable import Trio

@Suite("Health Ingest", .serialized, .healthIngestReminderIsolation) struct HealthIngestTests {
    @Test func serviceIsOffUntilEnabled() {
        let preferences = HealthIngestPreferences.initial
        #expect(!preferences.enabled)
        #expect(preferences.baseURL.isEmpty)
        #expect(preferences.deviceID == "trio-iphone")
        #expect(preferences.normalizedDeviceID == "trio-iphone")
        #expect(preferences.isOn(.glucose))
        #expect(preferences.isOn(.heart))
    }

    @Test func categoriesCoverEveryRecordType() {
        let covered = Set(HealthIngestCategory.allCases.flatMap(\.recordTypes))
        #expect(covered == HealthIngestType.all)
    }

    @Test func glucoseFloorIs39() {
        #expect(HealthIngestGlucose.lowFloorMgdl == 39)
        #expect(HealthIngestGlucose.isLow(mgdl: 39))
        #expect(HealthIngestGlucose.isLow(mgdl: 20))
        #expect(!HealthIngestGlucose.isLow(mgdl: 40))
        #expect(!HealthIngestGlucose.isLow(mgdl: 0))
    }

    @Test func stableIdsAreReusedAndDoNotCarryARevision() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let stamp = HealthIngestTime.string(from: start)
        let glucose = HealthIngestIdentity.glucose(source: "dexcom", start: start)
        #expect(glucose == "cgm:dexcom:\(stamp)")
        #expect(HealthIngestIdentity.glucose(source: "dexcom", start: start) == glucose)
        #expect(HealthIngestIdentity.loop(start: start) == "loop:\(stamp)")
        #expect(!glucose.contains("#"))
        #expect(stamp.hasSuffix("Z"))
        #expect(HealthIngestTime.date(from: "2026-01-01T05:30:00+05:30") != nil)
        #expect(HealthIngestTime.date(from: "2026-01-01T00:00:00Z") != nil)
    }

    @Test func sleepStagesUseTheServerNames() {
        #expect(HealthIngestSleep.stage(hkValue: HKCategoryValueSleepAnalysis.awake.rawValue) == "awake")
        #expect(HealthIngestSleep.stage(hkValue: HKCategoryValueSleepAnalysis.asleepCore.rawValue) == "core")
        #expect(HealthIngestSleep.stage(hkValue: HKCategoryValueSleepAnalysis.asleepDeep.rawValue) == "deep")
        #expect(HealthIngestSleep.stage(hkValue: HKCategoryValueSleepAnalysis.asleepREM.rawValue) == "rem")
        #expect(HealthIngestSleep.stage(hkValue: HKCategoryValueSleepAnalysis.inBed.rawValue) == "inBed")
        #expect(HealthIngestSleep.stage(hkValue: HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue) == "asleep")
    }

    @Test func originRequiresHTTPSAndRejectsUserinfo() throws {
        let origin = HealthIngestOrigin.parse("https://example.ts.net/")
        #expect(origin?.scheme == "https")
        #expect(origin?.host == "example.ts.net")
        #expect(origin?.path == "" || origin?.path == "/")
        #expect(HealthIngestOrigin.parse("http://example.ts.net") == nil)
        #expect(HealthIngestOrigin.parse("https://user:unit-test-token@example.ts.net") == nil)
        #expect(HealthIngestOrigin.parse("") == nil)
        #expect(HealthIngestOrigin.parse("https://example.ts.net/ingest")?.path == "/ingest")
        let withPort = HealthIngestOrigin.parse("https://example.ts.net:8443")
        #expect(withPort?.port == 8443)
        #expect(withPort?.host == "example.ts.net")
        let status = HealthIngestWire.endpoint(try #require(withPort), path: HealthIngestWire.statusPath)
        #expect(status?.port == 8443)
        #expect(status?.path == "/v1/status")
    }

    @Test func backoffDoublesAndCapsAtFifteenMinutes() {
        #expect(HealthIngestBackoff.delay(afterFailures: 0) == 0)
        #expect(HealthIngestBackoff.delay(afterFailures: 1) == 30)
        #expect(HealthIngestBackoff.delay(afterFailures: 2) == 60)
        #expect(HealthIngestBackoff.delay(afterFailures: 3) == 120)
        #expect(HealthIngestBackoff.delay(afterFailures: 6) == 15 * 60)
        #expect(HealthIngestBackoff.delay(afterFailures: 12) == 15 * 60)
    }

    @Test func envelopeUsesSchemaVersionAndUTCTimestamps() throws {
        let record = makeRecord(id: "glucose-1", type: HealthIngestType.glucose)
        let envelope = HealthIngestEnvelope(
            schemaVersion: HealthIngestWire.schemaVersion,
            device: HealthIngestDevice(id: "device-1", app: HealthIngestWire.appName, appVersion: "1.0 (1)"),
            records: [record]
        )
        let data = try HealthIngestWire.encodeEnvelope(envelope)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["schemaVersion"] as? Int == 1)
        let device = try #require(json["device"] as? [String: Any])
        #expect(device["app"] as? String == "trio")
        #expect(HealthIngestWire.maxBatchRecords == 500)
        #expect(HealthIngestWire.maxBatchBytes == 1024 * 1024)
        #expect(HealthIngestWire.maxPayloadBytes == 128 * 1024)
        #expect(device["id"] as? String == "device-1")
        let records = try #require(json["records"] as? [[String: Any]])
        let start = try #require(records.first?["start"] as? String)
        #expect(start.hasSuffix("Z"))
        #expect(records.first?["tz"] as? String != nil)
        #expect(records.first?["end"] == nil)
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(!text.contains("Bearer"))
        #expect(!text.contains("unit-test-token"))
    }

    @Test func responseIsResultsWithTypeAndId() throws {
        let body = Data(
            #"{"results":[{"type":"glucose","id":"a","status":"duplicate"},{"type":"bolus","id":"b","status":"rejected","reason":"no"}]}"#
                .utf8
        )
        let parsed = try HealthIngestWire.parseAcks(body)
        #expect(parsed.map(\.status) == [.duplicate, .rejected])
        #expect(parsed[0].type == "glucose")
        #expect(parsed[1].reason == "no")
        #expect(throws: HealthIngestWireError.unrecognizedResponse) {
            try HealthIngestWire.parseAcks(Data(#"{"records":[{"type":"glucose","id":"a","status":"accepted"}]}"#.utf8))
        }
        #expect(throws: HealthIngestWireError.unrecognizedResponse) {
            try HealthIngestWire.parseAcks(Data())
        }
    }

    @Test func gzipRoundTripsAndIsSkippedForSmallBodies() throws {
        let input = Data(repeating: 0x61, count: 2048)
        let compressed = try #require(HealthIngestGzip.compress(input))
        #expect(compressed.starts(with: Data([0x1F, 0x8B])))
        #expect(HealthIngestGzip.decompress(compressed) == input)
        #expect(HealthIngestWire.gzipIfWorthwhile(input) != nil)
        #expect(HealthIngestWire.gzipIfWorthwhile(Data("short".utf8)) == nil)
    }

    @Test func queueIsDurableAndDuplicatesAreSuccess() async throws {
        let disk = try makeDisk()
        let queue = HealthIngestQueue(disk: disk)
        let record = makeRecord(id: "glucose-1", type: HealthIngestType.glucose)
        #expect(await queue.enqueue([record]).queued == 1)
        #expect(await queue.enqueue([record]).queued == 0)
        #expect(await queue.depth() == 1)

        let reloaded = HealthIngestQueue(disk: disk)
        #expect(await reloaded.depth() == 1)
        let reason = await reloaded.resolve(
            batch: [record],
            acks: [HealthIngestAck(type: record.type, id: record.id, status: .duplicate)],
            transportFailed: false
        )
        #expect(reason == nil)
        #expect(await reloaded.depth() == 0)
        let afterAck = HealthIngestQueue(disk: disk)
        #expect(await afterAck.enqueue([record]).queued == 0)

        var changed = record
        changed.payload = .object(["mgdl": .number(121), "low": .bool(false)])
        #expect(await afterAck.enqueue([changed]).queued == 1)
    }

    @Test func timeoutKeepsTheSameIdAndRejectionIsRetried() async throws {
        let disk = try makeDisk()
        let queue = HealthIngestQueue(disk: disk)
        let record = makeRecord(id: "bolus-1", type: HealthIngestType.bolus)
        #expect(await queue.enqueue([record]).queued == 1)
        _ = await queue.resolve(batch: [record], acks: [], transportFailed: true)
        #expect(await queue.depth() == 1)
        #expect(await queue.hasReady() == false)
        let still = await queue.nextBatch(limit: 10, maxBytes: 1_000_000)
        #expect(still.isEmpty)

        let rejecting = HealthIngestQueue(disk: try makeDisk())
        #expect(await rejecting.enqueue([record]).queued == 1)
        let dropped = await rejecting.resolve(
            batch: [record],
            acks: [HealthIngestAck(type: record.type, id: record.id, status: .rejected, reason: "schema")],
            transportFailed: false
        )
        #expect(dropped == "bolus bolus-1: schema")
        #expect(await rejecting.depth() == 1)
        #expect(await rejecting.hasReady() == false)
        #expect(await rejecting.rejectedCount() == 1)
        #expect(await rejecting.enqueue([record]).queued == 0)
    }

    @Test func contentHashMatchesTheWorkedExample() {
        let payload = HealthIngestJSON.object(["b": .number(1), "a": .number(2)])
        #expect(HealthIngestCanonicalJSON.string(payload) == "{\"a\":2,\"b\":1}")
        #expect(
            HealthIngestCanonicalJSON.contentID(prefix: "profile", payload: payload) ==
                "profile:d3626ac30a87e6f7a6428233b3c68299"
        )
        let fraction = HealthIngestJSON.object([
            "rate": .number(0.9),
            "gramsPerUnit": .number(10)
        ])
        #expect(HealthIngestCanonicalJSON.string(fraction) == "{\"gramsPerUnit\":10,\"rate\":0.9}")
    }

    @Test func unchangedSettingsSnapshotIsSentAgainAfterADay() async throws {
        let queue = HealthIngestQueue(disk: try makeDisk())
        let snapshot = makeRecord(id: "settings", type: HealthIngestType.settingsSnapshot)
        #expect(await queue.enqueue([snapshot]).queued == 1)
        _ = await queue.resolve(
            batch: [snapshot],
            acks: [HealthIngestAck(type: snapshot.type, id: snapshot.id, status: .accepted)],
            transportFailed: false
        )
        #expect(await queue.enqueue([snapshot]).queued == 0)
        let tomorrow = Date().addingTimeInterval(25 * 3600)
        #expect(await queue.enqueue([snapshot], now: tomorrow).queued == 1)
    }

    @Test func statusCheckSendsTheBearerTokenAndNotTheBody() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HealthIngestURLStub.self]
        HealthIngestURLStub.request = nil
        HealthIngestURLStub.body = Data(#"{"ok":true}"#.utf8)
        HealthIngestURLStub.status = 200
        let client = HealthIngestClient(session: URLSession(configuration: configuration))
        let origin = try #require(HealthIngestOrigin.parse("https://example.ts.net"))
        let code = try await client.status(origin: origin, token: "unit-test-token")
        #expect(code == 200)
        let request = try #require(HealthIngestURLStub.request)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer unit-test-token")
        #expect(request.url?.path == "/v1/status")
        #expect(request.httpBody == nil)
    }

    @Test func postUsesIngestPathAndKeepsTheTokenOutOfTheBody() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HealthIngestURLStub.self]
        HealthIngestURLStub.request = nil
        HealthIngestURLStub.body = Data(#"{"records":[{"id":"glucose-1","status":"accepted"}]}"#.utf8)
        HealthIngestURLStub.status = 200
        let client = HealthIngestClient(session: URLSession(configuration: configuration))
        let origin = try #require(HealthIngestOrigin.parse("https://example.ts.net"))
        let record = makeRecord(id: "glucose-1", type: HealthIngestType.glucose)
        let body = try HealthIngestWire.encodeEnvelope(
            HealthIngestEnvelope(
                schemaVersion: 1,
                device: HealthIngestDevice(id: "trio-iphone", app: "trio", appVersion: "1.0 (1)"),
                records: [record]
            )
        )
        let (code, _) = try await client.post(origin: origin, token: "unit-test-token", body: body, gzip: false)
        #expect(code == 200)
        let request = try #require(HealthIngestURLStub.request)
        #expect(request.url?.path == "/v1/ingest")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer unit-test-token")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let sent = request.httpBody ?? Data()
        let text = String(data: sent, encoding: .utf8) ?? ""
        #expect(text.contains("\"schemaVersion\":1"))
        #expect(!text.contains("unit-test-token"))
    }

    @Test func payloadHelpersKeepStoredValuesAndDropOnlyNonFiniteNumbers() {
        #expect(HealthIngestPayload.diaHours(0) == .number(0))
        #expect(HealthIngestPayload.diaHours(-1) == .number(-1))
        #expect(HealthIngestPayload.diaHours(6) == .number(6))
        #expect(HealthIngestPayload.diaHours(30) == .number(30))
        #expect(HealthIngestPayload.diaHours(.infinity) == nil)
        #expect(HealthIngestPayload.unitMultiplier(percentage: 0) == .number(0))
        #expect(HealthIngestPayload.unitMultiplier(percentage: 80) == .number(0.8))
        #expect(HealthIngestPayload.unitMultiplier(percentage: 2000) == .number(20))
        #expect(HealthIngestPayload.unitMultiplier(percentage: nil) == nil)
        #expect(HealthIngestPayload.unitMultiplier(percentage: .nan) == nil)
    }

    @Test func healthKitPayloadsUseContractFieldNames() throws {
        let hrv = try #require(HealthIngestHealthMapping.quantityPayload(recordType: HealthIngestType.hrv, value: 45))
        let energy = try #require(
            HealthIngestHealthMapping
                .quantityPayload(recordType: HealthIngestType.activeEnergy, value: 1.5)
        )
        let exercise = try #require(
            HealthIngestHealthMapping
                .quantityPayload(recordType: HealthIngestType.exerciseMinutes, value: 1)
        )
        let heart = try #require(HealthIngestHealthMapping.quantityPayload(recordType: HealthIngestType.heartRate, value: 72))
        #expect(keys(hrv).contains("sdnnMs"))
        #expect(!keys(hrv).contains("sdnnMilliseconds"))
        #expect(keys(energy).contains("kcal"))
        #expect(!keys(energy).contains("kilocalories"))
        #expect(keys(exercise).contains("minutes"))
        #expect(keys(heart).contains("bpm"))
        #expect(HealthIngestHealthMapping.quantityPayload(recordType: HealthIngestType.hrv, value: 0) != nil)
        #expect(HealthIngestHealthMapping.quantityPayload(recordType: HealthIngestType.hrv, value: 501) != nil)
        #expect(HealthIngestHealthMapping.quantityPayload(recordType: HealthIngestType.heartRate, value: 0) != nil)
        #expect(HealthIngestHealthMapping.quantityPayload(recordType: HealthIngestType.hrv, value: .nan) == nil)

        let workout = try #require(
            HealthIngestHealthMapping.workoutPayload(
                activity: "running",
                durationSeconds: 1800,
                energyKcal: 120,
                distanceMeters: 4000,
                avgHeartRate: 140,
                workoutActivityType: Int(HKWorkoutActivityType.running.rawValue)
            )
        )
        #expect(keys(workout).contains("activity"))
        #expect(keys(workout).contains("workoutActivityType"))
        #expect(keys(workout).contains("energyKcal"))
        #expect(keys(workout).contains("avgHeartRate"))
        #expect(!keys(workout).contains("activityType"))
        #expect(!keys(workout).contains("energyKilocalories"))
        #expect(!keys(workout).contains("averageHeartRateBpm"))
        #expect(
            HealthIngestHealthMapping.workoutPayload(
                activity: "",
                durationSeconds: 60,
                energyKcal: nil,
                distanceMeters: nil,
                avgHeartRate: nil,
                workoutActivityType: Int(HKWorkoutActivityType.running.rawValue)
            ) == nil
        )

        let sleep = HealthIngestHealthMapping.sleepPayload(
            hkValue: HKCategoryValueSleepAnalysis.asleepCore.rawValue
        )
        #expect(keys(sleep).contains("stage"))
        if case let .object(fields) = sleep, case let .string(stage) = fields["stage"] {
            #expect(stage == "core")
        } else {
            Issue.record("sleep payload should include stage")
        }

        let start = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(
            HealthIngestHealthMapping.sampleEnd(
                recordType: HealthIngestType.activeEnergy,
                start: start,
                end: start
            ) == .value(start)
        )
        #expect(
            HealthIngestHealthMapping.sampleEnd(
                recordType: HealthIngestType.heartRate,
                start: start,
                end: start
            ) == .value(nil)
        )
        #expect(
            HealthIngestHealthMapping.sampleEnd(
                recordType: HealthIngestType.sleepStage,
                start: start,
                end: start.addingTimeInterval(-1)
            ) == .value(start.addingTimeInterval(-1))
        )
    }

    @Test func rejectedRecordsAreDroppedAfterThreeAttempts() async throws {
        let disk = try makeDisk()
        let queue = HealthIngestQueue(disk: disk)
        let record = makeRecord(id: "hrv-1", type: HealthIngestType.hrv)
        #expect(await queue.enqueue([record]).queued == 1)
        let ack = HealthIngestAck(
            type: record.type,
            id: record.id,
            status: .rejected,
            reason: "payload.sdnnMs is required"
        )
        for attempt in 1 ... 2 {
            let reason = await queue.resolve(batch: [record], acks: [ack], transportFailed: false)
            #expect(reason == "hrv hrv-1: payload.sdnnMs is required")
            #expect(await queue.depth() == 1)
            #expect(await queue.rejectedCount() == attempt)
            #expect(await queue.hasReady() == false)
        }
        let dropped = await queue.resolve(batch: [record], acks: [ack], transportFailed: false)
        #expect(dropped == "hrv hrv-1: payload.sdnnMs is required")
        #expect(await queue.depth() == 0)
        #expect(await queue.rejectedCount() == 3)
        #expect(await queue.enqueue([record]).queued == 0)
    }

    @Test func healthKitWireJSONMatchesTheServerContract() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let cases: [(String, HealthIngestJSON, Set<String>, Set<String>)] = [
            (
                HealthIngestType.hrv,
                try #require(HealthIngestHealthMapping.quantityPayload(recordType: HealthIngestType.hrv, value: 45)),
                ["sdnnMs", "source"],
                ["sdnnMilliseconds", "milliseconds"]
            ),
            (
                HealthIngestType.activeEnergy,
                try #require(HealthIngestHealthMapping.quantityPayload(recordType: HealthIngestType.activeEnergy, value: 1.5)),
                ["kcal", "source"],
                ["kilocalories", "activeEnergy", "calories"]
            ),
            (
                HealthIngestType.exerciseMinutes,
                try #require(HealthIngestHealthMapping.quantityPayload(recordType: HealthIngestType.exerciseMinutes, value: 12)),
                ["minutes", "source"],
                ["durationMinutes", "exerciseMinutes"]
            ),
            (
                HealthIngestType.heartRate,
                try #require(HealthIngestHealthMapping.quantityPayload(recordType: HealthIngestType.heartRate, value: 72)),
                ["bpm", "source"],
                ["beatsPerMinute", "heartRate"]
            ),
            (
                HealthIngestType.workout,
                try #require(HealthIngestHealthMapping.workoutPayload(
                    activity: "running",
                    durationSeconds: 1800,
                    energyKcal: 120,
                    distanceMeters: 4000,
                    avgHeartRate: 140,
                    workoutActivityType: Int(HKWorkoutActivityType.running.rawValue)
                )),
                ["activity", "durationSeconds", "energyKcal", "distanceMeters", "avgHeartRate", "workoutActivityType", "source"],
                ["activityType", "energyKilocalories", "averageHeartRateBpm", "kilocalories"]
            ),
            (
                HealthIngestType.sleepStage,
                HealthIngestHealthMapping.sleepPayload(
                    hkValue: HKCategoryValueSleepAnalysis.asleepCore.rawValue,
                    sourceBundleIdentifier: "com.apple.health",
                    productType: "Watch6,1"
                ),
                ["stage", "source", "sourceBundleIdentifier", "productType"],
                ["sleepStage", "value"]
            )
        ]
        for (type, payload, required, forbidden) in cases {
            let record = HealthIngestRecord(
                type: type,
                id: "\(type)-wire-1",
                start: start,
                end: type == HealthIngestType.sleepStage || type == HealthIngestType.activeEnergy || type == HealthIngestType
                    .workout
                    ? start.addingTimeInterval(60)
                    : nil,
                tz: "Etc/UTC",
                payload: payload
            )
            let wire = try wirePayload(record)
            for key in required {
                #expect(wire[key] != nil, "\(type) wire JSON missing \(key)")
            }
            for key in forbidden {
                #expect(wire[key] == nil, "\(type) wire JSON should not contain \(key)")
            }
        }
    }

    @Test func healthKitSourceFieldsSitBesidePayload() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let payload = try #require(
            HealthIngestHealthMapping.quantityPayload(recordType: HealthIngestType.heartRate, value: 72)
        )
        let record = HealthIngestRecord(
            type: HealthIngestType.heartRate,
            id: "hr-source-1",
            start: start,
            end: nil,
            tz: "Etc/UTC",
            payload: payload,
            sourceName: "Apple Watch",
            sourceBundleIdentifier: "com.apple.health",
            deviceName: "Apple Watch",
            deviceModel: "Watch",
            deviceManufacturer: "Apple Inc."
        )
        let wire = try wireRecord(record)
        #expect(wire["sourceName"] as? String == "Apple Watch")
        #expect(wire["sourceBundleIdentifier"] as? String == "com.apple.health")
        #expect(wire["deviceName"] as? String == "Apple Watch")
        #expect(wire["deviceModel"] as? String == "Watch")
        #expect(wire["deviceManufacturer"] as? String == "Apple Inc.")
        let body = try #require(wire["payload"] as? [String: Any])
        #expect(body["source"] as? String == "healthkit")
        #expect(body["bpm"] != nil)
        for key in ["sourceName", "sourceBundleIdentifier", "deviceName", "deviceModel", "deviceManufacturer"] {
            #expect(body[key] == nil, "payload should not contain \(key)")
        }

        let healthKitTypes = [
            HealthIngestType.heartRate,
            HealthIngestType.restingHR,
            HealthIngestType.hrv,
            HealthIngestType.sleepStage,
            HealthIngestType.activeEnergy,
            HealthIngestType.exerciseMinutes,
            HealthIngestType.workout,
            HealthIngestType.hkGlucose,
            HealthIngestType.hkInsulin,
            HealthIngestType.hkCarbs
        ]
        for type in healthKitTypes {
            let encoded = try wireRecord(
                HealthIngestRecord(
                    type: type,
                    id: "\(type)-source",
                    start: start,
                    end: nil,
                    tz: "Etc/UTC",
                    payload: .object(["source": .string(HealthIngestHealthMapping.source)]),
                    sourceName: "Apple Watch",
                    sourceBundleIdentifier: "com.apple.health"
                )
            )
            #expect(encoded["id"] as? String == "\(type)-source")
            #expect(encoded["sourceName"] as? String == "Apple Watch")
            #expect(encoded["sourceBundleIdentifier"] as? String == "com.apple.health")
            #expect(encoded["deviceName"] == nil)
            #expect(encoded["deviceModel"] == nil)
            #expect(encoded["deviceManufacturer"] == nil)
            let encodedPayload = try #require(encoded["payload"] as? [String: Any])
            #expect(encodedPayload["source"] as? String == "healthkit")
        }

        let trioTypes = [
            HealthIngestType.glucose,
            HealthIngestType.bolus,
            HealthIngestType.carbs,
            HealthIngestType.loopCycle
        ]
        for type in trioTypes {
            let encoded = try wireRecord(makeRecord(id: "\(type)-native", type: type))
            for key in ["sourceName", "sourceBundleIdentifier", "deviceName", "deviceModel", "deviceManufacturer"] {
                #expect(encoded[key] == nil, "\(type) should not send \(key)")
            }
        }
    }

    @Test func healthKitSourceOmitsMissingDeviceAndInvalidStrings() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let noDevice = HealthIngestRecord(
            type: HealthIngestType.hrv,
            id: "hrv-no-device",
            start: start,
            end: nil,
            tz: "Etc/UTC",
            payload: .object(["source": .string("healthkit"), "sdnnMs": .number(45)]),
            sourceName: " Watch ",
            sourceBundleIdentifier: "com.apple.health",
            deviceName: nil,
            deviceModel: nil,
            deviceManufacturer: nil
        )
        let bare = try wireRecord(noDevice)
        #expect(bare["sourceName"] as? String == " Watch ")
        #expect(bare["sourceBundleIdentifier"] as? String == "com.apple.health")
        #expect(bare["deviceName"] == nil)
        #expect(bare["deviceModel"] == nil)
        #expect(bare["deviceManufacturer"] == nil)
        let bareText = try wireText(noDevice)
        #expect(!bareText.contains("\"deviceName\""))
        #expect(!bareText.contains("\"deviceModel\""))
        #expect(!bareText.contains("\"deviceManufacturer\""))
        #expect(!bareText.contains("null"))

        let tooLong = String(repeating: "q", count: 257)
        let emojiLimit = String(repeating: "😀", count: 128)
        let emojiOver = String(repeating: "😀", count: 129)
        #expect(emojiLimit.utf16.count == 256)
        #expect(emojiOver.count == 129)
        #expect(emojiOver.utf16.count > 256)
        let invalid = HealthIngestRecord(
            type: HealthIngestType.sleepStage,
            id: "sleep-invalid",
            start: start,
            end: start.addingTimeInterval(60),
            tz: "Etc/UTC",
            payload: .object(["source": .string("healthkit"), "stage": .string("core")]),
            sourceName: "",
            sourceBundleIdentifier: "bad\u{0007}tail",
            deviceName: "line\nbreak",
            deviceModel: tooLong,
            deviceManufacturer: emojiOver
        )
        let dropped = try wireRecord(invalid)
        #expect(dropped["sourceName"] == nil)
        #expect(dropped["sourceBundleIdentifier"] == nil)
        #expect(dropped["deviceName"] == nil)
        #expect(dropped["deviceModel"] == nil)
        #expect(dropped["deviceManufacturer"] == nil)
        let droppedPayload = try #require(dropped["payload"] as? [String: Any])
        #expect(droppedPayload["source"] as? String == "healthkit")
        #expect(droppedPayload["stage"] as? String == "core")
        let droppedText = try wireText(invalid)
        #expect(!droppedText.contains(tooLong))
        #expect(!droppedText.contains(String(repeating: "q", count: 256)))
        #expect(!droppedText.contains("bad"))
        #expect(!droppedText.contains("tail"))
        #expect(!droppedText.contains("line"))
        #expect(!droppedText.contains(emojiOver))

        let kept = HealthIngestRecord(
            type: HealthIngestType.activeEnergy,
            id: "energy-limits",
            start: start,
            end: start,
            tz: "Etc/UTC",
            payload: .object(["source": .string("healthkit"), "kcal": .number(1)]),
            sourceName: String(repeating: "a", count: 256),
            sourceBundleIdentifier: emojiLimit,
            deviceName: "tab\tfails",
            deviceModel: "del\u{007F}fails",
            deviceManufacturer: "keep\u{2028}line"
        )
        let limits = try wireRecord(kept)
        #expect(limits["sourceName"] as? String == String(repeating: "a", count: 256))
        #expect(limits["sourceBundleIdentifier"] as? String == emojiLimit)
        #expect(limits["deviceName"] == nil)
        #expect(limits["deviceModel"] == nil)
        #expect(limits["deviceManufacturer"] as? String == "keep\u{2028}line")
        let limitsText = try wireText(kept)
        #expect(!limitsText.contains("tab"))
        #expect(!limitsText.contains("fails"))
    }

    @Test func mappingUpgradeFromSixToTenResetsHealthKit() async throws {
        let disk = try makeDisk()
        let cursor = Date(timeIntervalSince1970: 1_700_000_000)
        let anchor = Data([1, 2, 3, 4])
        disk.saveMappingVersion(6)
        disk.saveCursors(["heart_rate": cursor])
        disk.saveAnchors(["heart_rate": anchor])

        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        await uploader.applyMappingUpgradeIfNeeded()

        // Steps 7–9 rewind Core Data only. Version 10 also resets HealthKit, so the
        // union from 6 clears cursors and starts a backfill instead of a rewrite.
        #expect(disk.loadMappingVersion() == HealthIngestWire.mappingVersion)
        #expect(disk.loadCursors().isEmpty)
        #expect(disk.loadAnchors().isEmpty)
        #expect(disk.loadHistoricalResume() == nil)
        #expect(disk.loadBackfillProgress()?.active == true)
        #expect(disk.loadBackfillProgress()?.days == 90)
        let snapshot = uploader.currentSnapshot()
        #expect(snapshot.backfillRunning)
        #expect(snapshot.backfill?.days == 90)
        #expect(snapshot.stateTitle == "Backfilling")
        #expect(snapshot.rewrite == nil)
        #expect(
            HealthIngestMappingUpgrade.plan(storedVersion: 6, currentVersion: 7) ==
                HealthIngestMappingUpgrade.Plan(resetHealthKit: false, rewindCoreDataDays: 90)
        )
    }

    @Test func coreDataRewindReadsLiveRowsBeforeTheHistoricalChunk() async throws {
        let disk = try makeDisk()
        let cursor = Date(timeIntervalSince1970: 1_700_000_000)
        let anchor = Data([1, 2, 3, 4])
        // Already on the current mapping. Version 10's upgrade resets HealthKit, so
        // this pass is a Core Data rewrite that was already on disk.
        disk.saveMappingVersion(HealthIngestWire.mappingVersion)
        disk.saveCursors(["heart_rate": cursor])
        disk.saveAnchors(["heart_rate": anchor])
        let now = Date()
        disk.saveHistoricalResume(now.addingTimeInterval(-90 * 24 * 3600))

        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        let live = makeRecord(id: "loop-live", type: HealthIngestType.loopCycle, start: now.addingTimeInterval(-10))

        let wider = HealthIngestDiabetesSchedule.liveSince(
            now: now,
            lastLiveSuccess: now.addingTimeInterval(-3 * 24 * 3600)
        )
        #expect(wider <= now.addingTimeInterval(-3 * 24 * 3600))
        #expect(wider < now.addingTimeInterval(-36 * 3600))
        #expect(wider > now.addingTimeInterval(-90 * 24 * 3600))
        let bounded = HealthIngestDiabetesSchedule.liveSince(
            now: now,
            lastLiveSuccess: now.addingTimeInterval(-400 * 24 * 3600)
        )
        #expect(abs(bounded.timeIntervalSince(now.addingTimeInterval(-Double(HealthIngestHorizon.days) * 24 * 3600))) < 1)

        final class Seen: @unchecked Sendable {
            var reads: [HealthIngestDiabetesSchedule.Read] = []
            var batches: [[String]] = []
            var healthKitStarts: [Date] = []
        }
        let seen = Seen()
        _ = await uploader.runScheduledDiabetesPass(
            now: now,
            chunk: 2 * 24 * 3600,
            read: { spec in
                seen.reads.append(spec)
                let covers = spec.since <= live.start && (spec.until == nil || live.start < spec.until!)
                return (covers ? [live] : [], [])
            },
            onHealthKitBackfill: { since in
                seen.healthKitStarts.append(since)
            },
            enqueue: { records in
                seen.batches.append(records.map(\.id))
            }
        )

        #expect(seen.healthKitStarts.isEmpty)
        #expect(seen.reads.count == 2)
        guard seen.reads.count == 2 else { return }
        #expect(seen.reads[0].role == .live)
        #expect(seen.reads[0].since <= live.start)
        #expect(seen.reads[0].until == nil)
        #expect(seen.reads[1].role == .historical)
        #expect(seen.reads[1].since < now.addingTimeInterval(-80 * 24 * 3600))
        #expect(seen.batches.first == ["loop-live"])
        #expect(seen.batches.dropFirst().allSatisfy { !$0.contains("loop-live") })
        #expect(disk.loadCursors()["heart_rate"] == cursor)
        #expect(disk.loadAnchors()["heart_rate"] == anchor)
        #expect(disk.loadBackfillProgress()?.active != true)
        #expect(disk.loadHistoricalResume() != nil)
        let snapshot = uploader.currentSnapshot()
        #expect(!snapshot.backfillRunning)
        #expect(snapshot.backfill == nil)
        expectRewindCard(snapshot)
    }

    @Test func versionTenUpgradeDoesNotUseTheCoreDataKillWindow() async throws {
        let disk = try makeDisk()
        let cursor = Date(timeIntervalSince1970: 1_700_000_000)
        let anchor = Data([9, 9, 9])
        disk.saveMappingVersion(6)
        disk.saveCursors(["heart_rate": cursor])
        disk.saveAnchors(["heart_rate": anchor])

        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        // That hook returns before the mapping version is saved, and only on a
        // Core Data-only step. Version 10 resets HealthKit, so it does not apply.
        uploader.stopAfterPersistingCoreDataRewind = true
        await uploader.applyMappingUpgradeIfNeeded()

        #expect(disk.loadMappingVersion() == HealthIngestWire.mappingVersion)
        #expect(disk.loadHistoricalResume() == nil)
        #expect(disk.loadCursors().isEmpty)
        #expect(disk.loadAnchors().isEmpty)
        #expect(disk.loadBackfillProgress()?.active == true)
        #expect(uploader.currentSnapshot().backfillRunning)

        let restarted = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        await restarted.applyMappingUpgradeIfNeeded()

        #expect(disk.loadMappingVersion() == HealthIngestWire.mappingVersion)
        #expect(disk.loadHistoricalResume() == nil)
        #expect(disk.loadCursors().isEmpty)
        #expect(disk.loadAnchors().isEmpty)
        #expect(disk.loadBackfillProgress()?.active == true)
    }

    @Test func coreDataRewindCompletesAndClears() async throws {
        let disk = try makeDisk()
        let cursor = Date(timeIntervalSince1970: 1_700_000_000)
        disk.saveCursors(["heart_rate": cursor])
        disk.saveMappingVersion(HealthIngestWire.mappingVersion)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let start = now.addingTimeInterval(-90 * 24 * 3600)
        disk.saveHistoricalResume(start)

        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        expectRewindCard(uploader.currentSnapshot())
        let chunk: TimeInterval = 2 * 24 * 3600
        var passes = 0
        let firstHistorical = HealthIngestDateBox()
        while disk.loadHistoricalResume() != nil {
            passes += 1
            #expect(passes <= 50)
            _ = await uploader.runScheduledDiabetesPass(
                now: now,
                chunk: chunk,
                read: { spec in
                    if spec.role == .historical, firstHistorical.date == nil {
                        firstHistorical.date = spec.since
                    }
                    #expect(spec.role != .healthKitBackfill)
                    return ([], [])
                },
                onHealthKitBackfill: { _ in
                    Issue.record("A Core Data rewind must not start a HealthKit backfill")
                },
                enqueue: { _ in }
            )
        }
        #expect(firstHistorical.date == start)
        #expect(passes >= 45)
        #expect(passes <= 46)
        #expect(disk.loadHistoricalResume() == nil)
        #expect(disk.loadCursors()["heart_rate"] == cursor)
        #expect(disk.loadBackfillProgress()?.active != true)
        let done = uploader.currentSnapshot()
        #expect(done.rewrite == nil)
        #expect(done.stateTitle == "Up to date")
        #expect(done.rowsSentLine == nil)
        #expect(disk.loadRewriteRowsSent() == 0)
        #expect(!done.backfillRunning)
        #expect(done.backfill == nil)

        _ = await uploader.runScheduledDiabetesPass(
            now: now,
            chunk: chunk,
            read: { spec in
                #expect(spec.role == .live)
                return ([], [])
            },
            onHealthKitBackfill: { _ in
                Issue.record("A finished rewind must not start a HealthKit backfill")
            },
            enqueue: { _ in }
        )
        #expect(disk.loadHistoricalResume() == nil)
    }

    @Test func mappingUpgradeFromBeforeSixResetsHealthKitCursors() async throws {
        for stored in [0, 5] {
            let disk = try makeDisk()
            disk.saveMappingVersion(stored)
            disk.saveCursors(["heart_rate": Date(timeIntervalSince1970: 1_700_000_000)])
            disk.saveAnchors(["heart_rate": Data([9])])

            let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
            await uploader.applyMappingUpgradeIfNeeded()

            #expect(disk.loadMappingVersion() == HealthIngestWire.mappingVersion)
            #expect(disk.loadCursors().isEmpty)
            #expect(HealthIngestMappingUpgrade.plan(storedVersion: stored, currentVersion: 7)?.resetHealthKit == true)
        }
    }

    @Test func mappingVersionRegistersTheStepThatReachesIt() {
        let current = HealthIngestWire.mappingVersion
        let step = HealthIngestMappingUpgrade.steps[current]
        #expect(step != nil)
        let entered = HealthIngestMappingUpgrade.plan(storedVersion: current - 1, currentVersion: current)
        #expect(entered?.resetHealthKit == step?.resetHealthKit)
        #expect(entered?.rewindCoreDataDays == step?.rewindCoreDataDays)
    }

    @Test func mappingUpgradeSkippedVersionsUnionTheStepsOrFullReset() {
        // 5 → 7 applies version 6's HealthKit reset and version 7's Core Data rewind.
        #expect(
            HealthIngestMappingUpgrade.plan(storedVersion: 5, currentVersion: 7) ==
                HealthIngestMappingUpgrade.Plan(resetHealthKit: true, rewindCoreDataDays: 90)
        )
        // 6 → 7 is only version 7, so HealthKit cursors stay.
        #expect(
            HealthIngestMappingUpgrade.plan(storedVersion: 6, currentVersion: 7) ==
                HealthIngestMappingUpgrade.Plan(resetHealthKit: false, rewindCoreDataDays: 90)
        )
        // 7 → 8 resends glucose with trend and does not reset HealthKit.
        #expect(
            HealthIngestMappingUpgrade.plan(storedVersion: 7, currentVersion: 8) ==
                HealthIngestMappingUpgrade.Plan(resetHealthKit: false, rewindCoreDataDays: 90)
        )
        #expect(
            HealthIngestMappingUpgrade.plan(storedVersion: 6, currentVersion: 8) ==
                HealthIngestMappingUpgrade.Plan(resetHealthKit: false, rewindCoreDataDays: 90)
        )
        // 8 → 9 resends glucose with source and does not reset HealthKit.
        #expect(
            HealthIngestMappingUpgrade.plan(storedVersion: 8, currentVersion: 9) ==
                HealthIngestMappingUpgrade.Plan(resetHealthKit: false, rewindCoreDataDays: 90)
        )
        // 9 → 10 resends HealthKit with productType and rewinds Core Data.
        #expect(
            HealthIngestMappingUpgrade.plan(storedVersion: 9, currentVersion: 10) ==
                HealthIngestMappingUpgrade.Plan(resetHealthKit: true, rewindCoreDataDays: 90)
        )
        // Version 11 has no step. Crossing it is a full reset.
        #expect(
            HealthIngestMappingUpgrade.plan(storedVersion: 6, currentVersion: 11) ==
                HealthIngestMappingUpgrade.fullReset
        )
        #expect(
            HealthIngestMappingUpgrade.plan(storedVersion: 10, currentVersion: 11) ==
                HealthIngestMappingUpgrade.fullReset
        )
    }

    @Test func mappingDowngradeLeavesCursorsAndStoredVersionAlone() async throws {
        let current = HealthIngestWire.mappingVersion
        #expect(HealthIngestMappingUpgrade.plan(storedVersion: 11, currentVersion: current) == nil)
        #expect(HealthIngestMappingUpgrade.plan(storedVersion: current, currentVersion: current) == nil)

        let disk = try makeDisk()
        let cursor = Date(timeIntervalSince1970: 1_700_000_000)
        let anchor = Data([1, 2, 3, 4])
        disk.saveMappingVersion(11)
        disk.saveCursors(["heart_rate": cursor])
        disk.saveAnchors(["heart_rate": anchor])

        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        await uploader.applyMappingUpgradeIfNeeded()

        #expect(disk.loadMappingVersion() == 11)
        #expect(disk.loadCursors()["heart_rate"] == cursor)
        #expect(disk.loadAnchors()["heart_rate"] == anchor)
    }

    @Test func mappingVersionSixResendsHealthKitHistoryWithTheSameIds() async throws {
        #expect(HealthIngestWire.mappingVersion == 10)
        let disk = try makeDisk()
        disk.saveMappingVersion(5)
        #expect(disk.loadMappingVersion() < HealthIngestWire.mappingVersion)

        let queue = HealthIngestQueue(disk: disk)
        let heart = makeRecord(id: "hr-same", type: HealthIngestType.heartRate)
        #expect(await queue.enqueue([heart]).queued == 1)
        _ = await queue.resolve(
            batch: [heart],
            acks: [HealthIngestAck(type: heart.type, id: heart.id, status: .accepted)],
            transportFailed: false
        )
        #expect(await queue.enqueue([heart]).queued == 0)

        var blank = heart
        blank.sourceName = ""
        blank.deviceName = "\n"
        blank.deviceModel = String(repeating: "m", count: 257)
        #expect(await queue.enqueue([blank]).queued == 0)

        var sourced = heart
        sourced.sourceName = "Apple Watch"
        sourced.sourceBundleIdentifier = "com.apple.health"
        sourced.deviceName = "Apple Watch"
        sourced.deviceModel = "Watch"
        sourced.deviceManufacturer = "Apple Inc."
        #expect(sourced.id == heart.id)
        #expect(await queue.enqueue([sourced]).queued == 1)
        let batch = await queue.nextBatch(limit: 10, maxBytes: HealthIngestWire.maxBatchBytes)
        #expect(batch.map(\.id) == ["hr-same"])
        #expect(batch.first?.sourceBundleIdentifier == "com.apple.health")
        _ = await queue.resolve(
            batch: batch,
            acks: [HealthIngestAck(type: heart.type, id: heart.id, status: .accepted)],
            transportFailed: false
        )
        #expect(await queue.enqueue([sourced]).queued == 0)

        let glucose = makeRecord(id: "glucose-same", type: HealthIngestType.glucose)
        #expect(await queue.enqueue([glucose]).queued == 1)
        _ = await queue.resolve(
            batch: [glucose],
            acks: [HealthIngestAck(type: glucose.type, id: glucose.id, status: .accepted)],
            transportFailed: false
        )
        #expect(await queue.enqueue([glucose]).queued == 0)

        var persisted = makeRecord(id: "hr-disk", type: HealthIngestType.restingHR)
        persisted.sourceName = "Apple Watch"
        persisted.sourceBundleIdentifier = "com.apple.health"
        persisted.deviceName = ""
        persisted.deviceModel = "Watch"
        let persistDisk = try makeDisk()
        let store = HealthIngestQueue(disk: persistDisk)
        #expect(await store.enqueue([persisted]).queued == 1)
        let reloaded = HealthIngestQueue(disk: persistDisk)
        let restored = await reloaded.nextBatch(limit: 5, maxBytes: HealthIngestWire.maxBatchBytes)
        #expect(restored.first?.id == "hr-disk")
        #expect(restored.first?.sourceName == "Apple Watch")
        #expect(restored.first?.sourceBundleIdentifier == "com.apple.health")
        #expect(restored.first?.deviceName == nil)
        #expect(restored.first?.deviceModel == "Watch")
        #expect(restored.first?.deviceManufacturer == nil)
    }

    @Test func settingsVersionReadsStoredProfileAndOrefPreferences() {
        var preferences = Preferences()
        preferences.maxIOB = 8
        preferences.useNewFormula = true
        preferences.sigmoid = true
        preferences.adjustmentFactorSigmoid = 0.4
        preferences.enableSMBAlways = true
        preferences.maxSMBBasalMinutes = 30
        preferences.threshold_setting = 70
        preferences.curve = .rapidActing
        preferences.useCustomPeakTime = false
        preferences.insulinPeakTime = 75
        let profile = TrioTherapyProfile(
            name: "weekday",
            basal: [TherapyScheduleEntry(seconds: 0, value: 0.9)],
            carbRatio: [TherapyScheduleEntry(seconds: 6 * 3600 + 30 * 60, value: 10)],
            sensitivity: [TherapyScheduleEntry(seconds: 0, value: 50)],
            target: [TherapyTargetEntry(seconds: 0, low: 100, high: 120)]
        )
        let version = HealthIngestSettingsVersion.object(
            HealthIngestSettingsVersion.Input(
                preferences: preferences,
                profile: profile,
                activeProfileName: "weekday",
                diaHours: 6,
                maxBolus: 10,
                maxBasal: 3,
                pumpModel: "Omnipod DASH",
                supportedBasalRates: [0, 0.05, 30],
                trioVersion: "1.0.2 (18)",
                gitSha: "f1d371c"
            )
        )
        let object = HealthIngestCanonicalJSON.string(version)
        let parsed = try? JSONSerialization.jsonObject(with: Data(object.utf8)) as? [String: Any]
        #expect(parsed?["trioVersion"] as? String == "1.0.2 (18)")
        #expect(parsed?["gitSha"] as? String == "f1d371c")
        #expect(parsed?["activeProfileName"] as? String == "weekday")
        #expect(parsed?["insulinCurve"] as? String == "rapid-acting")
        #expect(parsed?["diaHours"] as? Double == 6)
        #expect(parsed?["maxIOB"] as? Double == 8)
        #expect(parsed?["thresholdMgdl"] as? Double == 70)
        let basal = (parsed?["basalSchedule"] as? [[String: Any]])?.first
        #expect(basal?["startMinuteOfDay"] as? Double == 0)
        #expect(basal?["value"] as? Double == 0.9)
        #expect(basal?["unit"] as? String == "U/hr")
        let ratio = (parsed?["carbRatioSchedule"] as? [[String: Any]])?.first
        #expect(ratio?["startMinuteOfDay"] as? Double == 390)
        #expect(ratio?["unit"] as? String == "g/U")
        let target = (parsed?["targetSchedule"] as? [[String: Any]])?.first
        #expect(target?["low"] as? Double == 100)
        #expect(target?["high"] as? Double == 100)
        #expect(parsed?["incomplete"] == nil)
        #expect(HealthIngestTempDelivery.pumpUnits(rate: 0.6, delivered: 0) == nil)
        #expect(HealthIngestTempDelivery.pumpUnits(rate: 0, delivered: 0) == 0)
        #expect(HealthIngestTempDelivery.pumpUnits(rate: 1.2, delivered: 0.4) == 0.4)
        let dynamic = parsed?["dynamicIsf"] as? [String: Any]
        #expect(dynamic?["mode"] as? String == "sigmoid")
        let raw = parsed?["raw"] as? [String: Any]
        let rawPump = raw?["pumpSettings"] as? [String: Any]
        #expect(rawPump?["pumpModel"] as? String == "Omnipod DASH")
        #expect(rawPump?["diaHours"] as? Double == 6)
        #expect(rawPump?["insulin_action_curve"] as? Double == 6)
        let rates = rawPump?["supportedBasalRates"] as? [Double]
        #expect(rates == [0, 0.05, 30])
        let rawPreferences = raw?["preferences"] as? [String: Any]
        #expect(rawPreferences?["max_iob"] as? Double == 8)
        #expect(rawPreferences?["curve"] as? String == "rapid-acting")
        let rawProfile = raw?["profile"] as? [String: Any]
        let rawBasal = (rawProfile?["basalprofile"] as? [[String: Any]])?.first
        #expect(rawBasal?["rate"] as? Double == 0.9)
        #expect(rawBasal?["minutes"] as? Double == 0)
        #expect(HealthIngestSettingsVersion.dynamicIsfMode(Preferences()) == "off")

        let placeholder = TrioTherapyProfile(
            name: "empty",
            basal: [TherapyScheduleEntry(seconds: 0, value: 0)],
            carbRatio: [],
            sensitivity: [],
            target: []
        )
        let missing = HealthIngestSettingsVersion.object(
            HealthIngestSettingsVersion.Input(
                preferences: Preferences(),
                profile: placeholder,
                activeProfileName: "empty",
                diaHours: 6,
                maxBolus: 10,
                maxBasal: 3,
                trioVersion: nil
            )
        )
        let missingJSON = HealthIngestCanonicalJSON.string(missing)
        let missingObject = try? JSONSerialization.jsonObject(with: Data(missingJSON.utf8)) as? [String: Any]
        #expect(missingObject?["incomplete"] as? Bool == true)
        #expect(missingObject?["basalSchedule"] == nil)
        #expect(missingObject?["carbRatioSchedule"] == nil)
        #expect(missingObject?["isfSchedule"] == nil)
        #expect(missingObject?["targetSchedule"] == nil)
        #expect(missingObject?["activeProfileName"] as? String == "empty")

        let live = TrioTherapyProfile(
            name: "ignored",
            basal: [TherapyScheduleEntry(seconds: 0, value: 0.8)],
            carbRatio: [TherapyScheduleEntry(seconds: 0, value: 18)],
            sensitivity: [TherapyScheduleEntry(seconds: 0, value: 45)],
            target: [TherapyTargetEntry(seconds: 0, low: 100, high: 100)]
        )
        let chosen = HealthIngestLiveProfile.resolved(stored: nil, live: live)
        #expect(chosen.name == "Default")
        let fromLive = HealthIngestSettingsVersion.object(
            HealthIngestSettingsVersion.Input(
                preferences: Preferences(),
                profile: chosen.profile,
                activeProfileName: chosen.name,
                diaHours: 6,
                maxBolus: 10,
                maxBasal: 3,
                trioVersion: "1.0.2 (18)"
            )
        )
        let liveJSON = HealthIngestCanonicalJSON.string(fromLive)
        let liveObject = try? JSONSerialization.jsonObject(with: Data(liveJSON.utf8)) as? [String: Any]
        #expect(liveObject?["incomplete"] == nil)
        #expect(liveObject?["activeProfileName"] as? String == "Default")
        let liveRatio = (liveObject?["carbRatioSchedule"] as? [[String: Any]])?.first
        #expect(liveRatio?["value"] as? Double == 18)
        let liveTarget = (liveObject?["targetSchedule"] as? [[String: Any]])?.first
        #expect(liveTarget?["value"] as? Double == 100)
        let liveRaw = (liveObject?["raw"] as? [String: Any])?["profile"] as? [String: Any]
        #expect(((liveRaw?["carb_ratios"] as? [[String: Any]])?.first)?["ratio"] as? Double == 18)
        #expect(((liveRaw?["isfProfile"] as? [[String: Any]])?.first)?["sensitivity"] as? Double == 45)
        #expect(((liveRaw?["bg_targets"] as? [[String: Any]])?.first)?["low"] as? Double == 100)
        #expect(HealthIngestSettingsVersion.profileName(nil) == "Default")
        #expect(HealthIngestSettingsVersion.profileName("  ") == "Default")
    }

    @Test func calibrationEventCarriesMeterSensorAndOutcome() throws {
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        let record = HealthIngestTherapy.cgmRecord(
            at: at,
            kind: "calibration",
            message: nil,
            sensor: "DXCM1A",
            meterMgdl: 110,
            sensorMgdl: 108,
            outcome: "accepted"
        )
        let payload = try wirePayload(record)
        #expect(payload["kind"] as? String == "calibration")
        #expect((payload["meterMgdl"] as? NSNumber)?.doubleValue == 110)
        #expect((payload["sensorMgdl"] as? NSNumber)?.doubleValue == 108)
        #expect(payload["outcome"] as? String == "accepted")
        #expect(payload["sensor"] as? String == "DXCM1A")
    }

    @Test func settingsSnapshotIdMatchesTheServerCanonicalHash() {
        // Server id is settings:<first 32 lowercase hex chars of SHA-256(stableJson(payload))>.
        // Keys must be sorted, no insignificant whitespace, payload only (not the envelope).
        let payload = HealthIngestJSON.object([
            "values": .object([
                "pumpSettings": .object([
                    "maxBolus": .number(10),
                    "diaHours": .number(6)
                ])
            ])
        ])
        #expect(HealthIngestCanonicalJSON.string(payload) == "{\"values\":{\"pumpSettings\":{\"diaHours\":6,\"maxBolus\":10}}}")
        let digest = HealthIngestCanonicalJSON.digest(payload)
        #expect(digest == "6f7a0ae872e2f1777fa07c58e8410e0e")
        let id = HealthIngestCanonicalJSON.contentID(prefix: HealthIngestWire.settingsIDPrefix, payload: payload)
        #expect(id == "settings:\(digest)")
        #expect(id == HealthIngestCanonicalJSON.contentID(prefix: "settings", payload: payload))
    }

    @Test func predictedBGKeepsNegativesAndDropsOnlyNonFiniteValues() {
        #expect(HealthIngestPayload.predictedBG(-12) == .number(-12))
        #expect(HealthIngestPayload.predictedBG(0) == .number(0))
        #expect(HealthIngestPayload.predictedBG(110) == .number(110))
        #expect(HealthIngestPayload.predictedBG(2001) == .number(2001))
        #expect(HealthIngestPayload.predictedBG(Double.nan) == nil)
        #expect(HealthIngestPayload.predictedBG(Double.infinity) == nil)
        #expect(HealthIngestPayload.predictedBG(NSDecimalNumber(value: -3)) == .number(-3))
        #expect(HealthIngestPayload.predictedBG(Decimal?.none) == nil)
    }

    @Test func rejectedReceiptsCanBeForgottenForALaterBackfill() async throws {
        let disk = try makeDisk()
        let queue = HealthIngestQueue(disk: disk)
        let record = makeRecord(id: "hrv-reset-1", type: HealthIngestType.hrv)
        #expect(await queue.enqueue([record]).queued == 1)
        let ack = HealthIngestAck(
            type: record.type,
            id: record.id,
            status: .rejected,
            reason: "payload.sdnnMs is required"
        )
        for _ in 1 ... 3 {
            _ = await queue.resolve(batch: [record], acks: [ack], transportFailed: false)
        }
        #expect(await queue.depth() == 0)
        #expect(await queue.enqueue([record]).queued == 0)
        await queue.forgetRejectedReceipts()
        #expect(await queue.enqueue([record]).queued == 1)
    }

    @Test func rejectedReceiptsAreCappedSoTheQueueFileCannotGrowWithoutBound() async throws {
        // Each rejection rewrites receipts.json. Rejecting one id past the cap,
        // 2,050 times, rewrote a growing file thousands of times and took about
        // three minutes. Seed a file that is already at the cap, then reject one
        // new id through the queue so the oldest rejected receipt is dropped.
        let disk = try makeDisk()
        let cap = HealthIngestQueue.rejectedReceiptCap
        let oldest = makeRecord(id: "hrv-cap-1", type: HealthIngestType.hrv)
        let seeded = (1 ... cap).map { index in
            let record = makeRecord(id: "hrv-cap-\(index)", type: HealthIngestType.hrv)
            return HealthIngestReceipt(
                key: "\(record.type)\n\(record.id)",
                hash: HealthIngestCanonicalJSON.digest(record.payload),
                state: .rejected,
                at: Date(timeIntervalSince1970: TimeInterval(index))
            )
        }
        disk.saveReceipts(seeded)

        let queue = HealthIngestQueue(disk: disk)
        #expect(await queue.enqueue([oldest]).queued == 0)

        let extra = makeRecord(id: "hrv-cap-\(cap + 1)", type: HealthIngestType.hrv)
        #expect(await queue.enqueue([extra]).queued == 1)
        let ack = HealthIngestAck(
            type: extra.type,
            id: extra.id,
            status: .rejected,
            reason: "payload.sdnnMs is required"
        )
        for _ in 1 ... 3 {
            _ = await queue.resolve(batch: [extra], acks: [ack], transportFailed: false)
        }

        let rejected = disk.loadReceipts().filter { $0.state == .rejected }
        #expect(rejected.count == cap)
        #expect(rejected.count <= HealthIngestQueue.receiptCap)
        #expect(!rejected.contains { $0.key == "\(HealthIngestType.hrv)\nhrv-cap-1" })
        #expect(rejected.contains { $0.key == "\(HealthIngestType.hrv)\nhrv-cap-\(cap + 1)" })
        #expect(await queue.enqueue([oldest]).queued == 1)
        #expect(await queue.enqueue([makeRecord(id: "hrv-cap-2", type: HealthIngestType.hrv)]).queued == 0)
    }

    @Test func canonicalJSONMatchesJavaScriptStringEscaping() {
        // JSON.stringify leaves "/" and non-ASCII raw and escapes only ", \\ and C0 controls.
        // JSONSerialization wrote "\\/", which changed the id of any snapshot containing "mg/dL".
        let payload = HealthIngestJSON.object([
            "values": .object([
                "preferences": .object([
                    "units": .string("mg/dL"),
                    "name": .string("a\"b\\c\n\u{01}é")
                ]),
                "n": .array([.number(1), .number(2.5)])
            ])
        ])
        let expected = "{\"values\":{\"n\":[1,2.5],\"preferences\":{\"name\":\"a\\\"b\\\\c\\n\\u0001é\",\"units\":\"mg/dL\"}}}"
        #expect(HealthIngestCanonicalJSON.string(payload) == expected)
        #expect(HealthIngestCanonicalJSON.digest(payload) == "864be80a81810c42970c041c89eed7cf")
        #expect(HealthIngestCanonicalJSON.digest(canonical: expected) == HealthIngestCanonicalJSON.digest(payload))
    }

    @Test func queueKeepsOnlyAWindowInMemoryAndSpillsTheRest() async throws {
        let disk = try makeDisk()
        let queue = HealthIngestQueue(disk: disk)
        let total = 2600
        var sent = 0
        while sent < total {
            let upper = min(sent + 500, total)
            let records = (sent ..< upper).map { makeRecord(id: "hr-\($0)", type: HealthIngestType.heartRate) }
            #expect(await queue.enqueue(records).queued == records.count)
            #expect(await queue.windowCount() <= HealthIngestQueue.windowCap)
            sent = upper
        }
        #expect(await queue.depth() == total)
        #expect(await queue.windowCount() == HealthIngestQueue.windowCap)

        // A relaunch sees the same rows without loading them all.
        let reopened = HealthIngestQueue(disk: disk)
        #expect(await reopened.depth() == total)
        #expect(await reopened.windowCount() <= HealthIngestQueue.windowCap)

        var delivered = Set<String>()
        while true {
            let batch = await reopened.nextBatch(
                limit: HealthIngestWire.maxBatchRecords,
                maxBytes: HealthIngestWire.maxBatchBytes
            )
            if batch.isEmpty { break }
            #expect(batch.count <= HealthIngestWire.maxBatchRecords)
            #expect(await reopened.windowCount() <= HealthIngestQueue.windowCap)
            let acks = batch.map { HealthIngestAck(type: $0.type, id: $0.id, status: .accepted, reason: nil) }
            _ = await reopened.resolve(batch: batch, acks: acks, transportFailed: false)
            for record in batch { delivered.insert(record.id) }
        }
        #expect(delivered.count == total)
        #expect(await reopened.depth() == 0)
    }

    @Test func anOversizedLegacyQueueFileIsSplitIntoSegmentsOnOpen() async throws {
        let disk = try makeDisk()
        let legacy = (0 ..< 2500).map { index -> HealthIngestQueuedRecord in
            let record = makeRecord(id: "legacy-\(index)", type: HealthIngestType.hrv)
            return HealthIngestQueuedRecord(
                record: record,
                bytes: 200,
                hash: "h\(index)",
                failures: 0,
                notBefore: Date(timeIntervalSince1970: 0)
            )
        }
        disk.saveQueue(legacy)
        let queue = HealthIngestQueue(disk: disk)
        #expect(await queue.depth() == 2500)
        #expect(await queue.windowCount() <= HealthIngestQueue.windowCap)
        #expect(disk.loadQueue().count <= HealthIngestQueue.windowCap)
        await queue.dropTypes([HealthIngestType.hrv])
        #expect(await queue.depth() == 0)
    }

    @Test func scheduleClocksUseHourMinuteWithLeadingZeros() {
        #expect(HealthIngestCanonicalJSON.clock(seconds: 0) == "00:00")
        #expect(HealthIngestCanonicalJSON.clock(seconds: 9 * 3600 + 30 * 60) == "09:30")
        #expect(HealthIngestCanonicalJSON.clock(start: "9:05:00", seconds: 0) == "09:05")
        #expect(HealthIngestCanonicalJSON.clock(hour: 0) == "00:00")
        #expect(HealthIngestWire.mappingVersion == 10)
        #expect(HealthIngestAck.acceptedRowCount([
            HealthIngestAck(type: "hrv", id: "1", status: .accepted),
            HealthIngestAck(type: "hrv", id: "2", status: .duplicate),
            HealthIngestAck(type: "hrv", id: "3", status: .rejected, reason: "payload.sdnnMs is required")
        ]) == 1)
        #expect(HealthIngestHealthKitReader.timeout(for: HealthIngestType.workout) == 90)
        #expect(HealthIngestHealthKitReader.timeout(for: HealthIngestType.heartRate) == 30)
        let error = NSError(
            domain: "HealthIngest",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Protected health data is unavailable"]
        )
        #expect(
            HealthIngestHealthKitReader
                .failureText(recordType: "workout", error: error) == "workout: Protected health data is unavailable"
        )
    }

    @Test func rejectLogKeepsTheLastTwoHundredAndClears() async throws {
        let disk = try makeDisk()
        let queue = HealthIngestQueue(disk: disk)
        for index in 0 ..< 205 {
            let record = makeRecord(
                id: "reject-\(index)",
                type: index.isMultiple(of: 2) ? HealthIngestType.loopCycle : HealthIngestType.profileSnapshot
            )
            #expect(await queue.enqueue([record]).queued == 1)
            let ack = HealthIngestAck(
                type: record.type,
                id: record.id,
                status: .rejected,
                reason: index.isMultiple(of: 2) ? "minPredBG out of range" : "schedule start",
                message: "detail \(index)"
            )
            _ = await queue.resolve(batch: [record], acks: [ack], transportFailed: false)
        }
        let summary = await queue.rejectionSummary()
        #expect(disk.loadRejectLog().events.count == 200)
        #expect(summary.groups.count == 2)
        let loop = try #require(summary.groups.first { $0.type == HealthIngestType.loopCycle })
        #expect(loop.count == 103)
        #expect(loop.message == "detail 204")
        #expect(await queue.rejectedCount() == 205)
        #expect(summary.groups.reduce(0) { $0 + $1.count } == 205)
        await queue.clearRejections()
        #expect(await queue.rejectedCount() == 0)
        #expect(disk.loadRejectLog().events.isEmpty)
        #expect(disk.loadRejectLog().reasons.isEmpty)
        #expect(await queue.rejectionSummary().groups.isEmpty)
    }

    @Test func rejectReasonsRemainAfterTheSampleBufferRollsOff() async throws {
        let disk = try makeDisk()
        let queue = HealthIngestQueue(disk: disk)
        for index in 0 ..< HealthIngestRejectLog.capacity {
            let record = makeRecord(id: "kcal-\(index)", type: HealthIngestType.activeEnergy)
            #expect(await queue.enqueue([record]).queued == 1)
            _ = await queue.resolve(
                batch: [record],
                acks: [HealthIngestAck(
                    type: record.type,
                    id: record.id,
                    status: .rejected,
                    reason: "payload.kcal is required",
                    message: "kcal missing"
                )],
                transportFailed: false
            )
        }
        for index in 0 ..< HealthIngestRejectLog.capacity {
            let record = makeRecord(id: "sdnn-\(index)", type: HealthIngestType.hrv)
            #expect(await queue.enqueue([record]).queued == 1)
            _ = await queue.resolve(
                batch: [record],
                acks: [HealthIngestAck(
                    type: record.type,
                    id: record.id,
                    status: .rejected,
                    reason: "payload.sdnnMs is required",
                    message: "sdnn missing"
                )],
                transportFailed: false
            )
        }
        let summary = await queue.rejectionSummary()
        #expect(disk.loadRejectLog().events.count == HealthIngestRejectLog.capacity)
        #expect(disk.loadRejectLog().events.allSatisfy { $0.type == HealthIngestType.hrv })
        let kcal = try #require(summary.groups.first { $0.reason == "payload.kcal is required" })
        #expect(kcal.count == HealthIngestRejectLog.capacity)
        #expect(kcal.message == "kcal missing")
        let rejected = await queue.rejectedCount()
        #expect(summary.groups.reduce(0) { $0 + $1.count } == rejected)
    }

    @Test func launchReconcileDropsTheStaleCounterWithoutAMappingBump() async throws {
        let disk = try makeDisk()
        disk.saveRejectedCount(15893)
        let orphaned = #"{"events":[],"counts":{"hrv\npayload.sdnnMs is required":15893}}"#
        try orphaned.write(to: disk.directory.appendingPathComponent("reject-log.json"), atomically: true, encoding: .utf8)
        let queue = HealthIngestQueue(disk: disk)
        #expect(await queue.rejectionSummary().groups.isEmpty)
        #expect(await queue.rejectedCount() == 0)
        await queue.reconcileRejectedCount()
        #expect(disk.loadRejectedCount() == 0)
        #expect(disk.loadRejectLog().reasons.isEmpty)
        #expect(disk.loadRejectLog().didMigrateLegacyCounts == false)
        let saved = try String(contentsOf: disk.directory.appendingPathComponent("reject-log.json"), encoding: .utf8)
        #expect(!saved.contains("\"counts\""))

        let visible = """
        {"events":[{"type":"hrv","reason":"payload.sdnnMs is required","message":"sdnn missing","at":"2026-01-01T00:00:00Z"}],"counts":{"hrv\\npayload.sdnnMs is required":4}}
        """
        try visible.write(to: disk.directory.appendingPathComponent("reject-log.json"), atomically: true, encoding: .utf8)
        disk.saveRejectedCount(15893)
        await queue.reconcileRejectedCount()
        let summary = await queue.rejectionSummary()
        let group = try #require(summary.groups.first)
        #expect(group.count == 4)
        #expect(group.reason == "payload.sdnnMs is required")
        let rejected = await queue.rejectedCount()
        #expect(summary.groups.reduce(0) { $0 + $1.count } == rejected)
        #expect(rejected == 4)
        #expect(disk.loadRejectedCount() == 4)
    }

    @Test func backfillProgressPersistsRestoresAndClears() throws {
        let disk = try makeDisk()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let stored = HealthIngestPersistedBackfill(
            days: 90,
            windowStart: start,
            rowsSent: 40,
            chosenDays: 90,
            active: true
        )
        disk.saveBackfillProgress(stored)
        #expect(disk.loadBackfillProgress() == stored)

        let restored = HealthIngestBackfillRestore.resolve(
            stored: disk.loadBackfillProgress(),
            pending: true,
            earliestCursor: start.addingTimeInterval(10 * 24 * 3600),
            now: start.addingTimeInterval(90 * 24 * 3600)
        )
        #expect(restored.active)
        #expect(restored.days == 90)
        #expect(restored.windowStart == start)
        #expect(restored.rowsSent == 40)
        #expect(restored.chosenDays == 90)

        let cleared = HealthIngestBackfillRestore.resolve(
            stored: stored,
            pending: false,
            earliestCursor: nil,
            now: start
        )
        #expect(!cleared.active)
        #expect(cleared.days == 0)
        #expect(cleared.rowsSent == 0)
        #expect(cleared.chosenDays == 90)
        disk.saveBackfillProgress(
            HealthIngestPersistedBackfill(
                days: cleared.days,
                windowStart: cleared.windowStart,
                rowsSent: cleared.rowsSent,
                chosenDays: cleared.chosenDays,
                active: cleared.active
            )
        )
        let loaded = try #require(disk.loadBackfillProgress())
        #expect(!loaded.active)
        #expect(loaded.rowsSent == 0)
        #expect(loaded.chosenDays == 90)
    }

    @Test func missingBackfillProgressUsesTheEarliestCursor() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        // 68 days unread means the pass has covered 22 days of a window that must be 90.
        let cursor = now.addingTimeInterval(-68 * 24 * 3600)
        let resolved = HealthIngestBackfillRestore.resolve(
            stored: nil,
            pending: true,
            earliestCursor: cursor,
            now: now
        )
        #expect(resolved.active)
        #expect(resolved.days == 90)
        #expect(resolved.rowsSent == 0)
        #expect(resolved.chosenDays == 90)
        let progress = HealthIngestBackfillProgress.measure(
            start: resolved.windowStart,
            frontier: cursor,
            days: resolved.days,
            rowsSent: resolved.rowsSent,
            phase: "Reading Health samples"
        )
        #expect(progress.day == 23)
        #expect(progress.days == 90)
        #expect(progress.fraction > 0)
        #expect(progress.fraction < 1)

        let recent = HealthIngestBackfillProgress.recover(
            earliestCursor: now.addingTimeInterval(-2 * 24 * 3600),
            now: now
        )
        #expect(recent.days == 3)
    }

    @Test func relaunchWithSavedBackfillPublishesTheWindowBeforeCursorsLoad() throws {
        let now = Date()
        let start = now.addingTimeInterval(-90 * 24 * 3600)
        let cursor = now.addingTimeInterval(-68 * 24 * 3600)
        let status = try relaunchStatus(
            stored: HealthIngestPersistedBackfill(
                days: 90,
                windowStart: start,
                rowsSent: 1240,
                chosenDays: 7,
                active: true
            ),
            cursor: cursor
        )
        let progress = try #require(status.backfill)
        #expect(status.backfillRunning)
        #expect(progress.days == 90)
        #expect(progress.day == 23)
        #expect(progress.rowsSent == 1240)
        #expect(progress.fraction > 0.2)
        #expect(progress.fraction < 0.3)
    }

    @Test func relaunchWithoutSavedBackfillRecoversTheWindowFromCursors() throws {
        let cursor = Date().addingTimeInterval(-68 * 24 * 3600)
        let missing = try relaunchStatus(stored: nil, cursor: cursor)
        try expectRecoveredNinetyDayWindow(missing)

        let inactive = try relaunchStatus(
            stored: HealthIngestPersistedBackfill(
                days: 0,
                windowStart: Date(timeIntervalSince1970: 0),
                rowsSent: 0,
                chosenDays: 7,
                active: false
            ),
            cursor: cursor
        )
        try expectRecoveredNinetyDayWindow(inactive)
    }

    private func expectRecoveredNinetyDayWindow(_ status: HealthIngestStatus) throws {
        let progress = try #require(status.backfill)
        #expect(status.backfillRunning)
        #expect(progress.days == 90)
        // The cursor is 68 days before the test's clock. Recovery uses a slightly later
        // "now", so the covered span is just under 22 days (day 22) or exactly 22 (day 23).
        #expect(progress.day == 22 || progress.day == 23)
        #expect(progress.fraction > 0.2)
        #expect(progress.fraction < 0.3)
    }

    /// Fresh uploader and reader over on-disk cursors. The reader is not loaded first.
    private func relaunchStatus(stored: HealthIngestPersistedBackfill?, cursor: Date) throws -> HealthIngestStatus {
        let disk = try makeDisk()
        if let stored {
            disk.saveBackfillProgress(stored)
        }
        disk.saveCursors([HealthIngestType.heartRate: cursor])
        disk.saveBackfillState(
            HealthIngestBackfillStateFile(
                version: HealthIngestBackfillStateMigration.currentVersion,
                types: [
                    HealthIngestType.heartRate: HealthIngestTypeBackfillState(
                        cursor: cursor,
                        lastPageSize: nil,
                        lastErrorCode: nil,
                        completed: false
                    )
                ]
            )
        )
        var preferences = HealthIngestPreferences.initial
        preferences.enabled = true
        preferences.baseURL = "https://example.ts.net"
        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: preferences)
        return uploader.publishRelaunchStatus()
    }

    @Test func freshBackfillReadsAsDayOneUntilTheCursorMoves() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let untouched = HealthIngestBackfillProgress.frontier(start: start, cursor: nil, resume: nil)
        let fresh = HealthIngestBackfillProgress.measure(
            start: start,
            frontier: untouched,
            days: 90,
            rowsSent: 0,
            phase: "Reading Health samples"
        )
        #expect(untouched == start)
        #expect(fresh.day == 1)
        #expect(fresh.days == 90)
        #expect(fresh.rowsSent == 0)
        #expect(fresh.fraction == 0)

        let day23 = start.addingTimeInterval(22 * 24 * 3600)
        let reading = HealthIngestBackfillProgress.measure(
            start: start,
            frontier: HealthIngestBackfillProgress.frontier(start: start, cursor: day23, resume: nil),
            days: 90,
            rowsSent: 1240,
            phase: "Reading Health samples"
        )
        #expect(reading.day == 23)
        #expect(reading.rowsSent == 1240)

        let finishedAt = start.addingTimeInterval(90 * 24 * 3600)
        let finished = HealthIngestBackfillProgress.measure(
            start: start,
            frontier: HealthIngestBackfillProgress.frontier(start: start, cursor: finishedAt, resume: nil),
            days: 90,
            rowsSent: 4000,
            phase: "Reading Health samples"
        )
        #expect(finished.day == 90)
        #expect(finished.fraction == 1)
    }

    @Test func diabetesItemsLeaveAheadOfAHealthKitBackfill() async throws {
        let disk = try makeDisk()
        let queue = HealthIngestQueue(disk: disk)
        let total = 1200
        var sent = 0
        while sent < total {
            let upper = min(sent + 400, total)
            let records = (sent ..< upper).map { makeRecord(id: "hr-\($0)", type: HealthIngestType.heartRate) }
            #expect(await queue.enqueue(records).queued == records.count)
            sent = upper
        }
        let recent = [
            makeRecord(id: "glucose-now", type: HealthIngestType.glucose),
            makeRecord(id: "loop-now", type: HealthIngestType.loopCycle),
            makeRecord(id: "bolus-now", type: HealthIngestType.bolus),
            makeRecord(id: "carbs-now", type: HealthIngestType.carbs),
            makeRecord(id: "basal-now", type: HealthIngestType.tempBasal)
        ]
        #expect(await queue.enqueue(recent).queued == recent.count)
        #expect(await queue.regularDepth() == total)
        #expect(await queue.priorityDepth() == recent.count)
        #expect(await queue.windowCount() <= HealthIngestQueue.windowCap)

        let batch = await queue.nextBatch(limit: HealthIngestWire.maxBatchRecords, maxBytes: HealthIngestWire.maxBatchBytes)
        #expect(Array(batch.prefix(recent.count)).map(\.id) == recent.map(\.id))
        #expect(batch.count > recent.count)
        #expect(batch[recent.count].type == HealthIngestType.heartRate)

        let acks = recent.map { HealthIngestAck(type: $0.type, id: $0.id, status: .accepted) }
        _ = await queue.resolve(batch: recent, acks: acks, transportFailed: false)
        #expect(await queue.priorityDepth() == 0)
        #expect(await queue.regularDepth() == total)
        let next = await queue.nextBatch(limit: 1, maxBytes: 1_000_000)
        #expect(next.first?.type == HealthIngestType.heartRate)
    }

    @Test func diabetesReadIsNotSkippedWhenHealthKitBacklogIsAtHighWater() async throws {
        let disk = try makeDisk()
        let queue = HealthIngestQueue(disk: disk)
        let backlog = (0 ..< 40).map { makeRecord(id: "hr-\($0)", type: HealthIngestType.heartRate) }
        #expect(await queue.enqueue(backlog).queued == backlog.count)
        let highWater = await queue.regularDepth()
        #expect(highWater == backlog.count)
        let open = HealthIngestReadGate.decide(
            healthKitDepth: highWater,
            priorityDepth: await queue.priorityDepth(),
            highWater: highWater,
            throttled: false
        )
        #expect(open.readDiabetes)
        #expect(!open.readHealthKit)

        let under = HealthIngestReadGate.decide(
            healthKitDepth: highWater,
            priorityDepth: 0,
            highWater: highWater + 1,
            throttled: false
        )
        #expect(under.readDiabetes)
        #expect(under.readHealthKit)

        let capped = HealthIngestReadGate.decide(
            healthKitDepth: 0,
            priorityDepth: HealthIngestReadGate.priorityCap,
            highWater: highWater,
            throttled: false
        )
        #expect(!capped.readDiabetes)
        #expect(capped.readHealthKit)

        let background = HealthIngestReadGate.decide(
            healthKitDepth: 0,
            priorityDepth: 0,
            highWater: highWater,
            throttled: true
        )
        #expect(!background.readDiabetes)
        #expect(background.readHealthKit)
    }

    @Test func healthReadsContinueWhileTheTrioFlushIsFailingAndStayUnderTheCap() {
        #expect(HealthIngestBacklog.foregroundHighWater == 6000)
        #expect(HealthIngestBacklog.backgroundHighWater == 1500)
        #expect(HealthIngestReadGate.priorityCap == 2000)

        let outage = HealthIngestCollectPolicy.decide(
            HealthIngestCollectPolicy.Input(
                trioFlushFailed: true,
                trioRowsWaiting: true,
                healthKitDepth: 0,
                highWater: HealthIngestBacklog.foregroundHighWater
            )
        )
        #expect(outage.readHealthKit)
        #expect(!outage.flushQueuedHealth)

        let underBackgroundCap = HealthIngestCollectPolicy.decide(
            HealthIngestCollectPolicy.Input(
                trioFlushFailed: true,
                trioRowsWaiting: false,
                healthKitDepth: HealthIngestBacklog.backgroundHighWater - 1,
                highWater: HealthIngestBacklog.backgroundHighWater
            )
        )
        #expect(underBackgroundCap.readHealthKit)
        let backgroundFull = HealthIngestCollectPolicy.decide(
            HealthIngestCollectPolicy.Input(
                trioFlushFailed: true,
                trioRowsWaiting: false,
                healthKitDepth: HealthIngestBacklog.backgroundHighWater,
                highWater: HealthIngestBacklog.backgroundHighWater
            )
        )
        #expect(!backgroundFull.readHealthKit)
        #expect(!backgroundFull.flushQueuedHealth)

        let foregroundFull = HealthIngestCollectPolicy.decide(
            HealthIngestCollectPolicy.Input(
                trioFlushFailed: true,
                trioRowsWaiting: true,
                healthKitDepth: HealthIngestBacklog.foregroundHighWater,
                highWater: HealthIngestBacklog.foregroundHighWater
            )
        )
        #expect(!foregroundFull.readHealthKit)

        let trioFirst = HealthIngestCollectPolicy.decide(
            HealthIngestCollectPolicy.Input(
                trioFlushFailed: false,
                trioRowsWaiting: true,
                healthKitDepth: 0,
                highWater: HealthIngestBacklog.foregroundHighWater
            )
        )
        #expect(!trioFirst.readHealthKit)
        #expect(!trioFirst.flushQueuedHealth)

        let caughtUp = HealthIngestCollectPolicy.decide(
            HealthIngestCollectPolicy.Input(
                trioFlushFailed: false,
                trioRowsWaiting: false,
                healthKitDepth: HealthIngestBacklog.foregroundHighWater,
                highWater: HealthIngestBacklog.foregroundHighWater
            )
        )
        #expect(!caughtUp.readHealthKit)
        #expect(caughtUp.flushQueuedHealth)
    }

    @Test func historyPhaseWaitsForTheServerUntilHealthKitIsRead() throws {
        #expect(
            HealthIngestBackfillPhase.label(uploadsFailing: true, healthKitReadHappened: false)
                == HealthIngestBackfillPhase.waitingForServer
        )
        #expect(
            HealthIngestBackfillPhase.label(uploadsFailing: true, healthKitReadHappened: true)
                == HealthIngestBackfillPhase.readingHealthSamples
        )
        #expect(
            HealthIngestBackfillPhase.label(uploadsFailing: false, healthKitReadHappened: false)
                == HealthIngestBackfillPhase.readingHealthSamples
        )
        #expect(HealthIngestBackfillPhase.uploadsAreFailing(kind: .unreachable))
        #expect(HealthIngestBackfillPhase.uploadsAreFailing(kind: .http))
        #expect(HealthIngestBackfillPhase.uploadsAreFailing(kind: .unreadableResponse))
        #expect(!HealthIngestBackfillPhase.uploadsAreFailing(kind: .paused))
        #expect(!HealthIngestBackfillPhase.uploadsAreFailing(kind: .tokenRejected))
        #expect(!HealthIngestBackfillPhase.uploadsAreFailing(kind: .read))
        #expect(!HealthIngestBackfillPhase.uploadsAreFailing(kind: nil))
        #expect(!HealthIngestBackfillPhase.uploadsAreFailing(kind: .read))

        var preferences = HealthIngestPreferences.initial
        preferences.enabled = true
        let disk = try makeDisk()
        disk.saveAnchors([HealthIngestType.heartRate: try archivedAnchor(6)])
        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: preferences)
        uploader.startRequestedHorizonBackfill()
        #expect(uploader.currentSnapshot().backfill?.phase == HealthIngestBackfillPhase.readingHealthSamples)

        uploader.applyHealthReadResult(
            attempted: false,
            failures: [HealthIngestFailure(kind: .unreachable, message: "Could not reach the server (code -1009).")]
        )
        #expect(uploader.currentSnapshot().backfill?.phase == HealthIngestBackfillPhase.waitingForServer)
        #expect(uploader.currentSnapshot().stateTitle == "Backfilling")

        uploader.setHealthKitReadHappened(true)
        #expect(uploader.currentSnapshot().backfill?.phase == HealthIngestBackfillPhase.readingHealthSamples)

        let pausedDisk = try makeDisk()
        pausedDisk.saveAnchors([HealthIngestType.heartRate: try archivedAnchor(7)])
        let paused = HealthIngestUploader(relaunchFrom: pausedDisk, preferences: preferences)
        paused.startRequestedHorizonBackfill()
        paused.applyHealthReadResult(
            attempted: false,
            failures: [HealthIngestFailure(kind: .paused, message: HealthIngestStatus.pausedUntilUnlock)]
        )
        #expect(paused.currentSnapshot().backfill?.phase == HealthIngestBackfillPhase.readingHealthSamples)
        #expect(paused.currentSnapshot().lastError == HealthIngestStatus.pausedUntilUnlock)
    }

    @Test func satisfiedNetworkPathWakesTheUploader() throws {
        #expect(HealthIngestConnectivity.shouldWake(.satisfied))
        #expect(!HealthIngestConnectivity.shouldWake(.unsatisfied))
        #expect(!HealthIngestConnectivity.shouldWake(.requiresConnection))
        let uploader = HealthIngestUploader(relaunchFrom: try makeDisk(), preferences: .initial)
        #expect(uploader.networkWakeCount == 0)
        uploader.noteNetworkPath(satisfied: HealthIngestConnectivity.shouldWake(.unsatisfied))
        #expect(uploader.networkWakeCount == 0)
        uploader.noteNetworkPath(satisfied: HealthIngestConnectivity.shouldWake(.requiresConnection))
        #expect(uploader.networkWakeCount == 0)
        uploader.noteNetworkPath(satisfied: HealthIngestConnectivity.shouldWake(.satisfied))
        #expect(uploader.networkWakeCount == 1)
        uploader.noteNetworkPath(satisfied: true)
        #expect(uploader.networkWakeCount == 2)
    }

    @Test func priorityLaneSurvivesRestart() async throws {
        let disk = try makeDisk()
        let queue = HealthIngestQueue(disk: disk)
        let heart = (0 ..< 8).map { makeRecord(id: "hr-\($0)", type: HealthIngestType.heartRate) }
        let diabetes = [
            makeRecord(id: "glucose-1", type: HealthIngestType.glucose),
            makeRecord(id: "bolus-1", type: HealthIngestType.bolus),
            makeRecord(id: "carbs-1", type: HealthIngestType.carbs),
            makeRecord(id: "loop-1", type: HealthIngestType.loopCycle),
            makeRecord(id: "basal-1", type: HealthIngestType.tempBasal)
        ]
        #expect(await queue.enqueue(heart).queued == heart.count)
        #expect(await queue.enqueue(diabetes).queued == diabetes.count)

        let stored = disk.loadQueue(named: "priority.json")
        #expect(stored.map(\.record.id) == diabetes.map(\.id))
        #expect(stored.map(\.record.type) == diabetes.map(\.type))

        let reloaded = HealthIngestQueue(disk: disk)
        #expect(await reloaded.priorityDepth() == diabetes.count)
        #expect(await reloaded.regularDepth() == heart.count)
        #expect(await reloaded.depth() == heart.count + diabetes.count)
        let batch = await reloaded.nextBatch(limit: 20, maxBytes: 1_000_000)
        #expect(Array(batch.prefix(diabetes.count)).map(\.id) == diabetes.map(\.id))
        #expect(Array(batch.prefix(diabetes.count)).map(\.type) == diabetes.map(\.type))
        #expect(batch.map(\.id).contains("hr-0"))
    }

    @Test func legacyQueueMigratesOntoThePriorityLaneWithoutLoss() async throws {
        let disk = try makeDisk()
        let windowCount = HealthIngestQueue.windowCap / 2
        var window: [HealthIngestQueuedRecord] = []
        var segment: [HealthIngestQueuedRecord] = []
        var expectedPriority: [String] = []
        var expectedRegular: [String] = []
        for index in 0 ..< windowCount {
            let priority = index.isMultiple(of: 5)
            let type = priority ? HealthIngestType.glucose : HealthIngestType.heartRate
            let id = priority ? "glucose-\(index)" : "hr-\(index)"
            window.append(queued(id: id, type: type, hash: "w\(index)"))
            if priority { expectedPriority.append(id) } else { expectedRegular.append(id) }
        }
        for index in 0 ..< 80 {
            let priority = index.isMultiple(of: 2)
            let type = priority ? HealthIngestType.bolus : HealthIngestType.hrv
            let id = priority ? "bolus-\(index)" : "hrv-\(index)"
            segment.append(queued(id: id, type: type, hash: "s\(index)"))
            if priority { expectedPriority.append(id) } else { expectedRegular.append(id) }
        }
        disk.saveQueue(window)
        disk.saveSpillSegment(1, segment)
        disk.saveSpillManifest(HealthIngestSpillManifest(segments: [.init(id: 1, count: segment.count)], nextID: 2))
        #expect(!disk.loadPriorityMigrated())

        let queue = HealthIngestQueue(disk: disk)
        let total = window.count + segment.count
        #expect(await queue.depth() == total)
        #expect(await queue.priorityDepth() == expectedPriority.count)
        #expect(await queue.regularDepth() == expectedRegular.count)
        #expect(disk.loadPriorityMigrated())
        #expect(disk.loadQueue().allSatisfy { !HealthIngestType.isPriorityLane($0.record.type) })
        let manifest = disk.loadSpillManifest()
        for part in manifest.segments {
            let rows = disk.loadSpillSegment(part.id)
            #expect(rows.allSatisfy { !HealthIngestType.isPriorityLane($0.record.type) })
        }

        let reloaded = HealthIngestQueue(disk: disk)
        #expect(await reloaded.depth() == total)
        #expect(await reloaded.priorityDepth() == expectedPriority.count)
        var delivered: [String] = []
        while delivered.count < total {
            let batch = await reloaded.nextBatch(
                limit: HealthIngestWire.maxBatchRecords,
                maxBytes: HealthIngestWire.maxBatchBytes
            )
            if batch.isEmpty { break }
            delivered.append(contentsOf: batch.map(\.id))
            let acks = batch.map { HealthIngestAck(type: $0.type, id: $0.id, status: .accepted) }
            _ = await reloaded.resolve(batch: batch, acks: acks, transportFailed: false)
        }
        #expect(delivered == expectedPriority + expectedRegular)
        #expect(await reloaded.depth() == 0)
    }

    @Test func automaticSmbUnitsStayOnDevNearestDouble() {
        let small = Decimal(string: "0.03")!
        let smallUnits = HealthIngestAutomaticBolus.units(NSDecimalNumber(decimal: small))
        #expect(smallUnits == small.nearestDouble)
        #expect(smallUnits > 0)
        #expect(smallUnits < 0.05)

        let seven = Decimal(string: "0.07")!
        let sevenUnits = HealthIngestAutomaticBolus.units(NSDecimalNumber(decimal: seven))
        #expect(sevenUnits == 0.07)
        #expect(sevenUnits == seven.nearestDouble)
    }

    @Test func therapyRecordsMatchTheServerContract() throws {
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        let decisionId = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let eaten = at.addingTimeInterval(-120)
        let decision = HealthIngestTherapy.decisionRecord(
            decisionId: decisionId,
            at: at,
            source: "phone",
            report: therapyReport(simulatedCob: 18, at: at),
            fat: 10,
            protein: 20,
            enteredUnits: 2,
            external: false,
            skipped: false,
            carbEntryId: "22222222-2222-4222-8222-222222222222",
            carbEntryEatenAt: eaten
        )
        #expect(decision.type == HealthIngestType.bolusDecision)
        #expect(decision.id == decisionId.uuidString)
        #expect(!decision.id.contains(":"))
        #expect(decision.start == at)
        let payload = try wirePayload(decision)
        #expect(payload["source"] as? String == "phone")
        #expect(payload["timestamp"] as? String == HealthIngestTime.string(from: at))
        let inputs = try #require(payload["inputs"] as? [String: Any])
        #expect(inputs["cobSimulated"] is NSNumber)
        #expect((inputs["cobSimulated"] as? NSNumber)?.doubleValue == 18)
        #expect(!(inputs["cobSimulated"] is Bool))
        #expect((inputs["cob"] as? NSNumber)?.doubleValue == 15)
        #expect(inputs["bgMgdl"] as? NSNumber != nil)
        #expect(inputs["fattyMeal"] as? Bool == true)
        #expect(inputs["superBolusFactor"] == nil)
        let action = try #require(payload["action"] as? [String: Any])
        #expect(action["outcome"] as? String == "reduced")
        #expect(action["external"] as? Bool == false)
        let text = try wireText(decision)
        #expect(!text.contains("\"cobSimulated\":true"))
        #expect(!text.contains("\"cobSimulated\":false"))

        let withoutSimulation = HealthIngestTherapy.decisionRecord(
            decisionId: decisionId,
            at: at,
            source: "watch",
            report: therapyReport(simulatedCob: nil, at: at),
            fat: 0,
            protein: 0,
            enteredUnits: 0,
            external: false,
            skipped: true,
            carbEntryId: nil,
            carbEntryEatenAt: nil
        )
        let skippedInputs = try #require(try wirePayload(withoutSimulation)["inputs"] as? [String: Any])
        #expect(skippedInputs["cobSimulated"] == nil)
        let skippedAction = try #require(try wirePayload(withoutSimulation)["action"] as? [String: Any])
        #expect(skippedAction["outcome"] as? String == "skipped")

        let tooMuch = HealthIngestTherapy.decisionRecord(
            decisionId: decisionId,
            at: at,
            source: "remote",
            report: therapyReport(simulatedCob: 2500, at: at),
            fat: 0,
            protein: 0,
            enteredUnits: 1,
            external: true,
            skipped: false,
            carbEntryId: nil,
            carbEntryEatenAt: nil
        )
        let remoteInputs = try #require(try wirePayload(tooMuch)["inputs"] as? [String: Any])
        #expect(remoteInputs["cobSimulated"] == nil)

        let failure = HealthIngestTherapy.failureRecord(
            at: at,
            requestedUnits: 2,
            source: "watch",
            reason: "pump_error",
            message: "example pump busy https://example.invalid/path 11111111-1111-4111-8111-111111111111",
            decisionId: decisionId
        )
        let failurePayload = try wirePayload(failure)
        #expect(failurePayload["reason"] as? String == "pump_error")
        #expect(failurePayload["source"] as? String == "watch")
        #expect(failurePayload["decisionId"] as? String == decisionId.uuidString)
        let message = try #require(failurePayload["message"] as? String)
        #expect(!message.contains("http"))
        #expect(!message.contains("11111111"))

        let cgm = HealthIngestTherapy.cgmRecord(at: at, kind: "warmup_end", message: "example sensor ready")
        let cgmPayload = try wirePayload(cgm)
        #expect(cgmPayload["kind"] as? String == "warmup_end")
        #expect(cgm.id.hasPrefix("cgm-event:"))
        #expect(!cgm.id.contains("serial"))
        #expect(HealthIngestCGM.kind(type: "sensorIssue", errorCode: "warmup", fatal: false) == "warmup_start")
        #expect(HealthIngestCGM.kind(type: "sensorIssue", errorCode: "expired", fatal: false) == "sensor_expired")
        #expect(HealthIngestCGM.kind(type: "sensorIssue", errorCode: "sensorFailed", fatal: true) == "sensor_failed")
        #expect(HealthIngestCGM.kind(type: "sensorStart", errorCode: nil, fatal: false) == "sensor_start")
        #expect(HealthIngestCGM.kind(type: "calibration", errorCode: nil, fatal: false) == "calibration")
        #expect(HealthIngestCGM.kind(type: "transmitterStart", errorCode: nil, fatal: false) == nil)
        #expect(HealthIngestCGM.kind(type: "sensorEnd", errorCode: nil, fatal: false) == "sensor_end")
        #expect(HealthIngestCGM.issueKind(code: "temporarySensorIssue", fatal: false) == "temporary_issue")
        #expect(HealthIngestCGM.issueKind(code: "sessionEnded", fatal: false) == "sensor_end")
        #expect(HealthIngestCGM.issueKind(code: "known(sensorFailed)", fatal: false) == "other")
        #expect(HealthIngestCGM.issueKind(code: "sensorFailed", fatal: true) == "sensor_failed")

        let loop = HealthIngestTherapy.loopFields(
            glucoseMgdl: 121,
            eventualBg: 110,
            recommendedBolus: nil,
            targetMgdl: 100,
            thresholdMgdl: 70,
            carbsRequired: 0,
            crUsed: 10
        )
        #expect(loop["glucoseMgdl"] != nil)
        // Values are optional, so a nil bolus is stored as `.some(nil)`. Flatten before comparing.
        #expect(loop["recommendedBolus"] ?? nil == nil)
        #expect(loop["crUsed"] != nil)
        #expect(HealthIngestTherapy.loopFields(
            glucoseMgdl: 5000,
            eventualBg: nil,
            recommendedBolus: -1,
            targetMgdl: 5,
            thresholdMgdl: nil,
            carbsRequired: nil,
            crUsed: nil
        ).values.allSatisfy { $0 == nil })

        #expect(HealthIngestTherapy.pumpKind(eventType: "PumpAlarm", alarmKind: "occlusion") == "alarm")
        #expect(HealthIngestTherapy.pumpKind(eventType: "PumpAlarm", alarmKind: "low_insulin") == "alert")
        #expect(HealthIngestTherapy.usableReservoir(0xDEAD_BEEF) == nil)
        #expect(HealthIngestTherapy.usableReservoir(80) == 80)
        #expect(HealthIngestTherapy.bolusOutcome(recommended: 2.5, entered: 2, skipped: false) == "reduced")
        #expect(HealthIngestTherapy.authenticationFailureReason(LAError(.userCancel)) == "cancelled")
        #expect(HealthIngestTherapy.authenticationFailureReason(LAError(.authenticationFailed)) == "auth_failed")
    }

    @Test func therapyQueueDrainsDecisionsAndSkipsAutomaticFailures() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ingest-therapy-\(UUID().uuidString)", isDirectory: true)
        HealthIngestTherapy.useTestDirectory(directory)
        defer { HealthIngestTherapy.useTestDirectory(nil) }
        let at = Date(timeIntervalSince1970: 1_700_000_100)
        let decisionId = UUID()
        HealthIngestTherapy.storeDecision(
            decisionId: decisionId,
            at: at,
            source: "phone",
            report: therapyReport(simulatedCob: 12, at: at),
            fat: 0,
            protein: 0,
            enteredUnits: 1,
            external: false,
            skipped: false,
            carbEntryId: nil,
            carbEntryEatenAt: nil
        )
        HealthIngestTherapy.storeFailure(
            at: at,
            requestedUnits: 1,
            source: "automatic",
            reason: "pump_error",
            message: "not a user bolus",
            decisionId: nil
        )
        HealthIngestTherapy.storeCGMEvent(at: at, kind: "sensor_start", message: nil)
        let carbId = UUID()
        HealthIngestTherapy.noteCarbEntered(id: carbId, at: at)
        HealthIngestTherapy.noteCarbEdited(previousID: carbId, newID: carbId, at: at.addingTimeInterval(60))
        let times = HealthIngestTherapy.carbTimes(id: carbId.uuidString)
        #expect(times.enteredAt == at)
        #expect(times.editedAt == at.addingTimeInterval(60))
        let drained = HealthIngestTherapy.drain(preferences: .initial)
        #expect(drained.contains { $0.type == HealthIngestType.bolusDecision && $0.id == decisionId.uuidString })
        #expect(drained.contains { $0.type == HealthIngestType.cgmEvent })
        #expect(!drained.contains { $0.type == HealthIngestType.bolusFailure })
        #expect(HealthIngestTherapy.drain(preferences: .initial).isEmpty)
    }

    @Test func therapyFileLoadDoesNotBlockAndMergesTheRecord() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ingest-load-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            HealthIngestTherapy.beforeDiskRead = nil
            HealthIngestTherapy.afterLoad = nil
            HealthIngestTherapy.useTestDirectory(nil)
            try? FileManager.default.removeItem(at: directory)
        }

        let seeded = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        let json = """
        {"\(seeded)":{"enteredAt":"2026-01-02T03:04:05.000Z"}}
        """
        try json.write(to: directory.appendingPathComponent("carb-times.json"), atomically: true, encoding: .utf8)
        HealthIngestTherapy.useTestDirectory(directory)

        final class LoadSignal: @unchecked Sendable {
            private let condition = NSCondition()
            private var loaded = false

            func mark() {
                condition.lock()
                loaded = true
                condition.broadcast()
                condition.unlock()
            }

            func wait(seconds: TimeInterval) -> Bool {
                condition.lock()
                defer { condition.unlock() }
                let deadline = Date().addingTimeInterval(seconds)
                while !loaded {
                    if !condition.wait(until: deadline) {
                        break
                    }
                }
                return loaded
            }
        }
        let signal = LoadSignal()
        // Holds the file queue so the caller must return before the read finishes.
        HealthIngestTherapy.beforeDiskRead = {
            Thread.sleep(forTimeInterval: 0.8)
        }
        HealthIngestTherapy.afterLoad = {
            signal.mark()
        }

        let fresh = UUID()
        let entered = Date(timeIntervalSince1970: 1_700_000_100)
        let started = Date()
        HealthIngestTherapy.noteCarbEntered(id: fresh, at: entered)
        #expect(Date().timeIntervalSince(started) < 0.3)
        #expect(HealthIngestTherapy.carbTimes(id: fresh.uuidString).enteredAt == entered)
        #expect(HealthIngestTherapy.carbTimes(id: seeded).enteredAt == nil)

        // The read is a utility-QoS block, and the hook above stalls it. A busy
        // CI simulator can leave that block unscheduled for well past a few
        // seconds, so wait on afterLoad with room for that delay.
        #expect(signal.wait(seconds: 30))
        #expect(HealthIngestTherapy.carbTimes(id: seeded).enteredAt != nil)
        #expect(HealthIngestTherapy.carbTimes(id: fresh.uuidString).enteredAt == entered)
    }

    private func therapyReport(simulatedCob: Int16?, at: Date) -> BolusCalculationReport {
        BolusCalculationReport(
            input: CalculationInput(
                carbs: 40,
                currentBG: 121,
                deltaBG: 8,
                target: 110,
                isf: 50,
                carbRatio: 10,
                iob: 1.2,
                cob: simulatedCob ?? 15,
                useFattyMealCorrectionFactor: true,
                fattyMealFactor: 1.2,
                useSuperBolus: false,
                sweetMealFactor: 0,
                basal: 0.9,
                fraction: 0.8,
                maxBolus: 8,
                maxIOB: 10,
                maxCOB: 120,
                minPredBG: 95,
                lastLoopDate: at.addingTimeInterval(-90)
            ),
            result: CalculationResult(
                insulinCalculated: 2.5,
                factoredInsulin: 2.5,
                wholeCalc: 3.1,
                iobInsulinReduction: -1.2,
                superBolusInsulin: 0,
                targetDifference: 11,
                targetDifferenceInsulin: 0.2,
                fifteenMinutesInsulin: 0.1,
                wholeCob: 55,
                wholeCobInsulin: 4
            ),
            loopCob: 15,
            simulatedCob: simulatedCob,
            enteredCarbs: 40,
            backdated: false
        )
    }

    private func queued(id: String, type: String, hash: String) -> HealthIngestQueuedRecord {
        HealthIngestQueuedRecord(
            record: makeRecord(id: id, type: type),
            bytes: 200,
            hash: hash,
            failures: 0,
            notBefore: Date(timeIntervalSince1970: 0)
        )
    }

    private func archivedAnchor(_ value: Int) throws -> Data {
        try NSKeyedArchiver.archivedData(
            withRootObject: HKQueryAnchor(fromValue: value),
            requiringSecureCoding: true
        )
    }

    private func unarchivedAnchor(_ data: Data?) throws -> HKQueryAnchor? {
        guard let data else { return nil }
        return try NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data)
    }

    private func heartOnlyPreferences() -> HealthIngestPreferences {
        var categories: [String: Bool] = [:]
        for category in HealthIngestCategory.allCases {
            categories[category.rawValue] = category == .heart
        }
        return HealthIngestPreferences(
            enabled: true,
            baseURL: "",
            deviceID: HealthIngestWire.defaultDeviceID,
            categories: categories
        )
    }

    private func makeDisk() throws -> HealthIngestDisk {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ingest-\(UUID().uuidString)", isDirectory: true)
        return try HealthIngestDisk(directory: directory)
    }

    @Test func glucosePayloadKeepsDirectionAndAddsTrendRateAndSensor() throws {
        let payload = try wirePayload(HealthIngestRecord(
            type: HealthIngestType.glucose,
            id: "cgm:test:1",
            start: Date(timeIntervalSince1970: 1_700_000_000),
            end: nil,
            tz: "UTC",
            payload: HealthIngestDiabetesAdapter.glucosePayload(
                mgdl: 110,
                direction: "FortyFiveUp",
                manual: false,
                smoothedMgdl: nil,
                trendRate: 1.25,
                sensor: "DXCM1A",
                source: "dexcom"
            )
        ))
        #expect(payload["direction"] as? String == "FortyFiveUp")
        #expect(payload["trend"] as? String == "FortyFiveUp")
        #expect((payload["trendRate"] as? NSNumber)?.doubleValue == 1.25)
        #expect(payload["sensor"] as? String == "DXCM1A")
        #expect(payload["source"] as? String == "dexcom")

        let wild = HealthIngestDiabetesAdapter.glucosePayload(
            mgdl: 110,
            direction: "Flat",
            manual: false,
            smoothedMgdl: nil,
            trendRate: 40,
            sensor: "1234"
        )
        let wildPayload = try wirePayload(HealthIngestRecord(
            type: HealthIngestType.glucose,
            id: "cgm:test:2",
            start: Date(timeIntervalSince1970: 1_700_000_000),
            end: nil,
            tz: "UTC",
            payload: wild
        ))
        #expect(wildPayload["trend"] as? String == "Flat")
        #expect(wildPayload["trendRate"] == nil)
        #expect(wildPayload["sensor"] == nil)
        #expect(HealthIngestLiveCGM.acceptedSensor("1234") == nil)
        #expect(HealthIngestLiveCGM.acceptedSensor("DXCM1A") == "DXCM1A")
    }

    @Test func liveG7SnapshotRecordsSessionTrendAndCalibrationWithoutSecrets() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ingest-cgm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        HealthIngestTherapy.useTestDirectory(directory)
        defer {
            HealthIngestTherapy.useTestDirectory(nil)
            HealthIngestLiveCGM.discardCachedStore()
        }

        let activated = Date(timeIntervalSince1970: 1_700_000_000)
        let reading = activated.addingTimeInterval(3600)
        var snapshot = HealthIngestCGMSnapshot(
            sensor: "DXCM1A",
            activatedAt: activated,
            readingAt: reading,
            trendRateMgdlPerMin: -0.4,
            algorithmState: "warmup",
            algorithmKind: "warmup_start",
            glucoseIsReliable: false,
            suspectedSessionEndAt: nil,
            calibration: nil,
            previous: HealthIngestCGMSnapshot.EndedSensor(
                sensor: "DXCM0Z",
                activatedAt: activated.addingTimeInterval(-86400),
                endedAt: activated,
                endReason: "replaced",
                failureMessage: nil
            )
        )
        let first = HealthIngestLiveCGM.observe(snapshot)
        let kinds = try eventKinds(first)
        #expect(kinds.contains("sensor_start"))
        #expect(kinds.contains("sensor_replaced"))
        #expect(kinds.contains("warmup_start"))
        let replaced = try #require(first.first { record in
            ((try? wirePayload(record))?["kind"] as? String) == "sensor_replaced"
        })
        let replacedPayload = try wirePayload(replaced)
        #expect(replacedPayload["endReason"] as? String == "replaced")
        #expect(replacedPayload["sensor"] as? String == "DXCM0Z")
        #expect(HealthIngestLiveCGM.observe(snapshot).isEmpty)

        snapshot.glucoseIsReliable = true
        snapshot.algorithmState = "ok"
        snapshot.readingAt = reading.addingTimeInterval(300)
        snapshot.suspectedSessionEndAt = reading.addingTimeInterval(600)
        snapshot.calibration = HealthIngestCGMSnapshot.Calibration(
            meterMgdl: 142,
            enteredAt: reading.addingTimeInterval(120),
            outcome: "accepted"
        )
        let next = HealthIngestLiveCGM.observe(snapshot)
        let nextKinds = try eventKinds(next)
        #expect(nextKinds.contains("warmup_end"))
        #expect(nextKinds.contains("signal_loss"))
        #expect(nextKinds.contains("calibration"))
        let calibration = try #require(next.first { record in
            ((try? wirePayload(record))?["kind"] as? String) == "calibration"
        })
        let calibrationPayload = try wirePayload(calibration)
        #expect((calibrationPayload["meterMgdl"] as? NSNumber)?.doubleValue == 142)
        #expect(calibrationPayload["outcome"] as? String == "accepted")
        #expect(calibrationPayload["sensorMgdl"] == nil)

        let note = HealthIngestLiveCGM.annotation(at: reading)
        #expect(note?.trendRate == -0.4)
        #expect(note?.sensor == "DXCM1A")
        let before = HealthIngestLiveCGM.annotation(at: activated.addingTimeInterval(-3600))
        #expect(before?.sensor == "DXCM0Z")
        #expect(before?.trendRate == nil)

        let wire = try wireText(HealthIngestRecord(
            type: HealthIngestType.cgmEvent,
            id: first[0].id,
            start: first[0].start,
            end: nil,
            tz: first[0].tz,
            payload: first[0].payload
        ))
        #expect(!wire.contains("pairing"))
        #expect(!wire.contains("sharedKey"))
        #expect(!wire.contains("password"))

        HealthIngestLiveCGM.discardCachedStore()
        snapshot.suspectedSessionEndAt = reading.addingTimeInterval(600)
        #expect(HealthIngestLiveCGM.observe(snapshot).isEmpty)
        #expect(HealthIngestLiveCGM.endReason(recorded: "replaced") == "replaced")
        #expect(HealthIngestLiveCGM.endReason(recorded: "deleted") == "deleted")
    }

    @Test func backfillKeepsTheServerErrorWhileARewriteIsAlsoSet() {
        let progress = HealthIngestBackfillProgress(
            days: 90,
            day: 4,
            rowsSent: 12,
            phase: "Reading Health samples",
            fraction: 0.04
        )
        let rewrite = HealthIngestBackfillProgress(
            days: 90,
            day: 37,
            rowsSent: 1234,
            phase: HealthIngestStatus.rewritingPhase,
            fraction: 0.4
        )
        let running = HealthIngestStatus(
            lastError: "Could not reach the server (code -1009).",
            failureKind: .unreachable,
            queueDepth: 3538,
            priorityDepth: 3538,
            failureCount: 1,
            backfillRunning: true,
            backfill: progress,
            rewrite: rewrite
        )
        #expect(running.stateTitle == "Backfilling")
        #expect(!running.showsLastError)
        #expect(running.showsStatusSpinner)
        #expect(running.showsBackfillPhase)
        #expect(running.progressCard?.phase == "Reading Health samples")
        #expect(running.rowsSentLine == "\(12.formatted()) rows sent")

        let idle = HealthIngestStatus(lastError: "Could not reach the server.", failureKind: .unreachable, failureCount: 2)
        #expect(idle.stateTitle == HealthIngestStatus.cantReachTitle)
        #expect(idle.showsLastError)
        #expect(idle.cardAction == "Still failing after a retry.")
        #expect(!idle.showsStatusSpinner)
        #expect(!idle.showsBackfillPhase)
        #expect(idle.progressCard == nil)
        #expect(HealthIngestStatus().stateTitle == "Up to date")
    }

    private func expectRewindCard(_ snapshot: HealthIngestStatus) {
        #expect(snapshot.stateTitle == HealthIngestStatus.rewritingTitle)
        #expect(snapshot.rewrite?.phase == HealthIngestStatus.rewritingPhase)
        #expect(snapshot.rewrite?.days == 90)
        #expect(snapshot.rewrite?.phase.contains("Health") != true)
        #expect(snapshot.showsStatusSpinner)
        #expect(snapshot.showsProgressPhase)
        #expect(snapshot.progressCard?.phase == HealthIngestStatus.rewritingPhase)
        #expect(snapshot.queueDepth == 0)
        #expect(snapshot.rowsSentLine?.hasSuffix(HealthIngestStatus.liveUploadsCurrent) == true)
    }

    @Test func rewriteCardCoversRewindingQueueAndUpToDate() {
        let window = HealthIngestBackfillProgress.measure(
            start: Date(timeIntervalSince1970: 0),
            frontier: Date(timeIntervalSince1970: 36 * 24 * 3600),
            days: 90,
            rowsSent: 1234,
            phase: HealthIngestStatus.rewritingPhase
        )
        #expect(window.day == 37)
        #expect(abs(window.fraction - 0.4) < 0.000_1)

        let queued = HealthIngestStatus(queueDepth: 640, priorityDepth: 640, rewrite: window)
        #expect(queued.stateTitle == HealthIngestStatus.rewritingTitle)
        #expect(queued.showsStatusSpinner)
        #expect(queued.showsProgressPhase)
        #expect(!queued.showsBackfillPhase)
        #expect(queued.rowsSentLine == "\(1234.formatted()) rows sent")

        let liveCurrent = HealthIngestStatus(rewrite: window)
        #expect(liveCurrent.stateTitle == HealthIngestStatus.rewritingTitle)
        #expect(liveCurrent.queueDepth == 0)
        #expect(liveCurrent.rowsSentLine == "\(1234.formatted()) rows sent · \(HealthIngestStatus.liveUploadsCurrent)")

        let draining = HealthIngestStatus(queueDepth: 4, priorityDepth: 4)
        #expect(draining.stateTitle == "Uploading")
        #expect(draining.rewrite == nil)
        #expect(draining.rowsSentLine == nil)
        #expect(!draining.showsStatusSpinner)

        let caughtUp = HealthIngestStatus()
        #expect(caughtUp.stateTitle == "Up to date")
        #expect(caughtUp.rowsSentLine == nil)

        let errored = HealthIngestStatus(
            lastError: "Could not reach the server.",
            failureKind: .unreachable,
            failureCount: 1,
            rewrite: window
        )
        #expect(errored.stateTitle == HealthIngestStatus.rewritingTitle)
        #expect(!errored.showsLastError)
    }

    @Test func lockedReadKeepsTheCursorAndRetriesTheSameWindow() async throws {
        let disk = try makeDisk()
        let queries = ScriptedHealthKitQueries()
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.protectedDataOverride = true
        let preferences = heartOnlyPreferences()
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        reader.beginBackfill(since: since, preferences: preferences)
        let cursor = disk.loadCursors()[HealthIngestType.heartRate]
        let heart = try #require(HKQuantityType.quantityType(forIdentifier: .heartRate))
        let sampleStart = since.addingTimeInterval(120)
        queries.heartSample = HKQuantitySample(
            type: heart,
            quantity: HKQuantity(unit: HKUnit.count().unitDivided(by: .minute()), doubleValue: 72),
            start: sampleStart,
            end: sampleStart
        )
        queries.failHeartSamples = true

        let failed = await reader.backfill(preferences: preferences, pageLimit: 50, maxPages: 4, sink: { _ in
            Issue.record("A failed HealthKit page is not uploaded")
        })
        #expect(failed == [HealthIngestHealthKitReader.pausedFailure()])
        #expect(disk.loadCursors()[HealthIngestType.heartRate] == cursor)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.lastErrorCode == HealthIngestProtectedData.databaseInaccessibleCode)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.chunkSeconds == nil)
        let locked = try #require(disk.loadReadErrorLog().events.first)
        #expect(locked.kind == .databaseInaccessible)
        #expect(locked.chunkSpanSeconds == Int(HealthIngestBackfillRead.spec(for: HealthIngestType.heartRate).chunk))
        let lockedGroup = try #require(HealthIngestReadErrorGroups.open([locked]) { _ in 6 * 3600.0 }.first)
        #expect(lockedGroup.lane == .history)
        #expect(lockedGroup.attempts.first?.code == "Locked (code 6)")
        #expect(lockedGroup.subtitle.hasPrefix("Locked phone · "))
        #expect(lockedGroup.attempts.first?.window == "6 h")
        #expect(lockedGroup.currentWindow == "Current window 6 h")
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.completed == false)
        #expect(queries.sampleFormats.count == 1)

        queries.failHeartSamples = false
        var sunk = 0
        let retried = await reader.backfill(preferences: preferences, pageLimit: 50, maxPages: 1, sink: { records in
            sunk += records.count
        })
        #expect(retried.isEmpty)
        #expect(queries.sampleFormats.count == 2)
        #expect(queries.sampleFormats[0] == queries.sampleFormats[1])
        #expect(sunk == 1)
        // The sample was read. The exact cursor moves just past it. The ISO cursor
        // string does not show a sub-millisecond step, and the rest of the chunk stays open.
        let moved = try #require(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.cursorSeconds)
        let openStart = try #require(cursor)
        #expect(moved > sampleStart.timeIntervalSinceReferenceDate)
        #expect(moved < openStart.addingTimeInterval(HealthIngestBackfillRead.spec(for: HealthIngestType.heartRate).chunk).timeIntervalSinceReferenceDate)
        let advanced = try #require(disk.loadBackfillState()?.types[HealthIngestType.heartRate])
        #expect(!advanced.completed)
        #expect(advanced.lastPageSize == 1)
        #expect(advanced.lastErrorCode == nil)

        queries.failHeartAnchored = true
        let incrementalFailed = await reader.incremental(
            preferences: preferences,
            pageLimit: 50,
            maxPagesPerKind: 1,
            sink: { _ in Issue.record("A failed anchored read is not uploaded") }
        )
        #expect(incrementalFailed == [HealthIngestHealthKitReader.pausedFailure()])
        #expect(queries.heartAnchors.count == 1)
        #expect(queries.heartAnchors[0] == nil)
        #expect(disk.loadAnchors()[HealthIngestType.heartRate] == nil)

        queries.failHeartAnchored = false
        let incrementalRetried = await reader.incremental(
            preferences: preferences,
            pageLimit: 50,
            maxPagesPerKind: 1,
            sink: { _ in }
        )
        #expect(incrementalRetried.isEmpty)
        #expect(queries.heartAnchors.count >= 2)
        if queries.heartAnchors.count >= 2 {
            #expect(queries.heartAnchors[1] == nil)
        }
        #expect(disk.loadAnchors()[HealthIngestType.heartRate] != nil)

        _ = await reader.incremental(preferences: preferences, pageLimit: 50, maxPagesPerKind: 1, sink: { _ in })
        #expect(queries.heartAnchors.last != nil)
    }

    @Test func emptyReadWhileLockedDoesNotFinishTheCursor() async throws {
        let disk = try makeDisk()
        let queries = ScriptedHealthKitQueries()
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        queries.reader = reader
        reader.protectedDataOverride = true
        let preferences = heartOnlyPreferences()
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        reader.beginBackfill(since: since, preferences: preferences)
        let cursor = disk.loadCursors()[HealthIngestType.heartRate]
        queries.lockDuringSample = true

        let emptied = await reader.backfill(preferences: preferences, pageLimit: 50, maxPages: 1, sink: { _ in
            Issue.record("An empty locked page is not uploaded")
        })
        #expect(emptied == [HealthIngestHealthKitReader.pausedFailure()])
        #expect(disk.loadCursors()[HealthIngestType.heartRate] == cursor)

        queries.lockDuringSample = false
        queries.forbidQueries = true
        let skipped = await reader.backfill(preferences: preferences, pageLimit: 50, maxPages: 1, sink: { _ in })
        #expect(skipped == [HealthIngestHealthKitReader.pausedFailure()])
        #expect(queries.sampleCalls == 1)
        #expect(disk.loadCursors()[HealthIngestType.heartRate] == cursor)
    }

    @Test func lockedPhoneShowsPausedInsteadOfAnError() {
        let progress = HealthIngestBackfillProgress(
            days: 90,
            day: 24,
            rowsSent: 155_657,
            phase: "Reading Health samples",
            fraction: 0.26
        )
        let running = HealthIngestStatus(
            lastError: HealthIngestStatus.pausedUntilUnlock,
            failureKind: .paused,
            backfillRunning: true,
            backfill: progress
        )
        #expect(running.stateTitle == HealthIngestStatus.pausedTitle)
        #expect(running.isPausedUntilUnlock)
        #expect(!running.showsLastError)
        #expect(!running.showsStatusSpinner)
        #expect(!running.showsBackfillPhase)
        #expect(running.backfill != nil)

        let idle = HealthIngestStatus(lastError: HealthIngestStatus.pausedUntilUnlock, failureKind: .paused)
        #expect(idle.stateTitle == HealthIngestStatus.pausedTitle)
        #expect(!idle.showsLastError)

        let legacy = HealthIngestStatus(lastError: "heart_rate: Protected health data is inaccessible")
        #expect(!legacy.isPausedUntilUnlock)
        #expect(legacy.stateTitle == "Up to date")

        let server = HealthIngestStatus(lastError: "Could not reach the server.", failureKind: .unreachable, failureCount: 1)
        #expect(!server.isPausedUntilUnlock)
        #expect(!server.showsLastError)
        #expect(server.stateTitle == "Up to date")
        let persistent = HealthIngestStatus(lastError: "Could not reach the server.", failureKind: .unreachable, failureCount: 2)
        #expect(persistent.showsLastError)
        #expect(persistent.stateTitle == HealthIngestStatus.cantReachTitle)
    }

    @Test func lockedPauseClearsAfterTheNextReadSucceeds() throws {
        let disk = try makeDisk()
        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        let mislabeled = HealthIngestStatus(
            lastError: "heart_rate: Protected health data is inaccessible",
            failureKind: .read,
            failureCount: 2
        )
        #expect(!mislabeled.isPausedUntilUnlock)
        #expect(mislabeled.stateTitle == HealthIngestStatus.readFailedTitle)

        uploader.applyHealthReadResult(
            attempted: true,
            failures: [HealthIngestHealthKitReader.pausedFailure()]
        )
        let paused = uploader.currentSnapshot()
        #expect(paused.lastError == HealthIngestStatus.pausedUntilUnlock)
        #expect(paused.isPausedUntilUnlock)
        #expect(!paused.showsLastError)
        #expect(paused.stateTitle == HealthIngestStatus.pausedTitle)

        uploader.applyHealthReadResult(attempted: true, failures: [])
        let cleared = uploader.currentSnapshot()
        #expect(cleared.lastError == nil)
        #expect(!cleared.isPausedUntilUnlock)
        #expect(cleared.stateTitle == "Up to date")

        uploader.applyHealthReadResult(
            attempted: true,
            failures: [HealthIngestFailure(kind: .read, message: "workout timed out")]
        )
        uploader.applyHealthReadResult(attempted: true, failures: [])
        #expect(uploader.currentSnapshot().lastError == "workout timed out")
        #expect(!uploader.currentSnapshot().showsLastError)

        uploader.applyHealthReadResult(
            attempted: true,
            failures: [HealthIngestHealthKitReader.pausedFailure()]
        )
        #expect(uploader.currentSnapshot().lastError == "workout timed out")
        #expect(uploader.currentSnapshot().stateTitle == "Up to date")
    }

    /// One case per row of the status-dot priority. Earlier rows beat later ones.
    @Test func statusDotFollowsThePriorityTable() {
        let progress = HealthIngestBackfillProgress(
            days: 90,
            day: 24,
            rowsSent: 155_657,
            phase: "Reading Health samples",
            fraction: 0.26
        )

        let token = HealthIngestStatus(
            lastError: HealthIngestStatus.tokenRejectedError,
            failureKind: .tokenRejected,
            queueDepth: 12,
            backfillRunning: true,
            backfill: progress
        )
        #expect(token.stateTitle == HealthIngestStatus.tokenRejectedTitle)
        #expect(token.isTokenRejected)
        #expect(token.showsLastError)
        #expect(token.lastError == HealthIngestStatus.tokenRejectedError)
        #expect(!token.showsStatusSpinner)
        #expect(!token.showsBackfillPhase)

        let device = HealthIngestStatus(
            lastError: HealthIngestStatus.deviceIdRejectedError,
            failureKind: .deviceRejected,
            queueDepth: 12,
            backfillRunning: true,
            backfill: progress
        )
        #expect(device.stateTitle == HealthIngestStatus.deviceIdRejectedTitle)
        #expect(device.isDeviceIdRejected)
        #expect(!device.isTokenRejected)
        #expect(device.showsLastError)
        #expect(device.lastError == HealthIngestStatus.deviceIdRejectedError)
        #expect(!device.showsStatusSpinner)
        #expect(!device.showsBackfillPhase)

        let paused = HealthIngestStatus(
            lastError: HealthIngestStatus.pausedUntilUnlock,
            failureKind: .paused,
            queueDepth: 4,
            backfillRunning: true,
            backfill: progress
        )
        #expect(paused.stateTitle == HealthIngestStatus.pausedTitle)
        #expect(!paused.showsLastError)
        #expect(!paused.showsStatusSpinner)
        #expect(!paused.showsBackfillPhase)
        #expect(paused.backfill != nil)

        let reading = HealthIngestStatus(
            queueDepth: 10,
            backfillRunning: true,
            backfill: progress
        )
        #expect(reading.stateTitle == "Backfilling")
        #expect(!reading.showsLastError)
        #expect(reading.showsStatusSpinner)
        #expect(reading.showsBackfillPhase)

        let stalled = HealthIngestStatus(
            lastError: "Could not reach the server (code -1009).",
            failureKind: .unreachable,
            queueDepth: 3,
            failureCount: 1,
            backfillRunning: true,
            backfill: progress
        )
        #expect(stalled.stateTitle == "Backfilling")
        #expect(!stalled.showsLastError)
        #expect(stalled.showsStatusSpinner)
        #expect(stalled.showsBackfillPhase)

        let failed = HealthIngestStatus(
            lastError: "workout timed out",
            failureKind: .read,
            queueDepth: 8,
            failureCount: 2
        )
        #expect(failed.stateTitle == HealthIngestStatus.readFailedTitle)
        #expect(failed.showsLastError)
        #expect(!failed.showsStatusSpinner)
        #expect(!failed.showsBackfillPhase)

        let uploading = HealthIngestStatus(queueDepth: 120, priorityDepth: 4)
        #expect(uploading.stateTitle == "Uploading")
        #expect(!uploading.showsLastError)
        #expect(!uploading.showsStatusSpinner)
        #expect(!uploading.showsBackfillPhase)
        #expect(uploading.healthDepth == 116)

        let caughtUp = HealthIngestStatus()
        #expect(caughtUp.stateTitle == "Up to date")
        #expect(caughtUp.queueDepth == 0)
        #expect(!caughtUp.showsLastError)
        #expect(!caughtUp.showsStatusSpinner)
        #expect(!caughtUp.showsBackfillPhase)
    }

    @Test func priorityLaneDrainsBeforeAnotherHistoricalRead() async throws {
        let disk = try makeDisk()
        let queue = HealthIngestQueue(disk: disk)
        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        let total = 1500
        var sent = 0
        while sent < total {
            let upper = min(sent + 400, total)
            let records = (sent ..< upper).map { makeRecord(id: "trio-\($0)", type: HealthIngestType.glucose) }
            #expect(await queue.enqueue(records).queued == records.count)
            sent = upper
        }
        let health = (0 ..< 5).map { makeRecord(id: "hr-\($0)", type: HealthIngestType.heartRate) }
        #expect(await queue.enqueue(health).queued == health.count)

        final class Sends: @unchecked Sendable { var count = 0 }
        let sends = Sends()
        let drained = await uploader.flushPriorityUntilDrained(queue: queue) { batch in
            sends.count += 1
            let acks = batch.map { HealthIngestAck(type: $0.type, id: $0.id, status: .accepted) }
            _ = await queue.resolve(batch: batch, acks: acks, transportFailed: false)
            return false
        }
        #expect(!drained.failed)
        #expect(!drained.priorityRemaining)
        #expect(sends.count >= 3)
        #expect(await queue.priorityDepth() == 0)
        #expect(await queue.regularDepth() == health.count)

        let failing = try makeDisk()
        let held = HealthIngestQueue(disk: failing)
        let heldUploader = HealthIngestUploader(relaunchFrom: failing, preferences: .initial)
        let rows = (0 ..< 3).map { makeRecord(id: "held-\($0)", type: HealthIngestType.bolus) }
        #expect(await held.enqueue(rows).queued == rows.count)
        let stopped = await heldUploader.flushPriorityUntilDrained(queue: held) { _ in true }
        #expect(stopped.failed)
        #expect(stopped.priorityRemaining)
        #expect(await held.priorityDepth() == rows.count)

        let waiting = try makeDisk()
        let later = HealthIngestQueue(disk: waiting)
        let laterUploader = HealthIngestUploader(relaunchFrom: waiting, preferences: .initial)
        let postponed = (0 ..< 2).map { makeRecord(id: "later-\($0)", type: HealthIngestType.carbs) }
        #expect(await later.enqueue(postponed).queued == postponed.count)
        let ready = await later.nextBatch(limit: 10, maxBytes: 1_000_000)
        _ = await later.resolve(batch: ready, acks: [], transportFailed: true)
        let skipped = await laterUploader.flushPriorityUntilDrained(queue: later) { _ in
            Issue.record("A Trio row waiting out a backoff is not sent again in this drain")
            return true
        }
        #expect(!skipped.failed)
        #expect(skipped.priorityRemaining)
        #expect(await later.priorityDepth() == postponed.count)
    }

    @Test func storedHistoryWaitsForThePriorityFlush() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let start = now.addingTimeInterval(-90 * 24 * 3600)
        let chunk: TimeInterval = 2 * 24 * 3600

        final class Steps: @unchecked Sendable { var values: [String] = [] }
        let steps = Steps()
        let disk = try makeDisk()
        disk.saveMappingVersion(HealthIngestWire.mappingVersion)
        disk.saveHistoricalResume(start)
        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        _ = await uploader.runScheduledDiabetesPass(
            now: now,
            chunk: chunk,
            read: { spec in
                steps.values.append(spec.role == .live ? "live" : "history")
                return ([], [])
            },
            onHealthKitBackfill: { _ in
                steps.values.append("health")
            },
            enqueue: { _ in },
            beforeStoredHistory: { _ in
                steps.values.append("flush")
                return false
            }
        )
        #expect(steps.values == ["live", "flush", "history"])

        let blockedSteps = Steps()
        let blockedDisk = try makeDisk()
        blockedDisk.saveMappingVersion(HealthIngestWire.mappingVersion)
        blockedDisk.saveHistoricalResume(start)
        let blocked = HealthIngestUploader(relaunchFrom: blockedDisk, preferences: .initial)
        _ = await blocked.runScheduledDiabetesPass(
            now: now,
            chunk: chunk,
            read: { spec in
                blockedSteps.values.append(spec.role == .live ? "live" : "history")
                return ([], [])
            },
            onHealthKitBackfill: { _ in },
            enqueue: { _ in },
            beforeStoredHistory: { _ in true }
        )
        #expect(blockedSteps.values == ["live"])
        let resume = try #require(blockedDisk.loadHistoricalResume())
        #expect(abs(resume.timeIntervalSince(start)) < 0.001)
    }

    @Test func unclaimedBolusLinkJoinsFromTheStoredDose() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ingest-bolus-\(UUID().uuidString)", isDirectory: true)
        HealthIngestTherapy.useTestDirectory(directory)
        defer { HealthIngestTherapy.useTestDirectory(nil) }
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        let decision = UUID()
        HealthIngestTherapy.rememberBolusLink(decisionId: decision, source: "phone", units: 1.05, at: at)
        #expect(HealthIngestTherapy.bolusLink(eventId: "not-yet") == nil)
        #expect(HealthIngestTherapy.bolusLink(
            eventId: "too-late",
            units: 1.05,
            programmedUnits: 1.05,
            at: at.addingTimeInterval(20 * 60)
        ) == nil)
        #expect(HealthIngestTherapy.bolusLink(
            eventId: "other-dose",
            units: 4,
            programmedUnits: 4,
            at: at
        ) == nil)
        let joined = HealthIngestTherapy.bolusLink(
            eventId: "event-1",
            units: 1.05,
            programmedUnits: 1.2,
            at: at.addingTimeInterval(60)
        )
        #expect(joined?.source == "phone")
        #expect(joined?.decisionId == decision.uuidString)
        #expect(HealthIngestTherapy.bolusLink(eventId: "event-1")?.decisionId == decision.uuidString)

        let programmed = UUID()
        HealthIngestTherapy.rememberBolusLink(decisionId: programmed, source: "watch", units: 2, at: at)
        let byProgrammed = HealthIngestTherapy.bolusLink(
            eventId: "event-2",
            units: 2.2,
            programmedUnits: 2,
            at: at.addingTimeInterval(30)
        )
        #expect(byProgrammed?.source == "watch")
        #expect(byProgrammed?.decisionId == programmed.uuidString)

        #expect(HealthIngestTherapy.bolusLink(
            eventId: "external",
            units: 0.5,
            programmedUnits: 0.5,
            at: at
        ) == nil)
    }

    @Test func trendRateStaysOffUnlessTheLiveSampleIsWithinTwoSeconds() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ingest-rate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        HealthIngestTherapy.useTestDirectory(directory)
        defer {
            HealthIngestTherapy.useTestDirectory(nil)
            HealthIngestLiveCGM.discardCachedStore()
        }
        let activated = Date(timeIntervalSince1970: 1_700_000_000)
        let reading = activated.addingTimeInterval(3600)
        _ = HealthIngestLiveCGM.observe(HealthIngestCGMSnapshot(
            sensor: "DXCM1A",
            activatedAt: activated,
            readingAt: reading,
            trendRateMgdlPerMin: 1.5,
            algorithmState: nil,
            glucoseIsReliable: true,
            suspectedSessionEndAt: nil,
            calibration: nil,
            previous: nil
        ))
        let matched = HealthIngestLiveCGM.annotation(at: reading)
        #expect(matched?.trendRate == 1.5)
        #expect(matched?.sensor == "DXCM1A")
        let later = HealthIngestLiveCGM.annotation(at: reading.addingTimeInterval(5 * 60))
        #expect(later?.sensor == "DXCM1A")
        #expect(later?.trendRate == nil)

        let payload = try wirePayload(HealthIngestRecord(
            type: HealthIngestType.glucose,
            id: "cgm:test:rate",
            start: reading,
            end: nil,
            tz: "UTC",
            payload: HealthIngestDiabetesAdapter.glucosePayload(
                mgdl: 118,
                direction: "Flat",
                manual: false,
                smoothedMgdl: nil,
                trendRate: later?.trendRate,
                sensor: later?.sensor
            )
        ))
        #expect(payload["trend"] as? String == "Flat")
        #expect(payload["sensor"] as? String == "DXCM1A")
        #expect(payload["trendRate"] == nil)
    }

    @Test func versionSevenLoopFieldsAreTheStoredColumnsOnly() {
        let fields = HealthIngestTherapy.loopFields(
            glucoseMgdl: 121,
            eventualBg: 110,
            recommendedBolus: 0.5,
            targetMgdl: 100,
            thresholdMgdl: 70,
            carbsRequired: 12,
            crUsed: 10
        )
        #expect(Set(fields.keys) == [
            "glucoseMgdl",
            "eventualBg",
            "recommendedBolus",
            "targetMgdl",
            "thresholdMgdl",
            "carbsRequired",
            "crUsed"
        ])
        #expect(fields["bolusSource"] == nil)
        #expect(fields["enteredAt"] == nil)
        #expect(fields["decisionId"] == nil)
    }

    @Test func carbTimesAreAbsentUntilTheMealIsNoted() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ingest-carb-\(UUID().uuidString)", isDirectory: true)
        HealthIngestTherapy.useTestDirectory(directory)
        defer { HealthIngestTherapy.useTestDirectory(nil) }
        let id = UUID()
        let missing = HealthIngestTherapy.carbTimes(id: id.uuidString)
        #expect(missing.enteredAt == nil)
        #expect(missing.editedAt == nil)
        let at = Date(timeIntervalSince1970: 1_700_000_100)
        HealthIngestTherapy.noteCarbEntered(id: id, at: at)
        #expect(HealthIngestTherapy.carbTimes(id: id.uuidString).enteredAt == at)
        #expect(HealthIngestTherapy.carbTimes(id: id.uuidString).editedAt == nil)
    }

    private func eventKinds(_ records: [HealthIngestRecord]) throws -> [String] {
        var kinds: [String] = []
        for record in records {
            if let kind = try wirePayload(record)["kind"] as? String {
                kinds.append(kind)
            }
        }
        return kinds
    }

    private func makeRecord(
        id: String,
        type: String,
        start: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> HealthIngestRecord {
        HealthIngestRecord(
            type: type,
            id: id,
            start: start,
            end: nil,
            tz: "Etc/UTC",
            payload: .object([
                "mgdl": .number(120),
                "low": .bool(false),
                "sourceId": .string(id)
            ])
        )
    }

    private func keys(_ value: HealthIngestJSON) -> Set<String> {
        if case let .object(fields) = value {
            return Set(fields.keys)
        }
        return []
    }

    private func wireRecord(_ record: HealthIngestRecord) throws -> [String: Any] {
        let data = try HealthIngestWire.encodeEnvelope(
            HealthIngestEnvelope(
                schemaVersion: HealthIngestWire.schemaVersion,
                device: HealthIngestDevice(id: "trio-iphone", app: "trio", appVersion: "1.0 (1)"),
                records: [record]
            )
        )
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let records = try #require(json["records"] as? [[String: Any]])
        return try #require(records.first)
    }

    private func wireText(_ record: HealthIngestRecord) throws -> String {
        let data = try HealthIngestWire.encodeEnvelope(
            HealthIngestEnvelope(
                schemaVersion: HealthIngestWire.schemaVersion,
                device: HealthIngestDevice(id: "trio-iphone", app: "trio", appVersion: "1.0 (1)"),
                records: [record]
            )
        )
        return try #require(String(data: data, encoding: .utf8))
    }

    private func wirePayload(_ record: HealthIngestRecord) throws -> [String: Any] {
        let data = try HealthIngestWire.encodeEnvelope(
            HealthIngestEnvelope(
                schemaVersion: HealthIngestWire.schemaVersion,
                device: HealthIngestDevice(id: "trio-iphone", app: "trio", appVersion: "1.0 (1)"),
                records: [record]
            )
        )
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let records = try #require(json["records"] as? [[String: Any]])
        return try #require(records.first?["payload"] as? [String: Any])
    }

    @Test func turningEveryCategoryOnDoesNotStartABackfill() throws {
        var preferences = HealthIngestPreferences.initial
        preferences.enabled = true
        preferences.categories[HealthIngestCategory.heart.rawValue] = false
        preferences.categories[HealthIngestCategory.glucose.rawValue] = false
        let turnedOn = preferences.withAllCategoriesOn()
        #expect(turnedOn.enabled)
        #expect(HealthIngestCategory.allCases.allSatisfy { turnedOn.isOn($0) })
        #expect(turnedOn.categories.values.allSatisfy { $0 })

        let disk = try makeDisk()
        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: preferences)
        #expect(HealthIngestCategory.allCases.allSatisfy { uploader.preferences.isOn($0) })
        let status = uploader.publishRelaunchStatus()
        #expect(!status.backfillRunning)
        #expect(status.backfill == nil)
        #expect(status.rewrite == nil)
        #expect(disk.loadHistoricalResume() == nil)
    }

    @Test func queueCountersAddUpAcrossTrioHealthAndBackfill() async throws {
        let disk = try makeDisk()
        let queue = HealthIngestQueue(disk: disk)
        let trio = makeRecord(id: "glucose-1", type: HealthIngestType.glucose)
        let liveHealth = makeRecord(id: "hr-live", type: HealthIngestType.heartRate)
        let older = makeRecord(id: "hr-old", type: HealthIngestType.heartRate)
        #expect(await queue.enqueue([trio]).queued == 1)
        #expect(await queue.enqueue([liveHealth]).queued == 1)
        #expect(await queue.enqueue([older], fromBackfill: true).queued == 1)

        let depth = await queue.depth()
        let trioDepth = await queue.priorityDepth()
        let regular = await queue.regularDepth()
        let backfill = await queue.backfillDepth()
        let health = regular - backfill
        #expect(trioDepth == 1)
        #expect(health == 1)
        #expect(backfill == 1)
        #expect(trioDepth + health + backfill == depth)

        let reloaded = HealthIngestQueue(disk: disk)
        let reloadedPriority = await reloaded.priorityDepth()
        let reloadedRegular = await reloaded.regularDepth()
        let reloadedBackfill = await reloaded.backfillDepth()
        let reloadedDepth = await reloaded.depth()
        #expect(reloadedPriority + (reloadedRegular - reloadedBackfill) + reloadedBackfill == reloadedDepth)
        #expect(reloadedBackfill == 1)
    }

    @Test func legendWidensATinySliceWithoutChangingTheTotal() {
        let parts = [
            HealthIngestQueuePart(name: "Trio", count: 3, color: .blue),
            HealthIngestQueuePart(name: "Apple Health", count: 120, color: .pink),
            HealthIngestQueuePart(name: "Backfill", count: 5, color: .indigo)
        ]
        let slices = HealthIngestQueueLegendLayout.layout(parts, width: 320)
        #expect(slices.count == 3)
        #expect(slices.map(\.part.count).reduce(0, +) == 128)
        #expect(slices[0].display + 3 + slices[1].display + 3 + slices[2].display <= 320.5)
        #expect(slices[0].display >= HealthIngestQueueLegendLayout.labelWidth(parts[0]) - 0.5)
        #expect(slices[2].display >= HealthIngestQueueLegendLayout.labelWidth(parts[2]) - 0.5)
        #expect(slices[0].display - slices[0].solid > 8)
        #expect(slices[2].display - slices[2].solid > 8)
    }

    @Test func uploadSuccessRefreshesConnectedAndKeepsAKnownLatency() {
        let earlier = Date(timeIntervalSince1970: 1_700_000_000)
        let later = Date(timeIntervalSince1970: 1_700_000_100)
        let tested = HealthIngestConnectionCheck(
            url: "https://example.ts.net",
            deviceID: "trio-iphone",
            tokenRevision: 2,
            testedAt: earlier,
            kind: .connected,
            latencyMS: 84,
            httpCode: nil
        )
        let refreshed = HealthIngestConnectionCheck.afterUpload(
            previous: tested,
            outcome: .succeeded(at: later),
            url: "https://example.ts.net",
            deviceID: "trio-iphone",
            tokenRevision: 2
        )
        #expect(refreshed.kind == .connected)
        #expect(refreshed.testedAt == later)
        #expect(refreshed.latencyMS == 84)

        let firstUpload = HealthIngestConnectionCheck.afterUpload(
            previous: nil,
            outcome: .succeeded(at: later),
            url: "https://example.ts.net",
            deviceID: "trio-iphone",
            tokenRevision: 1
        )
        #expect(firstUpload.kind == .connected)
        #expect(firstUpload.latencyMS == nil)
        #expect(firstUpload.testedAt == later)
    }

    @Test func uploadFailureReplacesConnectedAndANewTokenIsNotTested() {
        let when = Date(timeIntervalSince1970: 1_700_000_200)
        let connected = HealthIngestConnectionCheck(
            url: "https://example.ts.net",
            deviceID: "trio-iphone",
            tokenRevision: 1,
            testedAt: Date(timeIntervalSince1970: 1_700_000_000),
            kind: .connected,
            latencyMS: 84,
            httpCode: nil
        )
        let rejected = HealthIngestConnectionCheck.afterUpload(
            previous: connected,
            outcome: .tokenRejected(at: when),
            url: "https://example.ts.net",
            deviceID: "trio-iphone",
            tokenRevision: 1
        )
        #expect(rejected.kind == .tokenRejected)
        #expect(rejected.latencyMS == nil)
        #expect(rejected.testedAt == when)

        let timedOut = HealthIngestConnectionCheck.afterUpload(
            previous: connected,
            outcome: .timedOut(at: when),
            url: "https://example.ts.net",
            deviceID: "trio-iphone",
            tokenRevision: 1
        )
        #expect(timedOut.kind == .timedOut)

        let offline = HealthIngestConnectionCheck.afterUpload(
            previous: connected,
            outcome: .unreachable(at: when),
            url: "https://example.ts.net",
            deviceID: "trio-iphone",
            tokenRevision: 1
        )
        #expect(offline.kind == .unreachable)

        let changedToken = HealthIngestConnectionResolver.phase(
            check: connected,
            url: "https://example.ts.net",
            deviceID: "trio-iphone",
            hasToken: true,
            tokenRevision: 2,
            testing: false
        )
        #expect(changedToken == .notTested)

        let changedURL = HealthIngestConnectionResolver.phase(
            check: connected,
            url: "https://other.example.ts.net",
            deviceID: "trio-iphone",
            hasToken: true,
            tokenRevision: 1,
            testing: false
        )
        #expect(changedURL == .notTested)

        let stillConnected = HealthIngestConnectionResolver.phase(
            check: connected,
            url: "https://example.ts.net",
            deviceID: "trio-iphone",
            hasToken: true,
            tokenRevision: 1,
            testing: false
        )
        #expect(stillConnected == .connected(milliseconds: 84, testedAt: connected.testedAt))
    }

    @Test func cardStaysQuietUntilTheSecondNetworkFailure() {
        let first = HealthIngestStatus(
            lastError: "Could not reach the server (code -1001).",
            failureKind: .unreachable,
            failureCount: 1
        )
        #expect(first.stateTitle == "Up to date")
        #expect(!first.showsLastError)
        #expect(first.cardAction == nil)

        let second = HealthIngestStatus(
            lastError: "Could not reach the server (code -1001).",
            failureKind: .unreachable,
            failureCount: 2
        )
        #expect(second.stateTitle == HealthIngestStatus.cantReachTitle)
        #expect(second.cardAction == "Still failing after a retry.")

        let cleared = HealthIngestStatus(lastError: nil, failureCount: 0)
        #expect(cleared.stateTitle == "Up to date")
        #expect(cleared.cardAction == nil)

        let rejected = HealthIngestStatus(
            lastError: HealthIngestStatus.tokenRejectedError,
            failureKind: .tokenRejected,
            failureCount: 1
        )
        #expect(rejected.stateTitle == HealthIngestStatus.tokenRejectedTitle)
        #expect(rejected.cardAction == "Replace the token on the Server screen.")

        let oneRecord = HealthIngestStatus(
            lastError: "A record was rejected: heart_rate sample: missing unit",
            failureKind: .recordRejected,
            failureCount: 0
        )
        #expect(oneRecord.cardAction == nil)
        #expect(oneRecord.stateTitle == "Up to date")

        let http = HealthIngestStatus(lastError: "The server returned HTTP 500.", failureKind: .http, failureCount: 1)
        #expect(http.cardAction == nil)
        let httpAgain = HealthIngestStatus(lastError: "The server returned HTTP 500.", failureKind: .http, failureCount: 2)
        #expect(httpAgain.stateTitle == HealthIngestStatus.serverErrorTitle)

        let unreadable = HealthIngestStatus(
            lastError: HealthIngestStatus.unreadableResponseError,
            failureKind: .unreadableResponse,
            failureCount: 1
        )
        #expect(unreadable.cardAction == nil)
        let queue = HealthIngestStatus(
            lastError: HealthIngestStatus.queueOpenError,
            failureKind: .queueOpen,
            failureCount: 0
        )
        #expect(queue.stateTitle == HealthIngestStatus.queueOpenTitle)
        let encode = HealthIngestStatus(lastError: HealthIngestStatus.encodeError, failureKind: .encode, failureCount: 0)
        #expect(encode.stateTitle == HealthIngestStatus.encodeTitle)
        let dropped = HealthIngestStatus(lastError: HealthIngestStatus.oversizedError, failureKind: .oversized, failureCount: 0)
        #expect(dropped.stateTitle == HealthIngestStatus.oversizedTitle)
    }

    @Test func lastSuccessLineUsesAShortRelativeTime() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let twoMinutes = now.addingTimeInterval(-120)
        #expect(HealthIngestStatus.lastSuccessPhrase(at: twoMinutes, now: now) == "Last success · 2 min ago")
        #expect(HealthIngestStatus.lastSuccessPhrase(at: nil, now: now) == "No successful upload yet")
        let paused = HealthIngestStatus(
            lastSuccess: twoMinutes,
            lastError: HealthIngestStatus.pausedUntilUnlock,
            failureKind: .paused
        )
        #expect(paused.stateTitle == HealthIngestStatus.pausedTitle)
        #expect(paused.lastSuccessPhrase(now: now) == "Last success · 2 min ago")
    }

    @Test func serverCopyMatchesTheApprovedStates() {
        #expect(HealthIngestServerCopy.connectionFooter(phase: .notConfigured) == "Add an https address and a token before testing.")
        #expect(HealthIngestServerCopy.connectionFooter(phase: .timedOut(testedAt: Date(timeIntervalSince1970: 0))) == "Nothing was changed. Try again when the server can be reached.")
        #expect(HealthIngestServerCopy.connectionFooter(phase: .tokenRejected(testedAt: Date(timeIntervalSince1970: 0))) == "The device id has to be the one in the token.")
        #expect(HealthIngestServerCopy.connectionFooter(phase: .badURL(testedAt: Date(timeIntervalSince1970: 0))) == "The address has to be https. A port is allowed.")
        #expect(HealthIngestServerCopy.badURLDetail(address: " http://example.ts.net ") == "http://example.ts.net is not an https address.")
        #expect(HealthIngestServerCopy.inputsFooter(hasToken: true, phase: .notTested).contains("replacement"))
        #expect(!HealthIngestServerCopy.stripeFooter.hasSuffix("..."))
        #expect(HealthIngestServerCopy.stripeFooter.contains("real proportion."))
        #expect(HealthIngestServerCopy.waitingFooter(empty: true, widened: false) == HealthIngestServerCopy.emptyQueueFooter)
        #expect(HealthIngestServerCopy.waitingFooter(empty: false, widened: true) == HealthIngestServerCopy.stripeFooter)
        #expect(HealthIngestServerCopy.homeRowsFooter.contains("Upload on sends every category."))
    }

    @Test func rejectedRowsKeepEachReasonCount() {
        let groups = [
            HealthIngestRejectGroup(type: "heart_rate", reason: "Unrecognized record", message: "Unrecognized record", count: 3, lastSeen: Date(timeIntervalSince1970: 20)),
            HealthIngestRejectGroup(type: "heart_rate", reason: "Missing field", message: "Missing field", count: 1, lastSeen: Date(timeIntervalSince1970: 10))
        ]
        #expect(groups.map(\.reason) == ["Unrecognized record", "Missing field"])
        #expect(groups.map(\.count) == [3, 1])
        #expect(groups.reduce(0) { $0 + $1.count } == 4)
    }

    @Test func horizonKeepsThePayloadAndCapsThePickerAtOneYear() {
        #expect(HealthIngestWire.schemaVersion == 1)
        #expect(HealthIngestWire.mappingVersion == 10)
        #expect(HealthIngestHorizon.days == 365)
        #expect(HealthIngestHorizon.legacyDays == 90)
        #expect(HealthIngestHorizon.clamp(0) == 1)
        #expect(HealthIngestHorizon.clamp(90) == 90)
        #expect(HealthIngestHorizon.clamp(400) == 365)
        #expect(HealthIngestBackfillProgress.dayChoices == [1, 3, 7, 14, 30, 90, 365])

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let year = HealthIngestBackfillProgress.recover(
            earliestCursor: now.addingTimeInterval(-120 * 24 * 3600),
            now: now
        )
        #expect(year.days == 365)
        let ninety = HealthIngestBackfillProgress.recover(
            earliestCursor: now.addingTimeInterval(-68 * 24 * 3600),
            now: now
        )
        #expect(ninety.days == 90)

        let inside = HealthIngestDiabetesSchedule.liveSince(
            now: now,
            lastLiveSuccess: now.addingTimeInterval(-200 * 24 * 3600)
        )
        #expect(inside < now.addingTimeInterval(-90 * 24 * 3600))
        #expect(inside > now.addingTimeInterval(-Double(HealthIngestHorizon.days) * 24 * 3600))
    }

    @Test func horizonPlanExtendsAFinishedInstallOnceAndSkipsTheCoveredDays() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let finished = HealthIngestHorizon.plan(
            HealthIngestHorizon.Input(now: now, stored: nil, backfillBusy: false, hasAnchors: true)
        )
        guard case .start(let since, let until, let days, let record) = finished else {
            Issue.record("A finished 90-day install should read the older gap")
            return
        }
        #expect(days == 365)
        #expect(record.days == 365)
        #expect(record.pendingSince == nil)
        #expect(abs(since.timeIntervalSince(HealthIngestHorizon.date(daysAgo: 365, now: now))) < 0.001)
        #expect(until == HealthIngestHorizon.date(daysAgo: 90, now: now))

        let again = HealthIngestHorizon.plan(
            HealthIngestHorizon.Input(now: now, stored: record, backfillBusy: false, hasAnchors: true)
        )
        #expect(again == .none)

        let busy = HealthIngestHorizon.plan(
            HealthIngestHorizon.Input(now: now, stored: nil, backfillBusy: true, hasAnchors: true)
        )
        guard case .remember(let pending) = busy else {
            Issue.record("A pass that is already running should keep its cursors")
            return
        }
        #expect(pending.days == 90)
        #expect(pending.pendingSince == since)
        #expect(pending.pendingUntil == until)

        let stillBusy = HealthIngestHorizon.plan(
            HealthIngestHorizon.Input(now: now.addingTimeInterval(3600), stored: pending, backfillBusy: true, hasAnchors: true)
        )
        #expect(stillBusy == .none)

        let later = now.addingTimeInterval(40 * 24 * 3600)
        let resumed = HealthIngestHorizon.plan(
            HealthIngestHorizon.Input(now: later, stored: pending, backfillBusy: false, hasAnchors: true)
        )
        guard case .start(let resumedSince, let resumedUntil, _, _) = resumed else {
            Issue.record("An idle phone should start the gap it already stored")
            return
        }
        #expect(resumedSince == since)
        #expect(resumedUntil == until)

        let fresh = HealthIngestHorizon.plan(
            HealthIngestHorizon.Input(now: now, stored: nil, backfillBusy: false, hasAnchors: false)
        )
        guard case .start(let fullSince, let fullUntil, let fullDays, _) = fresh else {
            Issue.record("A phone that has never read HealthKit should read the whole year")
            return
        }
        #expect(fullDays == 365)
        #expect(fullSince == since)
        #expect(fullUntil == nil)

        let lostRecent = HealthIngestHorizon.plan(
            HealthIngestHorizon.Input(now: now, stored: pending, backfillBusy: false, hasAnchors: false)
        )
        guard case .start(_, let lostUntil, _, let lostRecord) = lostRecent else {
            Issue.record("A deferred gap with no anchors should not skip the recent window")
            return
        }
        #expect(lostUntil == nil)
        #expect(lostRecord.pendingSince == nil)
    }

    @Test func launchDoesNotStartTheYearAndABackfillTapReadsOnlyTheGap() async throws {
        let disk = try makeDisk()
        let anchor = try archivedAnchor(9)
        let anchorKey = HealthIngestType.heartRate
        disk.saveMappingVersion(HealthIngestWire.mappingVersion)
        disk.saveAnchors([anchorKey: anchor])
        var preferences = HealthIngestPreferences.initial
        preferences.enabled = true
        let launched = HealthIngestUploader(relaunchFrom: disk, preferences: preferences)
        let idle = launched.publishRelaunchStatus()
        #expect(!idle.backfillRunning)
        #expect(idle.backfill == nil)
        #expect(disk.loadCursors().isEmpty)
        #expect(disk.loadBackfillUntils().isEmpty)
        #expect(disk.loadHistoricalResume() == nil)
        #expect(disk.loadHorizon() == nil)
        #expect(disk.loadAutoHorizonCancelled())
        #expect(try unarchivedAnchor(disk.loadAnchors()[anchorKey]) != nil)

        await launched.backfill(days: 365)
        let now = Date()
        let cursor = try #require(disk.loadCursors()[anchorKey])
        let until = try #require(disk.loadBackfillUntils()[anchorKey])
        #expect(abs(now.timeIntervalSince(cursor) - Double(HealthIngestHorizon.days) * 24 * 3600) < 30)
        #expect(abs(now.timeIntervalSince(until) - Double(HealthIngestHorizon.legacyDays) * 24 * 3600) < 30)
        #expect(disk.loadMappingVersion() == HealthIngestWire.mappingVersion)
        let resume = try #require(disk.loadHistoricalResume())
        let limit = try #require(disk.loadHistoricalUntil())
        #expect(abs(resume.timeIntervalSince(cursor)) < 5)
        #expect(abs(limit.timeIntervalSince(until)) < 5)
        #expect(disk.loadHorizon()?.days == HealthIngestHorizon.days)
        #expect(disk.loadHorizon()?.pendingSince == nil)
        let snapshot = launched.currentSnapshot()
        #expect(snapshot.backfillRunning)
        #expect(snapshot.backfill?.days == HealthIngestHorizon.days)
        #expect(snapshot.stateTitle == "Backfilling")
        #expect(snapshot.backfill?.phase == HealthIngestBackfillPhase.readingHealthSamples)
        #expect(try unarchivedAnchor(disk.loadAnchors()[anchorKey]) != nil)
        #expect(!HealthIngestHorizon.requestsYear(90))
        #expect(HealthIngestHorizon.requestsYear(365))
    }

    @Test func shorterBackfillDoesNotOpenTheYearGap() async throws {
        var preferences = HealthIngestPreferences.initial
        preferences.enabled = true
        let disk = try makeDisk()
        disk.saveAnchors([HealthIngestType.heartRate: try archivedAnchor(4)])
        disk.saveMappingVersion(HealthIngestWire.mappingVersion)
        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: preferences)
        await uploader.backfill(days: 90)
        #expect(disk.loadBackfillUntils().isEmpty)
        #expect(disk.loadHistoricalUntil() == nil)
        #expect(disk.loadHistoricalResume() == nil)
        #expect(disk.loadHorizon() == nil)
        #expect(disk.loadBackfillProgress()?.active == true)
        #expect(disk.loadBackfillProgress()?.days == 90)
        #expect(uploader.currentSnapshot().backfill?.days == 90)
        #expect(uploader.currentSnapshot().backfillRunning)
    }

    @Test func automaticFullYearWithoutAnchorsIsClearedOnLaunch() throws {
        let disk = try makeDisk()
        let start = Date().addingTimeInterval(-Double(HealthIngestHorizon.days) * 24 * 3600)
        disk.saveCursors([HealthIngestType.workout: start])
        disk.saveHistoricalResume(start)
        disk.saveHorizon(HealthIngestHorizon.Record(days: HealthIngestHorizon.days))
        disk.saveBackfillProgress(
            HealthIngestPersistedBackfill(
                days: 365,
                windowStart: start,
                rowsSent: 0,
                chosenDays: 7,
                active: true
            )
        )
        disk.saveMappingVersion(HealthIngestWire.mappingVersion)
        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        let status = uploader.publishRelaunchStatus()
        #expect(!status.backfillRunning)
        #expect(status.rewrite == nil)
        #expect(disk.loadCursors().isEmpty)
        #expect(disk.loadHistoricalResume() == nil)
        #expect(disk.loadHorizon()?.days == HealthIngestHorizon.legacyDays)
        #expect(disk.loadMappingVersion() == HealthIngestWire.mappingVersion)
        #expect(disk.loadAutoHorizonCancelled())
    }

    @Test func phoneWithoutAnchorsReadsTheFullYearOnlyAfterBackfillIsTapped() throws {
        let disk = try makeDisk()
        disk.saveMappingVersion(HealthIngestWire.mappingVersion)
        let launched = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        let idle = launched.publishRelaunchStatus()
        #expect(!idle.backfillRunning)
        #expect(disk.loadCursors().isEmpty)
        #expect(disk.loadAutoHorizonCancelled())

        launched.startRequestedHorizonBackfill()
        let cursor = try #require(disk.loadCursors()[HealthIngestType.workout])
        #expect(abs(Date().timeIntervalSince(cursor) - Double(HealthIngestHorizon.days) * 24 * 3600) < 30)
        #expect(disk.loadBackfillUntils()[HealthIngestType.workout] == nil)
        #expect(disk.loadHistoricalUntil() == nil)
        let resume = try #require(disk.loadHistoricalResume())
        #expect(abs(resume.timeIntervalSince(cursor)) < 5)
        #expect(disk.loadHorizon()?.days == HealthIngestHorizon.days)
        #expect(disk.loadMappingVersion() == HealthIngestWire.mappingVersion)
    }

    @Test func automaticYearExtensionIsClearedOnceAndAUserPassSurvivesRelaunch() throws {
        let disk = try makeDisk()
        let anchorKey = HealthIngestType.heartRate
        let anchor = try archivedAnchor(11)
        let now = Date()
        let gapStart = now.addingTimeInterval(-Double(HealthIngestHorizon.days) * 24 * 3600)
        let gapEnd = now.addingTimeInterval(-Double(HealthIngestHorizon.legacyDays) * 24 * 3600)
        let diabetesResume = Date(timeIntervalSince1970: 1_700_000_000)
        disk.saveMappingVersion(HealthIngestWire.mappingVersion)
        disk.saveAnchors([anchorKey: anchor])
        disk.saveCursors([anchorKey: gapStart])
        disk.saveBackfillUntils([anchorKey: gapEnd])
        disk.saveHistoricalResume(gapStart)
        disk.saveHistoricalUntil(gapEnd)
        disk.saveHorizon(HealthIngestHorizon.Record(days: HealthIngestHorizon.days))
        disk.saveBackfillProgress(
            HealthIngestPersistedBackfill(
                days: HealthIngestHorizon.days,
                windowStart: gapStart,
                rowsSent: 0,
                chosenDays: 7,
                active: true
            )
        )
        disk.saveDiabetesResume(diabetesResume)
        disk.saveUploadedIDs(["glucose": ["cgm:kept"]])
        disk.saveRewriteRowsSent(40)

        var preferences = HealthIngestPreferences.initial
        preferences.enabled = true
        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: preferences)
        let cleared = uploader.publishRelaunchStatus()
        #expect(!cleared.backfillRunning)
        #expect(cleared.backfill == nil)
        #expect(cleared.rewrite == nil)
        #expect(disk.loadCursors().isEmpty)
        #expect(disk.loadBackfillUntils().isEmpty)
        #expect(disk.loadHistoricalResume() == nil)
        #expect(disk.loadHistoricalUntil() == nil)
        #expect(disk.loadRewriteRowsSent() == 0)
        #expect(disk.loadHorizon()?.days == HealthIngestHorizon.legacyDays)
        #expect(disk.loadHorizon()?.pendingSince == nil)
        #expect(disk.loadBackfillProgress()?.active == false)
        #expect(disk.loadBackfillProgress()?.chosenDays == 7)
        #expect(disk.loadAutoHorizonCancelled())
        #expect(disk.loadMappingVersion() == HealthIngestWire.mappingVersion)
        #expect(disk.loadDiabetesResume() == diabetesResume)
        #expect(disk.loadUploadedIDs()["glucose"] == ["cgm:kept"])
        #expect(try unarchivedAnchor(disk.loadAnchors()[anchorKey]) != nil)

        uploader.cancelAutomaticHorizonIfNeeded()
        #expect(disk.loadCursors().isEmpty)
        #expect(try unarchivedAnchor(disk.loadAnchors()[anchorKey]) != nil)

        uploader.startRequestedHorizonBackfill()
        let userCursor = try #require(disk.loadCursors()[anchorKey])
        let userUntil = try #require(disk.loadBackfillUntils()[anchorKey])
        let userResume = try #require(disk.loadHistoricalResume())
        let userLimit = try #require(disk.loadHistoricalUntil())
        #expect(abs(Date().timeIntervalSince(userCursor) - Double(HealthIngestHorizon.days) * 24 * 3600) < 30)
        #expect(abs(Date().timeIntervalSince(userUntil) - Double(HealthIngestHorizon.legacyDays) * 24 * 3600) < 30)
        #expect(disk.loadHorizon()?.days == HealthIngestHorizon.days)
        #expect(disk.loadBackfillProgress()?.active == true)
        #expect(disk.loadDiabetesResume() == diabetesResume)
        #expect(try unarchivedAnchor(disk.loadAnchors()[anchorKey]) != nil)

        uploader.cancelAutomaticHorizonIfNeeded()
        #expect(disk.loadCursors()[anchorKey] == userCursor)
        #expect(disk.loadBackfillUntils()[anchorKey] == userUntil)
        #expect(disk.loadHistoricalResume() == userResume)
        #expect(disk.loadHistoricalUntil() == userLimit)

        let restarted = HealthIngestUploader(relaunchFrom: disk, preferences: preferences)
        let kept = restarted.publishRelaunchStatus()
        #expect(kept.backfillRunning)
        #expect(kept.backfill?.days == HealthIngestHorizon.days)
        #expect(disk.loadCursors()[anchorKey] == userCursor)
        #expect(disk.loadBackfillUntils()[anchorKey] == userUntil)
        #expect(disk.loadHistoricalResume() == userResume)
        #expect(disk.loadHistoricalUntil() == userLimit)
        #expect(disk.loadHorizon()?.days == HealthIngestHorizon.days)
        #expect(disk.loadMappingVersion() == HealthIngestWire.mappingVersion)
        #expect(disk.loadDiabetesResume() == diabetesResume)
        #expect(disk.loadUploadedIDs()["glucose"] == ["cgm:kept"])
        #expect(try unarchivedAnchor(disk.loadAnchors()[anchorKey]) != nil)
    }

    @Test func storedPendingExtensionIsDroppedWithoutMovingAnOpenBackfill() throws {
        let disk = try makeDisk()
        let anchorKey = HealthIngestType.heartRate
        let anchor = try archivedAnchor(3)
        let cursor = Date(timeIntervalSince1970: 1_700_000_000)
        let pendingSince = Date(timeIntervalSince1970: 1_600_000_000)
        let pendingUntil = Date(timeIntervalSince1970: 1_680_000_000)
        disk.saveAnchors([anchorKey: anchor])
        disk.saveCursors([anchorKey: cursor])
        disk.saveHorizon(
            HealthIngestHorizon.Record(
                days: HealthIngestHorizon.legacyDays,
                pendingSince: pendingSince,
                pendingUntil: pendingUntil
            )
        )
        disk.saveBackfillProgress(
            HealthIngestPersistedBackfill(
                days: 14,
                windowStart: cursor,
                rowsSent: 12,
                chosenDays: 14,
                active: true
            )
        )
        disk.saveMappingVersion(HealthIngestWire.mappingVersion)
        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        let status = uploader.publishRelaunchStatus()
        #expect(status.backfillRunning)
        #expect(status.backfill?.days == 14)
        #expect(disk.loadCursors()[anchorKey] == cursor)
        #expect(disk.loadBackfillUntils().isEmpty)
        #expect(disk.loadHistoricalResume() == nil)
        #expect(disk.loadHorizon()?.days == HealthIngestHorizon.legacyDays)
        #expect(disk.loadHorizon()?.pendingSince == nil)
        #expect(disk.loadAutoHorizonCancelled())
        #expect(try unarchivedAnchor(disk.loadAnchors()[anchorKey]) != nil)

        let again = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        let kept = again.publishRelaunchStatus()
        #expect(kept.backfillRunning)
        #expect(disk.loadCursors()[anchorKey] == cursor)
        #expect(disk.loadHorizon()?.pendingSince == nil)
    }

    @Test func manualBackfillWithoutAHorizonSurvivesLaunch() throws {
        let disk = try makeDisk()
        let cursor = Date(timeIntervalSince1970: 1_720_000_000)
        disk.saveAnchors([HealthIngestType.heartRate: try archivedAnchor(2)])
        disk.saveCursors([HealthIngestType.heartRate: cursor])
        disk.saveBackfillProgress(
            HealthIngestPersistedBackfill(
                days: 7,
                windowStart: cursor,
                rowsSent: 3,
                chosenDays: 7,
                active: true
            )
        )
        disk.saveMappingVersion(HealthIngestWire.mappingVersion)
        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        let status = uploader.publishRelaunchStatus()
        #expect(status.backfillRunning)
        #expect(status.backfill?.days == 7)
        #expect(status.backfill?.rowsSent == 3)
        #expect(disk.loadCursors()[HealthIngestType.heartRate] == cursor)
        #expect(disk.loadAutoHorizonCancelled())
        #expect(try unarchivedAnchor(disk.loadAnchors()[HealthIngestType.heartRate]) != nil)
        let restarted = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        let kept = restarted.publishRelaunchStatus()
        #expect(kept.backfillRunning)
        #expect(kept.backfill?.days == 7)
        #expect(disk.loadCursors()[HealthIngestType.heartRate] == cursor)
        #expect(disk.loadMappingVersion() == HealthIngestWire.mappingVersion)
    }

    @Test func finishedYearRechecksHealthKitAndKeepsTheMappingRewind() throws {
        let disk = try makeDisk()
        let anchor = try archivedAnchor(8)
        let rewind = Date(timeIntervalSince1970: 1_710_000_000)
        disk.saveAnchors([HealthIngestType.heartRate: anchor])
        disk.saveHorizon(HealthIngestHorizon.Record(days: HealthIngestHorizon.days))
        disk.saveHistoricalResume(rewind)
        disk.saveMappingVersion(HealthIngestWire.mappingVersion)
        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        let status = uploader.publishRelaunchStatus()
        // The year looks finished because the old reader deleted cursors, including a
        // short page that never reached the end. Version 2 reads those types again
        // from the start of the recorded year. The Core Data rewrite cursor stays.
        #expect(status.backfillRunning)
        #expect(status.backfill?.days == HealthIngestHorizon.days)
        #expect(status.backfill?.day == 1)
        #expect(status.rewrite != nil)
        #expect(disk.loadHistoricalResume() == rewind)
        let cursor = try #require(disk.loadCursors()[HealthIngestType.sleepStage])
        #expect(abs(Date().timeIntervalSince(cursor) - Double(HealthIngestHorizon.days) * 24 * 3600) < 30)
        #expect(disk.loadCursors()[HealthIngestType.hkGlucose] == cursor)
        #expect(disk.loadCursors()[HealthIngestType.hkInsulin] == cursor)
        #expect(disk.loadCursors()[HealthIngestType.hkCarbs] == cursor)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.sleepStage]?.completed == false)
        #expect(disk.loadHorizon()?.days == HealthIngestHorizon.days)
        #expect(disk.loadAutoHorizonCancelled())
        #expect(try unarchivedAnchor(disk.loadAnchors()[HealthIngestType.heartRate]) != nil)

        uploader.startRequestedHorizonBackfill()
        #expect(disk.loadHistoricalResume() == rewind)
        #expect(disk.loadBackfillUntils()[HealthIngestType.heartRate] != nil)
        #expect(disk.loadHorizon()?.days == HealthIngestHorizon.days)
        #expect(try unarchivedAnchor(disk.loadAnchors()[HealthIngestType.heartRate]) != nil)
    }

    @Test func migrationPlanClearsAnAutomaticPassOnce() {
        let started = HealthIngestHorizonMigration.Input(
            alreadyCancelled: false,
            horizon: HealthIngestHorizon.Record(days: 365),
            backfillActive: true,
            backfillDays: 365,
            hasHistoricalResume: true,
            hasHistoricalUntil: true,
            hasBackfillCursors: true
        )
        #expect(HealthIngestHorizonMigration.plan(started) == .cancelStartedExtension)
        var done = started
        done.alreadyCancelled = true
        #expect(HealthIngestHorizonMigration.plan(done) == .alreadyDone)

        let pending = HealthIngestHorizonMigration.Input(
            alreadyCancelled: false,
            horizon: HealthIngestHorizon.Record(
                days: 90,
                pendingSince: Date(timeIntervalSince1970: 10),
                pendingUntil: Date(timeIntervalSince1970: 20)
            ),
            backfillActive: true,
            backfillDays: 14,
            hasHistoricalResume: false,
            hasHistoricalUntil: false,
            hasBackfillCursors: true
        )
        #expect(
            HealthIngestHorizonMigration.plan(pending)
                == .clearPending(HealthIngestHorizon.Record(days: 90))
        )

        let finished = HealthIngestHorizonMigration.Input(
            alreadyCancelled: false,
            horizon: HealthIngestHorizon.Record(days: 365),
            backfillActive: false,
            backfillDays: 0,
            hasHistoricalResume: false,
            hasHistoricalUntil: false,
            hasBackfillCursors: false
        )
        #expect(HealthIngestHorizonMigration.plan(finished) == .markChecked)

        let rewrite = HealthIngestHorizonMigration.Input(
            alreadyCancelled: false,
            horizon: HealthIngestHorizon.Record(days: 365),
            backfillActive: false,
            backfillDays: 0,
            hasHistoricalResume: true,
            hasHistoricalUntil: false,
            hasBackfillCursors: false
        )
        #expect(HealthIngestHorizonMigration.plan(rewrite) == .markChecked)
    }

    @Test func historicalGapStopsAtTheCoveredEdgeAndReadsLiveFirst() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let start = HealthIngestHorizon.date(daysAgo: HealthIngestHorizon.days, now: now)
        let limit = HealthIngestHorizon.date(daysAgo: HealthIngestHorizon.legacyDays, now: now)
        let chunk: TimeInterval = 2 * 24 * 3600
        let first = HealthIngestDiabetesSchedule.plan(
            now: now,
            chunk: chunk,
            lastLiveSuccess: nil,
            backfillRequest: nil,
            diabetesResume: nil,
            historicalResume: start,
            historicalUntil: limit
        )
        #expect(first.reads.map(\.role) == [.live, .historical])
        #expect(first.reads[1].since == start)
        #expect(first.reads[1].until == start.addingTimeInterval(chunk))
        #expect(first.historicalResume == start.addingTimeInterval(chunk))

        let near = limit.addingTimeInterval(-24 * 3600)
        let finishing = HealthIngestDiabetesSchedule.plan(
            now: now,
            chunk: chunk,
            lastLiveSuccess: nil,
            backfillRequest: nil,
            diabetesResume: nil,
            historicalResume: near,
            historicalUntil: limit
        )
        #expect(finishing.reads[0].role == .live)
        #expect(finishing.reads[1].since == near)
        #expect(finishing.reads[1].until == limit)
        #expect(finishing.historicalResume == nil)

        let disk = try makeDisk()
        disk.saveMappingVersion(HealthIngestWire.mappingVersion)
        disk.saveHistoricalResume(near)
        disk.saveHistoricalUntil(limit)
        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: .initial)
        final class Seen: @unchecked Sendable {
            var roles: [HealthIngestDiabetesSchedule.Read.Role] = []
            var until: Date?
        }
        let seen = Seen()
        _ = await uploader.runScheduledDiabetesPass(
            now: now,
            chunk: chunk,
            read: { spec in
                seen.roles.append(spec.role)
                if spec.role == .historical { seen.until = spec.until }
                return ([], [])
            },
            onHealthKitBackfill: { _ in
                Issue.record("A horizon gap must not start another HealthKit window")
            },
            enqueue: { _ in }
        )
        #expect(seen.roles == [.live, .historical])
        #expect(seen.until == limit)
        #expect(disk.loadHistoricalResume() == nil)
        #expect(disk.loadHistoricalUntil() == nil)
    }

    @Test func boundedHealthKitPageDoesNotEmitSamplesPastTheCoveredEdge() async throws {
        let disk = try makeDisk()
        let queries = ScriptedHealthKitQueries()
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.protectedDataOverride = true
        let preferences = heartOnlyPreferences()
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let sampleStart = since.addingTimeInterval(500)
        let heart = try #require(HKQuantityType.quantityType(forIdentifier: .heartRate))
        queries.heartSample = HKQuantitySample(
            type: heart,
            quantity: HKQuantity(unit: HKUnit.count().unitDivided(by: .minute()), doubleValue: 70),
            start: sampleStart,
            end: sampleStart
        )
        reader.beginBackfill(since: since, until: sampleStart, preferences: preferences)
        var sunk = 0
        let dropped = await reader.backfill(preferences: preferences, pageLimit: 50, maxPages: 2, sink: { records in
            sunk += records.count
        })
        #expect(dropped.isEmpty)
        #expect(sunk == 0)
        #expect(disk.loadCursors()[HealthIngestType.heartRate] == nil)

        reader.beginBackfill(since: since, until: sampleStart.addingTimeInterval(10), preferences: preferences)
        #expect(disk.loadBackfillUntils()[HealthIngestType.heartRate] == sampleStart.addingTimeInterval(10))
        let kept = await reader.backfill(preferences: preferences, pageLimit: 50, maxPages: 2, sink: { records in
            sunk += records.count
        })
        #expect(kept.isEmpty)
        #expect(sunk == 1)
        // The sample was read. The exact cursor moves just past it; the window is not finished.
        let keptCursor = try #require(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.cursorSeconds)
        #expect(keptCursor > sampleStart.timeIntervalSinceReferenceDate)
        #expect(keptCursor < sampleStart.addingTimeInterval(10).timeIntervalSinceReferenceDate)
        #expect(disk.loadBackfillUntils()[HealthIngestType.heartRate] == sampleStart.addingTimeInterval(10))
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.completed == false)

        queries.sampleFormats.removeAll()
        queries.heartSample = nil
        reader.beginBackfill(since: since, until: since.addingTimeInterval(1_000), preferences: preferences)
        _ = await reader.backfill(preferences: preferences, pageLimit: 10, maxPages: 3, sink: { _ in })
        let bounded = try #require(queries.sampleFormats.first)
        queries.sampleFormats.removeAll()
        // The bounded page was empty, so heart is finished through its end.
        // Reading through now is a larger window and starts at that covered edge.
        // Resting heart rate and HRV are still earlier in the same category, and
        // the pass reads the oldest cursor first, so heart is the third page.
        reader.beginBackfill(since: since, preferences: preferences)
        _ = await reader.backfill(preferences: preferences, pageLimit: 10, maxPages: 3, sink: { _ in })
        let open = try #require(queries.sampleFormats.first)
        let covered = since.addingTimeInterval(1_000)
        let chunk = HealthIngestBackfillRead.spec(for: HealthIngestType.heartRate).chunk
        let expected = HKQuery.predicateForSamples(
            withStart: covered,
            end: covered.addingTimeInterval(chunk),
            options: .strictStartDate
        ).predicateFormat
        #expect(open == expected)
        #expect(open != bounded)
    }

    @Test func shortPageDoesNotFinishTheSleepBackfill() async throws {
        let disk = try makeDisk()
        let queries = SleepBackfillQueries()
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.protectedDataOverride = true
        let preferences = preferences(only: .sleep)
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let sleepType = try #require(HKCategoryType.categoryType(forIdentifier: .sleepAnalysis))
        let first = HKCategorySample(
            type: sleepType,
            value: HKCategoryValueSleepAnalysis.asleepCore.rawValue,
            start: since.addingTimeInterval(60),
            end: since.addingTimeInterval(660)
        )
        let second = HKCategorySample(
            type: sleepType,
            value: HKCategoryValueSleepAnalysis.asleepDeep.rawValue,
            start: since.addingTimeInterval(700),
            end: since.addingTimeInterval(1_300)
        )
        queries.pages = [[first, second]]
        // The open window ends inside the shared chunk, so the empty page is the last one.
        reader.backfillStateNow = since.addingTimeInterval(2 * 24 * 3600)
        reader.beginBackfill(since: since, preferences: preferences)
        var sunk = 0
        let shortPage = await reader.backfill(preferences: preferences, pageLimit: 10, maxPages: 1, sink: { records in
            sunk += records.count
        })
        #expect(shortPage.isEmpty)
        #expect(sunk == 2)
        #expect(queries.calls == 1)
        let openCursor = try #require(disk.loadCursors()[HealthIngestType.sleepStage])
        let openNow = try #require(reader.backfillStateNow)
        let openSeconds = try #require(disk.loadBackfillState()?.types[HealthIngestType.sleepStage]?.cursorSeconds)
        #expect(openSeconds > second.startDate.timeIntervalSinceReferenceDate)
        #expect(openSeconds < openNow.timeIntervalSinceReferenceDate)
        #expect(openCursor <= openNow)
        let open = try #require(disk.loadBackfillState()?.types[HealthIngestType.sleepStage])
        #expect(!open.completed)
        #expect(open.lastPageSize == 2)
        #expect(open.lastErrorCode == nil)
        #expect(open.cursor == openCursor)

        let emptied = await reader.backfill(preferences: preferences, pageLimit: 10, maxPages: 1, sink: { _ in })
        #expect(emptied.isEmpty)
        #expect(queries.calls == 2)
        #expect(disk.loadCursors()[HealthIngestType.sleepStage] == nil)
        let finished = try #require(disk.loadBackfillState()?.types[HealthIngestType.sleepStage])
        #expect(finished.completed)
        #expect(finished.cursor == reader.backfillStateNow)
        #expect(finished.lastPageSize == 0)
        #expect(finished.lastErrorCode == nil)
    }

    @Test func oldBackfillStateReopensTypesMarkedFinished() throws {
        let disk = try makeDisk()
        let window = Date(timeIntervalSince1970: 1_700_000_000)
        let heartCursor = window.addingTimeInterval(12 * 24 * 3600)
        disk.saveCursors([HealthIngestType.heartRate: heartCursor])
        disk.saveBackfillProgress(
            HealthIngestPersistedBackfill(
                days: 365,
                windowStart: window,
                rowsSent: 999,
                chosenDays: 365,
                active: true
            )
        )
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk)
        _ = reader.oldestPendingCursor(preferences: .initial)
        let file = disk.loadBackfillState()
        #expect(file?.version == HealthIngestBackfillStateMigration.currentVersion)
        let sleep = file?.types[HealthIngestType.sleepStage]
        #expect(sleep?.completed == false)
        #expect(sleep?.cursor == window)
        #expect(sleep?.lastPageSize == nil)
        #expect(sleep?.lastErrorCode == nil)
        #expect(file?.types[HealthIngestType.heartRate]?.cursor == heartCursor)
        #expect(file?.types[HealthIngestType.heartRate]?.completed == false)
        #expect(file?.types[HealthIngestType.hkGlucose]?.cursor == window)
        #expect(file?.types[HealthIngestType.hkGlucose]?.completed == false)
        #expect(file?.types[HealthIngestType.hkInsulin]?.cursor == window)
        #expect(file?.types[HealthIngestType.hkCarbs]?.cursor == window)
        #expect(disk.loadCursors()[HealthIngestType.sleepStage] == window)
        #expect(disk.loadCursors()[HealthIngestType.heartRate] == heartCursor)

        let again = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk)
        _ = again.oldestPendingCursor(preferences: .initial)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.cursor == heartCursor)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.sleepStage]?.cursor == window)
    }

    @Test func recordedYearReopensFinishedTypesFromTheWindowStart() throws {
        let disk = try makeDisk()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        disk.saveHorizon(HealthIngestHorizon.Record(days: HealthIngestHorizon.days))
        disk.saveBackfillProgress(
            HealthIngestPersistedBackfill(
                days: 0,
                windowStart: Date(timeIntervalSince1970: 0),
                rowsSent: 0,
                chosenDays: 7,
                active: false
            )
        )
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk)
        reader.backfillStateNow = now
        _ = reader.oldestPendingCursor(preferences: .initial)
        let expected = now.addingTimeInterval(-Double(HealthIngestHorizon.days) * 24 * 3600)
        let file = disk.loadBackfillState()
        #expect(file?.types[HealthIngestType.sleepStage]?.completed == false)
        #expect(file?.types[HealthIngestType.sleepStage]?.cursor == expected)
        #expect(file?.types[HealthIngestType.hkInsulin]?.cursor == expected)
        #expect(file?.types[HealthIngestType.hkCarbs]?.cursor == expected)
        #expect(disk.loadCursors()[HealthIngestType.sleepStage] == expected)

        let legacy = try makeDisk()
        legacy.saveHorizon(HealthIngestHorizon.Record(days: HealthIngestHorizon.legacyDays))
        let untouched = HealthIngestHealthKitReader(store: HKHealthStore(), disk: legacy)
        _ = untouched.oldestPendingCursor(preferences: .initial)
        #expect(legacy.loadCursors().isEmpty)
        #expect(legacy.loadBackfillState()?.types.isEmpty == true)
        #expect(legacy.loadBackfillState()?.version == HealthIngestBackfillStateMigration.currentVersion)
    }

    @Test func currentBackfillStateIsNotReopened() throws {
        let disk = try makeDisk()
        let cursor = Date(timeIntervalSince1970: 1_700_000_000)
        disk.saveHorizon(HealthIngestHorizon.Record(days: HealthIngestHorizon.days))
        disk.saveBackfillState(
            HealthIngestBackfillStateFile(
                version: HealthIngestBackfillStateMigration.currentVersion,
                types: [
                    HealthIngestType.sleepStage: HealthIngestTypeBackfillState(
                        cursor: cursor,
                        lastPageSize: 3,
                        lastErrorCode: nil,
                        completed: true
                    )
                ]
            )
        )
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk)
        _ = reader.oldestPendingCursor(preferences: .initial)
        let sleep = disk.loadBackfillState()?.types[HealthIngestType.sleepStage]
        #expect(sleep?.completed == true)
        #expect(sleep?.cursor == cursor)
        #expect(sleep?.lastPageSize == 3)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.hkGlucose] == nil)
        #expect(disk.loadCursors()[HealthIngestType.sleepStage] == nil)
        #expect(!reader.hasPendingBackfill(preferences: .initial))
    }

    @Test func freshInstallDoesNotStartABackfillFromTheStateVersion() throws {
        let disk = try makeDisk()
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk)
        _ = reader.oldestPendingCursor(preferences: .initial)
        #expect(disk.loadCursors().isEmpty)
        #expect(disk.loadBackfillState()?.version == HealthIngestBackfillStateMigration.currentVersion)
        #expect(disk.loadBackfillState()?.types.isEmpty == true)
        #expect(!reader.hasPendingBackfill(preferences: .initial))
    }

    @Test func completedTypeKeepsItsBoundAndIsNotReread() async throws {
        let disk = try makeDisk()
        let queries = SleepBackfillQueries()
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.protectedDataOverride = true
        let preferences = preferences(only: .sleep)
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let until = since.addingTimeInterval(10 * 24 * 3600)
        reader.beginBackfill(since: since, until: until, preferences: preferences)
        let first = await reader.backfill(preferences: preferences, pageLimit: 10, maxPages: 2, sink: { _ in })
        #expect(first.isEmpty)
        #expect(queries.calls == 1)
        let finished = try #require(disk.loadBackfillState()?.types[HealthIngestType.sleepStage])
        #expect(finished.completed)
        #expect(finished.coveredUntil == until)
        #expect(disk.loadBackfillUntils()[HealthIngestType.sleepStage] == until)

        reader.beginBackfill(since: since, until: until, preferences: preferences)
        _ = await reader.backfill(preferences: preferences, pageLimit: 10, maxPages: 2, sink: { _ in })
        #expect(queries.calls == 1)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.sleepStage]?.completed == true)
        #expect(disk.loadBackfillUntils()[HealthIngestType.sleepStage] == until)

        let earlier = since.addingTimeInterval(-24 * 3600)
        reader.beginBackfill(since: earlier, until: until, preferences: preferences)
        _ = await reader.backfill(preferences: preferences, pageLimit: 10, maxPages: 2, sink: { _ in })
        #expect(queries.calls == 2)
        let extended = try #require(disk.loadBackfillState()?.types[HealthIngestType.sleepStage])
        #expect(extended.completed)
        #expect(extended.windowStart == earlier)
        #expect(extended.coveredUntil == until)
        #expect(disk.loadBackfillUntils()[HealthIngestType.sleepStage] == until)
        let gap = HKQuery.predicateForSamples(withStart: earlier, end: since, options: .strictStartDate)
        #expect(queries.predicates.last?.predicateFormat == gap.predicateFormat)
    }

    @Test func workoutTimeoutIsVisibleWhileHeartAdvances() async throws {
        let disk = try makeDisk()
        let queries = RecordingHealthQueries()
        let heart = try #require(HKQuantityType.quantityType(forIdentifier: .heartRate))
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let sampleStart = since.addingTimeInterval(3_600)
        queries.failIdentifiers = [HKWorkoutType.workoutType().identifier]
        queries.samplesByIdentifier[heart.identifier] = [
            HKQuantitySample(
                type: heart,
                quantity: HKQuantity(unit: HKUnit.count().unitDivided(by: .minute()), doubleValue: 70),
                start: sampleStart,
                end: sampleStart
            )
        ]
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.protectedDataOverride = true
        let preferences = preferences(Set([.heart, .workouts]))
        reader.beginBackfill(since: since, preferences: preferences)
        let workoutCursor = disk.loadCursors()[HealthIngestType.workout]
        var sunk = 0
        let failures = await reader.backfill(preferences: preferences, pageLimit: 50, maxPages: 4, sink: { records in
            sunk += records.count
        })
        #expect(failures.contains { $0.kind == .read })
        #expect(sunk == 1)
        #expect(disk.loadCursors()[HealthIngestType.workout] == workoutCursor)
        let heartMoved = try #require(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.cursorSeconds)
        #expect(heartMoved > sampleStart.timeIntervalSinceReferenceDate)
        #expect(
            disk.loadBackfillState()?.types[HealthIngestType.workout]?.lastErrorCode
                == HealthIngestBackfillErrorCode.timedOut
        )
        let errors = reader.readErrors(preferences: preferences)
        let workoutChunk = HealthIngestBackfillRead.spec(for: HealthIngestType.workout).chunk
        #expect(errors == [
            HealthIngestTypeReadError(
                recordType: HealthIngestType.workout,
                code: HealthIngestBackfillErrorCode.timedOut,
                consecutiveFailures: 1,
                chunkSeconds: workoutChunk / 2
            )
        ])
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.chunkSeconds == nil)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.workout]?.chunkSeconds == workoutChunk / 2)
        let status = HealthIngestStatus(
            backfillRunning: true,
            backfill: HealthIngestBackfillProgress(
                days: 365,
                day: 1,
                rowsSent: sunk,
                phase: HealthIngestBackfillPhase.readingHealthSamples,
                fraction: 0
            ),
            typeReadErrors: errors
        )
        #expect(status.stateTitle == "Backfilling")
        #expect(status.showsStatusSpinner)
        #expect(status.backfill != nil)
        #expect(status.readErrorLine == nil)
    }

    @Test func stuckReopenKeepsItsCursorAndRegainsTheBound() async throws {
        let window = Date(timeIntervalSince1970: 1_700_000_000)
        let gapEnd = window.addingTimeInterval(275 * 24 * 3600)
        let heartCursor = window.addingTimeInterval(40 * 24 * 3600)
        let old = """
        {"types":{"heart_rate":{"completed":false,"cursor":"\(HealthIngestTime.string(from: heartCursor))","lastPageSize":12},"workout":{"completed":false,"cursor":"\(HealthIngestTime.string(from: window))","lastErrorCode":1001}},"version":2}
        """
        let decoded = try HealthIngestWire.makeDecoder().decode(HealthIngestBackfillStateFile.self, from: Data(old.utf8))
        #expect(decoded.version == 2)
        #expect(decoded.types[HealthIngestType.workout]?.windowStart == nil)
        #expect(decoded.types[HealthIngestType.workout]?.lastErrorCode == HealthIngestBackfillErrorCode.timedOut)
        #expect(decoded.types[HealthIngestType.heartRate]?.cursor == heartCursor)

        let disk = try makeDisk()
        disk.saveBackfillState(decoded)
        disk.saveBackfillUntils([HealthIngestType.heartRate: gapEnd])
        disk.saveCursors([
            HealthIngestType.workout: window,
            HealthIngestType.heartRate: heartCursor
        ])
        disk.saveBackfillProgress(
            HealthIngestPersistedBackfill(
                days: 365,
                windowStart: window,
                rowsSent: 225_232,
                chosenDays: 365,
                active: true
            )
        )
        let queries = RecordingHealthQueries()
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.protectedDataOverride = true
        reader.backfillStateNow = gapEnd.addingTimeInterval(90 * 24 * 3600)
        _ = reader.oldestPendingCursor(preferences: .initial)
        let file = try #require(disk.loadBackfillState())
        #expect(file.version == HealthIngestBackfillStateMigration.currentVersion)
        let workout = try #require(file.types[HealthIngestType.workout])
        #expect(workout.cursor == window)
        #expect(!workout.completed)
        #expect(workout.lastErrorCode == HealthIngestBackfillErrorCode.timedOut)
        #expect(disk.loadBackfillUntils()[HealthIngestType.workout] == gapEnd)
        #expect(file.types[HealthIngestType.heartRate]?.cursor == heartCursor)
        #expect(disk.loadCursors()[HealthIngestType.heartRate] == heartCursor)

        let fromHistory = try makeDisk()
        fromHistory.saveBackfillState(decoded)
        fromHistory.saveHistoricalUntil(gapEnd)
        fromHistory.saveBackfillProgress(
            HealthIngestPersistedBackfill(
                days: 365,
                windowStart: window,
                rowsSent: 1,
                chosenDays: 365,
                active: true
            )
        )
        let historyReader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: fromHistory)
        _ = historyReader.oldestPendingCursor(preferences: .initial)
        #expect(fromHistory.loadBackfillUntils()[HealthIngestType.workout] == gapEnd)
        #expect(fromHistory.loadBackfillState()?.types[HealthIngestType.workout]?.cursor == window)
        #expect(fromHistory.loadBackfillState()?.types[HealthIngestType.heartRate]?.cursor == heartCursor)

        queries.predicates.removeAll()
        let read = await reader.backfill(preferences: preferences(only: .workouts), pageLimit: 10, maxPages: 1, sink: { _ in })
        #expect(read.isEmpty)
        let chunkEnd = window.addingTimeInterval(HealthIngestBackfillRead.spec(for: HealthIngestType.workout).chunk)
        let bounded = HKQuery.predicateForSamples(withStart: window, end: chunkEnd, options: .strictStartDate)
        let unbounded = HKQuery.predicateForSamples(withStart: window, end: nil, options: .strictStartDate)
        let predicate = try #require(queries.predicates.first)
        #expect(predicate.predicateFormat == bounded.predicateFormat)
        #expect(predicate.predicateFormat != unbounded.predicateFormat)
        #expect(disk.loadCursors()[HealthIngestType.workout] == chunkEnd)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.workout]?.lastErrorCode == nil)
        #expect(disk.loadCursors()[HealthIngestType.heartRate] == heartCursor)
    }

    @Test func workoutPageIsNotAYearQuery() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let since = now.addingTimeInterval(-Double(HealthIngestHorizon.days) * 24 * 3600)
        let disk = try makeDisk()
        let queries = RecordingHealthQueries()
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.protectedDataOverride = true
        reader.backfillStateNow = now
        reader.beginBackfill(since: since, preferences: preferences(only: .workouts))
        let read = await reader.backfill(preferences: preferences(only: .workouts), pageLimit: 10, maxPages: 1, sink: { _ in })
        #expect(read.isEmpty)
        let chunkEnd = since.addingTimeInterval(HealthIngestBackfillRead.spec(for: HealthIngestType.workout).chunk)
        #expect(disk.loadCursors()[HealthIngestType.workout] == chunkEnd)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.workout]?.completed == false)
        let bounded = HKQuery.predicateForSamples(withStart: since, end: chunkEnd, options: .strictStartDate)
        let unbounded = HKQuery.predicateForSamples(withStart: since, end: nil, options: .strictStartDate)
        let predicate = try #require(queries.predicates.first)
        #expect(predicate.predicateFormat == bounded.predicateFormat)
        #expect(predicate.predicateFormat != unbounded.predicateFormat)
    }

    @Test func yearGapProgressCompletesAtTheCoveredEdge() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let start = HealthIngestHorizon.date(daysAgo: HealthIngestHorizon.days, now: now)
        let until = HealthIngestHorizon.date(daysAgo: HealthIngestHorizon.legacyDays, now: now)
        let done = HealthIngestBackfillProgress.measure(
            start: start,
            frontier: until,
            days: HealthIngestHorizon.days,
            rowsSent: 20,
            phase: HealthIngestBackfillPhase.readingHealthSamples,
            end: until
        )
        #expect(done.fraction == 1)
        #expect(done.day == HealthIngestHorizon.days)
        #expect(done.days == HealthIngestHorizon.days)

        let partial = HealthIngestBackfillProgress.measure(
            start: start,
            frontier: start.addingTimeInterval(until.timeIntervalSince(start) / 2),
            days: HealthIngestHorizon.days,
            rowsSent: 10,
            phase: HealthIngestBackfillPhase.readingHealthSamples,
            end: until
        )
        #expect(partial.fraction < 1)
        #expect(partial.fraction > 0)
        #expect(partial.day < HealthIngestHorizon.days)
        #expect(partial.days == HealthIngestHorizon.days)

        let unscaled = HealthIngestBackfillProgress.measure(
            start: start,
            frontier: until,
            days: HealthIngestHorizon.days,
            rowsSent: 20,
            phase: HealthIngestBackfillPhase.readingHealthSamples
        )
        #expect(unscaled.fraction < 1)
        #expect(unscaled.day < HealthIngestHorizon.days)

        let disk = try makeDisk()
        disk.saveBackfillProgress(
            HealthIngestPersistedBackfill(
                days: HealthIngestHorizon.days,
                windowStart: start,
                rowsSent: 20,
                chosenDays: HealthIngestHorizon.days,
                active: true
            )
        )
        disk.saveBackfillUntils([HealthIngestType.heartRate: until])
        disk.saveCursors([HealthIngestType.heartRate: until])
        disk.saveBackfillState(
            HealthIngestBackfillStateFile(
                version: HealthIngestBackfillStateMigration.currentVersion,
                types: [
                    HealthIngestType.heartRate: HealthIngestTypeBackfillState(
                        cursor: until,
                        lastPageSize: 1,
                        lastErrorCode: nil,
                        completed: false
                    )
                ]
            )
        )
        var preferences = HealthIngestPreferences.initial
        preferences.enabled = true
        preferences.baseURL = "https://example.ts.net"
        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: preferences)
        let progress = try #require(uploader.publishRelaunchStatus().backfill)
        #expect(progress.fraction == 1)
        #expect(progress.day == HealthIngestHorizon.days)
        #expect(progress.days == HealthIngestHorizon.days)
        #expect(progress.rowsSent == 20)
    }

    @Test func everyBackfillTypeUsesTheSharedChunkedReader() async throws {
        let kinds = HealthIngestHealthKitReader.backfillKinds()
        #expect(kinds.map(\.recordType).count == Set(kinds.map(\.recordType)).count)
        #expect(!kinds.isEmpty)
        for kind in kinds {
            #expect(HealthIngestBackfillRead.specs[kind.recordType] != nil)
        }
        #expect(HealthIngestBackfillRead.spec(for: "not-a-type") == HealthIngestBackfillRead.fallback)

        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let now = since.addingTimeInterval(Double(HealthIngestHorizon.days) * 24 * 3600)
        let disk = try makeDisk()
        let queries = ChunkedBackfillQueries()
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.protectedDataOverride = true
        reader.backfillStateNow = now
        reader.beginBackfill(since: since, preferences: .initial)
        let read = await reader.backfill(
            preferences: .initial,
            pageLimit: 20,
            maxPages: kinds.count,
            sink: { _ in }
        )
        #expect(read.isEmpty)
        #expect(queries.calls.count == kinds.count)
        for kind in kinds {
            let spec = HealthIngestBackfillRead.spec(for: kind.recordType)
            let page = HealthIngestBackfillPage.query(cursor: since, until: nil, now: now, chunk: spec.chunk)
            let expected = HKQuery.predicateForSamples(withStart: since, end: page.end, options: .strictStartDate)
            let call = try #require(queries.calls.first { $0.identifier == kind.sampleIdentifier })
            #expect(call.predicate.predicateFormat == expected.predicateFormat)
            #expect(call.timeout == spec.timeout)
            #expect(disk.loadCursors()[kind.recordType] == page.emptyAdvance)
            #expect(disk.loadBackfillState()?.types[kind.recordType]?.completed == false)
        }
    }

    @Test func emptyChunkAdvancesAndAFullPageDoesNotSkip() async throws {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let now = since.addingTimeInterval(Double(HealthIngestHorizon.days) * 24 * 3600)
        let chunk = HealthIngestBackfillRead.spec(for: HealthIngestType.exerciseMinutes).chunk
        let disk = try makeDisk()
        let queries = ChunkedBackfillQueries()
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.protectedDataOverride = true
        reader.backfillStateNow = now
        let activity = preferences(only: .activity)
        let heartOnly = preferences(only: .heart)
        reader.beginBackfill(since: since, until: now, preferences: activity)

        let first = await reader.backfill(preferences: activity, pageLimit: 10, maxPages: 2, sink: { _ in })
        #expect(first.isEmpty)
        #expect(disk.loadCursors()[HealthIngestType.exerciseMinutes] == since.addingTimeInterval(chunk))
        #expect(disk.loadCursors()[HealthIngestType.activeEnergy] == since.addingTimeInterval(chunk))
        #expect(disk.loadBackfillState()?.types[HealthIngestType.exerciseMinutes]?.completed == false)

        let second = await reader.backfill(preferences: activity, pageLimit: 10, maxPages: 2, sink: { _ in })
        #expect(second.isEmpty)
        #expect(disk.loadCursors()[HealthIngestType.exerciseMinutes] == since.addingTimeInterval(chunk * 2))
        #expect(disk.loadBackfillState()?.types[HealthIngestType.exerciseMinutes]?.completed == false)

        let heart = try #require(HKQuantityType.quantityType(forIdentifier: .heartRate))
        let samples = (0 ..< 3).map { index in
            HKQuantitySample(
                type: heart,
                quantity: HKQuantity(unit: HKUnit.count().unitDivided(by: .minute()), doubleValue: 70),
                start: since.addingTimeInterval(Double(index + 1) * 10),
                end: since.addingTimeInterval(Double(index + 1) * 10)
            )
        }
        queries.samplesByIdentifier[heart.identifier] = samples
        let heartDisk = try makeDisk()
        let heartQueries = ChunkedBackfillQueries()
        heartQueries.samplesByIdentifier = queries.samplesByIdentifier
        let heartReader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: heartDisk, queries: heartQueries)
        heartReader.protectedDataOverride = true
        heartReader.backfillStateNow = now
        heartReader.beginBackfill(since: since, until: now, preferences: heartOnly)
        var sunk = 0
        let full = await heartReader.backfill(
            preferences: heartOnly,
            pageLimit: samples.count,
            maxPages: 1,
            sink: { records in sunk += records.count }
        )
        #expect(full.isEmpty)
        #expect(sunk == samples.count)
        let heartChunk = HealthIngestBackfillRead.spec(for: HealthIngestType.heartRate).chunk
        // A full page stops on its last sample. The rest of the chunk is still unread.
        #expect(heartDisk.loadCursors()[HealthIngestType.heartRate] == samples.last?.startDate)
        #expect(heartDisk.loadCursors()[HealthIngestType.heartRate] != since.addingTimeInterval(heartChunk))
        #expect(heartDisk.loadBackfillState()?.types[HealthIngestType.heartRate]?.completed == false)
    }

    @Test func timeoutDoesNotStarveTheNextTypeAndTheErrorIsShown() async throws {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let now = since.addingTimeInterval(Double(HealthIngestHorizon.days) * 24 * 3600)
        let workout = HKWorkoutType.workoutType()
        let active = try #require(HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned))
        let exercise = try #require(HKQuantityType.quantityType(forIdentifier: .appleExerciseTime))
        let queries = ChunkedBackfillQueries()
        queries.failIdentifiers = [workout.identifier, active.identifier]
        let disk = try makeDisk()
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.protectedDataOverride = true
        reader.backfillStateNow = now
        let preferences = preferences(Set([.workouts, .activity]))
        reader.beginBackfill(since: since, until: now, preferences: preferences)
        let failures = await reader.backfill(preferences: preferences, pageLimit: 10, maxPages: 1, sink: { _ in })
        #expect(failures.allSatisfy { $0.kind == .read })
        #expect(failures.count == 2)
        let exerciseChunk = HealthIngestBackfillRead.spec(for: HealthIngestType.exerciseMinutes).chunk
        #expect(disk.loadCursors()[HealthIngestType.exerciseMinutes] == since.addingTimeInterval(exerciseChunk))
        #expect(disk.loadCursors()[HealthIngestType.workout] == since)
        #expect(disk.loadCursors()[HealthIngestType.activeEnergy] == since)
        let state = disk.loadBackfillState()?.types
        #expect(state?[HealthIngestType.workout]?.lastErrorCode == HealthIngestBackfillErrorCode.timedOut)
        #expect(state?[HealthIngestType.activeEnergy]?.lastErrorCode == HealthIngestBackfillErrorCode.timedOut)
        #expect(state?[HealthIngestType.exerciseMinutes]?.lastErrorCode == nil)

        queries.failIdentifiers = [exercise.identifier]
        reader.retryHealthKitReadsNow()
        let again = await reader.backfill(preferences: preferences, pageLimit: 10, maxPages: 3, sink: { _ in })
        #expect(again.contains { $0.kind == .read && $0.message.contains(HealthIngestType.exerciseMinutes) })
        #expect(disk.loadCursors()[HealthIngestType.exerciseMinutes] == since.addingTimeInterval(exerciseChunk))
        #expect(
            disk.loadBackfillState()?.types[HealthIngestType.exerciseMinutes]?.lastErrorCode
                == HealthIngestBackfillErrorCode.timedOut
        )
        let errors = reader.readErrors(preferences: preferences)
        #expect(errors.contains {
            $0.recordType == HealthIngestType.exerciseMinutes && $0.code == HealthIngestBackfillErrorCode.timedOut
        })
        let status = HealthIngestStatus(
            backfillRunning: true,
            backfill: HealthIngestBackfillProgress(
                days: HealthIngestHorizon.days,
                day: 1,
                rowsSent: 0,
                phase: HealthIngestBackfillPhase.readingHealthSamples,
                fraction: 0
            ),
            typeReadErrors: errors
        )
        #expect(status.showsProgressPhase)
        #expect(errors.first { $0.recordType == HealthIngestType.exerciseMinutes }?.consecutiveFailures == 1)
        #expect(status.readErrorLine == nil)
        #expect(!status.typeReadErrors.isEmpty)
    }

    @Test func finishedTypeResumesFromCoverageAndTheDayCounterAdvances() throws {
        let window = Date(timeIntervalSince1970: 1_700_000_000)
        let covered = window.addingTimeInterval(40 * 24 * 3600)
        let until = window.addingTimeInterval(Double(HealthIngestHorizon.days) * 24 * 3600)
        let disk = try makeDisk()
        disk.saveBackfillState(
            HealthIngestBackfillStateFile(
                version: 3,
                types: [
                    HealthIngestType.workout: HealthIngestTypeBackfillState(
                        cursor: window,
                        lastPageSize: nil,
                        lastErrorCode: nil,
                        completed: false,
                        windowStart: window,
                        coveredUntil: until
                    ),
                    HealthIngestType.exerciseMinutes: HealthIngestTypeBackfillState(
                        cursor: window,
                        lastPageSize: 4,
                        lastErrorCode: nil,
                        completed: false,
                        windowStart: window,
                        coveredUntil: covered
                    ),
                    HealthIngestType.heartRate: HealthIngestTypeBackfillState(
                        cursor: covered,
                        lastPageSize: 8,
                        lastErrorCode: nil,
                        completed: false,
                        windowStart: window,
                        coveredUntil: covered
                    )
                ]
            )
        )
        disk.saveBackfillUntils([
            HealthIngestType.workout: until,
            HealthIngestType.exerciseMinutes: until,
            HealthIngestType.heartRate: until
        ])
        disk.saveCursors([
            HealthIngestType.workout: window,
            HealthIngestType.exerciseMinutes: window,
            HealthIngestType.heartRate: covered
        ])
        disk.saveBackfillProgress(
            HealthIngestPersistedBackfill(
                days: HealthIngestHorizon.days,
                windowStart: window,
                rowsSent: 20,
                chosenDays: HealthIngestHorizon.days,
                active: true
            )
        )
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk)
        let oldest = reader.oldestPendingCursor(preferences: .initial)
        let file = try #require(disk.loadBackfillState())
        #expect(file.version == HealthIngestBackfillStateMigration.currentVersion)
        #expect(file.types[HealthIngestType.workout]?.completed == true)
        #expect(file.types[HealthIngestType.workout]?.coveredUntil == until)
        #expect(file.types[HealthIngestType.exerciseMinutes]?.completed == false)
        #expect(file.types[HealthIngestType.exerciseMinutes]?.cursor == covered)
        #expect(file.types[HealthIngestType.heartRate]?.cursor == covered)
        #expect(oldest == covered)

        var preferences = HealthIngestPreferences.initial
        preferences.enabled = true
        preferences.baseURL = "https://example.ts.net"
        let uploader = HealthIngestUploader(relaunchFrom: disk, preferences: preferences)
        let progress = try #require(uploader.publishRelaunchStatus().backfill)
        #expect(progress.day > 1)
        #expect(progress.day == 41)
        #expect(progress.days == HealthIngestHorizon.days)
    }

    @Test func historicalCursorDoesNotStopOnAFullPageOrATiedInstant() {
        let cursor = Date(timeIntervalSinceReferenceDate: 1_000)
        let end = cursor.addingTimeInterval(6 * 3600)
        let first = cursor.addingTimeInterval(10)
        let middle = cursor.addingTimeInterval(20)
        let last = cursor.addingTimeInterval(30)
        let full = HealthIngestHistoricalCursor.step(
            cursor: cursor,
            windowEnd: end,
            samples: [
                .init(start: first, id: "first"),
                .init(start: middle, id: "middle"),
                .init(start: last, id: "last")
            ],
            limit: 3
        )
        #expect(full == .reread(last, seen: ["last"]))

        let short = HealthIngestHistoricalCursor.step(
            cursor: cursor,
            windowEnd: end,
            samples: [.init(start: first, id: "only")],
            limit: 500
        )
        guard case .advance(let past) = short else {
            Issue.record("A short page moves just past its last sample")
            return
        }
        #expect(past > first)
        #expect(past < first.addingTimeInterval(0.001))

        let tied = HealthIngestHistoricalCursor.step(
            cursor: cursor,
            windowEnd: end,
            samples: (0 ..< 4).map { .init(start: first, id: "tie-\($0)") },
            limit: 4
        )
        #expect(tied == .largerPage(8, seen: (0 ..< 4).map { "tie-\($0)" }))

        let cap = HealthIngestHistoricalCursor.tiePageCap
        let stuck = HealthIngestHistoricalCursor.step(
            cursor: cursor,
            windowEnd: end,
            samples: (0 ..< cap).map { .init(start: first, id: "cap-\($0)") },
            limit: cap
        )
        guard case .advance(let afterTie) = stuck else {
            Issue.record("A tie at the page cap still moves the cursor")
            return
        }
        #expect(afterTie > first)
        #expect(afterTie < first.addingTimeInterval(1))

        let empty = HealthIngestHistoricalCursor.step(cursor: cursor, windowEnd: end, samples: [], limit: 500)
        #expect(empty == .finishedWindow)

        let boundary = cursor.addingTimeInterval(40)
        let cut = HealthIngestHistoricalCursor.step(
            cursor: cursor,
            windowEnd: end,
            samples: [
                .init(start: first, id: "early"),
                .init(start: boundary, id: "tie-a"),
                .init(start: boundary, id: "tie-b")
            ],
            limit: 3
        )
        #expect(cut == .reread(boundary, seen: ["tie-a", "tie-b"]))

        let completeTie = HealthIngestHistoricalCursor.step(
            cursor: cursor,
            windowEnd: end,
            samples: [
                .init(start: boundary, id: "tie-a"),
                .init(start: boundary, id: "tie-b")
            ],
            limit: 4
        )
        guard case .advance(let pastTie) = completeTie else {
            Issue.record("A short page that includes a whole tie moves strictly past it")
            return
        }
        #expect(pastTie > boundary)
        #expect(pastTie < boundary.addingTimeInterval(0.001))
    }

    @Test func tiedInstantDoesNotReplayTheSamePageForever() async throws {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let now = since.addingTimeInterval(2 * 24 * 3600)
        let instant = since.addingTimeInterval(30)
        let heart = try #require(HKQuantityType.quantityType(forIdentifier: .heartRate))
        let samples = (0 ..< 9).map { _ in
            HKQuantitySample(
                type: heart,
                quantity: HKQuantity(unit: HKUnit.count().unitDivided(by: .minute()), doubleValue: 80),
                start: instant,
                end: instant
            )
        }
        let later = HKQuantitySample(
            type: heart,
            quantity: HKQuantity(unit: HKUnit.count().unitDivided(by: .minute()), doubleValue: 81),
            start: instant.addingTimeInterval(60),
            end: instant.addingTimeInterval(60)
        )
        let disk = try makeDisk()
        let queries = ShrinkingBackfillQueries()
        queries.samplesByIdentifier[heart.identifier] = samples + [later]
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.protectedDataOverride = true
        reader.backfillStateNow = now
        let selected = preferences(only: .heart)
        reader.beginBackfill(since: since, until: now, preferences: selected)
        var seen: [String] = []
        for _ in 0 ..< 6 {
            _ = await reader.backfill(preferences: selected, pageLimit: 4, maxPages: 1, sink: { records in
                seen.append(contentsOf: records.map(\.id))
            })
        }
        #expect(Set(seen) == Set((samples + [later]).map(\.uuid.uuidString)))
        let cursor = try #require(disk.loadCursors()[HealthIngestType.heartRate])
        #expect(cursor > later.startDate)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.completed == false)
    }

    @Test func timeoutAfterAFullPageShrinksInsteadOfRepeatingThatWindow() async throws {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let now = since.addingTimeInterval(3 * 24 * 3600)
        let heart = try #require(HKQuantityType.quantityType(forIdentifier: .heartRate))
        let samples = (0 ..< 4).map { index in
            HKQuantitySample(
                type: heart,
                quantity: HKQuantity(unit: HKUnit.count().unitDivided(by: .minute()), doubleValue: 70),
                start: since.addingTimeInterval(Double(index + 1) * 60),
                end: since.addingTimeInterval(Double(index + 1) * 60)
            )
        }
        let disk = try makeDisk()
        let queries = ShrinkingBackfillQueries()
        queries.samplesByIdentifier[heart.identifier] = samples
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.protectedDataOverride = true
        reader.backfillStateNow = now
        let selected = preferences(only: .heart)
        reader.beginBackfill(since: since, until: now, preferences: selected)
        var sunk = 0
        let first = await reader.backfill(preferences: selected, pageLimit: 4, maxPages: 1, sink: { records in
            sunk += records.count
        })
        #expect(first.isEmpty)
        #expect(sunk == 4)
        let parked = try #require(disk.loadCursors()[HealthIngestType.heartRate])
        #expect(parked == samples.last?.startDate)
        let fullChunk = HealthIngestBackfillRead.spec(for: HealthIngestType.heartRate).chunk
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.chunkSeconds == fullChunk / 2)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.boundarySampleIDs == [samples.last?.uuid.uuidString].compactMap { $0 })

        queries.timeoutsRemaining[heart.identifier] = 1
        var failed: [HealthIngestFailure] = []
        for _ in 0 ..< 6 {
            failed = await reader.backfill(preferences: selected, pageLimit: 4, maxPages: 1, sink: { _ in
                Issue.record("A timed-out page is not uploaded")
            })
            if failed.contains(where: { $0.kind == .read }) { break }
        }
        #expect(failed.map(\.kind) == [.read])
        #expect(disk.loadCursors()[HealthIngestType.heartRate] == parked)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.chunkSeconds == fullChunk / 4)

        reader.retryHealthKitReadsNow()
        for _ in 0 ..< 6 {
            _ = await reader.backfill(preferences: selected, pageLimit: 4, maxPages: 1, sink: { _ in })
            if queries.identifiers.last == heart.identifier { break }
        }
        let retried = try #require(queries.predicates.last)
        let expected = HKQuery.predicateForSamples(
            withStart: parked,
            end: parked.addingTimeInterval(fullChunk / 4),
            options: .strictStartDate
        )
        #expect(queries.identifiers.last == heart.identifier)
        #expect(retried.predicateFormat == expected.predicateFormat)
    }

    @Test func chunkPolicyHalvesUntilTheFloorThenDoublesBack() {
        #expect(HealthIngestBackfillChunk.floor == 15 * 60)
        #expect(HealthIngestBackfillChunk.successesBeforeGrow == 2)
        let heart = HealthIngestBackfillRead.spec(for: HealthIngestType.heartRate).chunk
        let workout = HealthIngestBackfillRead.spec(for: HealthIngestType.workout).chunk
        #expect(HealthIngestBackfillChunk.shrink(heart) == heart / 2)
        #expect(HealthIngestBackfillChunk.shrink(workout) == workout / 2)
        var chunk = heart
        while chunk > HealthIngestBackfillChunk.floor {
            let next = HealthIngestBackfillChunk.shrink(chunk)
            #expect(next < chunk)
            #expect(next >= HealthIngestBackfillChunk.floor)
            chunk = next
        }
        #expect(chunk == HealthIngestBackfillChunk.floor)
        #expect(HealthIngestBackfillChunk.shrink(chunk) == HealthIngestBackfillChunk.floor)
        let once = HealthIngestBackfillChunk.adjusted(
            current: chunk,
            successes: 0,
            rows: 0,
            limit: 10,
            querySeconds: 1,
            capped: false,
            defaultChunk: heart
        )
        #expect(once == HealthIngestBackfillChunk.Grown(chunk: chunk, successes: 1))
        let twice = HealthIngestBackfillChunk.adjusted(
            current: once.chunk,
            successes: once.successes,
            rows: 0,
            limit: 10,
            querySeconds: 1,
            capped: false,
            defaultChunk: heart
        )
        #expect(twice == HealthIngestBackfillChunk.Grown(chunk: chunk * 2, successes: 0))
        let atDefault = HealthIngestBackfillChunk.adjusted(
            current: heart,
            successes: 0,
            rows: 10,
            limit: 250,
            querySeconds: 1,
            capped: false,
            defaultChunk: heart
        )
        #expect(atDefault == HealthIngestBackfillChunk.Grown(chunk: heart, successes: 1))
        let pastDefault = HealthIngestBackfillChunk.adjusted(
            current: heart,
            successes: 1,
            rows: 10,
            limit: 250,
            querySeconds: 1,
            capped: false,
            defaultChunk: heart
        )
        #expect(pastDefault == HealthIngestBackfillChunk.Grown(chunk: heart * 2, successes: 0))
        #expect(pastDefault.chunk > heart)
        let week = HealthIngestBackfillChunk.maxSpan
        let topped = HealthIngestBackfillChunk.adjusted(
            current: week,
            successes: 5,
            rows: 1,
            limit: 250,
            querySeconds: 1,
            capped: false,
            defaultChunk: heart
        )
        #expect(topped == HealthIngestBackfillChunk.Grown(chunk: week, successes: 0))
        let cappedPage = HealthIngestBackfillChunk.adjusted(
            current: heart,
            successes: 3,
            rows: 250,
            limit: 250,
            querySeconds: 1,
            capped: true,
            defaultChunk: heart
        )
        #expect(cappedPage == HealthIngestBackfillChunk.Grown(chunk: heart / 2, successes: 0))
        let slow = HealthIngestBackfillChunk.adjusted(
            current: heart,
            successes: 1,
            rows: 10,
            limit: 250,
            querySeconds: HealthIngestBackfillChunk.slowQuery,
            capped: false,
            defaultChunk: heart
        )
        #expect(slow == HealthIngestBackfillChunk.Grown(chunk: heart / 2, successes: 0))
        let glucose = HealthIngestBackfillChunk.adjusted(
            current: heart,
            successes: 1,
            rows: 134,
            limit: 250,
            querySeconds: 1,
            capped: false,
            defaultChunk: heart
        )
        #expect(glucose == HealthIngestBackfillChunk.Grown(chunk: heart * 2, successes: 0))
        let held = HealthIngestBackfillChunk.adjusted(
            current: heart,
            successes: 1,
            rows: 200,
            limit: 250,
            querySeconds: 1,
            capped: false,
            defaultChunk: heart
        )
        #expect(held == HealthIngestBackfillChunk.Grown(chunk: heart, successes: 0))
        let resting = HealthIngestBackfillRead.spec(for: HealthIngestType.restingHR).chunk
        #expect(HealthIngestBackfillChunk.ceiling(defaultChunk: heart) == week)
        #expect(HealthIngestBackfillChunk.ceiling(defaultChunk: resting) == resting)
        let shortWindow = HealthIngestBackfillChunk.adjusted(
            current: heart,
            successes: 1,
            rows: 1,
            limit: 50,
            querySeconds: 1,
            capped: false,
            defaultChunk: heart,
            clipped: true
        )
        #expect(shortWindow == HealthIngestBackfillChunk.Grown(chunk: heart, successes: 1))
        let shortAndCapped = HealthIngestBackfillChunk.adjusted(
            current: heart,
            successes: 1,
            rows: 50,
            limit: 50,
            querySeconds: 1,
            capped: true,
            defaultChunk: heart,
            clipped: true
        )
        #expect(shortAndCapped == HealthIngestBackfillChunk.Grown(chunk: heart / 2, successes: 0))
    }

    @Test func timeoutShrinksTheChunkForEveryTypeAndTheNextPageUsesIt() async throws {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let now = since.addingTimeInterval(Double(HealthIngestHorizon.days) * 24 * 3600)
        let disk = try makeDisk()
        let queries = ShrinkingBackfillQueries()
        let workout = HKWorkoutType.workoutType()
        let heart = try #require(HKQuantityType.quantityType(forIdentifier: .heartRate))
        queries.timeoutsRemaining = [workout.identifier: 1, heart.identifier: 1]
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.protectedDataOverride = true
        reader.backfillStateNow = now
        let selected = preferences(Set([.workouts, .heart]))
        reader.beginBackfill(since: since, until: now, preferences: selected)
        let failed = await reader.backfill(preferences: selected, pageLimit: 10, maxPages: 4, sink: { _ in })
        #expect(failed.count == 2)
        let heartDefault = HealthIngestBackfillRead.spec(for: HealthIngestType.heartRate).chunk
        let workoutDefault = HealthIngestBackfillRead.spec(for: HealthIngestType.workout).chunk
        #expect(disk.loadCursors()[HealthIngestType.heartRate] == since)
        #expect(disk.loadCursors()[HealthIngestType.workout] == since)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.chunkSeconds == heartDefault / 2)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.workout]?.chunkSeconds == workoutDefault / 2)

        reader.retryHealthKitReadsNow()
        let again = await reader.backfill(preferences: selected, pageLimit: 10, maxPages: 2, sink: { _ in })
        #expect(again.isEmpty)
        let formats = queries.predicates.map(\.predicateFormat)
        let heartHalf = HKQuery.predicateForSamples(
            withStart: since,
            end: since.addingTimeInterval(heartDefault / 2),
            options: .strictStartDate
        )
        let workoutHalf = HKQuery.predicateForSamples(
            withStart: since,
            end: since.addingTimeInterval(workoutDefault / 2),
            options: .strictStartDate
        )
        #expect(formats.contains(heartHalf.predicateFormat))
        #expect(formats.contains(workoutHalf.predicateFormat))

        let reloaded = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reloaded.protectedDataOverride = true
        reloaded.backfillStateNow = now
        #expect(reloaded.chunkSpans(preferences: selected)[HealthIngestType.heartRate] == heartDefault / 2)
        #expect(reloaded.chunkSpans(preferences: selected)[HealthIngestType.workout] == workoutDefault / 2)

        reader.beginBackfill(since: since, until: now, preferences: selected)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.chunkSeconds == heartDefault / 2)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.lastErrorCode == nil)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.workout]?.chunkSeconds == workoutDefault / 2)
    }

    @Test func timeoutStopsAtTheFloorAndKeepsTheErrorOpen() async throws {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let now = since.addingTimeInterval(30 * 24 * 3600)
        let disk = try makeDisk()
        let queries = ShrinkingBackfillQueries()
        let heart = try #require(HKQuantityType.quantityType(forIdentifier: .heartRate))
        queries.timeoutsRemaining = [heart.identifier: 20]
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.protectedDataOverride = true
        reader.backfillStateNow = now
        let selected = preferences(only: .heart)
        reader.beginBackfill(since: since, until: now, preferences: selected)
        for _ in 0 ..< 8 {
            reader.retryHealthKitReadsNow()
            _ = await reader.backfill(preferences: selected, pageLimit: 10, maxPages: 1, sink: { _ in })
        }
        let state = try #require(disk.loadBackfillState()?.types[HealthIngestType.heartRate])
        #expect(state.chunkSeconds == HealthIngestBackfillChunk.floor)
        #expect(state.lastErrorCode == HealthIngestBackfillErrorCode.timedOut)
        #expect(state.consecutiveFailures == 8)
        #expect(state.cursor == since)
        let floorEnd = since.addingTimeInterval(HealthIngestBackfillChunk.floor)
        let floorPredicate = HKQuery.predicateForSamples(withStart: since, end: floorEnd, options: .strictStartDate)
        reader.retryHealthKitReadsNow()
        _ = await reader.backfill(preferences: selected, pageLimit: 10, maxPages: 1, sink: { _ in })
        let heartQuery = queries.identifiers.lastIndex(of: heart.identifier).map { queries.predicates[$0] }
        #expect(heartQuery?.predicateFormat == floorPredicate.predicateFormat)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.chunkSeconds == HealthIngestBackfillChunk.floor)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.lastErrorCode == HealthIngestBackfillErrorCode.timedOut)
    }

    @Test func successfulPagesGrowTheChunkBackTowardTheDefault() async throws {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let now = since.addingTimeInterval(10 * 24 * 3600)
        let disk = try makeDisk()
        disk.saveBackfillState(
            HealthIngestBackfillStateFile(
                version: HealthIngestBackfillStateMigration.currentVersion,
                types: [
                    HealthIngestType.heartRate: HealthIngestTypeBackfillState(
                        cursor: since,
                        lastPageSize: nil,
                        lastErrorCode: HealthIngestBackfillErrorCode.timedOut,
                        completed: false,
                        chunkSeconds: HealthIngestBackfillChunk.floor,
                        consecutiveSuccesses: 0,
                        consecutiveFailures: 3
                    )
                ]
            )
        )
        disk.saveCursors([HealthIngestType.heartRate: since])
        let queries = ShrinkingBackfillQueries()
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.protectedDataOverride = true
        reader.backfillStateNow = now
        let selected = preferences(only: .heart)
        let first = await reader.backfill(preferences: selected, pageLimit: 10, maxPages: 1, sink: { _ in })
        #expect(first.isEmpty)
        let stayed = try #require(disk.loadBackfillState()?.types[HealthIngestType.heartRate])
        #expect(stayed.chunkSeconds == HealthIngestBackfillChunk.floor)
        #expect(stayed.consecutiveSuccesses == 1)
        #expect(stayed.consecutiveFailures == 0)
        #expect(stayed.lastErrorCode == nil)
        #expect(stayed.cursor == since.addingTimeInterval(HealthIngestBackfillChunk.floor))

        _ = await reader.backfill(preferences: selected, pageLimit: 10, maxPages: 1, sink: { _ in })
        let grown = try #require(disk.loadBackfillState()?.types[HealthIngestType.heartRate])
        #expect(grown.chunkSeconds == HealthIngestBackfillChunk.floor * 2)
        #expect(grown.consecutiveSuccesses == nil)
        #expect(grown.cursor == since.addingTimeInterval(HealthIngestBackfillChunk.floor * 2))

        let capDisk = try makeDisk()
        let fourHours: TimeInterval = 4 * 3600
        capDisk.saveBackfillState(
            HealthIngestBackfillStateFile(
                version: HealthIngestBackfillStateMigration.currentVersion,
                types: [
                    HealthIngestType.activeEnergy: HealthIngestTypeBackfillState(
                        cursor: since,
                        lastPageSize: nil,
                        lastErrorCode: nil,
                        completed: false,
                        chunkSeconds: fourHours,
                        consecutiveSuccesses: 0,
                        consecutiveFailures: 0
                    )
                ]
            )
        )
        capDisk.saveCursors([HealthIngestType.activeEnergy: since])
        let capQueries = ShrinkingBackfillQueries()
        let capReader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: capDisk, queries: capQueries)
        capReader.protectedDataOverride = true
        capReader.backfillStateNow = now
        let activity = preferences(only: .activity)
        _ = await capReader.backfill(preferences: activity, pageLimit: 10, maxPages: 1, sink: { _ in })
        _ = await capReader.backfill(preferences: activity, pageLimit: 10, maxPages: 1, sink: { _ in })
        let capped = try #require(capDisk.loadBackfillState()?.types[HealthIngestType.activeEnergy])
        let energyDefault = HealthIngestBackfillRead.spec(for: HealthIngestType.activeEnergy).chunk
        #expect(fourHours * 2 > energyDefault)
        #expect(capped.chunkSeconds == fourHours * 2)
        #expect(capped.cursor == since.addingTimeInterval(fourHours * 2))
        _ = await capReader.backfill(preferences: activity, pageLimit: 10, maxPages: 1, sink: { _ in })
        let cappedPage = HKQuery.predicateForSamples(
            withStart: since.addingTimeInterval(fourHours * 2),
            end: since.addingTimeInterval(fourHours * 4),
            options: .strictStartDate
        )
        #expect(capQueries.predicates.last?.predicateFormat == cappedPage.predicateFormat)
    }

    @Test func aSmallerPageAdvancesOnlyAcrossSamplesItRead() async throws {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let now = since.addingTimeInterval(Double(HealthIngestHorizon.days) * 24 * 3600)
        let offsets = [10 * 60.0, 2 * 3600.0, 4 * 3600.0, 5 * 3600.0]
        let heart = try #require(HKQuantityType.quantityType(forIdentifier: .heartRate))
        let samples = offsets.map { offset in
            HKQuantitySample(
                type: heart,
                quantity: HKQuantity(unit: HKUnit.count().unitDivided(by: .minute()), doubleValue: 70),
                start: since.addingTimeInterval(offset),
                end: since.addingTimeInterval(offset)
            )
        }
        let disk = try makeDisk()
        let queries = ShrinkingBackfillQueries()
        queries.timeoutsRemaining = [heart.identifier: 1]
        queries.samplesByIdentifier[heart.identifier] = samples
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.protectedDataOverride = true
        reader.backfillStateNow = now
        let selected = preferences(only: .heart)
        reader.beginBackfill(since: since, until: now, preferences: selected)
        var batches: [[Date]] = []
        let sink: ([HealthIngestRecord]) async -> Void = { records in
            batches.append(records.map(\.start))
        }
        _ = await reader.backfill(preferences: selected, pageLimit: 10, maxPages: 1, sink: sink)
        #expect(batches.isEmpty)
        #expect(disk.loadCursors()[HealthIngestType.heartRate] == since)

        reader.retryHealthKitReadsNow()
        _ = await reader.backfill(preferences: selected, pageLimit: 10, maxPages: 1, sink: sink)
        #expect(batches.count == 1)
        #expect(batches[0] == [since.addingTimeInterval(offsets[0]), since.addingTimeInterval(offsets[1])])
        let afterEarly = try #require(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.cursorSeconds)
        #expect(afterEarly > since.addingTimeInterval(offsets[1]).timeIntervalSinceReferenceDate)
        #expect(afterEarly < since.addingTimeInterval(offsets[2]).timeIntervalSinceReferenceDate)
        let half = HealthIngestBackfillRead.spec(for: HealthIngestType.heartRate).chunk / 2
        let halfPredicate = HKQuery.predicateForSamples(
            withStart: since,
            end: since.addingTimeInterval(half),
            options: .strictStartDate
        )
        let predicate = try #require(queries.predicates.last)
        #expect(predicate.predicateFormat == halfPredicate.predicateFormat)
        let bounds = try #require(HealthIngestSampleWindow.bounds(predicate))
        #expect(abs(bounds.start.timeIntervalSince(since)) < 1)
        #expect(abs(bounds.end.timeIntervalSince(since.addingTimeInterval(half))) < 1)

        for _ in 0 ..< 6 {
            _ = await reader.backfill(preferences: selected, pageLimit: 10, maxPages: 1, sink: sink)
        }
        #expect(Set(batches.flatMap { $0 }) == Set(samples.map(\.startDate)))
        #expect(batches[0].contains(since.addingTimeInterval(offsets[2])) == false)
        #expect(batches[0].contains(since.addingTimeInterval(offsets[3])) == false)
    }

    @Test func readErrorLogRecordsResolvesAndLeavesOtherTypesOpen() async throws {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let now = since.addingTimeInterval(2 * 24 * 3600)
        let disk = try makeDisk()
        let queries = ShrinkingBackfillQueries()
        let heart = try #require(HKQuantityType.quantityType(forIdentifier: .heartRate))
        let workout = HKWorkoutType.workoutType()
        queries.timeoutsRemaining = [heart.identifier: 2, workout.identifier: 1]
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.protectedDataOverride = true
        reader.backfillStateNow = now
        let selected = preferences(Set([.heart, .workouts]))
        reader.beginBackfill(since: since, until: now, preferences: selected)
        _ = await reader.backfill(preferences: selected, pageLimit: 10, maxPages: 4, sink: { _ in })

        var log = disk.loadReadErrorLog()
        #expect(log.openEvents.count == 2)
        let heartEvent = try #require(log.events.first { $0.recordType == HealthIngestType.heartRate })
        #expect(heartEvent.kind == .timedOut)
        #expect(heartEvent.code == HealthIngestBackfillErrorCode.timedOut)
        #expect(heartEvent.resolvedAt == nil)
        #expect(heartEvent.at == now)
        #expect(heartEvent.chunkStart == since)
        let heartChunk = HealthIngestBackfillRead.spec(for: HealthIngestType.heartRate).chunk
        #expect(heartEvent.chunkEnd == since.addingTimeInterval(heartChunk))
        #expect(heartEvent.timeoutSeconds == HealthIngestBackfillRead.spec(for: HealthIngestType.heartRate).timeout)
        #expect(heartEvent.chunkSpanSeconds == Int(heartChunk))
        let workoutChunk = HealthIngestBackfillRead.spec(for: HealthIngestType.workout).chunk
        let workoutEvent = try #require(log.events.first { $0.recordType == HealthIngestType.workout })
        #expect(workoutEvent.kind == .timedOut)
        #expect(workoutEvent.timeoutSeconds == HealthIngestBackfillRead.spec(for: HealthIngestType.workout).timeout)
        #expect(workoutEvent.chunkSpanSeconds == Int(workoutChunk))
        #expect(workoutEvent.resolvedAt == nil)

        reader.retryHealthKitReadsNow()
        _ = await reader.backfill(preferences: selected, pageLimit: 10, maxPages: 4, sink: { _ in })
        log = disk.loadReadErrorLog()
        let heartOpen = log.events.filter { $0.recordType == HealthIngestType.heartRate }
        #expect(heartOpen.count == 2)
        #expect(heartOpen.allSatisfy { $0.resolvedAt == nil })
        #expect(heartOpen.compactMap(\.chunkSpanSeconds) == [Int(heartChunk), Int(heartChunk / 2)])
        let workoutResolved = try #require(log.events.first { $0.recordType == HealthIngestType.workout })
        #expect(workoutResolved.resolvedAt == now)
        #expect(workoutResolved.chunkSpanSeconds == Int(workoutChunk))
        let current = reader.chunkSpans(preferences: selected)[HealthIngestType.heartRate]
        let openGroup = try #require(HealthIngestReadErrorGroups.open(heartOpen) { _ in current }.first)
        #expect(openGroup.failureCount == "2 failures")
        #expect(openGroup.attempts.map(\.window) == ["3 h", "6 h"])
        #expect(openGroup.currentWindow == "Current window 90 min")
        let resolvedGroup = try #require(HealthIngestReadErrorGroups.resolved([workoutResolved]).first)
        #expect(resolvedGroup.attempts.first?.window == "7 d")
        #expect(resolvedGroup.currentWindow == nil)
        #expect(resolvedGroup.subtitle.contains("resolved"))
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.consecutiveFailures == 2)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.workout]?.consecutiveFailures == 0)
        let status = HealthIngestStatus(typeReadErrors: reader.readErrors(preferences: selected))
        #expect(status.readErrorLine == "Heart rate read error 1001")
    }

    @Test func readErrorLogCapsAt200AndClears() throws {
        var log = HealthIngestReadErrorLog()
        let limit = HealthIngestReadErrorLog.capacity + 1
        for index in 0 ..< limit {
            log.record(
                recordType: HealthIngestType.heartRate,
                code: HealthIngestBackfillErrorCode.timedOut,
                at: Date(timeIntervalSince1970: TimeInterval(index)),
                chunkStart: Date(timeIntervalSince1970: 0),
                chunkEnd: Date(timeIntervalSince1970: 60),
                timeoutSeconds: 30,
                chunkSpanSeconds: 6 * 3600
            )
        }
        #expect(log.events.count == HealthIngestReadErrorLog.capacity)
        #expect(log.events.first?.at == Date(timeIntervalSince1970: 1))
        #expect(log.events.last?.at == Date(timeIntervalSince1970: TimeInterval(HealthIngestReadErrorLog.capacity)))

        let disk = try makeDisk()
        disk.saveReadErrorLog(log)
        let loaded = disk.loadReadErrorLog()
        #expect(loaded.events.count == HealthIngestReadErrorLog.capacity)
        #expect(loaded.events.first?.kind == .timedOut)
        #expect(loaded.events.first?.code == 1001)
        let data = try HealthIngestWire.makeEncoder().encode(loaded.events[0])
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["message"] == nil)
        #expect(object["kind"] as? String == HealthIngestReadErrorKind.timedOut.rawValue)
        #expect(object["recordType"] as? String == HealthIngestType.heartRate)
        #expect((object["code"] as? NSNumber)?.intValue == 1001)
        #expect(object["chunkStart"] != nil)
        #expect(object["timeoutSeconds"] != nil)
        #expect(object["resolvedAt"] == nil)
        #expect((object["chunkSpanSeconds"] as? NSNumber)?.intValue == 6 * 3600)
        #expect((object["chunkSpanSeconds"] as? String) == nil)
        disk.saveReadErrorLog(HealthIngestReadErrorLog())
        #expect(disk.loadReadErrorLog().events.isEmpty)
    }

    @Test func oneReadFailureStaysOffTheCardAndTwoAreShown() {
        let once = HealthIngestStatus(
            typeReadErrors: [
                HealthIngestTypeReadError(
                    recordType: HealthIngestType.heartRate,
                    code: 1001,
                    consecutiveFailures: 1,
                    chunkSeconds: 10_800
                )
            ]
        )
        #expect(once.readErrorLine == nil)
        let twice = HealthIngestStatus(
            typeReadErrors: [
                HealthIngestTypeReadError(
                    recordType: HealthIngestType.heartRate,
                    code: 1001,
                    consecutiveFailures: HealthIngestCardPolicy.persistedFailureCount,
                    chunkSeconds: 10_800
                )
            ]
        )
        #expect(twice.readErrorLine == "Heart rate read error 1001")
    }

    @Test func readErrorCodeIsShownWithoutGrouping() {
        #expect(HealthIngestReadErrorCopy.codeText(1001) == "1001")
        #expect(HealthIngestReadErrorCopy.codeText(HealthIngestBackfillErrorCode.timedOut) == "1001")
        let line = HealthIngestStatus(
            typeReadErrors: [
                HealthIngestTypeReadError(
                    recordType: HealthIngestType.heartRate,
                    code: 1001,
                    consecutiveFailures: 2,
                    chunkSeconds: 900
                )
            ]
        ).readErrorLine
        #expect(line == "Heart rate read error 1001")
        #expect(line?.contains("1,001") == false)
    }

    @Test func diagnosticsRowMentionsOpenReadErrors() {
        #expect(HealthIngestDiagnosticsLine.summary(openReadErrors: 0, rejectedCount: 0, queueDepth: 0) == "Nothing waiting")
        #expect(
            HealthIngestDiagnosticsLine.summary(openReadErrors: 0, rejectedCount: 0, queueDepth: 4)
                == "\(4.formatted()) waiting"
        )
        #expect(
            HealthIngestDiagnosticsLine.summary(openReadErrors: 0, rejectedCount: 3, queueDepth: 4)
                == "\(3.formatted()) rejected"
        )
        #expect(HealthIngestDiagnosticsLine.summary(openReadErrors: 1, rejectedCount: 0, queueDepth: 4) == "1 read error")
        #expect(
            HealthIngestDiagnosticsLine.summary(openReadErrors: 2, rejectedCount: 3, queueDepth: 4)
                == "2 read errors · \(3.formatted()) rejected"
        )
        let open = HealthIngestReadErrorEvent(
            id: UUID(),
            recordType: HealthIngestType.heartRate,
            code: 1001,
            kind: .timedOut,
            at: Date(timeIntervalSince1970: 20),
            resolvedAt: nil,
            chunkStart: Date(timeIntervalSince1970: 0),
            chunkEnd: Date(timeIntervalSince1970: 60),
            timeoutSeconds: 30
        )
        let resolved = HealthIngestReadErrorEvent(
            id: UUID(),
            recordType: HealthIngestType.workout,
            code: 1001,
            kind: .timedOut,
            at: Date(timeIntervalSince1970: 10),
            resolvedAt: Date(timeIntervalSince1970: 30),
            chunkStart: Date(timeIntervalSince1970: 0),
            chunkEnd: nil,
            timeoutSeconds: 90
        )
        let status = HealthIngestStatus(readErrorEvents: [open, resolved])
        #expect(status.diagnosticsSummary == "1 read error")
        #expect(status.openReadErrors.map(\.recordType) == [HealthIngestType.heartRate])
        #expect(status.resolvedReadErrors.map(\.recordType) == [HealthIngestType.workout])
        #expect(status.chunkSpan(for: HealthIngestType.heartRate) == HealthIngestBackfillRead.spec(for: HealthIngestType.heartRate).chunk)
        let spanned = HealthIngestStatus(backfillChunkSeconds: [HealthIngestType.heartRate: 900])
        #expect(spanned.chunkSpan(for: HealthIngestType.heartRate) == 900)
    }

    @Test func readErrorLabelsComeFromTheKind() {
        let sentences: [(HealthIngestReadErrorKind, String, String)] = [
            (.timedOut, HealthIngestType.heartRate, "Timed out reading heart rate"),
            (.timedOut, HealthIngestType.hkGlucose, "Timed out reading Apple Health glucose"),
            (.databaseInaccessible, HealthIngestType.heartRate, "Couldn't read heart rate while the iPhone was locked"),
            (
                .databaseInaccessible,
                HealthIngestType.hkGlucose,
                "Couldn't read Apple Health glucose while the iPhone was locked"
            ),
            (.other, HealthIngestType.workout, "Couldn't read workout"),
            (.other, HealthIngestType.hkCarbs, "Couldn't read Apple Health carbs")
        ]
        for (kind, type, sentence) in sentences {
            #expect(HealthIngestReadErrorCopy.label(kind: kind, recordType: type) == sentence)
        }
        let names: [String: String] = [
            HealthIngestType.glucose: "glucose",
            HealthIngestType.bolus: "bolus",
            HealthIngestType.bolusDecision: "bolus decision",
            HealthIngestType.bolusFailure: "bolus failure",
            HealthIngestType.tempBasal: "temp basal",
            HealthIngestType.carbs: "carbs",
            HealthIngestType.override: "override",
            HealthIngestType.tempTarget: "temp target",
            HealthIngestType.profileSnapshot: "profile snapshot",
            HealthIngestType.settingsSnapshot: "settings snapshot",
            HealthIngestType.settingsActivation: "settings activation",
            HealthIngestType.smb: "SMB",
            HealthIngestType.loopCycle: "loop cycle",
            HealthIngestType.pumpEvent: "pump event",
            HealthIngestType.workout: "workout",
            HealthIngestType.heartRate: "heart rate",
            HealthIngestType.restingHR: "resting heart rate",
            HealthIngestType.hrv: "HRV",
            HealthIngestType.sleepStage: "sleep",
            HealthIngestType.activeEnergy: "active energy",
            HealthIngestType.exerciseMinutes: "exercise minutes",
            HealthIngestType.hkGlucose: "Apple Health glucose",
            HealthIngestType.hkInsulin: "Apple Health insulin",
            HealthIngestType.hkCarbs: "Apple Health carbs",
            HealthIngestType.hkBackfillPage: "HealthKit backfill page",
            HealthIngestType.deletion: "deletion",
            HealthIngestType.cgmEvent: "CGM event",
            HealthIngestType.mealReminder: "meal reminder",
            HealthIngestType.profileSwitch: "profile switch",
            HealthIngestType.effectiveProfile: "effective profile",
            HealthIngestType.loopStat: "loop stat",
            HealthIngestType.tzChange: "time zone change"
        ]
        #expect(Set(names.keys) == HealthIngestType.all)
        for (type, name) in names {
            #expect(HealthIngestReadErrorCopy.sentenceName(type) == name)
            #expect(HealthIngestReadErrorCopy.label(kind: .timedOut, recordType: type) == "Timed out reading \(name)")
            #expect(
                HealthIngestReadErrorCopy.label(kind: .databaseInaccessible, recordType: type)
                    == "Couldn't read \(name) while the iPhone was locked"
            )
            #expect(HealthIngestReadErrorCopy.label(kind: .other, recordType: type) == "Couldn't read \(name)")
        }
        #expect(HealthIngestReadErrorCopy.spanText(6 * 3600) == "6 hours")
        #expect(HealthIngestReadErrorCopy.spanText(15 * 60) == "15 minutes")
        #expect(HealthIngestReadErrorCopy.spanText(7 * 24 * 3600) == "7 days")
        #expect(HealthIngestReadErrorCopy.spanText(90 * 60) == "1 hour 30 minutes")
        #expect(HealthIngestReadErrorCopy.chunkLabel(seconds: 6 * 3600) == "6 h chunk")
        #expect(HealthIngestReadErrorCopy.chunkLabel(seconds: 45 * 60) == "45 min chunk")
        #expect(HealthIngestReadErrorCopy.chunkLabel(seconds: 15 * 60) == "15 min chunk")
        #expect(HealthIngestReadErrorCopy.chunkLabel(seconds: 90 * 60) == "90 min chunk")
        #expect(HealthIngestReadErrorCopy.chunkLabel(seconds: 7 * 24 * 3600) == "7 d chunk")
        #expect(HealthIngestReadErrorCopy.chunkLabel(seconds: 1350) == "1350 s chunk")
        #expect(HealthIngestReadErrorCopy.currentChunkLabel(seconds: 3 * 3600) == "Current 3 h chunk")
    }

    @Test func readErrorsCoalesceByTypeAndLane() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: -8 * 3600)!
        calendar.locale = Locale(identifier: "en_US")
        func at(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
        }
        let now = at(12, 10, 13, 40)
        let today1229 = at(12, 10, 12, 29)
        let today1300 = at(12, 10, 13, 0)
        let today1100 = at(12, 10, 11, 0)
        let june22 = at(6, 22, 9, 15)
        let june23 = at(6, 23, 8, 0)
        let december9 = at(12, 9, 16, 0)
        func event(
            type: String,
            kind: HealthIngestReadErrorKind,
            code: Int,
            at: Date,
            resolvedAt: Date? = nil,
            start: Date,
            end: Date? = nil,
            span: Int? = nil,
            mode: HealthIngestReadMode? = nil
        ) -> HealthIngestReadErrorEvent {
            HealthIngestReadErrorEvent(
                id: UUID(),
                recordType: type,
                code: code,
                kind: kind,
                at: at,
                resolvedAt: resolvedAt,
                chunkStart: start,
                chunkEnd: end,
                timeoutSeconds: 30,
                chunkSpanSeconds: span,
                mode: mode
            )
        }
        let heartBackfill = event(
            type: HealthIngestType.heartRate,
            kind: .timedOut,
            code: 1001,
            at: june22,
            start: june22,
            end: june22.addingTimeInterval(6 * 3600),
            span: 6 * 3600,
            mode: .backfill
        )
        let heartNilMode = event(
            type: HealthIngestType.heartRate,
            kind: .databaseInaccessible,
            code: 6,
            at: today1229,
            start: today1229,
            end: today1229.addingTimeInterval(45 * 60),
            span: 45 * 60,
            mode: nil
        )
        let heartLive = event(
            type: HealthIngestType.heartRate,
            kind: .timedOut,
            code: 1001,
            at: today1300,
            start: today1300,
            span: 6 * 3600,
            mode: .incremental
        )
        let workout = event(
            type: HealthIngestType.workout,
            kind: .other,
            code: 7,
            at: june23,
            start: june23,
            end: june23.addingTimeInterval(30 * 60),
            mode: .backfill
        )
        let glucoseOpenEnded = event(
            type: HealthIngestType.hkGlucose,
            kind: .timedOut,
            code: 1001,
            at: june22,
            start: june22,
            span: 6 * 3600,
            mode: .backfill
        )
        let resolvedNewer = event(
            type: HealthIngestType.heartRate,
            kind: .timedOut,
            code: 1001,
            at: june22,
            resolvedAt: today1100,
            start: june22,
            end: june22.addingTimeInterval(6 * 3600),
            span: 6 * 3600,
            mode: .backfill
        )
        let resolvedOlder = event(
            type: HealthIngestType.heartRate,
            kind: .databaseInaccessible,
            code: 6,
            at: june22,
            resolvedAt: december9,
            start: june22,
            end: june22.addingTimeInterval(3 * 3600),
            span: 6 * 3600,
            mode: .backfill
        )
        let resolvedLive = event(
            type: HealthIngestType.heartRate,
            kind: .timedOut,
            code: 1001,
            at: june23,
            resolvedAt: june23,
            start: june23,
            span: 6 * 3600,
            mode: .incremental
        )
        let mixed = [heartBackfill, heartNilMode, heartLive, workout, glucoseOpenEnded, resolvedNewer, resolvedOlder, resolvedLive]
        let open = HealthIngestReadErrorGroups.open(mixed, now: now, calendar: calendar) { type in
            type == HealthIngestType.workout ? 24 * 3600.0 : 6 * 3600.0
        }
        #expect(open.map(\.recordType) == [
            HealthIngestType.heartRate,
            HealthIngestType.heartRate,
            HealthIngestType.workout,
            HealthIngestType.hkGlucose
        ])
        #expect(open.map(\.lane) == [.live, .history, .history, .history])

        let live = open[0]
        let todayClock = HealthIngestReadErrorCopy.lastStamp(today1300, now: now, calendar: calendar)
        #expect(todayClock.contains("1:00"))
        #expect(todayClock.contains("PM"))
        #expect(todayClock.contains("Today") == false)
        #expect(todayClock.contains("Dec") == false)
        #expect(live.title == "Heart rate")
        #expect(live.laneTitle == "Live")
        #expect(live.failureCount == nil)
        #expect(live.subtitle == "Timed out · last \(todayClock) · retrying")
        #expect(live.currentWindow == nil)
        #expect(live.attempts.count == 1)
        #expect(live.attempts[0].window == nil)
        #expect(live.attempts[0].code == "Timed out (code 1001)")
        #expect(
            live.attempts[0].reading
                == "Live, from \(HealthIngestReadErrorCopy.when(today1300, now: now, calendar: calendar))"
        )
        #expect(live.attempts[0].reading.contains("chunk") == false)
        #expect(live.subtitle.contains("chunk") == false)
        #expect(live.subtitle.contains("code") == false)

        let history = open[1]
        let lockedClock = HealthIngestReadErrorCopy.lastStamp(today1229, now: now, calendar: calendar)
        #expect(lockedClock.contains("12:29"))
        #expect(lockedClock.contains("PM"))
        #expect(history.title == "Heart rate")
        #expect(history.failureCount == "2 failures")
        #expect(history.lane == .history)
        #expect(history.subtitle == "Locked phone · last \(lockedClock) · retrying")
        #expect(history.currentWindow == "Current window 6 h")
        #expect(history.attempts.map(\.code) == ["Locked (code 6)", "Timed out (code 1001)"])
        #expect(history.attempts[0].window == "45 min")
        #expect(history.attempts[0].reading.hasSuffix("(45 min)"))
        #expect(history.attempts[0].failed.hasPrefix("Today at "))
        #expect(history.attempts[1].window == "6 h")
        #expect(history.attempts[1].reading.hasSuffix("(6 h)"))
        #expect(history.attempts[1].reading.contains("–"))

        #expect(open[2].title == "Workout")
        #expect(open[2].failureCount == nil)
        #expect(open[2].subtitle == "Couldn't read · last Jun 23 · retrying")
        #expect(open[2].attempts[0].window == nil)
        #expect(open[2].attempts[0].reading.hasSuffix("(30 min)"))
        #expect(open[2].currentWindow == "Current window 1 d")
        #expect(open[2].attempts[0].code == "Couldn't read (code 7)")

        let openEnded = open[3]
        #expect(openEnded.title == "Apple Health glucose")
        #expect(openEnded.failureCount == nil)
        #expect(HealthIngestReadErrorCopy.lastStamp(june22, now: now, calendar: calendar) == "Jun 22")
        #expect(openEnded.subtitle == "Timed out · last Jun 22 · retrying")
        #expect(openEnded.attempts[0].window == "6 h")
        #expect(openEnded.attempts[0].reading.contains("–") == false)
        #expect(openEnded.attempts[0].reading.contains("(") == false)
        #expect(openEnded.currentWindow == "Current window 6 h")

        let resolved = HealthIngestReadErrorGroups.resolved(mixed, now: now, calendar: calendar)
        #expect(resolved.map(\.lane) == [.history, .live])
        #expect(resolved.map(\.recordType) == [HealthIngestType.heartRate, HealthIngestType.heartRate])
        #expect(resolved[0].failureCount == "2 failures")
        #expect(resolved[0].currentWindow == nil)
        #expect(resolved[0].laneTitle == "History")
        let resolvedClock = HealthIngestReadErrorCopy.lastStamp(today1100, now: now, calendar: calendar)
        #expect(resolvedClock.contains("11:00"))
        #expect(resolvedClock.contains("AM"))
        #expect(resolved[0].subtitle == "Timed out · resolved \(resolvedClock)")
        #expect(resolved[0].subtitle.contains("retrying") == false)
        #expect(resolved[0].attempts.map(\.code) == ["Timed out (code 1001)", "Locked (code 6)"])
        #expect(resolved[0].attempts[0].window == "6 h")
        #expect(resolved[1].failureCount == nil)
        #expect(resolved[1].currentWindow == nil)
        #expect(resolved[1].attempts[0].window == nil)
        #expect(resolved[1].attempts[0].reading.hasPrefix("Live, from "))
        #expect(resolved[1].subtitle == "Timed out · resolved Jun 23")

        let tiedAt = at(12, 10, 12, 0)
        let earlier = event(
            type: HealthIngestType.heartRate,
            kind: .other,
            code: 1,
            at: tiedAt,
            start: tiedAt,
            span: 3600,
            mode: .backfill
        )
        let later = event(
            type: HealthIngestType.heartRate,
            kind: .other,
            code: 2,
            at: tiedAt,
            start: tiedAt,
            span: 7200,
            mode: .backfill
        )
        let tied = HealthIngestReadErrorGroups.open([earlier, later], now: now, calendar: calendar)
        #expect(tied.count == 1)
        #expect(tied[0].failureCount == "2 failures")
        #expect(tied[0].attempts.map(\.code) == ["Couldn't read (code 2)", "Couldn't read (code 1)"])
        #expect(tied[0].attempts.map(\.window) == ["2 h", "1 h"])
    }

    @Test func readErrorRowShowsTheStoredSpanAndLabelsALockedCode() throws {
        let open = HealthIngestReadErrorEvent(
            id: UUID(),
            recordType: HealthIngestType.hkGlucose,
            code: HealthIngestProtectedData.databaseInaccessibleCode,
            kind: .databaseInaccessible,
            at: Date(timeIntervalSince1970: 20),
            resolvedAt: nil,
            chunkStart: Date(timeIntervalSince1970: 0),
            chunkEnd: Date(timeIntervalSince1970: 30 * 60),
            timeoutSeconds: 30,
            chunkSpanSeconds: 6 * 3600
        )
        let openGroup = try #require(HealthIngestReadErrorGroups.open([open]) { _ in 45 * 60.0 }.first)
        let openAttempt = try #require(openGroup.attempts.first)
        #expect(openGroup.title == "Apple Health glucose")
        #expect(openGroup.failureCount == nil)
        #expect(openGroup.subtitle.hasPrefix("Locked phone · "))
        #expect(openAttempt.code == "Locked (code 6)")
        #expect(openAttempt.code.contains(",") == false)
        #expect(openAttempt.window == "6 h")
        #expect(openAttempt.reading.hasSuffix("(30 min)"))
        #expect(openGroup.currentWindow == "Current window 45 min")

        let resolved = HealthIngestReadErrorEvent(
            id: UUID(),
            recordType: HealthIngestType.hkCarbs,
            code: 1001,
            kind: .timedOut,
            at: Date(timeIntervalSince1970: 10),
            resolvedAt: Date(timeIntervalSince1970: 30),
            chunkStart: Date(timeIntervalSince1970: 0),
            chunkEnd: nil,
            timeoutSeconds: 30,
            chunkSpanSeconds: 45 * 60
        )
        let resolvedGroup = try #require(HealthIngestReadErrorGroups.resolved([resolved]).first)
        let resolvedAttempt = try #require(resolvedGroup.attempts.first)
        #expect(resolvedGroup.subtitle.hasPrefix("Timed out · resolved "))
        #expect(resolvedAttempt.code == "Timed out (code 1001)")
        #expect(resolvedAttempt.code.contains(",") == false)
        #expect(resolvedAttempt.window == "45 min")
        #expect(resolvedAttempt.reading.contains("–") == false)
        #expect(resolvedGroup.currentWindow == nil)

        #expect(HealthIngestReadErrorCopy.trailingCode(kind: .databaseInaccessible, code: 6) == "Code 6")
        #expect(HealthIngestReadErrorCopy.trailingCode(kind: .databaseInaccessible, code: 1001) == "Code 1001")
        #expect(HealthIngestReadErrorCopy.trailingCode(kind: .timedOut, code: 1001) == "1001")
        #expect(HealthIngestReadErrorCopy.trailingCode(kind: .other, code: 1001) == "1001")
        #expect(HealthIngestReadErrorCopy.codeText(1001) == "1001")
        #expect(HealthIngestReadErrorCopy.detailCode(kind: .databaseInaccessible, code: 6) == "Locked (code 6)")
        #expect(HealthIngestReadErrorCopy.detailCode(kind: .timedOut, code: 1001) == "Timed out (code 1001)")
        #expect(HealthIngestReadErrorCopy.detailCode(kind: .other, code: 7) == "Couldn't read (code 7)")
    }

    @Test func readErrorLogKeepsARowThatPredatesChunkSpan() throws {
        let stored = """
        {"events":[{"at":"2023-11-14T22:13:20Z","chunkEnd":"2023-11-14T22:43:20Z","chunkStart":"2023-11-14T22:13:20Z","code":6,"id":"2B0B0B0B-0B0B-0B0B-0B0B-0B0B0B0B0B0B","kind":"databaseInaccessible","recordType":"hk_glucose","timeoutSeconds":30}]}
        """
        let decoded = try HealthIngestWire.makeDecoder().decode(HealthIngestReadErrorLog.self, from: Data(stored.utf8))
        let event = try #require(decoded.events.first)
        #expect(event.chunkSpanSeconds == nil)
        #expect(event.kind == .databaseInaccessible)
        let group = try #require(HealthIngestReadErrorGroups.open([event]) { _ in 6 * 3600.0 }.first)
        let attempt = try #require(group.attempts.first)
        #expect(group.lane == .history)
        #expect(group.subtitle.hasPrefix("Locked phone · "))
        #expect(attempt.code == "Locked (code 6)")
        #expect(attempt.window == nil)
        #expect(attempt.reading.contains("Live") == false)
        #expect(attempt.reading.hasSuffix("(30 min)"))
        #expect(group.currentWindow == "Current window 6 h")
    }

    @Test func readErrorStoresTheRequestedChunkNotTheShorterWindow() async throws {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let until = since.addingTimeInterval(30 * 60)
        let disk = try makeDisk()
        let queries = ShrinkingBackfillQueries()
        let heart = try #require(HKQuantityType.quantityType(forIdentifier: .heartRate))
        queries.timeoutsRemaining = [heart.identifier: 1]
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.protectedDataOverride = true
        reader.backfillStateNow = until
        let selected = preferences(only: .heart)
        reader.beginBackfill(since: since, until: until, preferences: selected)
        _ = await reader.backfill(preferences: selected, pageLimit: 10, maxPages: 1, sink: { _ in })
        let event = try #require(disk.loadReadErrorLog().events.first)
        #expect(event.chunkEnd == until)
        #expect(event.chunkSpanSeconds == 6 * 3600)
        let lines = try #require(
            HealthIngestReadErrorGroups.open([event]) { _ in
                reader.chunkSpans(preferences: selected)[HealthIngestType.heartRate]
            }.first
        )
        #expect(lines.attempts.first?.window == "6 h")
        #expect(lines.attempts.first?.reading.hasSuffix("(30 min)") == true)
        #expect(lines.currentWindow == "Current window 3 h")
        let resolved = HealthIngestReadErrorEvent(
            id: event.id,
            recordType: event.recordType,
            code: event.code,
            kind: event.kind,
            at: event.at,
            resolvedAt: until,
            chunkStart: event.chunkStart,
            chunkEnd: event.chunkEnd,
            timeoutSeconds: event.timeoutSeconds,
            chunkSpanSeconds: event.chunkSpanSeconds
        )
        let resolvedLines = try #require(HealthIngestReadErrorGroups.resolved([resolved]).first)
        #expect(resolvedLines.attempts.first?.window == "6 h")
        #expect(resolvedLines.attempts.first?.reading.hasSuffix("(30 min)") == true)
        #expect(resolvedLines.currentWindow == nil)
    }

    @Test func oldBackfillStateKeepsTheDefaultChunk() async throws {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let now = since.addingTimeInterval(3 * 24 * 3600)
        let old = """
        {"types":{"heart_rate":{"completed":false,"cursor":"\(HealthIngestTime.string(from: since))","lastErrorCode":1001,"lastPageSize":4}},"version":4}
        """
        let decoded = try HealthIngestWire.makeDecoder().decode(HealthIngestBackfillStateFile.self, from: Data(old.utf8))
        let stored = try #require(decoded.types[HealthIngestType.heartRate])
        #expect(stored.chunkSeconds == nil)
        #expect(stored.consecutiveFailures == nil)
        #expect(stored.consecutiveSuccesses == nil)
        #expect(stored.lastErrorCode == HealthIngestBackfillErrorCode.timedOut)
        let quiet = HealthIngestStatus(
            typeReadErrors: [
                HealthIngestTypeReadError(
                    recordType: HealthIngestType.heartRate,
                    code: 1001,
                    consecutiveFailures: stored.consecutiveFailures ?? 0,
                    chunkSeconds: HealthIngestBackfillRead.spec(for: HealthIngestType.heartRate).chunk
                )
            ]
        )
        #expect(quiet.readErrorLine == nil)

        let disk = try makeDisk()
        try Data(old.utf8).write(to: disk.directory.appendingPathComponent("backfill-state.json"))
        let queries = ShrinkingBackfillQueries()
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.protectedDataOverride = true
        reader.backfillStateNow = now
        let read = await reader.backfill(preferences: preferences(only: .heart), pageLimit: 10, maxPages: 1, sink: { _ in })
        #expect(read.isEmpty)
        let chunk = HealthIngestBackfillRead.spec(for: HealthIngestType.heartRate).chunk
        let expected = HKQuery.predicateForSamples(
            withStart: since,
            end: since.addingTimeInterval(chunk),
            options: .strictStartDate
        )
        #expect(queries.predicates.first?.predicateFormat == expected.predicateFormat)
        #expect(disk.loadCursors()[HealthIngestType.heartRate] == since.addingTimeInterval(chunk))
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.chunkSeconds == nil)
    }

    @Test func aNonTimeoutReadErrorDoesNotShrinkTheChunk() async throws {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let now = since.addingTimeInterval(2 * 24 * 3600)
        let disk = try makeDisk()
        let queries = CodedFailureQueries()
        let reader = HealthIngestHealthKitReader(store: HKHealthStore(), disk: disk, queries: queries)
        reader.protectedDataOverride = true
        reader.backfillStateNow = now
        let selected = preferences(only: .heart)
        reader.beginBackfill(since: since, until: now, preferences: selected)
        let failed = await reader.backfill(preferences: selected, pageLimit: 10, maxPages: 1, sink: { _ in })
        #expect(failed.contains { $0.kind == .read })
        #expect(disk.loadCursors()[HealthIngestType.heartRate] == since)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.chunkSeconds == nil)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.consecutiveFailures == 1)
        let event = try #require(disk.loadReadErrorLog().events.first)
        #expect(event.kind == .other)
        #expect(event.code == 7)
        #expect(event.resolvedAt == nil)
        #expect(event.chunkSpanSeconds == Int(HealthIngestBackfillRead.spec(for: HealthIngestType.heartRate).chunk))
        let openLines = try #require(HealthIngestReadErrorGroups.open([event]) { _ in 6 * 3600.0 }.first)
        #expect(openLines.subtitle.hasPrefix("Couldn't read · "))
        #expect(openLines.attempts.first?.code == "Couldn't read (code 7)")
        #expect(openLines.attempts.first?.window == "6 h")
        #expect(openLines.currentWindow == "Current window 6 h")
        reader.retryHealthKitReadsNow()
        let retried = await reader.backfill(preferences: selected, pageLimit: 10, maxPages: 1, sink: { _ in })
        #expect(retried.isEmpty)
        let chunk = HealthIngestBackfillRead.spec(for: HealthIngestType.heartRate).chunk
        let expected = HKQuery.predicateForSamples(
            withStart: since,
            end: since.addingTimeInterval(chunk),
            options: .strictStartDate
        )
        #expect(queries.predicates.last?.predicateFormat == expected.predicateFormat)
        #expect(disk.loadReadErrorLog().events.first?.resolvedAt == now)
        #expect(disk.loadBackfillState()?.types[HealthIngestType.heartRate]?.consecutiveFailures == 0)
    }

    private func preferences(only category: HealthIngestCategory) -> HealthIngestPreferences {
        preferences(Set([category]))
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

    func incremental(
        preferences: HealthIngestPreferences,
        pageLimit: Int,
        maxPagesPerKind: Int,
        sink: ([HealthIngestRecord]) async -> Void
    ) async -> [HealthIngestFailure] {
        await incremental(preferences: preferences, pageLimit: pageLimit, maxPagesPerKind: maxPagesPerKind, durableSink: { records in
            await sink(records)
            return true
        })
    }
}

private protocol BackfillQueryFixture: HealthIngestHealthKitQuerying {
    func samples(type: HKSampleType, predicate: NSPredicate, limit: Int, timeout: TimeInterval) async throws -> [HKSample]
    func anchored(
        type: HKSampleType,
        predicate: NSPredicate?,
        anchor: HKQueryAnchor?,
        limit: Int,
        timeout: TimeInterval
    ) async throws -> (samples: [HKSample], anchor: HKQueryAnchor?)
    var cursorOffsets: [HKQueryAnchor: Int] { get set }
}

private extension BackfillQueryFixture {
    func anchoredPage(
        type: HKSampleType,
        predicate: NSPredicate?,
        anchor: HKQueryAnchor?,
        limit: Int,
        timeout: TimeInterval
    ) async throws -> HealthIngestAnchoredPage {
        guard let predicate, let bounds = HealthIngestSampleWindow.bounds(predicate) else {
            let result = try await anchored(type: type, predicate: predicate, anchor: anchor, limit: limit, timeout: timeout)
            return .init(samples: result.samples, anchor: result.anchor, deletedCount: 0)
        }
        let offset = anchor.flatMap { cursorOffsets[$0] } ?? 0
        let result = try await samples(type: type, predicate: predicate, limit: HKObjectQueryNoLimit, timeout: timeout)
        let matching = result.filter { bounds.start <= $0.startDate && $0.startDate < bounds.end }
        let page = Array(matching.dropFirst(offset).prefix(limit))
        let next = page.isEmpty ? anchor : HKQueryAnchor(fromValue: offset + page.count)
        if let next { cursorOffsets[next] = offset + page.count }
        return .init(samples: page, anchor: next, deletedCount: 0)
    }

    func historicalSamples(
        type: HKSampleType,
        predicate: NSPredicate,
        limit: Int,
        timeout: TimeInterval
    ) async throws -> [HKSample] {
        try await samples(type: type, predicate: predicate, limit: limit, timeout: timeout)
    }
}

private final class ChunkedBackfillQueries: BackfillQueryFixture, @unchecked Sendable {
    var cursorOffsets: [HKQueryAnchor: Int] = [:]
    struct Call {
        var identifier: String
        var predicate: NSPredicate
        var timeout: TimeInterval
    }

    var failIdentifiers: Set<String> = []
    var samplesByIdentifier: [String: [HKSample]] = [:]
    private(set) var calls: [Call] = []

    func samples(
        type: HKSampleType,
        predicate: NSPredicate,
        limit _: Int,
        timeout: TimeInterval
    ) async throws -> [HKSample] {
        calls.append(Call(identifier: type.identifier, predicate: predicate, timeout: timeout))
        if failIdentifiers.contains(type.identifier) {
            throw HealthIngestQueryTimeout()
        }
        return samplesByIdentifier[type.identifier] ?? []
    }

    func historicalSamples(
        type: HKSampleType,
        predicate: NSPredicate,
        limit: Int,
        timeout: TimeInterval
    ) async throws -> [HKSample] {
        try await samples(type: type, predicate: predicate, limit: limit, timeout: timeout)
    }

    func anchored(
        type _: HKSampleType,
        predicate _: NSPredicate?,
        anchor _: HKQueryAnchor?,
        limit _: Int,
        timeout _: TimeInterval
    ) async throws -> (samples: [HKSample], anchor: HKQueryAnchor?) {
        ([], nil)
    }
}

private final class SleepBackfillQueries: BackfillQueryFixture, @unchecked Sendable {
    var cursorOffsets: [HKQueryAnchor: Int] = [:]
    var pages: [[HKSample]] = []
    private var index = 0
    private(set) var calls = 0
    var predicates: [NSPredicate] = []

    func samples(
        type: HKSampleType,
        predicate: NSPredicate,
        limit _: Int,
        timeout _: TimeInterval
    ) async throws -> [HKSample] {
        calls += 1
        predicates.append(predicate)
        guard type.identifier == HKCategoryType.categoryType(forIdentifier: .sleepAnalysis)?.identifier else {
            return []
        }
        if index >= pages.count { return [] }
        let page = pages[index]
        index += 1
        return page
    }

    func historicalSamples(
        type: HKSampleType,
        predicate: NSPredicate,
        limit: Int,
        timeout: TimeInterval
    ) async throws -> [HKSample] {
        try await samples(type: type, predicate: predicate, limit: limit, timeout: timeout)
    }

    func anchored(
        type _: HKSampleType,
        predicate _: NSPredicate?,
        anchor _: HKQueryAnchor?,
        limit _: Int,
        timeout _: TimeInterval
    ) async throws -> (samples: [HKSample], anchor: HKQueryAnchor?) {
        ([], nil)
    }
}

private final class RecordingHealthQueries: BackfillQueryFixture, @unchecked Sendable {
    var cursorOffsets: [HKQueryAnchor: Int] = [:]
    var failIdentifiers: Set<String> = []
    var samplesByIdentifier: [String: [HKSample]] = [:]
    var predicates: [NSPredicate] = []

    func samples(
        type: HKSampleType,
        predicate: NSPredicate,
        limit _: Int,
        timeout _: TimeInterval
    ) async throws -> [HKSample] {
        predicates.append(predicate)
        if failIdentifiers.contains(type.identifier) {
            throw HealthIngestQueryTimeout()
        }
        return samplesByIdentifier[type.identifier] ?? []
    }

    func historicalSamples(
        type: HKSampleType,
        predicate: NSPredicate,
        limit: Int,
        timeout: TimeInterval
    ) async throws -> [HKSample] {
        try await samples(type: type, predicate: predicate, limit: limit, timeout: timeout)
    }

    func anchored(
        type _: HKSampleType,
        predicate _: NSPredicate?,
        anchor _: HKQueryAnchor?,
        limit _: Int,
        timeout _: TimeInterval
    ) async throws -> (samples: [HKSample], anchor: HKQueryAnchor?) {
        ([], nil)
    }
}

private final class ScriptedHealthKitQueries: BackfillQueryFixture, @unchecked Sendable {
    var cursorOffsets: [HKQueryAnchor: Int] = [:]
    var failHeartSamples = false
    var failHeartAnchored = false
    var lockDuringSample = false
    var forbidQueries = false
    var sampleCalls = 0
    var sampleFormats: [String] = []
    var heartAnchors: [HKQueryAnchor?] = []
    var heartSample: HKQuantitySample?
    weak var reader: HealthIngestHealthKitReader?

    private static let locked = NSError(
        domain: HKErrorDomain,
        code: HealthIngestProtectedData.databaseInaccessibleCode,
        userInfo: [NSLocalizedDescriptionKey: "Protected health data is inaccessible"]
    )

    func samples(
        type: HKSampleType,
        predicate: NSPredicate,
        limit _: Int,
        timeout _: TimeInterval
    ) async throws -> [HKSample] {
        sampleCalls += 1
        if forbidQueries {
            Issue.record("HealthKit was queried while the phone was locked")
        }
        guard type.identifier == HKQuantityType.quantityType(forIdentifier: .heartRate)?.identifier else {
            return []
        }
        sampleFormats.append(predicate.predicateFormat)
        if lockDuringSample {
            reader?.protectedDataOverride = false
            return []
        }
        if failHeartSamples { throw Self.locked }
        return heartSample.map { [$0] } ?? []
    }

    func historicalSamples(
        type: HKSampleType,
        predicate: NSPredicate,
        limit: Int,
        timeout: TimeInterval
    ) async throws -> [HKSample] {
        try await samples(type: type, predicate: predicate, limit: limit, timeout: timeout)
    }

    func anchored(
        type: HKSampleType,
        predicate _: NSPredicate?,
        anchor: HKQueryAnchor?,
        limit _: Int,
        timeout _: TimeInterval
    ) async throws -> (samples: [HKSample], anchor: HKQueryAnchor?) {
        if forbidQueries {
            Issue.record("HealthKit was queried while the phone was locked")
        }
        guard type.identifier == HKQuantityType.quantityType(forIdentifier: .heartRate)?.identifier else {
            return ([], nil)
        }
        heartAnchors.append(anchor)
        if failHeartAnchored { throw Self.locked }
        return (anchor == nil ? heartSample.map { [$0] } ?? [] : [], HKQueryAnchor(fromValue: 4))
    }
}

private final class HealthIngestDateBox: @unchecked Sendable {
    var date: Date?
}

private final class HealthIngestURLStub: URLProtocol {
    static var request: URLRequest?
    static var body = Data()
    static var status = 200

    override class func canInit(with _: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var copy = request
        if copy.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 1024)
            defer { buffer.deallocate() }
            while stream.hasBytesAvailable {
                let count = stream.read(buffer, maxLength: 1024)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            copy.httpBody = data
        }
        Self.request = copy
        let url = request.url ?? URL(string: "https://example.ts.net")!
        let response = HTTPURLResponse(url: url, statusCode: Self.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private enum HealthIngestSampleWindow {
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

private final class ShrinkingBackfillQueries: BackfillQueryFixture, @unchecked Sendable {
    var cursorOffsets: [HKQueryAnchor: Int] = [:]
    var timeoutsRemaining: [String: Int] = [:]
    var samplesByIdentifier: [String: [HKSample]] = [:]
    private(set) var predicates: [NSPredicate] = []
    private(set) var identifiers: [String] = []

    func samples(
        type: HKSampleType,
        predicate: NSPredicate,
        limit: Int,
        timeout _: TimeInterval
    ) async throws -> [HKSample] {
        predicates.append(predicate)
        identifiers.append(type.identifier)
        let left = timeoutsRemaining[type.identifier] ?? 0
        if left > 0 {
            timeoutsRemaining[type.identifier] = left - 1
            throw HealthIngestQueryTimeout()
        }
        let matched = (samplesByIdentifier[type.identifier] ?? []).filter { sample in
            guard let bounds = HealthIngestSampleWindow.bounds(predicate) else { return false }
            return sample.startDate >= bounds.start && sample.startDate < bounds.end
        }.sorted { $0.startDate < $1.startDate }
        if limit == HKObjectQueryNoLimit { return matched }
        return Array(matched.prefix(max(limit, 0)))
    }

    func historicalSamples(
        type: HKSampleType,
        predicate: NSPredicate,
        limit: Int,
        timeout: TimeInterval
    ) async throws -> [HKSample] {
        try await samples(type: type, predicate: predicate, limit: limit, timeout: timeout)
    }

    func anchored(
        type _: HKSampleType,
        predicate _: NSPredicate?,
        anchor _: HKQueryAnchor?,
        limit _: Int,
        timeout _: TimeInterval
    ) async throws -> (samples: [HKSample], anchor: HKQueryAnchor?) {
        ([], nil)
    }
}

private final class CodedFailureQueries: BackfillQueryFixture, @unchecked Sendable {
    var cursorOffsets: [HKQueryAnchor: Int] = [:]
    var code = 7
    private var thrown = false
    private(set) var predicates: [NSPredicate] = []

    func samples(
        type _: HKSampleType,
        predicate: NSPredicate,
        limit _: Int,
        timeout _: TimeInterval
    ) async throws -> [HKSample] {
        predicates.append(predicate)
        if !thrown {
            thrown = true
            throw NSError(domain: "HealthIngestTests", code: code)
        }
        return []
    }

    func historicalSamples(
        type: HKSampleType,
        predicate: NSPredicate,
        limit: Int,
        timeout: TimeInterval
    ) async throws -> [HKSample] {
        try await samples(type: type, predicate: predicate, limit: limit, timeout: timeout)
    }

    func anchored(
        type _: HKSampleType,
        predicate _: NSPredicate?,
        anchor _: HKQueryAnchor?,
        limit _: Int,
        timeout _: TimeInterval
    ) async throws -> (samples: [HKSample], anchor: HKQueryAnchor?) {
        ([], nil)
    }
}

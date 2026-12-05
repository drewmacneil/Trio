import Foundation
import XCTest
@testable import Trio

final class HealthIngestLoopCaptureWriterTests: XCTestCase {
    func testDosingReturnsAndSnapshotsArePreparedWhileStorageIsBlocked() throws {
        try withCaptureDirectory {
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let prepared = DispatchSemaphore(value: 0)
            HealthIngestLoopCapture.enqueueWriterWorkForTests {
                entered.signal()
                // A finite timeout lets this test fail instead of hanging on a regression.
                XCTAssertEqual(release.wait(timeout: .now() + 30), .success)
            }
            defer { release.signal() }
            XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)

            let first = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 900)
            let second = first.addingTimeInterval(300)
            let identity = HealthIngestActiveProfile.Identity(id: UUID(), name: "Original profile")
            let history: [HealthIngestJSON] = [.object(["date": .string("2026-01-02"), "tdd": .number(42)])]
            let sources: @Sendable (TimeZone) -> HealthIngestLoopCapture.Sources = { _ in
                prepared.signal()
                return .init(identity: identity, tddHistory: history)
            }
            var profile = self.profile()
            let autosens = Autosens(ratio: 1.25, newisf: nil)
            let expected = determination(at: first)
            var variables = ParityInputs.orefVariables(clock: first)
            variables.weightedAverage = 42
            variables.past2hoursAverage = 40

            var result = try HealthIngestLoopCapture.recording(
                profile: profile, autosens: autosens, meal: nil, iob: [], variables: variables,
                at: first, enabled: true, sources: sources
            ) { expected }
            XCTAssertEqual(result, expected)
            result?.timestamp = first
            result?.iobLimitReached = true
            profile.dia = 7
            let next = determination(at: second)
            XCTAssertEqual(try HealthIngestLoopCapture.recording(
                profile: profile, autosens: nil, meal: nil, iob: [], variables: variables,
                at: second, enabled: true, sources: sources
            ) { next }, next)
            // Both preparations can run even though the writer holds the storage lock.
            XCTAssertEqual(prepared.wait(timeout: .now() + 2), .success)
            XCTAssertEqual(prepared.wait(timeout: .now() + 2), .success)
            release.signal()

            let profiles = HealthIngestLoopCapture.drainProfiles()
            XCTAssertEqual(profiles.map(\.start), [first, second])
            XCTAssertNotEqual(profiles.first?.id, profiles.last?.id)
            XCTAssertTrue(HealthIngestLoopCapture.drainProfiles().isEmpty)

            let note = try XCTUnwrap(HealthIngestLoopCapture.lookup(start: first))
            XCTAssertEqual(note.start, first)
            XCTAssertEqual(note.timeZone, TimeZone.current.identifier)
            XCTAssertEqual(note.effectiveProfileId, profiles.first?.id)
            XCTAssertEqual(note.effectivePayload, profiles.first?.payload)
            XCTAssertEqual(note.autosensRaw, 1.25)
            XCTAssertEqual(note.activeProfileId, identity.id.uuidString)
            XCTAssertEqual(note.activeProfileName, identity.name)
            XCTAssertEqual(note.profileISF, 44)
            XCTAssertEqual(note.maxSafeBasal, 3)
            XCTAssertEqual(note.iobLimitReached, false)
            XCTAssertEqual(note.dynamicIsf, .object([
                "tddHistory": .array(history), "weightedAverage": .number(42), "average2h": .number(40)
            ]))
            XCTAssertEqual(note.determination, [
                "minPredBG": .number(88), "minGuardBG": .number(90), "tdd": .number(42),
                "timestamp": .string(HealthIngestTime.string(from: first.addingTimeInterval(-15))),
                "predBGs": .object(["IOB": .array([.number(123)])])
            ])

            HealthIngestLoopCapture.dropNotesForTests()
            HealthIngestLoopCapture.withRead { cache in
                XCTAssertEqual(cache.kept(matching: first), .init(note: note))
                XCTAssertEqual(cache.kept(matching: second)?.effectiveProfileId, profiles.last?.id)
            }
        }
    }

    func testDisabledSkipsCaptureAndBothModesPreserveOutcome() throws {
        try withCaptureDirectory {
            let first = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 900)
            let expected = determination(at: first)
            let profile = self.profile()
            let variables = ParityInputs.orefVariables(clock: first)
            let sources: @Sendable (TimeZone) -> HealthIngestLoopCapture.Sources = { _ in
                XCTFail("Disabled, skipped, and failed loops must not load success sources")
                return .init(identity: nil, tddHistory: [])
            }
            var invocations = 0
            XCTAssertEqual(try HealthIngestLoopCapture.recording(
                profile: profile, autosens: nil, meal: nil, iob: [], variables: variables,
                at: first, enabled: false, sources: sources
            ) {
                invocations += 1
                return expected
            }, expected)
            XCTAssertEqual(invocations, 1)

            for enabled in [false, true] {
                XCTAssertNil(try HealthIngestLoopCapture.recording(
                    profile: profile, autosens: nil, meal: nil, iob: [], variables: variables,
                    at: first, enabled: enabled, sources: sources
                ) { nil })
                XCTAssertThrowsError(try HealthIngestLoopCapture.recording(
                    profile: profile, autosens: nil, meal: nil, iob: [], variables: variables,
                    at: first.addingTimeInterval(300), enabled: enabled, sources: sources
                ) { throw ExpectedError.failure }) { error in
                    XCTAssertEqual(error as? ExpectedError, .failure)
                }
            }

            XCTAssertNil(HealthIngestLoopCapture.lookup(start: first))
            XCTAssertTrue(HealthIngestLoopCapture.drainProfiles().isEmpty)
            let stats = HealthIngestLoopCapture.drainStats()
            XCTAssertEqual(stats.map(\.payload), [
                .object(["result": .string("skipped"), "error": .string("No determination")]),
                .object(["result": .string("failed"), "error": .string("Expected failure")])
            ])
            XCTAssertEqual(stats.first?.end, first)
            XCTAssertTrue(HealthIngestLoopCapture.drainStats().isEmpty)
        }
    }

    func testRealDeterminationIsIdenticalWithCaptureEnabledOrDisabled() throws {
        try withCaptureDirectory {
            let scenario = ParityScenarios.build("high-bg-rising-smb")
            let inputs = try ParityScenarios.runPipeline(scenario)
            let meal = try XCTUnwrap(inputs.meal)

            func run(enabled: Bool) throws -> Determination {
                let result = try HealthIngestLoopCapture.recording(
                    profile: inputs.profile, autosens: inputs.autosens, meal: meal, iob: inputs.iob,
                    variables: scenario.orefVariables, at: scenario.clock, enabled: enabled,
                    sources: { _ in .init(identity: nil, tddHistory: []) }
                ) {
                    try DeterminationGenerator.generate(
                        profile: inputs.profile,
                        preferences: scenario.preferences,
                        currentTemp: scenario.currentTemp,
                        iobData: inputs.iob,
                        mealData: meal,
                        autosensData: inputs.autosens,
                        glucose: scenario.glucose,
                        microBolusAllowed: true,
                        trioCustomOrefVariables: scenario.orefVariables,
                        currentTime: scenario.clock
                    )
                }
                return try XCTUnwrap(result)
            }

            func encodedWithoutID(_ result: Determination) throws -> Data {
                let encoded = try JSONEncoder().encode(result)
                // The engine assigns a fresh UUID on each run.
                var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
                fields.removeValue(forKey: "id")
                return try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
            }

            let disabled = try run(enabled: false)
            let enabled = try run(enabled: true)
            XCTAssertEqual(try encodedWithoutID(enabled), try encodedWithoutID(disabled))
            XCTAssertEqual(enabled.cobProjection, disabled.cobProjection)
            XCTAssertEqual(enabled.iobLimitReached, disabled.iobLimitReached)
            XCTAssertEqual(HealthIngestLoopCapture.drainProfiles().count, 1)
        }
    }

    private enum ExpectedError: LocalizedError {
        case failure

        var errorDescription: String? { "Expected failure" }
    }

    private func withCaptureDirectory(_ body: () throws -> Void) throws {
        try HealthIngestLoopCapture.isolatedForTests {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            HealthIngestLoopCapture.useTestDirectory(directory)
            defer {
                HealthIngestLoopCapture.useTestDirectory(nil)
                try? FileManager.default.removeItem(at: directory)
            }
            try body()
        }
    }

    private func profile() -> Profile {
        var profile = Profile()
        profile.dia = 6
        profile.currentBasal = 1
        profile.maxDailyBasal = 1
        profile.maxBasal = 4
        profile.isfProfile = ComputedInsulinSensitivities(
            units: .mgdL, userPreferredUnits: .mgdL,
            sensitivities: [.init(sensitivity: 44, offset: 0, start: "00:00:00")]
        )
        return profile
    }

    private func determination(at start: Date) -> Determination {
        Determination(
            id: UUID(), reason: "Display only", units: 0, insulinReq: 0.4,
            eventualBG: 120, sensitivityRatio: 1, rate: 1.1, duration: 30, iob: 2, cob: 10,
            predictions: .init(iob: [123], zt: nil, cob: nil, uam: nil), deliverAt: start,
            carbsReq: nil, temp: .absolute, bg: 140, reservoir: nil, isf: 50,
            timestamp: start.addingTimeInterval(-15), tdd: 42, current_target: 100,
            minDelta: nil, expectedDelta: nil, minGuardBG: 90, minPredBG: 88,
            threshold: 70, carbRatio: 10, received: false
        )
    }
}

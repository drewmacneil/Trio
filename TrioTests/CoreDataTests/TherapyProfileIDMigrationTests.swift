import CoreData
import Foundation
import Testing

@testable import Trio

/// A store from the previous model, opened on the profile-id model.
enum TherapyProfileMigrationHarness {
    static let weekday = TherapyProfileFixtures.profile(
        "Weekday",
        basal: [(0, 1), (21_600, 1.2)],
        carbratio: [(0, 10), (43_200, 8)],
        sens: [(0, 40)],
        target: [(0, 100, 100), (28_800, 110, 110)]
    )
    static let sport = TherapyProfileFixtures.profile(
        "Sport",
        basal: [(0, 0.5)],
        carbratio: [(0, 12)],
        sens: [(0, 70)],
        target: [(0, 120, 120)]
    )
    static let night = TherapyProfileFixtures.profile(
        "Night",
        basal: [(0, 0.8), (79_200, 0.7)],
        carbratio: [(0, 9)],
        sens: [(0, 55)],
        target: [(0, 90, 90)]
    )
    static let profiles = [weekday, sport, night]
    static let stamp = Date(timeIntervalSince1970: 1_700_000_000)
    static let tempTargetID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    struct Store {
        var directory: URL
        var url: URL
        var before: String
        var model: NSManagedObjectModel
    }

    static func previousModel() throws -> NSManagedObjectModel {
        let bundle = Bundle(for: CoreDataStack.self)
        guard let momd = bundle.url(forResource: "TrioCoreDataPersistentContainer", withExtension: "momd") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let mom = momd.appendingPathComponent("TrioCoreDataPersistentContainer.mom")
        guard let model = NSManagedObjectModel(contentsOf: mom) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let attributes = model.entitiesByName["TherapyProfileStored"]?.attributesByName
        try #require(attributes?["id"] == nil)
        try #require(model.entitiesByName["TherapyProfileSwitchStored"]?.attributesByName["profileID"] == nil)
        return model
    }

    /// Writes the previous-model store and returns a snapshot of every attribute that model already had.
    static func seed() async throws -> Store {
        let model = try previousModel()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("profile-id-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("Trio.sqlite")
        let container = NSPersistentContainer(name: "TrioCoreDataPersistentContainer", managedObjectModel: model)
        let description = NSPersistentStoreDescription(url: url)
        description.shouldMigrateStoreAutomatically = false
        description.shouldInferMappingModelAutomatically = false
        description.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
        container.persistentStoreDescriptions = [description]
        try await load(container)

        let context = container.newBackgroundContext()
        try await context.perform {
            let profiles = model.entitiesByName["TherapyProfileStored"]!
            let entries = model.entitiesByName["TherapyProfileEntryStored"]!
            for profile in Self.profiles {
                let row = NSManagedObject(entity: profiles, insertInto: context)
                row.setValue(profile.name, forKey: "name")
                row.setValue(profile.name == "Weekday", forKey: "isActive")
                row.setValue(false, forKey: "isUploadedToNS")
                if profile.name == "Weekday" {
                    row.setValue(stamp, forKey: "scheduledSwitchesSettledAt")
                }
                func add(kind: String, seconds: Int, value: Decimal, high: Decimal?) {
                    let entry = NSManagedObject(entity: entries, insertInto: context)
                    entry.setValue(kind, forKey: "kind")
                    entry.setValue(Int32(seconds), forKey: "seconds")
                    entry.setValue(NSDecimalNumber(decimal: value), forKey: "value")
                    if let high {
                        entry.setValue(NSDecimalNumber(decimal: high), forKey: "high")
                    }
                    entry.setValue(row, forKey: "profile")
                }
                profile.basal.forEach { add(kind: "basal", seconds: $0.seconds, value: $0.value, high: nil) }
                profile.carbRatio.forEach { add(kind: "carbRatio", seconds: $0.seconds, value: $0.value, high: nil) }
                profile.sensitivity.forEach { add(kind: "sensitivity", seconds: $0.seconds, value: $0.value, high: nil) }
                profile.target.forEach { add(kind: "target", seconds: $0.seconds, value: $0.low, high: $0.high) }
            }

            let settings = model.entitiesByName["OverrideStored"]!
            let override = NSManagedObject(entity: settings, insertInto: context)
            override.setValue("override-1", forKey: "id")
            override.setValue("Activity", forKey: "name")
            override.setValue(stamp, forKey: "date")
            override.setValue(true, forKey: "enabled")
            override.setValue(false, forKey: "indefinite")
            override.setValue(false, forKey: "isPreset")
            override.setValue(80.0, forKey: "percentage")
            override.setValue(NSDecimalNumber(decimal: 140), forKey: "target")
            override.setValue(NSDecimalNumber(decimal: 60), forKey: "duration")
            override.setValue(true, forKey: "smbIsOff")
            override.setValue(false, forKey: "smbIsScheduledOff")
            override.setValue(NSDecimalNumber(decimal: 30), forKey: "smbMinutes")
            override.setValue(NSDecimalNumber(decimal: 30), forKey: "uamMinutes")

            let temps = model.entitiesByName["TempTargetStored"]!
            let temp = NSManagedObject(entity: temps, insertInto: context)
            temp.setValue(tempTargetID, forKey: "id")
            temp.setValue("Exercise", forKey: "name")
            temp.setValue(stamp, forKey: "date")
            temp.setValue(true, forKey: "enabled")
            temp.setValue(false, forKey: "isPreset")
            temp.setValue(NSDecimalNumber(decimal: 150), forKey: "target")
            temp.setValue(NSDecimalNumber(decimal: 30), forKey: "duration")
            temp.setValue(NSDecimalNumber(decimal: 160), forKey: "halfBasalTarget")
            temp.setValue("local", forKey: "enteredBy")

            let switches = model.entitiesByName["TherapyProfileSwitchStored"]!
            let profileSwitch = NSManagedObject(entity: switches, insertInto: context)
            profileSwitch.setValue("Weekday", forKey: "name")
            profileSwitch.setValue(stamp, forKey: "date")
            profileSwitch.setValue("local", forKey: "trigger")
            profileSwitch.setValue(false, forKey: "isUploadedToNS")

            let scheduled = model.entitiesByName["ScheduledProfileSwitchStored"]!
            let plan = NSManagedObject(entity: scheduled, insertInto: context)
            plan.setValue("sched-1", forKey: "id")
            plan.setValue("Sport", forKey: "profileName")
            plan.setValue(Int16(2), forKey: "weekday")
            plan.setValue(Int32(21_600), forKey: "time")
            plan.setValue(false, forKey: "paused")
            plan.setValue(false, forKey: "isUploadedToNS")

            try context.save()
        }

        let before = try await snapshot(context, model: model)
        for store in container.persistentStoreCoordinator.persistentStores {
            try container.persistentStoreCoordinator.remove(store)
        }
        return Store(directory: directory, url: url, before: before, model: model)
    }

    /// One launch: migrate, assign ids, and return the profiles. The directory is removed.
    static func readBack() async throws -> [TrioTherapyProfile] {
        let seeded = try await seed()
        defer { try? FileManager.default.removeItem(at: seeded.directory) }
        let stack = try await CoreDataStack.createForTests(storeAt: seeded.url)
        defer { try? stack.unloadStoreForTests() }
        let after = try await snapshot(stack.newTaskContext(), model: seeded.model)
        try #require(after == seeded.before)
        return try await profiles(in: stack)
    }

    static func snapshot(_ context: NSManagedObjectContext, model: NSManagedObjectModel) async throws -> String {
        try await context.perform {
            var lines: [String] = []
            for name in model.entities.compactMap(\.name).sorted() {
                guard let entity = model.entitiesByName[name] else { continue }
                let request = NSFetchRequest<NSManagedObject>(entityName: name)
                let rows = try context.fetch(request)
                for row in rows {
                    var parts: [String] = []
                    for attribute in entity.attributesByName.keys.sorted() {
                        parts.append("\(attribute)=\(describe(row.value(forKey: attribute)))")
                    }
                    if name == "TherapyProfileEntryStored",
                       let profile = row.value(forKey: "profile") as? NSManagedObject
                    {
                        parts.append("profile=\(describe(profile.value(forKey: "name")))")
                    }
                    lines.append("\(name) \(parts.joined(separator: " "))")
                }
            }
            return lines.sorted().joined(separator: "\n")
        }
    }

    static func profiles(in stack: CoreDataStack) async throws -> [TrioTherapyProfile] {
        let context = stack.newTaskContext()
        return try await context.perform {
            try context.fetch(TherapyProfileStored.fetchRequest()).compactMap(\.therapyProfile)
        }
    }

    private static func load(_ container: NSPersistentContainer) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            container.loadPersistentStores { _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private static func describe(_ value: Any?) -> String {
        guard let value else { return "nil" }
        if value is NSNull { return "nil" }
        if let decimal = value as? NSDecimalNumber { return decimal.stringValue }
        if let date = value as? Date { return String(date.timeIntervalSince1970) }
        if let uuid = value as? UUID { return uuid.uuidString }
        if let number = value as? NSNumber { return number.stringValue }
        return String(describing: value)
    }
}

@Suite("Therapy profile id migration", .serialized) struct TherapyProfileIDMigrationTests {
    @Test func migrationAssignsStableIDsAndLeavesTherapySettingsUnchanged() async throws {
        let seeded = try await TherapyProfileMigrationHarness.seed()
        defer { try? FileManager.default.removeItem(at: seeded.directory) }

        let first = try await CoreDataStack.createForTests(storeAt: seeded.url)
        let after = try await TherapyProfileMigrationHarness.snapshot(first.newTaskContext(), model: seeded.model)
        #expect(after == seeded.before)

        let firstIDs = try await idsByName(first)
        #expect(Set(firstIDs.keys) == ["Weekday", "Sport", "Night"])
        #expect(Set(firstIDs.values).count == 3)
        for (name, id) in firstIDs {
            #expect(id.uuidString != name)
            #expect(UUID(uuidString: id.uuidString) == id)
        }

        let migrated = try await TherapyProfileMigrationHarness.profiles(in: first)
        for profile in TherapyProfileMigrationHarness.profiles {
            let stored = try #require(migrated.first { $0.name == profile.name })
            #expect(stored == profile)
            #expect(stored.storedID == firstIDs[profile.name])
        }

        let oldSwitch = try await profileSwitch(first)
        #expect(oldSwitch.name == "Weekday")
        #expect(oldSwitch.profileID == nil)
        #expect(oldSwitch.profileID != firstIDs["Weekday"])

        try first.unloadStoreForTests()
        let second = try await CoreDataStack.createForTests(storeAt: seeded.url)
        let secondIDs = try await idsByName(second)
        #expect(secondIDs == firstIDs)
        let secondSnapshot = try await TherapyProfileMigrationHarness.snapshot(second.newTaskContext(), model: seeded.model)
        #expect(secondSnapshot == seeded.before)

        let storage = BaseTherapyProfileStorage { second.newTaskContext() }
        var fetched = try await storage.fetchProfiles()
        let sportID = try #require(fetched.inactiveProfiles.first { $0.name == "Sport" }?.storedID)
        #expect(sportID == firstIDs["Sport"])
        let renamed = try #require(fetched.inactiveProfiles.first { $0.name == "Sport" }).renamed("Exercise")
        #expect(renamed.storedID == sportID)
        fetched.inactiveProfiles = fetched.inactiveProfiles.map { $0.name == "Sport" ? renamed : $0 }
        let saved = try await storage.storeProfiles(fetched)
        #expect(saved.inactiveProfiles.first { $0.name == "Exercise" }?.storedID == sportID)
        #expect(saved.activeProfileID == firstIDs["Weekday"])

        let afterRename = try await storage.fetchProfiles()
        #expect(afterRename.inactiveProfiles.first { $0.name == "Exercise" }?.storedID == sportID)
        #expect(afterRename.inactiveProfiles.first { $0.name == "Night" }?.storedID == firstIDs["Night"])
        #expect(afterRename.activeProfileID == firstIDs["Weekday"])
        #expect(afterRename.activeProfileValues == TherapyProfileMigrationHarness.weekday)
        let resaved = try await storage.storeProfiles(afterRename)
        #expect(resaved.activeProfileID == firstIDs["Weekday"])
        #expect(resaved.inactiveProfiles.first { $0.name == "Exercise" }?.storedID == sportID)
        #expect(try await idsByName(second)["Exercise"] == sportID)
        #expect(try await idsByName(second)["Weekday"] == firstIDs["Weekday"])
        try second.unloadStoreForTests()
    }

    private func idsByName(_ stack: CoreDataStack) async throws -> [String: UUID] {
        let context = stack.newTaskContext()
        return try await context.perform {
            let rows = try context.fetch(TherapyProfileStored.fetchRequest())
            var ids: [String: UUID] = [:]
            for row in rows {
                let name = try #require(row.name)
                let id = try #require(row.id)
                ids[name] = id
            }
            return ids
        }
    }

    private func profileSwitch(_ stack: CoreDataStack) async throws -> (name: String?, profileID: UUID?) {
        let context = stack.newTaskContext()
        return try await context.perform {
            let row = try #require(context.fetch(TherapyProfileSwitchStored.fetchRequest()).first)
            return (row.name, row.profileID)
        }
    }
}

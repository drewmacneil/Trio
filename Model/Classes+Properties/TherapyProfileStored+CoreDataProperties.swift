import CoreData
import Foundation

public extension TherapyProfileStored {
    @nonobjc class func fetchRequest() -> NSFetchRequest<TherapyProfileStored> {
        NSFetchRequest<TherapyProfileStored>(entityName: "TherapyProfileStored")
    }

    /// Stable identity. Assigned once in the store. A rename does not change it.
    @NSManaged var id: UUID?
    @NSManaged var isActive: Bool
    @NSManaged var isUploadedToNS: Bool
    @NSManaged var name: String?
    @NSManaged var scheduledSwitchesSettledAt: Date?
    @NSManaged var entries: Set<TherapyProfileEntryStored>?
}

extension TherapyProfileStored: Identifiable {}

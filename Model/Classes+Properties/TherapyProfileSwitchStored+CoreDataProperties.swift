import CoreData
import Foundation

public extension TherapyProfileSwitchStored {
    @nonobjc class func fetchRequest() -> NSFetchRequest<TherapyProfileSwitchStored> {
        NSFetchRequest<TherapyProfileSwitchStored>(entityName: "TherapyProfileSwitchStored")
    }

    @NSManaged var date: Date?
    @NSManaged var isUploadedToNS: Bool
    @NSManaged var name: String?
    /// The profile row's id at the time of the switch. Nil on a switch stored before profiles had ids.
    @NSManaged var profileID: UUID?
    @NSManaged var trigger: String?
}

extension TherapyProfileSwitchStored: Identifiable {}

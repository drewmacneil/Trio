import Foundation

#if canImport(AlarmKit)
    import AlarmKit
    import AppIntents

    /// Stop button on the meal-time AlarmKit timer. Records the timestamp and nothing else.
    /// iOS 26.1+ draws the system Stop control and ignores a custom label. A countdown swipe
    /// is not delivered to the app. Cancel and stop called by Trio do not run this intent.
    @available(iOS 26.0, *) struct MealTimeReminderEatNowIntent: LiveActivityIntent {
        static var title: LocalizedStringResource = "Eating now"
        static var isDiscoverable: Bool = false

        @Parameter(title: "Reminder") var reminderID: String

        init() {}

        init(reminderID: String) {
            self.reminderID = reminderID
        }

        func perform() async throws -> some IntentResult {
            let id = UUID(uuidString: reminderID)
            HealthIngestMealReminder.noteEatingNow(at: Date(), reminderID: id)
            return .result()
        }
    }
#endif

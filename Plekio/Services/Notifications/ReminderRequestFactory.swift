//
//  ReminderRequestFactory.swift
//  Plekio
//
//  Created by Edward Gasparian on 14.09.2026.
//

import Foundation
import UserNotifications

/// Builds every `UNNotificationRequest` the app schedules; decides nothing.
enum ReminderRequestFactory {

    // MARK: - Constants

    static let doseCategoryIdentifier = "PILL_REMINDER_CATEGORY"

    /// Snooze delay; must match the "Snooze 15m" action title.
    static let snoozeInterval: TimeInterval = 15 * 60

    // MARK: - Dose Reminders

    static func doseReminder(
        identifier: String,
        medicationIds: [String],
        medicationNames: [String],
        triggerDate: Date,
        trigger: UNNotificationTrigger,
        badge: Int? = nil,
        asksToOpenApp: Bool = false
    ) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        // Localized now; safe because the schedule is rebuilt on every scene activation.
        content.title = String(localized: "💊 Time to take your meds")
        // Locale-aware list formatting.
        let names = medicationNames.formatted(.list(type: .and))
        content.body = String(localized: "Time to take: \(names)")
        if asksToOpenApp {
            content.body += "\n" + String(localized: "Open Plekio to keep your reminders coming.")
        }
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.categoryIdentifier = doseCategoryIdentifier
        // Nil leaves the icon as it is (snoozes, regrouped reminders).
        content.badge = badge.map { NSNumber(value: $0) }
        content.userInfo = ReminderPayload.userInfo(
            medicationIds: medicationIds,
            medicationNames: medicationNames,
            triggerDate: triggerDate
        )
        return UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
    }

    /// A non-repeating dose reminder for a fixed date.
    static func doseReminder(
        medicationIds: [String],
        medicationNames: [String],
        triggerDate: Date,
        calendar: Calendar,
        badge: Int? = nil,
        asksToOpenApp: Bool = false
    ) -> UNNotificationRequest {
        let components = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute], from: triggerDate
        )
        return doseReminder(
            identifier: UUID().uuidString,
            medicationIds: medicationIds,
            medicationNames: medicationNames,
            triggerDate: triggerDate,
            trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: false),
            badge: badge,
            asksToOpenApp: asksToOpenApp
        )
    }

    // MARK: - Snooze

    private static let snoozePrefix = "SNOOZE_"

    /// One id per slot and group, so snoozing one slot never replaces another's snooze.
    static func snoozeIdentifier(for medicationIds: [String], slot: Date) -> String {
        snoozePrefix + "\(Int(slot.timeIntervalSince1970))_" + medicationIds.sorted().joined(separator: "_")
    }

    static func isSnooze(_ identifier: String) -> Bool {
        identifier.hasPrefix(snoozePrefix)
    }

    /// Fires after `snoozeInterval`, but carries the dose's own `slot`: that is what
    /// Take / Skip / tap look the dose up by.
    static func snooze(
        medicationIds: [String],
        names: [String],
        slot: Date
    ) -> UNNotificationRequest {
        doseReminder(
            identifier: snoozeIdentifier(for: medicationIds, slot: slot),
            medicationIds: medicationIds,
            medicationNames: names,
            triggerDate: slot,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: snoozeInterval, repeats: false)
        )
    }

    // MARK: - Repeat

    private static let repeatPrefix = "REPEAT_"

    /// One id per slot and group, so a rebuild's repeat replaces its own earlier copy.
    static func repeatIdentifier(for medicationIds: [String], slot: Date) -> String {
        repeatPrefix + "\(Int(slot.timeIntervalSince1970))_" + medicationIds.sorted().joined(separator: "_")
    }

    static func isRepeat(_ identifier: String) -> Bool {
        identifier.hasPrefix(repeatPrefix)
    }

    /// The reminder again at `fireDate`, carrying the dose's own `slot`, so Take / Skip /
    /// tap act on that dose. Leaves the icon badge alone, as a snooze does.
    static func repeatReminder(
        medicationIds: [String],
        medicationNames: [String],
        slot: Date,
        fireDate: Date,
        calendar: Calendar
    ) -> UNNotificationRequest {
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
        return doseReminder(
            identifier: repeatIdentifier(for: medicationIds, slot: slot),
            medicationIds: medicationIds,
            medicationNames: medicationNames,
            triggerDate: slot,
            trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        )
    }

    // MARK: - Refill Reminder

    /// No category: a tap just opens Today, where the low-stock card has the refill button.
    static func refillReminder(_ plan: RefillReminder.Plan, calendar: Calendar) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Running low on medication")
        let names = plan.medicationNames.formatted(.list(type: .and))
        content.body = String(localized: "Time to refill: \(names)")
        content.sound = .default
        content.userInfo = [RefillReminder.userInfoKey: true]

        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: plan.fireDate)
        return UNNotificationRequest(
            identifier: RefillReminder.identifier,
            content: content,
            trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        )
    }

    // MARK: - Daily Reminders

    /// Repeating, so each time costs exactly one of iOS's 64 pending slots.
    static func dailyReminder(
        _ reminder: DailyReminder,
        minuteOfDay: Int,
        index: Int
    ) -> UNNotificationRequest {
        let (hour, minute) = MinuteOfDay.hourAndMinute(minuteOfDay)
        var components = DateComponents()
        components.hour = hour
        components.minute = minute

        let content = UNMutableNotificationContent()
        content.title = reminder.notificationTitle
        content.body = reminder.notificationBody
        content.sound = .default
        content.categoryIdentifier = reminder.categoryIdentifier
        // No medicationIds: that is how responses tell daily reminders apart.
        content.userInfo = [DailyReminder.userInfoKey: reminder.rawValue]

        return UNNotificationRequest(
            identifier: reminder.requestIdentifier(at: index),
            content: content,
            trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: true)
        )
    }

    // MARK: - Categories

    /// The dose category with Take/Snooze/Skip, plus one action-less category per daily reminder.
    static func categories() -> Set<UNNotificationCategory> {
        let doseCategory = UNNotificationCategory(
            identifier: doseCategoryIdentifier,
            actions: [
                // Logged in the background, straight from the lock screen.
                UNNotificationAction(
                    identifier: NotificationAction.take,
                    title: String(localized: "Take Now"),
                    options: []
                ),
                UNNotificationAction(
                    identifier: NotificationAction.snooze,
                    title: String(localized: "Snooze 15m"),
                    options: []
                ),
                UNNotificationAction(
                    identifier: NotificationAction.skip,
                    title: String(localized: "Skip"),
                    options: .destructive
                )
            ],
            intentIdentifiers: [],
            options: .customDismissAction
        )

        let reminderCategories = DailyReminder.allCases.map { reminder in
            UNNotificationCategory(
                identifier: reminder.categoryIdentifier,
                actions: [],
                intentIdentifiers: [],
                options: .customDismissAction
            )
        }

        return Set([doseCategory] + reminderCategories)
    }
}

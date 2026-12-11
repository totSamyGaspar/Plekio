//
//  NotificationService.swift
//  Plekio
//
//  Created by Edward Gasparian on 02.05.2026.
//

import Foundation
import OSLog
import UserNotifications

// MARK: - NotificationAction

/// Notification action identifiers shared by category registration and response parsing.
enum NotificationAction {
    static let take = "ACTION_TAKE"
    static let snooze = "ACTION_SNOOZE"
    static let skip = "ACTION_SKIP"
}

// MARK: - NotificationService

/// Sequences reminder work: planning is `ReminderPlanner`, building is
/// `ReminderRequestFactory`, and iOS access is `NotificationCenterClient`.
/// Explicit `@MainActor`: it reads SwiftData models and guards `queueTail`.
@MainActor
final class NotificationService: NotificationServiceProtocol {

    // MARK: - Properties

    private let center: any NotificationCenterClient

    /// Source of daily reminder on/off and times when the queue is rebuilt.
    private let settings: SettingsStore

    private let time: any TimeSource

    /// The last operation queued through `serialized`.
    private var queueTail: Task<Void, Never>?

    // MARK: - Init

    init(center: any NotificationCenterClient, settings: SettingsStore, time: any TimeSource = SystemTime()) {
        self.time = time
        self.center = center
        self.settings = settings

        // Registered here, not only on permission request, or later launches get buttonless reminders.
        center.setCategories(ReminderRequestFactory.categories())
    }

    /// Uses the real notification centre. Not a default argument: those are evaluated
    /// at the call site, outside main-actor isolation, and would not compile.
    convenience init(settings: SettingsStore, time: any TimeSource) {
        self.init(center: SystemNotificationCenterClient(), settings: settings, time: time)
    }

    // MARK: - Permission

    /// Whether notifications are allowed.
    @discardableResult
    func requestPermission() async -> Bool {
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            if !granted {
                AppLog.notifications.info("Notifications declined by user")
            }
            return granted
        } catch {
            AppLog.notifications.error("Permission request failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func delivery() async -> ReminderDelivery {
        await center.delivery()
    }

    // MARK: - Full Rebuild

    /// Clears the queue and refills it from active courses. Serialized: overlapping
    /// rebuilds interleave clears and adds and duplicate every reminder.
    func rescheduleAll(using dbService: any CourseStoring) async {
        await serialized { [weak self] in
            guard let self else { return }
            let allCourses = dbService.fetchAllCourses()
            let courses = allCourses.filter { $0.isActive(on: self.time.now, calendar: self.time.calendar) }
            let keptSnoozes = await self.clearForRebuild(courses: allCourses)
            await self.scheduleDoseReminders(activeCourses: courses, snoozes: keptSnoozes)
            await self.scheduleRefillReminder(activeCourses: courses)
            // Every dose write, course change and app activation ends up here.
            await self.center.setBadgeCount(
                DoseBadge.count(courses: courses, at: self.time.now, calendar: self.time.calendar)
            )
        }
    }

    /// Runs `work` after everything queued before it, so rebuilds and cancellations
    /// never interleave. No await between reading and reassigning `queueTail`: keep it atomic.
    private func serialized(_ work: @escaping () async -> Void) async {
        let previous = queueTail
        let task = Task {
            _ = await previous?.value
            await work()
        }
        queueTail = task
        await task.value
    }

    /// Clears the queue except snoozes whose doses are still open: the user was
    /// promised those. Snoozes of doses logged since are dropped with the rest.
    /// - Returns: the snoozes kept, so repeats of their slots are not planned on top.
    @discardableResult
    private func clearForRebuild(courses: [TreatmentCourse]) async -> [ReminderSnapshot] {
        let pending = await center.pendingReminders()
        let keep = ReminderPlanner.snoozesToKeep(pending: pending, courses: courses, calendar: time.calendar)

        center.removePending(identifiers: pending.map(\.identifier).filter { !keep.contains($0) })
        // The centre runs calls in order, so this read waits for the removal.
        _ = await center.pendingReminders()

        await restoreDailyRemindersIfEnabled()
        return pending.filter { keep.contains($0.identifier) }
    }

    func removeAllPending() async {
        await center.removeAllPending()

        // Daily reminders share the queue, so they are re-armed after every clear.
        await restoreDailyRemindersIfEnabled()
    }

    // MARK: - Scheduling

    func scheduleNotifications(activeCourses: [TreatmentCourse]) async {
        await scheduleDoseReminders(activeCourses: activeCourses, snoozes: [])
    }

    /// Dose reminders and, when switched on, their repeats. Repeats come out of the
    /// dose budget, so the queue reaches fewer days ahead rather than past the iOS limit.
    private func scheduleDoseReminders(activeCourses: [TreatmentCourse], snoozes: [ReminderSnapshot]) async {
        let calendar = time.calendar
        let repeats = settings.isRepeatReminderEnabled
            ? ReminderPlanner.buildRepeats(activeCourses: activeCourses, snoozes: snoozes, now: time.now, calendar: calendar)
            : [:]
        let slotBudget = ReminderPlanner.maxScheduled - repeats.count
        let schedule = ReminderPlanner.buildSchedule(
            activeCourses: activeCourses, now: time.now, calendar: calendar, slotBudget: slotBudget
        )
        let scheduleMap = schedule.map

        // Soonest first, so the iOS limit drops the furthest reminders.
        let sortedEntries = scheduleMap.sorted { $0.key < $1.key }

        let scheduled = sortedEntries.prefix(slotBudget)
        // Each reminder sets the icon to what will be open when it fires.
        let badges = DoseBadge.counts(at: scheduled.map(\.key), courses: activeCourses, calendar: calendar)

        // Within the queue, not a request of its own: the last day's reminders ask for the
        // app to be opened, a day before they would stop.
        let lastDay = schedule.isCutShort ? scheduled.last.map { calendar.startOfDay(for: $0.key) } : nil

        // Build all requests before any await, while the SwiftData objects are in hand.
        let requests = scheduled.map { triggerDate, medsAtTime in
            ReminderRequestFactory.doseReminder(
                medicationIds: medsAtTime.map { $0.medication.id.uuidString },
                medicationNames: medsAtTime.map { MealTiming.label($0.medication.name, $0.medication.mealTiming) },
                triggerDate: triggerDate,
                calendar: calendar,
                badge: badges[triggerDate],
                asksToOpenApp: lastDay.map { calendar.isDate(triggerDate, inSameDayAs: $0) } ?? false
            )
        }

        if sortedEntries.count > requests.count {
            AppLog.notifications.warning("Slots beyond the iOS limit were not scheduled: \(sortedEntries.count - requests.count)")
        }

        if let lastCovered = sortedEntries.prefix(requests.count).last?.key {
            let days = calendar.dateComponents(
                [.day], from: calendar.startOfDay(for: time.now), to: lastCovered
            ).day ?? 0
            AppLog.notifications.debug("Reminders cover the next \(days) day(s)")
        }

        let repeatRequests = repeats.map { slot, medsAtTime in
            ReminderRequestFactory.repeatReminder(
                medicationIds: medsAtTime.map { $0.medication.id.uuidString },
                medicationNames: medsAtTime.map { MealTiming.label($0.medication.name, $0.medication.mealTiming) },
                slot: slot,
                fireDate: slot.addingTimeInterval(ReminderPlanner.repeatInterval),
                calendar: calendar
            )
        }

        await add(requests + repeatRequests, failureMessage: "Failed to schedule")
        AppLog.notifications.debug("Scheduled dose reminders: \(requests.count), repeats: \(repeatRequests.count)")
    }

    // MARK: - Refill

    /// Runs inside the rebuild, after the queue was cleared, so it never piles up.
    private func scheduleRefillReminder(activeCourses: [TreatmentCourse]) async {
        guard settings.isRefillReminderEnabled,
              let plan = RefillReminder.plan(
                activeCourses: activeCourses,
                minuteOfDay: settings.refillReminderMinuteOfDay,
                now: time.now,
                calendar: time.calendar
              )
        else { return }

        await add(
            [ReminderRequestFactory.refillReminder(plan, calendar: time.calendar)],
            failureMessage: "Refill reminder failed"
        )
    }

    // MARK: - Snooze

    /// Serialized, so a rebuild can't refill the queue between the room check and the add.
    func scheduleSnooze(for medicationIds: [String], names: [String], slot: Date) async {
        guard !medicationIds.isEmpty else { return }

        await serialized { [weak self] in
            await self?.performSnooze(for: medicationIds, names: names, slot: slot)
        }
    }

    /// A full queue gives up its furthest dose reminder: the user asked for this one,
    /// and the next rebuild brings the other back.
    private func performSnooze(for medicationIds: [String], names: [String], slot: Date) async {
        let request = ReminderRequestFactory.snooze(medicationIds: medicationIds, names: names, slot: slot)
        let pending = await center.pendingReminders()

        // The snooze takes over: a repeat of the same dose would fire before it.
        let replacedRepeats = ReminderPlanner.repeatsReplacedBySnooze(
            medicationIds: medicationIds, slot: slot, pending: pending
        )
        center.removePending(identifiers: replacedRepeats)

        if let evicted = ReminderPlanner.evictionForSnooze(
            identifier: request.identifier,
            pending: pending.filter { !replacedRepeats.contains($0.identifier) }
        ) {
            center.removePending(identifiers: [evicted])
            AppLog.notifications.debug("Queue full: dropped the furthest dose reminder for a snooze")
        }

        await add([request], failureMessage: "Snooze failed")
    }

    // MARK: - Cancellation

    /// Stops reminding about one medication. Removals run before re-adding
    /// regrouped requests, so a regrouped reminder is never removed right after adding.
    func cancelNotifications(for medicationId: UUID) async {
        await serialized { [weak self] in
            await self?.performCancellation(for: medicationId)
        }
    }

    private func performCancellation(for medicationId: UUID) async {
        let plan = ReminderPlanner.cancellationPlan(
            forMedication: medicationId,
            pending: await center.pendingReminders(),
            delivered: await center.deliveredReminders()
        )
        guard !plan.isEmpty else { return }

        center.removeDelivered(identifiers: plan.deliveredToRemove)
        if !plan.deliveredToRemove.isEmpty {
            AppLog.notifications.debug("Removed from lock screen: \(plan.deliveredToRemove.count)")
        }

        center.removePending(identifiers: plan.pendingToRemove)
        if !plan.pendingToRemove.isEmpty {
            AppLog.notifications.debug("Cancelled pending notifications: \(plan.pendingToRemove.count)")
        }

        let replacements = plan.regrouped.map { group in
            ReminderRequestFactory.doseReminder(
                identifier: group.identifier,
                medicationIds: group.medicationIds,
                medicationNames: group.medicationNames,
                triggerDate: group.triggerDate,
                trigger: group.trigger
            )
        }
        await add(replacements, failureMessage: "Regroup failed")
    }

    // MARK: - Delivered Cleanup

    func clearDelivered(settledMedicationIds: [UUID], scheduledTime: Date) async {
        guard !settledMedicationIds.isEmpty else { return }

        let toRemove = ReminderPlanner.deliveredToClear(
            settledMedicationIds: Set(settledMedicationIds.map(\.uuidString)),
            slot: scheduledTime,
            delivered: await center.deliveredReminders()
        )

        guard !toRemove.isEmpty else { return }
        center.removeDelivered(identifiers: toRemove)
        AppLog.notifications.debug("Removed delivered reminders for a fully logged slot: \(toRemove.count)")
    }

    // MARK: - Daily Reminders

    func scheduleDailyReminder(_ reminder: DailyReminder, minutesOfDay: [Int]) async {
        // All slots, so a removed time stops firing too.
        center.removePending(identifiers: reminder.allRequestIdentifiers)

        let times = Array(minutesOfDay.prefix(reminder.maxTimes))
        let requests = times.enumerated().map { index, minuteOfDay in
            ReminderRequestFactory.dailyReminder(reminder, minuteOfDay: minuteOfDay, index: index)
        }

        await add(requests, failureMessage: "Daily reminder failed")
    }

    func cancelDailyReminder(_ reminder: DailyReminder) {
        center.removePending(identifiers: reminder.allRequestIdentifiers)
    }

    private func restoreDailyRemindersIfEnabled() async {
        for reminder in DailyReminder.allCases where settings.isEnabled(reminder) {
            await scheduleDailyReminder(reminder, minutesOfDay: settings.minutesOfDay(for: reminder))
        }
    }

    // MARK: - Adding

    /// Adds each request, logging (never silently dropping) any failure.
    private func add(_ requests: [UNNotificationRequest], failureMessage: String) async {
        for request in requests {
            do {
                try await center.add(request)
            } catch {
                AppLog.notifications.error("\(failureMessage, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

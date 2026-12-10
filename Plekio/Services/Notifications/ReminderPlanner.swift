//
//  ReminderPlanner.swift
//  Plekio
//
//  Created by Edward Gasparian on 14.09.2026.
//

import Foundation
import OSLog
import UserNotifications

/// Pure decisions about the notification queue; never touches the notification centre.
enum ReminderPlanner {

    // MARK: - Limits

    /// Requests the dose schedule may occupy: iOS caps pending at 64, and daily reminders
    /// (up to four), the refill reminder and snoozes need headroom. `nonisolated`: used as a default argument.
    nonisolated static let maxScheduled = 55

    /// iOS keeps at most this many pending requests per app.
    nonisolated static let pendingLimit = 64

    /// Hard stop for the day walk, so a rare frequency or corrupt end date cannot spin.
    nonisolated static let maxHorizonDays = 365

    // MARK: - MedicationPlan

    /// One medication flattened once per rebuild, so the day walk never touches
    /// SwiftData relationships or rescans `logs`.
    private struct MedicationPlan {
        let courseName: String
        let medication: MedicationItem
        let startDay: LocalDay
        let endDay: LocalDay
        let frequencyDays: Int
        let minutesOfDay: [Int]
        /// Slots already taken or skipped, keyed like trigger dates.
        let settledSlots: Set<LocalSlot>
    }

    // MARK: - Schedule Building

    /// Slots to schedule: meds sharing a time are grouped, taken/skipped slots are left out,
    /// and the horizon runs as far as `slotBudget` allows (nothing re-plans while the app is closed).
    static func buildScheduleMap(
        activeCourses: [TreatmentCourse],
        now: Date,
        calendar: Calendar,
        slotBudget: Int = maxScheduled,
        horizonLimitInDays: Int = maxHorizonDays
    ) -> [Date: [(courseName: String, medication: MedicationItem)]] {
        buildSchedule(
            activeCourses: activeCourses, now: now, calendar: calendar,
            slotBudget: slotBudget, horizonLimitInDays: horizonLimitInDays
        ).map
    }

    struct Schedule {
        let map: [Date: [(courseName: String, medication: MedicationItem)]]
        /// Stopped by the budget while courses go on: past its last day nothing reminds
        /// until the app rebuilds the queue.
        let isCutShort: Bool
    }

    static func buildSchedule(
        activeCourses: [TreatmentCourse],
        now: Date,
        calendar: Calendar,
        slotBudget: Int = maxScheduled,
        horizonLimitInDays: Int = maxHorizonDays
    ) -> Schedule {

        let today = LocalDay(now, in: calendar)
        let todayStart = calendar.startOfDay(for: now)

        let plans: [MedicationPlan] = activeCourses.flatMap { course in
            course.medications.compactMap { med -> MedicationPlan? in
                // Guard against zero frequency from migrated or imported data.
                guard med.frequencyDays > 0 else { return nil }

                return MedicationPlan(
                    courseName: course.name,
                    medication: med,
                    // From today on, the course's and medication's own fields are in force:
                    // revisions only describe days before an edit.
                    startDay: med.startDay.map { max(course.startDay, $0) } ?? course.startDay,
                    endDay: course.endDay,
                    frequencyDays: med.frequencyDays,
                    minutesOfDay: med.minutesOfDay,
                    // Skipped counts as settled, or the rebuild would bring it back.
                    settledSlots: DoseSchedule.settledSlots(of: med, from: todayStart, calendar: calendar)
                )
            }
        }

        guard !plans.isEmpty else { return Schedule(map: [:], isCutShort: false) }

        var scheduleMap: [Date: [(courseName: String, medication: MedicationItem)]] = [:]

        // Walk day by day: the budget is spent in whole days.
        for dayOffset in 0..<horizonLimitInDays {
            let day = today.adding(days: dayOffset)

            // Every course is over; nothing further out can match.
            if plans.allSatisfy({ $0.endDay < day }) { break }

            var slotsForDay: [Date: [(courseName: String, medication: MedicationItem)]] = [:]

            for plan in plans {
                // Same DoseSchedule rule as the on-screen day list.
                guard DoseSchedule.isDoseDay(
                    day, start: plan.startDay, end: plan.endDay, frequencyDays: plan.frequencyDays
                ) else { continue }

                for minuteOfDay in plan.minutesOfDay {
                    guard let triggerDate = LocalSlot(day: day, minuteOfDay: minuteOfDay).date(in: calendar),
                          triggerDate > now else { continue }

                    guard !plan.settledSlots.contains(LocalSlot(triggerDate, in: calendar)) else { continue }

                    slotsForDay[triggerDate, default: []].append(
                        (courseName: plan.courseName, medication: plan.medication)
                    )
                }
            }

            guard !slotsForDay.isEmpty else { continue }

            // Whole days only, except a first day that alone exceeds the budget.
            if !scheduleMap.isEmpty, scheduleMap.count + slotsForDay.count > slotBudget {
                return Schedule(map: scheduleMap, isCutShort: true)
            }

            scheduleMap.merge(slotsForDay) { current, _ in current }

            if scheduleMap.count >= slotBudget {
                return Schedule(map: scheduleMap, isCutShort: !plans.allSatisfy { $0.endDay <= day })
            }
        }

        return Schedule(map: scheduleMap, isCutShort: false)
    }

    // MARK: - Cancellation

    /// A group reminder rebuilt without one of its medications.
    struct RegroupedReminder {
        let identifier: String
        let medicationIds: [String]
        let medicationNames: [String]
        let triggerDate: Date
        let trigger: UNNotificationTrigger
    }

    /// Queue changes that stop reminders for one medication.
    struct CancellationPlan {
        let deliveredToRemove: [String]
        let pendingToRemove: [String]
        /// Re-added after the removals above, under the same identifiers.
        let regrouped: [RegroupedReminder]

        var isEmpty: Bool {
            deliveredToRemove.isEmpty && pendingToRemove.isEmpty && regrouped.isEmpty
        }
    }

    /// Delivered reminders are removed only if they name this medication alone;
    /// pending group reminders are rebuilt without it so the others still fire.
    static func cancellationPlan(
        forMedication medicationId: UUID,
        pending: [ReminderSnapshot],
        delivered: [ReminderSnapshot]
    ) -> CancellationPlan {
        let targetId = medicationId.uuidString

        let deliveredToRemove = delivered
            .filter { $0.medicationIds == [targetId] }
            .map(\.identifier)

        var pendingToRemove: [String] = []
        var regrouped: [RegroupedReminder] = []

        for reminder in pending {
            guard reminder.medicationIds.contains(targetId) else { continue }
            pendingToRemove.append(reminder.identifier)

            // Older requests lack names, so they can only be removed, not rebuilt.
            guard reminder.medicationNames.count == reminder.medicationIds.count else { continue }

            let kept = zip(reminder.medicationIds, reminder.medicationNames)
                .filter { $0.0 != targetId }

            guard !kept.isEmpty,
                  let trigger = reminder.trigger,
                  let slotTime = reminder.slotTime
            else { continue }

            regrouped.append(
                RegroupedReminder(
                    identifier: reminder.identifier,
                    medicationIds: kept.map(\.0),
                    medicationNames: kept.map(\.1),
                    triggerDate: Date(timeIntervalSince1970: slotTime),
                    // Reused as is; a snooze interval trigger restarts its countdown.
                    trigger: trigger
                )
            )
        }

        return CancellationPlan(
            deliveredToRemove: deliveredToRemove,
            pendingToRemove: pendingToRemove,
            regrouped: regrouped
        )
    }

    // MARK: - Snoozes

    /// Keep a snooze only while its original slot still has an open dose.
    /// Include finished courses: the last dose can be snoozed past midnight.
    static func snoozesToKeep(
        pending: [ReminderSnapshot],
        courses: [TreatmentCourse],
        calendar: Calendar
    ) -> Set<String> {
        var pillsByDay: [Date: [PillDose]] = [:]

        return Set(pending.compactMap { reminder in
            guard ReminderRequestFactory.isSnooze(reminder.identifier),
                  let slotTime = reminder.slotTime else { return nil }
            let slot = Date(timeIntervalSince1970: slotTime)
            let day = calendar.startOfDay(for: slot)
            let pills = pillsByDay[day] ?? DoseDay.pills(of: courses, on: day, calendar: calendar)
            pillsByDay[day] = pills

            let stillOpen = pills.contains { pill in
                reminder.medicationIds.contains(pill.medicationId.uuidString)
                    && abs(pill.time.timeIntervalSince(slot)) < 1
                    && !pill.status.isSettled
            }
            return stillOpen ? reminder.identifier : nil
        })
    }

    /// The dose reminder to drop so a snooze fits under `pendingLimit`: the furthest one,
    /// which the next rebuild brings back. Nil when there is room, when the snooze replaces
    /// a request of the same id, or when no dose reminder is left to give way.
    static func evictionForSnooze(
        identifier: String,
        pending: [ReminderSnapshot],
        limit: Int = pendingLimit
    ) -> String? {
        let others = pending.filter { $0.identifier != identifier }
        guard others.count >= limit else { return nil }

        return others
            .filter { !isSnooze($0) && !$0.medicationIds.isEmpty && $0.slotTime != nil }
            .max { ($0.slotTime ?? 0) < ($1.slotTime ?? 0) }?.identifier
    }

    private static func isSnooze(_ reminder: ReminderSnapshot) -> Bool {
        ReminderRequestFactory.isSnooze(reminder.identifier)
    }

    // MARK: - Delivered Cleanup

    /// Delivered reminders for `slot` whose medications are all settled; partly open groups stay.
    static func deliveredToClear(
        settledMedicationIds: Set<String>,
        slot: Date,
        delivered: [ReminderSnapshot]
    ) -> [String] {
        guard !settledMedicationIds.isEmpty else { return [] }

        return delivered.compactMap { reminder in
            guard !reminder.medicationIds.isEmpty,
                  reminder.covers(slot: slot),
                  Set(reminder.medicationIds).isSubset(of: settledMedicationIds)
            else { return nil }
            return reminder.identifier
        }
    }
}

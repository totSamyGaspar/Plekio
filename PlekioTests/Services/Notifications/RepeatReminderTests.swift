//
//  RepeatReminderTests.swift
//  PlekioTests
//
//  Created by Edward Gasparian on 10.12.2026.
//

import Testing
import Foundation
import UserNotifications
@testable import Plekio

@MainActor
@Suite("Repeat reminders", .serialized)
struct RepeatReminderTests {

    // MARK: - Helpers

    private let calendar = Calendar.current

    /// June 2030, `day` at `hour`:`minute`.
    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2030, month: 6, day: day, hour: hour, minute: minute))!
    }

    /// Service over the fake centre with isolated settings, repeats on unless `repeatsOn` is false.
    private func makeService(
        _ center: FakeNotificationCenterClient,
        now: Date,
        repeatsOn: Bool = true
    ) -> (NotificationService, UserDefaults, String) {
        let suite = "PlekioTests.RepeatReminder.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        if !repeatsOn { defaults.set(false, forKey: SettingsKey.repeatReminderEnabled) }
        let service = NotificationService(
            center: center,
            settings: SettingsStore(defaults: defaults),
            time: FixedTime(now)
        )
        return (service, defaults, suite)
    }

    /// One medication every day of 10–`lastDay` June, at each of `minutes`.
    private func database(minutes: [Int] = [9 * 60], lastDay: Int = 12) -> MockDatabaseService {
        let db = MockDatabaseService()
        let course = TreatmentCourse(name: "Course", startDate: date(10, 0), endDate: date(lastDay, 0))
        course.medications.append(
            MedicationItem(id: UUID(), name: "Ibuprofen", form: .pill,
                           dosage: 1, minutesOfDay: minutes, frequencyDays: 1)
        )
        db.coursesToReturn = [course]
        return db
    }

    private func repeats(in center: FakeNotificationCenterClient) -> [UNNotificationRequest] {
        center.pending.filter { ReminderRequestFactory.isRepeat($0.identifier) }
    }

    /// Repeats of the 10 June 09:00 dose; 11 June 09:00 is within the window from 09:00 on.
    private func repeatsOfFirstDose(in center: FakeNotificationCenterClient) -> [UNNotificationRequest] {
        repeats(in: center).filter { slot(of: $0) == date(10, 9) }
    }

    private func slot(of request: UNNotificationRequest) -> Date? {
        ReminderPayload.slotTime(in: request.content.userInfo).map(Date.init(timeIntervalSince1970:))
    }

    // MARK: - Planning

    @Test("A dose within the next day gets one repeat 10 minutes after its time, carrying its slot")
    func repeatFollowsTheDose() async throws {
        let center = FakeNotificationCenterClient()
        let (service, defaults, suite) = makeService(center, now: date(10, 8))
        defer { defaults.removePersistentDomain(forName: suite) }
        let db = database()
        let med = try #require(db.coursesToReturn.first?.medications.first)

        await service.rescheduleAll(using: db)

        // 11 June 09:00 is 25 hours away: outside the window.
        let request = try #require(repeats(in: center).first)
        #expect(repeats(in: center).count == 1)
        #expect(slot(of: request) == date(10, 9))
        let trigger = try #require(request.trigger as? UNCalendarNotificationTrigger)
        #expect(trigger.dateComponents.day == 10 && trigger.dateComponents.hour == 9 && trigger.dateComponents.minute == 10)

        // Take from the repeat logs the 09:00 dose.
        let intent = NotificationIntent.parse(userInfo: request.content.userInfo, actionIdentifier: NotificationAction.take)
        #expect(intent == .take(medicationIds: [med.id], slot: date(10, 9)))
    }

    @Test("A rebuild after the reminder fired keeps the repeat, until the repeat's own time")
    func rebuildAfterTheReminderKeepsTheRepeat() async throws {
        for (minute, expectsRepeat) in [(5, true), (11, false)] {
            let center = FakeNotificationCenterClient()
            let (service, defaults, suite) = makeService(center, now: date(10, 9, minute))
            defer { defaults.removePersistentDomain(forName: suite) }

            await service.rescheduleAll(using: database())

            #expect(repeatsOfFirstDose(in: center).isEmpty != expectsRepeat)
        }
    }

    @Test("A taken or skipped dose has no repeat")
    func settledDoseHasNoRepeat() async throws {
        for status in [DoseStatus.taken(at: date(10, 9), dispensed: 1), .skipped(at: date(10, 9))] {
            let center = FakeNotificationCenterClient()
            let (service, defaults, suite) = makeService(center, now: date(10, 9, 2))
            defer { defaults.removePersistentDomain(forName: suite) }
            let db = database()
            let med = try #require(db.coursesToReturn.first?.medications.first)
            let log = DoseLog(scheduledTime: date(10, 9), status: status)
            log.medication = med
            med.logs.append(log)

            await service.rescheduleAll(using: db)

            #expect(repeatsOfFirstDose(in: center).isEmpty)
        }
    }

    @Test("With repeats switched off in Settings, none are scheduled")
    func switchedOffMeansNoRepeats() async {
        let center = FakeNotificationCenterClient()
        let (service, defaults, suite) = makeService(center, now: date(10, 8), repeatsOn: false)
        defer { defaults.removePersistentDomain(forName: suite) }

        await service.rescheduleAll(using: database())

        #expect(repeats(in: center).isEmpty)
        #expect(!center.pending.isEmpty)
    }

    // MARK: - Snooze

    @Test("Snoozing replaces the repeat, and a later rebuild doesn't bring it back")
    func snoozeReplacesTheRepeat() async throws {
        let center = FakeNotificationCenterClient()
        let (service, defaults, suite) = makeService(center, now: date(10, 9, 2))
        defer { defaults.removePersistentDomain(forName: suite) }
        let db = database()
        let med = try #require(db.coursesToReturn.first?.medications.first)

        await service.rescheduleAll(using: db)
        #expect(repeatsOfFirstDose(in: center).count == 1)

        await service.scheduleSnooze(for: [med.id.uuidString], names: [med.name], slot: date(10, 9))
        #expect(repeatsOfFirstDose(in: center).isEmpty)

        await service.rescheduleAll(using: db)
        #expect(repeatsOfFirstDose(in: center).isEmpty)
        // Another dose's repeat is not the snooze's business.
        #expect(repeats(in: center).count == 1)
        #expect(center.pending.contains { ReminderRequestFactory.isSnooze($0.identifier) })
    }

    // MARK: - Budget

    @Test("Repeats come out of the dose budget, so the queue stays within its share")
    func repeatsShareTheDoseBudget() async {
        let center = FakeNotificationCenterClient()
        let (service, defaults, suite) = makeService(center, now: date(10, 7))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Four doses a day for a month: far more slots than the queue holds.
        await service.rescheduleAll(using: database(minutes: [8 * 60, 12 * 60, 16 * 60, 20 * 60], lastDay: 30))

        let doseRequests = center.pending.filter { slot(of: $0) != nil }
        #expect(repeats(in: center).count == 4)
        #expect(doseRequests.count <= ReminderPlanner.maxScheduled)
    }

    @Test("Past the limit, the soonest slots keep their repeats")
    func limitKeepsTheSoonestRepeats() {
        let course = TreatmentCourse(name: "Course", startDate: date(10, 0), endDate: date(12, 0))
        course.medications.append(
            MedicationItem(id: UUID(), name: "Ibuprofen", form: .pill, dosage: 1,
                           minutesOfDay: [8 * 60, 12 * 60, 16 * 60, 20 * 60], frequencyDays: 1)
        )

        let repeats = ReminderPlanner.buildRepeats(
            activeCourses: [course], now: date(10, 7), calendar: calendar, limit: 2
        )

        #expect(Set(repeats.keys) == [date(10, 8), date(10, 12)])
    }
}

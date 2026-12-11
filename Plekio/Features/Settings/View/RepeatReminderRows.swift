//
//  RepeatReminderRows.swift
//  Plekio
//
//  Created by Edward Gasparian on 10.12.2026.
//

import SwiftUI

/// On/off for the one repeat of a dose reminder that wasn't answered.
struct RepeatReminderRows: View {

    // MARK: - Properties

    @Environment(AppDependencies.self) private var dependencies

    // Same key and default as SettingsStore, which the reminder rebuild reads.
    @AppStorage(SettingsKey.repeatReminderEnabled) private var isEnabled = true

    // MARK: - Body

    var body: some View {
        Toggle(isOn: $isEnabled) {
            VStack(alignment: .leading, spacing: 2) {
                Label("Remind again", systemImage: "bell.badge")
                    .foregroundStyle(Color.textPrimary)
                Text("If a dose isn't logged, one more reminder comes 10 minutes later.")
                    .font(.footnote)
                    .foregroundStyle(Color.textSecondary)
            }
        }
        .tint(.accentPrimary)
        // Repeats are planned with the rest of the queue. No permission request:
        // without permission there are no dose reminders to repeat.
        .onChange(of: isEnabled) { _, _ in dependencies.reminderSync.sync() }
    }
}

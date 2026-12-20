import ActivityKit
// The iOS 26 SDK predates complete Sendable annotations on AlarmManager.
// All app-initiated access remains confined to this MainActor service.
@preconcurrency import AlarmKit
import AppIntents
import SwiftUI

@MainActor
final class NativeAlarmService {
    var manager: AlarmManager { .shared }
    private var authorizationRequest: Task<AlarmManager.AuthorizationState, Error>?
    var isRequestingAuthorization: Bool { authorizationRequest != nil }

    func requestAccess() async throws -> AlarmManager.AuthorizationState {
        if let authorizationRequest { return try await authorizationRequest.value }
        let state = manager.authorizationState
        guard state == .notDetermined else { return state }

        let request = Task { try await manager.requestAuthorization() }
        authorizationRequest = request
        defer { authorizationRequest = nil }
        return try await request.value
    }

    func authorize() async throws {
        guard try await requestAccess() == .authorized else { throw NativeAlarmError.permissionDenied }
    }
    func schedule(_ alarm: AlarmRecord, tint: Color) async throws {
        try await authorize()
        let stop = AlarmButton(text: alarm.hasTests ? "Wake-up tests" : "Stop", textColor: .white,
                               systemImageName: alarm.hasTests ? "arrow.up.right" : "stop.fill")
        let open = AlarmButton(text: "Open LunkAlarm",
                               textColor: .white, systemImageName: "arrow.up.right")
        let presentation = AlarmPresentation(alert: AlarmPresentation.Alert(
            title: "\(alarm.isTimer ? alarm.soundName : alarm.accessibleName)", stopButton: stop, secondaryButton: alarm.hasTests ? nil : open,
            secondaryButtonBehavior: alarm.hasTests ? nil : .custom))
        let attributes = AlarmAttributes(presentation: presentation,
                                         metadata: LunkAlarmMetadata(soundName: alarm.soundName, hasTests: alarm.hasTests),
                                         tintColor: tint)
        let stopIntent: (any LiveActivityIntent)? = alarm.hasTests ? OpenWakeTestsIntent(id: alarm.id) : nil
        // Saved routines repeat in local wall-clock time. Timers and one-shot
        // recovery/question guards use fixed deadlines; no snooze controls.
        let weekdays: [Locale.Weekday] = [.sunday, .monday, .tuesday, .wednesday, .thursday, .friday, .saturday]
        let schedule: Alarm.Schedule = !alarm.isTimer && !alarm.days.isEmpty
            ? .relative(.init(time: .init(hour: alarm.clockHour ?? Calendar.current.component(.hour, from: alarm.target), minute: alarm.clockMinute ?? Calendar.current.component(.minute, from: alarm.target)), repeats: .weekly(alarm.days.map { weekdays[$0 - 1] })))
            : .fixed(alarm.target)
        let configuration = AlarmManager.AlarmConfiguration(
            schedule: schedule, attributes: attributes,
            stopIntent: stopIntent, secondaryIntent: alarm.hasTests ? nil : OpenLunkAlarmIntent(id: alarm.id),
            sound: .named(alarm.soundFilename))
        let accepted = try await manager.schedule(id: alarm.id, configuration: configuration)
        if !alarm.isTimer && alarm.days.isEmpty && !snapshot(accepted).matches(alarm.target) {
            try cancel(id: accepted.id)
            throw NativeAlarmError.wrongDeadline
        }
    }
    func snapshot(_ alarm: Alarm) -> AlarmReconciliation.SystemSchedule {
        let date: Date?
        if case .fixed(let fixed)? = alarm.schedule { date = fixed }
        else { date = nil }
        return .init(fixedDate: date, alerting: alarm.state == .alerting)
    }
    func cancel(id: UUID) throws { try manager.cancel(id: id) }
    func stop(id: UUID) throws { try manager.stop(id: id) }
}

enum NativeAlarmError: LocalizedError {
    case permissionDenied, soundUnavailable, readOnly, wrongDeadline
    var errorDescription: String? {
        switch self {
        case .wrongDeadline: "iOS did not confirm the requested alarm time. Check the alarm and try again."
        case .permissionDenied: "Allow Alarms for LunkAlarm in iPhone Settings before adding an alarm."
        case .soundUnavailable: "That sound is unavailable. Choose another ringtone or import the file again."
        case .readOnly: "Saved data could not be loaded safely. Adding or changing alarms is disabled to protect it."
        }
    }
}

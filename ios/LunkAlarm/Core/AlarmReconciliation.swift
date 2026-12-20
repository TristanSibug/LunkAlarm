import Foundation

public enum AlarmReconciliation {
    // AlarmManager returns only this app's alerts. Include every recovery and
    // in-flight question ID when checking ownership, even during migration.
    public static func obsoleteIDs(_ records: [AlarmRecord], systemIDs: Set<UUID>) -> Set<UUID> {
        systemIDs.subtracting(records.filter(\.isEnabled).flatMap(\.nativeAlarmIDs))
    }

    // Weekly alarms follow local time and active questions have their own
    // deadlines. Only compare the original, fixed one-shot schedule here.
    private static func isEarly(_ record: AlarmRecord, now: Date) -> Bool {
        !record.isTimer && record.days.isEmpty && record.status != .needsChallenge &&
            record.target.timeIntervalSince(now) > 1
    }

    struct SystemSchedule {
        let fixedDate: Date?
        let alerting: Bool

        func matches(_ expected: Date) -> Bool {
            guard let fixedDate else { return false }
            return abs(fixedDate.timeIntervalSince(expected)) < 1
        }
    }

    static func needsRepair(_ record: AlarmRecord, schedules: [UUID: SystemSchedule], now: Date) -> Bool {
        guard record.isEnabled, !record.requiresSystemMigration, isEarly(record, now: now) else { return false }
        func conflicts(_ id: UUID, _ expected: Date) -> Bool {
            // Missing alerts may have been deliberately stopped.
            guard let schedule = schedules[id] else { return false }
            return schedule.alerting || !schedule.matches(expected)
        }
        if conflicts(record.primaryAlarmID, record.target) { return true }
        return zip(record.challengeAlarmIDs ?? [], AlarmRecovery.dates(after: record.target))
            .contains { conflicts($0, $1) }
    }

    public static func reconcile(_ records: [AlarmRecord], systemIDs: Set<UUID>, stoppedIDs: Set<UUID>, now: Date, alertingIDs: Set<UUID> = []) -> [AlarmRecord] {
        records.compactMap { original in
            var record = original
            if !record.isEnabled { return record }
            // Migration owns these records until AlarmKit has accepted them.
            if record.requiresSystemMigration { return record }
            let primaryExists = systemIDs.contains(record.primaryAlarmID)
            let alerting = !alertingIDs.isDisjoint(with: record.nativeAlarmIDs)
            if !record.isTimer && !record.hasTests && record.target <= now && !alerting {
                if record.days.isEmpty { record.enabled = false }
                else if !primaryExists { record.status = .notScheduled }
                else { record.target = (try? AlarmRoutine.next(hour: record.clockHour ?? Calendar.current.component(.hour, from: record.target), minute: record.clockMinute ?? Calendar.current.component(.minute, from: record.target), days: record.days, now: now)) ?? record.target }
                return record
            }
            if record.hasTests && !isEarly(record, now: now) && (alerting || stoppedIDs.contains(record.id) ||
                (record.status == .scheduled && record.target <= now && !primaryExists)) {
                record.status = .needsChallenge
            } else if record.status == .notScheduled && primaryExists {
                record.status = .scheduled
            }
            let existsInSystem = !systemIDs.isDisjoint(with: record.nativeAlarmIDs)
            if record.status == .scheduled && !existsInSystem {
                record.status = .notScheduled
            }
            if record.isTimer && !record.hasTests && record.target <= now && !existsInSystem { return nil }
            return record
        }
    }

    public static func nextPending(_ records: [AlarmRecord], savedOwner: UUID?, alertingIDs: Set<UUID>, now: Date = Date()) -> AlarmRecord? {
        let enabled = records.filter { $0.isEnabled && !$0.requiresSystemMigration }
        if let savedOwner, let saved = enabled.first(where: { $0.id == savedOwner && $0.hasTests }) {
            return saved
        }
        return enabled.filter {
            $0.status == .needsChallenge ||
                (!isEarly($0, now: now) && !alertingIDs.isDisjoint(with: $0.nativeAlarmIDs))
        }.min { $0.target < $1.target }
    }
}

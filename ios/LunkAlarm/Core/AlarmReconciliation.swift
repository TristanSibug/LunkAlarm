import Foundation

public enum AlarmReconciliation {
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
            if record.hasTests && (alerting || stoppedIDs.contains(record.id) ||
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

    public static func nextPending(_ records: [AlarmRecord], savedOwner: UUID?, alertingIDs: Set<UUID>) -> AlarmRecord? {
        let enabled = records.filter { $0.isEnabled && !$0.requiresSystemMigration }
        if let savedOwner, let saved = enabled.first(where: { $0.id == savedOwner && $0.hasTests }) {
            return saved
        }
        return enabled.filter { $0.status == .needsChallenge || !alertingIDs.isDisjoint(with: $0.nativeAlarmIDs) }
            .min { $0.target < $1.target }
    }
}

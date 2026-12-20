import AlarmKit
import Foundation
import Observation
import SwiftUI

@MainActor @Observable
final class AlarmStore {
    var state: SavedState
    var message: String?
    var errorMessage: String?
    private(set) var readOnly = false
    private(set) var saving = false
    private(set) var authorization = AlarmManager.shared.authorizationState
    private(set) var ringing: AlarmRecord?
    private(set) var challenge: TimedWakeChallenge?
    private(set) var challengeSoundEnabled = false
    private(set) var finishing = false
    let sound = SoundService()
    private let repository: StateRepository
    private let service = NativeAlarmService()
    private var systemIDs = Set<UUID>()
    private var alertingIDs = Set<UUID>()
    private var isActive = false
    private var refreshAfterSave = false
    private var attemptedRepairs = Set<UUID>()
    private var isUITesting = false
    private let hasSavedStateAtLaunch: Bool
    private var muteOnReturn = false
    private var challengeTimer: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var watchdogTasks: [Task<Void, Never>] = []
    private var watchdogRevision = 0

    init() {
        var dataFolder = "LunkAlarm"
        #if DEBUG
        let uiTesting = ProcessInfo.processInfo.arguments.contains("--ui-testing")
        if uiTesting { dataFolder = "LunkAlarm-UI-Tests" }
        #endif
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(dataFolder)
        let saved = StateRepository(url: folder.appendingPathComponent("state.json"))
        repository = saved
        hasSavedStateAtLaunch = [saved.url, saved.backupURL].contains { FileManager.default.fileExists(atPath: $0.path) }
        do { state = try repository.load() }
        catch {
            state = SavedState(); readOnly = true
            errorMessage = "\(error.localizedDescription) Existing iOS alarms are not changed."
        }
        #if DEBUG
        isUITesting = uiTesting
        if uiTesting { state = SavedState(); readOnly = false; errorMessage = nil }
        if uiTesting && ProcessInfo.processInfo.arguments.contains("--ui-math-alarm") {
            state.alarms = [AlarmRecord(target: Date().addingTimeInterval(-1), isTimer: true,
                ringtoneID: "classic-beep", soundFilename: "classic-beep.wav", soundName: "Classic Beep",
                typing: false, mathCount: 3, status: .needsChallenge)]
        }
        if uiTesting && ProcessInfo.processInfo.arguments.contains("--ui-queued-alarms") {
            let now = Date()
            var first = AlarmRecord(target: now.addingTimeInterval(-2), isTimer: true,
                ringtoneID: "classic-beep", soundFilename: "classic-beep.wav", soundName: "First alarm sound",
                typing: false, mathCount: 1, status: .needsChallenge)
            first.mathTimeLimit = 15
            var second = first
            second.id = UUID(); second.target = now.addingTimeInterval(-1); second.soundName = "Second alarm sound"
            state.alarms = [first, second]
        }
        if uiTesting && ProcessInfo.processInfo.arguments.contains("--ui-typing-alarm") {
            var alarm = AlarmRecord(target: Date().addingTimeInterval(-1), isTimer: true,
                ringtoneID: "classic-beep", soundFilename: "classic-beep.wav", soundName: "Classic Beep",
                typing: true, mathCount: 0, status: .needsChallenge)
            alarm.typingCodeLength = 4
            state.alarms = [alarm]
        }
        if uiTesting && ProcessInfo.processInfo.arguments.contains("--ui-stroop-alarm") {
            var alarm = AlarmRecord(target: Date().addingTimeInterval(-1), isTimer: true,
                ringtoneID: "classic-beep", soundFilename: "classic-beep.wav", soundName: "Classic Beep",
                typing: false, mathCount: 0, status: .needsChallenge)
            var games = WakeGameOptions(); games.stroop = true; games.stroopRounds = 3; games.stroopSeconds = 6
            alarm.wakeGames = games; state.alarms = [alarm]
        }
        let smartDuplicateFixture = ProcessInfo.processInfo.arguments.contains("--ui-smart-duplicate")
        if uiTesting && (ProcessInfo.processInfo.arguments.contains("--ui-saved-seven-am") || smartDuplicateFixture) {
            var alarm = AlarmRecord(target: (try? AlarmRoutine.next(hour: 7, minute: 0, days: Array(1...7))) ?? Date().addingTimeInterval(3600), isTimer: false,
                ringtoneID: "classic-beep", soundFilename: "classic-beep.wav", soundName: "Classic Beep", typing: false, mathCount: 0)
            alarm.name = "Morning"; alarm.repeatDays = Array(1...7); alarm.clockHour = 7; alarm.clockMinute = 0
            if smartDuplicateFixture { alarm.typing = true; alarm.enabled = false }
            state.alarms = [alarm]
        }
        if uiTesting && ProcessInfo.processInfo.arguments.contains("--ui-mixed-alarms") {
            var routine = AlarmRecord(target: Date().addingTimeInterval(3600), isTimer: false,
                ringtoneID: "classic-beep", soundFilename: "classic-beep.wav", soundName: "Classic Beep", typing: false, mathCount: 0)
            routine.name = "Morning"; routine.repeatDays = Array(1...7)
            var timer = routine; timer.id = UUID(); timer.isTimer = true; timer.name = nil; timer.repeatDays = []; timer.durationSeconds = 1800
            timer.target = Date().addingTimeInterval(1800)
            state.alarms = [routine, timer]
        }
        if uiTesting && ProcessInfo.processInfo.arguments.contains("--ui-alarm-order") {
            let now = Date()
            var nine = AlarmRecord(target: now.addingTimeInterval(60), isTimer: false,
                ringtoneID: "classic-beep", soundFilename: "classic-beep.wav", soundName: "Classic Beep",
                typing: false, mathCount: 0)
            nine.name = "Nine"; nine.clockHour = 9; nine.clockMinute = 0; nine.enabled = false
            var four = nine
            four.id = UUID(); four.name = "Four"; four.clockHour = 4
            four.target = now.addingTimeInterval(86_400)
            state.alarms = [nine, four]
        }
        #endif
    }
    var theme: AlarmTheme { AlarmTheme.find(state.settings.themeID) }
    var selectedSound: (name: String, filename: String)? {
        if let tone = RingtoneCatalog.tones.first(where: { $0.id == state.settings.ringtoneID }) {
            return (tone.name, tone.filename)
        }
        if let imported = state.importedSounds.first(where: { $0.id == state.settings.ringtoneID }) {
            return (imported.name, imported.filename)
        }
        return nil
    }
    var alarmAccessDenied: Bool { authorization == .denied }

    func requestInitialAlarmAccess() async {
        let key = "didOfferInitialAlarmAccess"
        guard isActive, !isUITesting, !hasSavedStateAtLaunch, !UserDefaults.standard.bool(forKey: key),
              authorization == .notDetermined else { return }
        UserDefaults.standard.set(true, forKey: key)
        // Denial leaves the clock usable. Saving an alarm still enforces AlarmKit access.
        if let result = try? await service.requestAccess() { authorization = result }
    }

    @discardableResult private func commit(_ next: SavedState) -> Bool {
        guard !readOnly else { errorMessage = NativeAlarmError.readOnly.localizedDescription; return false }
        do { try repository.save(next); state = next; return true }
        catch { errorMessage = "Could not save changes: \(error.localizedDescription)"; return false }
    }
    func saveSettings() {
        guard !readOnly else { return }
        do { try repository.save(state) }
        catch { errorMessage = "Could not save preferences: \(error.localizedDescription)" }
    }
    @discardableResult
    func addAlarm(soundCheck: Bool = false, replacing id: UUID? = nil) async -> Bool {
        guard !readOnly, !saving, id == nil || ringing?.id != id else { return false }
        saving = true
        defer { finishSaving() }
        do {
            guard let selectedSound, SoundService.url(filename: selectedSound.filename) != nil else { throw NativeAlarmError.soundUnavailable }
            let settings = state.settings
            let original = id.flatMap { id in state.alarms.first { $0.id == id } }
            if id != nil && (original == nil || original?.status == .needsChallenge) { return false }
            let target = soundCheck ? Date().addingTimeInterval(5) : settings.mode == .time
                ? try AlarmRoutine.next(hour: settings.hour, minute: settings.minute, days: settings.repeatDays ?? Array(1...7))
                : try AlarmScheduling.countdown(seconds: settings.durationSeconds)
            let filename = try SoundService.alarmFilename(original: selectedSound.filename, level: settings.soundLevel ?? 1, gradual: settings.gradualVolume == true)
            var record = AlarmRecord(id: id ?? UUID(), target: target, isTimer: soundCheck || settings.mode == .timer,
                ringtoneID: settings.ringtoneID, soundFilename: filename, soundName: selectedSound.name,
                typing: soundCheck ? false : settings.typing, mathCount: soundCheck ? 0 : settings.mathCount)
            record.durationSeconds = record.isTimer ? (soundCheck ? 5 : settings.durationSeconds) : nil
            record.enabled = original?.isEnabled ?? true
            record.name = soundCheck ? nil : (settings.alarmName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !record.isTimer {
                record.repeatDays = settings.repeatDays ?? Array(1...7)
                record.clockHour = settings.hour; record.clockMinute = settings.minute
            }
            record.playbackSoundFilename = selectedSound.filename
            record.soundLevel = settings.soundLevel ?? 1; record.gradualVolume = settings.gradualVolume == true
            record.typingCodeLength = settings.typingCodeLength; record.typingTimeLimit = settings.typingTimeLimit; record.mathTimeLimit = settings.mathTimeLimit
            record.wakeGames = soundCheck ? nil : settings.wakeGames
            record.nativeMathKeyboard = settings.nativeMathKeyboard; record.vibrateInApp = settings.vibrateInApp
            return await persistDefinition(record, replacing: original)
        } catch { errorMessage = error.localizedDescription; return false }
    }
    func loadEditor(_ alarm: AlarmRecord) {
        var settings = state.settings
        settings.mode = alarm.isTimer ? .timer : .time; settings.alarmName = alarm.name ?? ""
        if alarm.isTimer { settings.durationSeconds = alarm.durationSeconds ?? max(1, min(AlarmScheduling.maximumDuration, Int(ceil(alarm.target.timeIntervalSinceNow)))) }
        settings.repeatDays = alarm.days; settings.hour = alarm.clockHour ?? Calendar.current.component(.hour, from: alarm.target)
        settings.minute = alarm.clockMinute ?? Calendar.current.component(.minute, from: alarm.target)
        settings.ringtoneID = alarm.ringtoneID; settings.typing = alarm.typing; settings.mathCount = alarm.mathCount
        settings.soundLevel = alarm.soundLevel; settings.gradualVolume = alarm.gradualVolume
        settings.typingCodeLength = alarm.typingCodeLength
        settings.typingTimeLimit = alarm.typingTimeLimit.map { WakeTestOptions.nearest($0, choices: WakeTestOptions.typingChoices) }
        settings.mathTimeLimit = alarm.mathTimeLimit.map { WakeTestOptions.nearest($0, choices: WakeTestOptions.mathTimes) }
        settings.wakeGames = alarm.wakeGames; settings.nativeMathKeyboard = alarm.nativeMathKeyboard; settings.vibrateInApp = alarm.vibrateInApp
        state.settings = settings; message = nil; errorMessage = nil
    }
    func duplicate(_ alarm: AlarmRecord) async {
        guard !readOnly, !saving, let alarm = state.alarms.first(where: { $0.id == alarm.id }),
              alarm.status != .needsChallenge, ringing?.id != alarm.id else { return }
        saving = true
        defer { finishSaving() }
        do { _ = await persistDefinition(try alarm.duplicated(), replacing: nil) }
        catch { errorMessage = error.localizedDescription }
    }
    func smartDuplicate(_ id: UUID, count: Int, intervalMinutes: Int, copyTests: Bool) async -> Bool {
        guard !readOnly, !saving, ringing?.id != id,
              let alarm = state.alarms.first(where: { $0.id == id }), alarm.status != .needsChallenge else { return false }
        saving = true
        defer { finishSaving() }
        do {
            let copies = try alarm.smartDuplicates(count: count, intervalMinutes: intervalMinutes, copyTests: copyTests).map(prepared)
            var next = state
            next.alarms.append(contentsOf: copies)
            // Save ownership before scheduling so interruption cannot orphan an alert.
            guard commit(next) else { return false }
            do {
                for copy in copies { try await install(copy) }
                return true
            } catch {
                var rollback = state
                var retained = false
                for copy in copies {
                    do {
                        try stopNativeAlarms(copy, onlyAlerting: false)
                        rollback.alarms.removeAll { $0.id == copy.id }
                    } catch {
                        var unresolved = copy
                        unresolved.status = .notScheduled
                        put(unresolved, in: &rollback)
                        retained = true
                    }
                }
                guard commit(rollback) else { return false }
                if retained {
                    errorMessage = "Some copies could not be canceled. Check the alarm list before trying again."
                    return false
                }
                throw error
            }
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
    private func prepared(_ original: AlarmRecord) -> AlarmRecord {
        var record = original
        record.engine = nil
        record.nativePrimaryID = record.isEnabled ? UUID() : nil
        record.challengeAlarmIDs = recoveryDates(record).map { _ in UUID() }
        return record
    }
    private func recoveryDates(_ alarm: AlarmRecord) -> [Date] {
        guard alarm.isEnabled, alarm.hasTests else { return [] }
        return alarm.days.isEmpty ? AlarmRecovery.dates(after: alarm.target) : [60.0, 120, 180].map { alarm.target.addingTimeInterval($0) }
    }
    private func install(_ record: AlarmRecord) async throws {
        guard record.isEnabled else { return }
        if isUITesting { return }
        var primary = record
        primary.id = record.primaryAlarmID
        try await service.schedule(primary, tint: theme.accent)
        for (id, date) in zip(record.challengeAlarmIDs ?? [], recoveryDates(record)) {
            try await service.schedule(recoveryRecord(record, id: id, date: date), tint: theme.accent)
        }
    }
    private func put(_ record: AlarmRecord, in next: inout SavedState) {
        if let index = next.alarms.firstIndex(where: { $0.id == record.id }) { next.alarms[index] = record }
        else { next.alarms.append(record) }
    }
    private func persistDefinition(_ definition: AlarmRecord, replacing original: AlarmRecord?) async -> Bool {
        let record = prepared(definition)
        do {
            if let original { try stopNativeAlarms(original, onlyAlerting: false) }
            var next = state; put(record, in: &next)
            guard commit(next) else {
                if let original { try? await install(original) }
                return false
            }
            do {
                try await install(record)
                message = record.isEnabled ? "Alarm set for " + record.target.formatted(date: .abbreviated, time: .shortened) + "." : "Alarm saved."
                return true
            } catch {
                let scheduleError = error
                // Keep ownership visible if system cancellation itself fails.
                do { try stopNativeAlarms(record, onlyAlerting: false) }
                catch {
                    var retained = state; var failed = record; failed.status = .notScheduled
                    put(failed, in: &retained); _ = commit(retained)
                    errorMessage = "Could not finish scheduling or cancel all alerts. Turn the alarm off or delete it to retry."
                    return false
                }
                var rollback = state; rollback.alarms.removeAll { $0.id == record.id }
                if var original {
                    do { try await install(original) }
                    catch { original.status = .notScheduled }
                    put(original, in: &rollback)
                }
                _ = commit(rollback)
                throw scheduleError
            }
        } catch { errorMessage = error.localizedDescription; return false }
    }
    @discardableResult func remove(_ alarm: AlarmRecord) -> Bool {
        guard !readOnly, !saving, ringing?.id != alarm.id,
              let alarm = state.alarms.first(where: { $0.id == alarm.id }), alarm.status != .needsChallenge else { return false }
        do {
            try stopNativeAlarms(alarm, onlyAlerting: false)
            var next = state; next.alarms.removeAll { $0.id == alarm.id }
            guard commit(next) else {
                if let index = state.alarms.firstIndex(where: { $0.id == alarm.id }) { state.alarms[index].status = .notScheduled }
                return false
            }
            return true
        } catch { errorMessage = "Could not cancel the iOS alarm: \(error.localizedDescription)"; return false }
    }
    private func recoveryRecord(_ alarm: AlarmRecord, id: UUID, date: Date) -> AlarmRecord {
        var result = alarm
        result.id = id; result.target = date; result.nativePrimaryID = nil; result.challengeAlarmIDs = nil
        if alarm.days.isEmpty { result.repeatDays = [] }
        else {
            let calendar = Calendar.current
            let shift = calendar.dateComponents([.day], from: calendar.startOfDay(for: alarm.target), to: calendar.startOfDay(for: date)).day ?? 0
            result.repeatDays = alarm.days.map { ($0 - 1 + shift) % 7 + 1 }.sorted()
            result.clockHour = calendar.component(.hour, from: date)
            result.clockMinute = calendar.component(.minute, from: date)
        }
        return result
    }
    func setEnabled(_ id: UUID, _ enabled: Bool) async {
        guard !readOnly, !saving, ringing?.id != id,
              let original = state.alarms.first(where: { $0.id == id }), original.status != .needsChallenge else { return }
        saving = true
        defer { finishSaving() }
        do {
            var record = original
            record.enabled = enabled; record.status = .scheduled
            if enabled {
                if record.isTimer { record.target = try AlarmScheduling.countdown(seconds: record.durationSeconds ?? max(1, min(AlarmScheduling.maximumDuration, Int(ceil(record.target.timeIntervalSinceNow))))) }
                else { record.target = try AlarmRoutine.next(hour: record.clockHour ?? Calendar.current.component(.hour, from: record.target), minute: record.clockMinute ?? Calendar.current.component(.minute, from: record.target), days: record.days) }
            }
            _ = await persistDefinition(record, replacing: original)
        } catch { errorMessage = error.localizedDescription }
    }
    // Upgrade alarms created with the removed experimental engine, preserving
    // their definitions/IDs. Existing system alarms and their recovery guards
    // never pass through this migration.
    private func migrateLegacyAudioAlarms() async {
        guard !readOnly, !saving else { return }
        saving = true
        defer { finishSaving() }
        for original in state.alarms where original.requiresSystemMigration {
            do {
                var record = original
                record.engine = nil
                if record.isEnabled && record.target <= Date() {
                    if record.hasTests { record.status = .needsChallenge }
                    record.target = record.isTimer ? Date().addingTimeInterval(5)
                        : try AlarmRoutine.next(hour: record.clockHour ?? Calendar.current.component(.hour, from: record.target), minute: record.clockMinute ?? Calendar.current.component(.minute, from: record.target), days: record.days)
                }
                _ = await persistDefinition(record, replacing: original)
            } catch { errorMessage = "Could not move an existing alarm to iOS: \(error.localizedDescription)" }
        }
    }
    func resumeAudioAfterInterruption() {
        if challengeSoundEnabled { sound.resumeAfterInterruption() }
    }
    func preview() {
        if sound.previewing { sound.stop(); return }
        do {
            guard let selectedSound else { throw NativeAlarmError.soundUnavailable }
            try sound.play(filename: selectedSound.filename, preview: true, volume: Float(state.settings.soundLevel ?? 1), gradual: state.settings.gradualVolume == true, vibrate: state.settings.vibrateInApp == true)
        } catch { errorMessage = error.localizedDescription }
    }
    func importSound(_ url: URL) {
        guard !readOnly else { return }
        do {
            let imported = try SoundService.importSound(from: url)
            var next = state
            next.importedSounds.append(imported); next.settings.ringtoneID = imported.id
            if !commit(next) {
                try? FileManager.default.removeItem(at: SoundService.soundsDirectory.appendingPathComponent(imported.filename))
            }
        } catch { errorMessage = error.localizedDescription }
    }
    func observeAlarms() async {
        await migrateLegacyAudioAlarms()
        refresh()
        for await _ in service.manager.alarmUpdates {
            if Task.isCancelled { return }
            refresh()
        }
    }
    func observeAuthorization() async {
        for await newState in service.manager.authorizationUpdates {
            if Task.isCancelled { return }
            authorization = newState
        }
    }
    func setActive(_ active: Bool, backgrounded: Bool = false) {
        isActive = active; sound.setForeground(active)
        if backgrounded { muteOnReturn = true }
        if active {
            refresh()
            if muteOnReturn, ringing?.hasTests == true { setChallengeSound(false) }
            muteOnReturn = false
        }
        else if sound.previewing { sound.stop() }
        sound.setAlarmVibration(active && challengeSoundEnabled && ringing?.vibrateInApp == true)
        // Real, audible wake-up-test playback can continue in the background.
        // Scheduled alerts remain owned by AlarmKit; there is no idle keepalive.
    }
    func refresh() {
        // Closing the system permission dialog can reactivate the scene before
        // the authorization request has returned. Do not query AlarmKit then.
        guard !service.isRequestingAuthorization else { return }
        authorization = service.manager.authorizationState
        guard !saving else { refreshAfterSave = true; return }
        refreshAfterSave = false
        guard authorization == .authorized || isUITesting else { return }
        do {
            guard !isUITesting else { reconcile([]); return }
            guard !readOnly, FileManager.default.fileExists(atPath: repository.url.path) else { return }
            let alarms = try service.manager.alarms
            let obsolete = AlarmReconciliation.obsoleteIDs(state.alarms, systemIDs: Set(alarms.map(\.id)))
            for alarm in alarms where obsolete.contains(alarm.id) {
                do { try cancelNative(alarm) }
                catch { errorMessage = "Could not cancel an outdated iOS alarm: \(error.localizedDescription)" }
            }
            let current = alarms.filter { !obsolete.contains($0.id) }
            reconcile(current)
            repairOneShotSchedules(current)
        }
        catch { errorMessage = "Could not read iOS alarms: \(error.localizedDescription)" }
    }
    private func repairOneShotSchedules(_ alarms: [Alarm]) {
        let now = Date()
        let schedules = Dictionary(uniqueKeysWithValues: alarms.map { ($0.id, service.snapshot($0)) })
        let repairs = state.alarms.filter {
            !attemptedRepairs.contains($0.id) && AlarmReconciliation.needsRepair($0, schedules: schedules, now: now)
        }
        guard !repairs.isEmpty else { return }
        saving = true
        Task {
            defer { finishSaving() }
            for record in repairs where state.alarms.contains(record) && record.target > Date() {
                // Bound retries if iOS repeatedly reports a different deadline.
                attemptedRepairs.insert(record.id)
                var replacement = record
                replacement.status = .scheduled
                _ = await persistDefinition(replacement, replacing: record)
            }
        }
    }
    private func finishSaving() {
        saving = false
        if refreshAfterSave && !finishing { refresh() }
    }
    private func reconcile(_ nativeAlarms: [Alarm]) {
        systemIDs = Set(nativeAlarms.map(\.id))
        alertingIDs = Set(nativeAlarms.filter { $0.state == .alerting }.map(\.id))
        guard !readOnly, !saving else { return }
        var next = state
        let events = UserDefaults.standard.stringArray(forKey: AlarmIntentInbox.key) ?? []
        var stoppedIDs = Set<UUID>()
        for event in events {
            let pieces = event.split(separator: ":", maxSplits: 1)
            guard pieces.count == 2, let id = UUID(uuidString: String(pieces[1])),
                  let alarm = next.alarms.first(where: { $0.nativeAlarmIDs.contains(id) }) else { continue }
            if pieces[0] == "stop" || (pieces[0] == "open" && alarm.hasTests) { stoppedIDs.insert(alarm.id) }
        }
        next.alarms = AlarmReconciliation.reconcile(next.alarms, systemIDs: systemIDs, stoppedIDs: stoppedIDs, now: Date(), alertingIDs: alertingIDs)
        if let owner = next.challengeSession?.owner, !next.alarms.contains(where: { $0.id == owner && $0.hasTests && $0.isEnabled }) { next.challengeSession = nil }
        if next != state, !commit(next) { return }
        UserDefaults.standard.removeObject(forKey: AlarmIntentInbox.key)
        if !isActive {
            if let current = currentRecord, nativeAlertIsSounding(current) { sound.stop() }
            return
        }
        if let current = ringing {
            if !state.alarms.contains(where: { $0.id == current.id }) {
                endChallengeSession()
            } else {
                checkChallengeDeadline()
                if challengeSoundEnabled, let record = currentRecord, !nativeAlertIsSounding(record) { playChallengeSound(record) }
            }
        }
        if ringing == nil, let nextAlarm = AlarmReconciliation.nextPending(
            state.alarms, savedOwner: state.challengeSession?.owner, alertingIDs: alertingIDs
        ) {
            begin(nextAlarm)
        }
    }
    func begin(_ alarm: AlarmRecord) {
        guard !finishing, ringing == nil, alarm.isEnabled, !alarm.requiresSystemMigration else { return }
        sound.stop()
        ringing = alarm
        var restored = state.challengeSession.flatMap { $0.owner == alarm.id ? $0.challenge : nil }
            ?? TimedWakeChallenge(typing: alarm.typing, mathCount: alarm.mathCount,
                codeLength: alarm.typingCodeLength ?? 8, typingTimeLimit: alarm.typingTimeLimit ?? 30,
                mathTimeLimit: alarm.mathTimeLimit ?? 10, games: alarm.wakeGames ?? .init())
        let expired = restored.expireIfNeeded()
        challenge = restored
        challengeSoundEnabled = !alarm.hasTests || expired
        if alarm.hasTests {
            var next = state
            next.challengeSession = SavedChallengeSession(owner: alarm.id, challenge: restored)
            if let index = next.alarms.firstIndex(where: { $0.id == alarm.id }) { next.alarms[index].status = .needsChallenge }
            guard commit(next) else { challengeSoundEnabled = true; return }
            // Quiet the current alert, but retain future recovery alerts until
            // iOS confirms their replacement question guards are scheduled.
            do { try stopNativeAlarms(alarm, onlyAlerting: true) }
            catch { errorMessage = "Could not pause the system sound: \(error.localizedDescription)" }
            if restored.complete { finishCurrent(); return }
            startChallengeTimer()
            armChallengeDeadline()
            if expired { playChallengeSound(alarm) }
        } else if !nativeAlertIsSounding(alarm) { playChallengeSound(alarm) }
        sound.setAlarmVibration(isActive && challengeSoundEnabled && alarm.vibrateInApp == true)
    }
    private func playChallengeSound(_ alarm: AlarmRecord) {
        guard !sound.isPlaying || sound.previewing else { return }
        do { try sound.play(filename: alarm.playbackSoundFilename ?? alarm.soundFilename, preview: false,
                            volume: Float(alarm.soundLevel ?? 1), gradual: alarm.gradualVolume == true, vibrate: alarm.vibrateInApp == true) }
        catch { errorMessage = "Alarm audio could not play: \(error.localizedDescription)" }
    }
    func submitCode(_ value: String) -> Bool {
        updateChallenge { $0.submit(code: value) ? .correct : .incorrect } == .correct
    }
    func submitMathDigits(_ value: String) -> WakeChallenge.DigitResult {
        updateChallenge { $0.submit(digits: value) }
    }
    func placePiece(_ piece: Int) { _ = updateChallenge { $0.placePiece(piece) } }
    func mineAction(cell: Int, flag: Bool, chord: Bool) { _ = updateChallenge { $0.mineAction(cell: cell, flag: flag, chord: chord) } }
    func sudokuAction(cell: Int, digit: Int) { _ = updateChallenge { $0.sudokuAction(cell: cell, digit: digit) } }
    func submitStroop(_ color: StroopColor) -> WakeChallenge.DigitResult {
        updateChallenge { $0.submit(stroop: color) }
    }
    @discardableResult private func updateChallenge(_ action: (inout TimedWakeChallenge) -> WakeChallenge.DigitResult) -> WakeChallenge.DigitResult {
        guard var nextChallenge = challenge, let alarm = currentRecord, !finishing else { return .incomplete }
        let previous = nextChallenge
        let result = action(&nextChallenge)
        guard nextChallenge != previous else { return result }
        var next = state; next.challengeSession = SavedChallengeSession(owner: alarm.id, challenge: nextChallenge)
        guard commit(next) else { challengeSoundEnabled = true; playChallengeSound(alarm); return .incomplete }
        challenge = nextChallenge
        if previous.resetCount != nextChallenge.resetCount { handleChallengeTimeout() }
        else if nextChallenge.complete { finishCurrent() }
        else if previous.deadline != nextChallenge.deadline { armChallengeDeadline() }
        return result
    }
    func finishCurrent() {
        guard let alarm = currentRecord, challenge?.complete == true, !finishing else { return }
        finishing = true
        challengeTimer?.cancel()
        watchdogRevision += 1
        let pending = watchdogTasks
        pending.forEach { $0.cancel() }
        Task {
            var didFinish = false
            defer {
                finishing = false
                if didFinish { refresh() }
            }
            // Let an in-flight system schedule finish/cancel before deleting its owner.
            for task in pending { await task.value }
            do {
                try stopNativeAlarms(currentRecord ?? alarm, onlyAlerting: false)
                var next = state; next.challengeSession = nil
                if alarm.isTimer { next.alarms.removeAll { $0.id == alarm.id } }
                else if let index = next.alarms.firstIndex(where: { $0.id == alarm.id }) {
                    next.alarms[index].enabled = false
                    next.alarms[index].nativePrimaryID = nil
                    next.alarms[index].challengeAlarmIDs = nil
                    next.alarms[index].status = .scheduled
                }
                guard commit(next) else { return }
                endChallengeSession(); message = nil
                if !alarm.isTimer && !alarm.days.isEmpty { await setEnabled(alarm.id, true) }
                didFinish = true
            } catch { errorMessage = "Could not stop the iOS alarm: \(error.localizedDescription)" }
        }
    }

    private var currentRecord: AlarmRecord? { state.alarms.first { $0.id == ringing?.id } }
    private func nativeAlertIsSounding(_ alarm: AlarmRecord) -> Bool { alarm.nativeAlarmIDs.contains { alertingIDs.contains($0) } }
    private func stopNativeAlarms(_ alarm: AlarmRecord, onlyAlerting: Bool) throws {
        guard !isUITesting, service.manager.authorizationState == .authorized else { return }
        let ids = Set(alarm.nativeAlarmIDs)
        for native in try service.manager.alarms where ids.contains(native.id) {
            if onlyAlerting && native.state != .alerting { continue }
            if onlyAlerting { try service.stop(id: native.id) }
            else { try cancelNative(native) }
            systemIDs.remove(native.id); alertingIDs.remove(native.id)
        }
    }
    private func cancelNative(_ native: Alarm) throws {
        if native.state == .alerting {
            try service.stop(id: native.id)
            // Stopping a weekly occurrence can leave its schedule in place.
            guard try service.manager.alarms.contains(where: { $0.id == native.id }) else { return }
        }
        try service.cancel(id: native.id)
    }
    func setChallengeSound(_ enabled: Bool) {
        guard let alarm = currentRecord else { return }
        challengeSoundEnabled = enabled
        sound.setAlarmVibration(isActive && enabled && alarm.vibrateInApp == true)
        if enabled {
            if !nativeAlertIsSounding(alarm) { playChallengeSound(alarm) }
        } else {
            sound.stop()
            do { try stopNativeAlarms(alarm, onlyAlerting: true) }
            catch { errorMessage = "Could not pause alarm sound: \(error.localizedDescription)" }
        }
    }
    private func startChallengeTimer() {
        challengeTimer?.cancel()
        challengeTimer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                self?.checkChallengeDeadline()
            }
        }
    }
    private func checkChallengeDeadline() {
        // Avoid a mutating inout access to the observable challenge every 250 ms.
        // Only publish a change when a deadline actually expires.
        guard isActive, !finishing, let deadline = challenge?.deadline, Date() >= deadline else { return }
        _ = updateChallenge { _ = $0.expireIfNeeded(); return .timedOut }
    }

    private func handleChallengeTimeout() {
        guard let alarm = currentRecord else { return }
        do { try stopNativeAlarms(alarm, onlyAlerting: true) }
        catch { errorMessage = error.localizedDescription }
        challengeSoundEnabled = true
        sound.setAlarmVibration(isActive && alarm.vibrateInApp == true)
        playChallengeSound(alarm)
        armChallengeDeadline()
    }
    private func armChallengeDeadline() {
        watchdogRevision += 1
        let revision = watchdogRevision
        watchdogTask?.cancel()
        guard !isUITesting, let deadline = challenge?.deadline, let alarm = currentRecord else { return }
        watchdogTask = Task {
            do {
                // Retain every in-flight ID in its owner's record until the session
                // ends, so a crash cannot leave an untracked system timeout alarm.
                // Add the exact timeout plus bounded recovery alerts in advance.
                // A failed unlock cannot prevent already scheduled alerts firing.
                let first = deadline.addingTimeInterval(1)
                let dates = [first] + AlarmRecovery.dates(after: first)
                let nativeIDs = dates.map { _ in UUID() }
                var next = state
                guard let index = next.alarms.firstIndex(where: { $0.id == alarm.id }) else { return }
                let previousIDs = next.alarms[index].challengeAlarmIDs ?? []
                next.alarms[index].challengeAlarmIDs = previousIDs + nativeIDs
                guard commit(next) else { return }
                for (offset, pair) in zip(nativeIDs, dates).enumerated() {
                    guard !Task.isCancelled, watchdogRevision == revision, ringing?.id == alarm.id else { return }
                    var timeoutAlarm = alarm
                    timeoutAlarm.id = pair.0; timeoutAlarm.target = pair.1
                    timeoutAlarm.nativePrimaryID = nil; timeoutAlarm.challengeAlarmIDs = nil; timeoutAlarm.repeatDays = []
                    try await service.schedule(timeoutAlarm, tint: theme.accent)
                    systemIDs.insert(pair.0)
                    // A newer generation owns cleanup of older IDs. Leave these
                    // persisted guards armed until its own first guard is confirmed.
                    guard !Task.isCancelled, watchdogRevision == revision, ringing?.id == alarm.id else { return }
                    if offset == 0 {
                        // Replace the deadline first, then release predecessors.
                        // This avoids both a silence gap and doubling every backup
                        // slot while several user alarms are already scheduled.
                        let previous = Set(previousIDs)
                        for native in try service.manager.alarms where previous.contains(native.id) {
                            if native.state == .alerting { try service.stop(id: native.id) }
                            else { try service.cancel(id: native.id) }
                            systemIDs.remove(native.id); alertingIDs.remove(native.id)
                        }
                    }
                }
            } catch {
                if !Task.isCancelled && watchdogRevision == revision {
                    errorMessage = "Could not schedule the test timeout with iOS: \(error.localizedDescription)"
                }
            }
        }
        if let watchdogTask { watchdogTasks.append(watchdogTask) }
    }
    private func endChallengeSession() {
        challengeTimer?.cancel(); challengeTimer = nil
        watchdogRevision += 1; watchdogTask?.cancel(); watchdogTask = nil
        watchdogTasks.forEach { $0.cancel() }; watchdogTasks.removeAll()
        sound.stop(); ringing = nil; challenge = nil; challengeSoundEnabled = false
    }
}

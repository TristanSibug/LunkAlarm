import Foundation
import XCTest
@testable import LunkAlarmCore

final class AlarmCoreTests: XCTestCase {
    func testOneShotAt1030AMAcrossMidnightAndNoon() throws {
        for zone in ["Asia/Manila", "America/New_York", "Australia/Adelaide"] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
            // The US spring transition changes the elapsed time from midnight.
            func date(_ day: Int, _ hour: Int, _ minute: Int) -> Date {
                calendar.date(from: DateComponents(year: 2026, month: 3, day: day, hour: hour, minute: minute))!
            }
            let morning = date(8, 10, 30)
            for now in [date(7, 23, 59), date(8, 0, 0), date(8, 10, 29)] {
                XCTAssertEqual(try AlarmRoutine.next(hour: 10, minute: 30, days: [], now: now, calendar: calendar), morning)
            }
            XCTAssertEqual(try AlarmRoutine.next(hour: 10, minute: 30, days: [], now: morning, calendar: calendar), date(9, 10, 30))
            XCTAssertEqual(try AlarmRoutine.next(hour: 0, minute: 0, days: [], now: morning, calendar: calendar), date(9, 0, 0))
            XCTAssertEqual(try AlarmRoutine.next(hour: 12, minute: 0, days: [], now: morning, calendar: calendar), date(8, 12, 0))
        }
    }

    func testMidnightAlertCannotStartFutureOneShotOrItsWakeTests() throws {
        let midnight = Date(timeIntervalSince1970: 0)
        let morning = midnight.addingTimeInterval(10 * 3600 + 30 * 60)
        var alarm = AlarmRecord(target: morning, isTimer: false, ringtoneID: "siren",
                                soundFilename: "siren.wav", soundName: "Siren", typing: false, mathCount: 0)
        alarm.clockHour = 10; alarm.clockMinute = 30; alarm.repeatDays = []
        alarm.nativePrimaryID = UUID()
        let primary = alarm.primaryAlarmID
        XCTAssertNil(AlarmReconciliation.nextPending([alarm], savedOwner: nil, alertingIDs: [primary], now: midnight))
        XCTAssertEqual(AlarmReconciliation.nextPending([alarm], savedOwner: nil, alertingIDs: [primary], now: morning), alarm)

        alarm.typing = true
        let recovery = [UUID(), UUID(), UUID()]
        alarm.challengeAlarmIDs = recovery
        typealias Schedule = AlarmReconciliation.SystemSchedule
        var schedules = [primary: Schedule(fixedDate: morning, alerting: false)]
        for (id, offset) in zip(recovery, [20.0, 40, 60]) {
            schedules[id] = Schedule(fixedDate: morning.addingTimeInterval(offset), alerting: false)
        }
        XCTAssertFalse(AlarmReconciliation.needsRepair(alarm, schedules: schedules, now: midnight))
        XCTAssertFalse(AlarmReconciliation.needsRepair(alarm, schedules: [:], now: midnight))
        schedules[primary] = Schedule(fixedDate: midnight, alerting: false)
        XCTAssertTrue(AlarmReconciliation.needsRepair(alarm, schedules: schedules, now: midnight))
        schedules[primary] = Schedule(fixedDate: morning, alerting: true)
        XCTAssertTrue(AlarmReconciliation.needsRepair(alarm, schedules: schedules, now: midnight))
        schedules[primary] = Schedule(fixedDate: morning, alerting: false)
        schedules[recovery[0]] = Schedule(fixedDate: midnight, alerting: false)
        XCTAssertTrue(AlarmReconciliation.needsRepair(alarm, schedules: schedules, now: midnight))
        let ids = Set(alarm.nativeAlarmIDs)
        let early = AlarmReconciliation.reconcile([alarm], systemIDs: ids, stoppedIDs: [alarm.id],
                                                   now: midnight, alertingIDs: ids)
        XCTAssertEqual(early, [alarm])
        XCTAssertNil(AlarmReconciliation.nextPending(early, savedOwner: nil, alertingIDs: ids, now: midnight))
        let due = AlarmReconciliation.reconcile(early, systemIDs: ids, stoppedIDs: [], now: morning, alertingIDs: [primary])
        XCTAssertEqual(due.first?.status, .needsChallenge)
        XCTAssertFalse(AlarmReconciliation.needsRepair(due[0], schedules: schedules, now: morning))
        alarm.repeatDays = [2]
        XCTAssertFalse(AlarmReconciliation.needsRepair(alarm, schedules: schedules, now: midnight))
        alarm.repeatDays = []; alarm.isTimer = true
        XCTAssertFalse(AlarmReconciliation.needsRepair(alarm, schedules: schedules, now: midnight))
    }

    func testCleanupPreservesCurrentAlarmsAndEveryQuestionGuard() {
        var alarm = AlarmRecord(target: Date(), isTimer: false, ringtoneID: "siren",
                                soundFilename: "siren.wav", soundName: "Siren", typing: true, mathCount: 0)
        alarm.nativePrimaryID = UUID()
        alarm.challengeAlarmIDs = [UUID(), UUID(), UUID(), UUID()]
        var disabled = alarm
        disabled.id = UUID(); disabled.enabled = false
        disabled.nativePrimaryID = UUID(); disabled.challengeAlarmIDs = nil
        let obsolete: Set<UUID> = [UUID(), alarm.id, disabled.primaryAlarmID]
        let systemIDs = obsolete.union(alarm.nativeAlarmIDs)
        XCTAssertEqual(AlarmReconciliation.obsoleteIDs([alarm, disabled], systemIDs: systemIDs), obsolete)
        XCTAssertEqual(AlarmReconciliation.obsoleteIDs([], systemIDs: systemIDs), systemIDs)
    }

    func testCardDaysOnlyListSelectedDays() {
        XCTAssertEqual(AlarmRoutine.cardDays([]), "Once")
        XCTAssertEqual(AlarmRoutine.summary([]), "Once")
        XCTAssertEqual(AlarmRoutine.cardDays([6, 3]), "Tue · Fri")
        XCTAssertEqual(AlarmRoutine.cardDays([1, 7]), "Sun · Sat")
        XCTAssertEqual(AlarmRoutine.cardDays([2, 3, 4, 5, 6]), "Mon · Tue · Wed · Thu · Fri")
        XCTAssertEqual(AlarmRoutine.cardDays(Array(1...7)), "Daily")
    }

    func testSmartDuplicatesKeepOriginalAndSpaceOutCopiesWithOptionalTests() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 6))!
        let target = now.addingTimeInterval(3600)
        var alarm = AlarmRecord(target: target, isTimer: false, ringtoneID: "classic-beep",
                                soundFilename: "classic-beep.wav", soundName: "Classic Beep", typing: true, mathCount: 3)
        alarm.name = "Morning"
        alarm.repeatDays = Array(1...7)
        alarm.soundLevel = 0.6
        alarm.challengeAlarmIDs = [UUID()]
        alarm.wakeGames = WakeGameOptions()
        alarm.wakeGames?.stroop = true

        let copies = try alarm.smartDuplicates(count: 3, intervalMinutes: 5, copyTests: false, now: now, calendar: calendar)
        XCTAssertEqual(copies.map(\.target), [5, 10, 15].map { target.addingTimeInterval(TimeInterval($0 * 60)) })
        XCTAssertEqual(copies.map(\.clockMinute), [5, 10, 15])
        XCTAssertEqual(Set(([alarm] + copies).map(\.id)).count, 4)
        XCTAssertTrue(copies.allSatisfy { !$0.hasTests && $0.challengeAlarmIDs == nil })
        XCTAssertTrue(copies.allSatisfy { $0.days == alarm.days && $0.name == alarm.name && $0.soundLevel == alarm.soundLevel })
        XCTAssertTrue(alarm.hasTests)
        XCTAssertEqual(alarm.target, target)

        let tested = try alarm.smartDuplicates(count: 4, intervalMinutes: 8, copyTests: true, now: now, calendar: calendar)
        XCTAssertTrue(tested.allSatisfy { $0.typing && $0.mathCount == 3 && $0.wakeGames == alarm.wakeGames })
        XCTAssertTrue(tested.allSatisfy { $0.challengeAlarmIDs == nil })
        XCTAssertThrowsError(try alarm.smartDuplicates(count: 0, intervalMinutes: 5, copyTests: false))
        XCTAssertThrowsError(try alarm.smartDuplicates(count: 5, intervalMinutes: 5, copyTests: false))
        for interval in [1, 59, 60, 23 * 60] {
            XCTAssertNoThrow(try alarm.smartDuplicates(count: 1, intervalMinutes: interval, copyTests: false, now: now, calendar: calendar))
        }
        for interval in [0, 61, 24 * 60] {
            XCTAssertThrowsError(try alarm.smartDuplicates(count: 1, intervalMinutes: interval, copyTests: false))
        }
    }

    func testSmartDuplicatesRollOverAtMidnightAndKeepOneTimeAlarmOnItsDate() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 21, hour: 22))!
        let target = try AlarmRoutine.next(hour: 23, minute: 58, days: [7], now: now, calendar: calendar)
        var alarm = AlarmRecord(target: target, isTimer: false, ringtoneID: "classic-beep",
                                soundFilename: "classic-beep.wav", soundName: "Classic Beep", typing: false, mathCount: 0)
        alarm.repeatDays = [7]
        alarm.enabled = false
        let copy = try XCTUnwrap(alarm.smartDuplicates(count: 1, intervalMinutes: 5, copyTests: true, now: now, calendar: calendar).first)
        XCTAssertEqual(copy.days, [1])
        XCTAssertEqual(copy.clockHour, 0)
        XCTAssertEqual(copy.clockMinute, 3)
        XCTAssertEqual(copy.target, target.addingTimeInterval(300))
        XCTAssertFalse(copy.isEnabled)
        let hoursLater = try alarm.smartDuplicates(count: 4, intervalMinutes: 23 * 60, copyTests: false, now: now, calendar: calendar)
        XCTAssertEqual(hoursLater.last?.days, [4])
        XCTAssertEqual(hoursLater.last?.target, target.addingTimeInterval(92 * 3600))

        alarm.repeatDays = []
        let once = try XCTUnwrap(alarm.smartDuplicates(count: 1, intervalMinutes: 5, copyTests: false, now: now, calendar: calendar).first)
        XCTAssertTrue(once.days.isEmpty)
        XCTAssertEqual(once.target, target.addingTimeInterval(300))
    }

    func testCountdownBoundsAndAbsoluteDeadline() throws {
        let now = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(try AlarmScheduling.countdown(seconds: 30, now: now).timeIntervalSince1970, 1030)
        XCTAssertThrowsError(try AlarmScheduling.countdown(seconds: 0))
        XCTAssertThrowsError(try AlarmScheduling.countdown(seconds: -1))
        XCTAssertThrowsError(try AlarmScheduling.countdown(seconds: AlarmScheduling.maximumDuration + 1))
        XCTAssertNoThrow(try AlarmScheduling.countdown(seconds: AlarmScheduling.maximumDuration))
    }
    func testClockTimeTodayTomorrowAndDST() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 3, day: 7, hour: 23))!
        let skipped = try AlarmScheduling.nextTime(hour: 2, minute: 30, now: now, calendar: calendar)
        XCTAssertGreaterThan(skipped, now)
        XCTAssertEqual(calendar.component(.day, from: skipped), 8)
        XCTAssertEqual(calendar.component(.hour, from: skipped), 3)
        let next = try AlarmScheduling.nextTime(hour: 23, minute: 0, now: now, calendar: calendar)
        XCTAssertGreaterThan(next, now) // A matching minute in the past must select tomorrow.
        XCTAssertEqual(calendar.component(.day, from: next), 8)
        XCTAssertThrowsError(try AlarmScheduling.nextTime(hour: 24, minute: 0))
    }
    func testChallengeCannotSkipTypingOrWrongAnswers() {
        var challenge = WakeChallenge(typing: true, mathCount: 3)
        XCTAssertEqual(challenge.code.count, 8)
        XCTAssertFalse(challenge.submit(answer: challenge.left + challenge.right))
        XCTAssertFalse(challenge.submit(code: "wrong"))
        XCTAssertTrue(challenge.submit(code: challenge.code))
        XCTAssertFalse(challenge.submit(answer: -1))
        for remaining in stride(from: 3, through: 1, by: -1) {
            XCTAssertEqual(challenge.remaining, remaining)
            XCTAssertTrue(challenge.submit(answer: challenge.left + challenge.right))
        }
        XCTAssertTrue(challenge.complete)
        XCTAssertFalse(challenge.submit(answer: 0))
    }
    func testPersistenceBackupAndPerAlarmSoundSnapshot() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let repository = StateRepository(url: folder.appendingPathComponent("state.json"))
        XCTAssertEqual(try repository.load(), SavedState())
        var first = SavedState()
        first.alarms = [AlarmRecord(target: Date(), isTimer: true, ringtoneID: "custom-a", soundFilename: "a.wav", soundName: "First", typing: true, mathCount: 2)]
        try repository.save(first)
        var second = first
        second.settings.ringtoneID = "custom-b"
        second.importedSounds = [ImportedSound(id: "custom-b", name: "Second", filename: "b.wav")]
        try repository.save(second)
        XCTAssertEqual(try repository.load(), second)
        XCTAssertEqual(try JSONDecoder().decode(SavedState.self, from: Data(contentsOf: repository.backupURL)), first)
        XCTAssertEqual(try repository.load().alarms[0].soundFilename, "a.wav")
        let corrupt = Data("broken".utf8)
        try corrupt.write(to: repository.url)
        XCTAssertThrowsError(try repository.load())
        XCTAssertThrowsError(try repository.save(second))
        XCTAssertEqual(try Data(contentsOf: repository.url), corrupt)
    }
    func testUnsafeSoundPathsAndFutureSchemaRejected() throws {
        var state = SavedState()
        state.importedSounds = [ImportedSound(id: "bad", name: "Bad", filename: "../state.json")]
        XCTAssertThrowsError(try state.validated())
        state = SavedState(); state.version = 2
        XCTAssertThrowsError(try state.validated())
    }
    func testSystemReconciliationPreservesActiveAlarmsAndDoesNotResurrectStoppedOnes() {
        let now = Date(timeIntervalSince1970: 1000)
        let active = AlarmRecord(target: now.addingTimeInterval(-1), isTimer: true, ringtoneID: "siren", soundFilename: "siren.wav", soundName: "Siren", typing: false, mathCount: 0)
        var stopped = active; stopped.id = UUID()
        var challenge = active; challenge.id = UUID(); challenge.typing = true
        var lost = active; lost.id = UUID(); lost.target = now.addingTimeInterval(100)
        let result = AlarmReconciliation.reconcile([active, stopped, challenge, lost], systemIDs: [active.id], stoppedIDs: [challenge.id], now: now)
        XCTAssertEqual(result.count, 3)
        XCTAssertEqual(result.first(where: { $0.id == active.id })?.status, .scheduled)
        XCTAssertNil(result.first(where: { $0.id == stopped.id }))
        XCTAssertEqual(result.first(where: { $0.id == challenge.id })?.status, .needsChallenge)
        XCTAssertEqual(result.first(where: { $0.id == lost.id })?.status, .notScheduled)
    }
    func testMathAutomaticallySubmitsOnlyAtExpectedDigitCount() {
        var challenge = WakeChallenge(typing: false, mathCount: 3)
        for remaining in stride(from: 3, through: 1, by: -1) {
            let correct = String(challenge.left + challenge.right)
            XCTAssertEqual(challenge.answerDigitCount, correct.count)
            XCTAssertEqual(challenge.submit(digits: String(correct.dropLast())), .incomplete)
            XCTAssertEqual(challenge.remaining, remaining)
            XCTAssertEqual(challenge.submit(digits: correct.count == 1 ? "0" : "99"), .incorrect)
            XCTAssertEqual(challenge.remaining, remaining)
            XCTAssertEqual(challenge.submit(digits: correct), .correct)
        }
        XCTAssertTrue(challenge.complete)
        var typing = WakeChallenge(typing: true, mathCount: 1)
        XCTAssertEqual(typing.submit(digits: String(typing.left + typing.right)), .incomplete)
    }
    func testSoundPreferencesRemainCompatibleWithEarlierSavedSettings() throws {
        let old = try JSONDecoder().decode(AlarmSettings.self, from: JSONEncoder().encode(AlarmSettings()))
        XCTAssertNil(old.soundLevel)
        XCTAssertNil(old.soundCheckCompleted)
        var state = SavedState(); state.settings.soundLevel = 0.5; state.settings.soundCheckCompleted = true
        XCTAssertEqual(try JSONDecoder().decode(SavedState.self, from: JSONEncoder().encode(state)).validated(), state)
        state.settings.soundLevel = 0
        XCTAssertThrowsError(try state.validated())
    }
    func testClockFontPreferenceIsOptionalAndPersists() throws {
        let initial = try JSONEncoder().encode(SavedState())
        var state = try JSONDecoder().decode(SavedState.self, from: initial).validated()
        XCTAssertNil(state.settings.clockFontID)

        state.settings.clockFontID = "serif"
        XCTAssertEqual(try JSONDecoder().decode(SavedState.self, from: JSONEncoder().encode(state)).validated(), state)
    }
    func testTimedTypingThenMathAndTimeoutResetsEntireSequence() {
        let start = Date(timeIntervalSince1970: 1000)
        var test = TimedWakeChallenge(typing: true, mathCount: 3, now: start)
        XCTAssertEqual(test.secondsRemaining(now: start), 30)
        XCTAssertTrue(test.submit(code: test.code, now: start.addingTimeInterval(29)))
        XCTAssertEqual(test.deadline, start.addingTimeInterval(39))
        XCTAssertEqual(test.submit(digits: String(test.left + test.right), now: start.addingTimeInterval(32)), .correct)
        XCTAssertEqual(test.answered, 1)
        XCTAssertEqual(test.deadline, start.addingTimeInterval(42))
        XCTAssertFalse(test.expireIfNeeded(now: start.addingTimeInterval(41.9)))
        XCTAssertTrue(test.expireIfNeeded(now: start.addingTimeInterval(42)))
        XCTAssertTrue(test.typingPending)
        XCTAssertEqual(test.answered, 0)
        XCTAssertEqual(test.remaining, 3)
        XCTAssertEqual(test.resetCount, 1)
        XCTAssertEqual(test.deadline, start.addingTimeInterval(72))
    }
    func testLateMathAnswerCannotPassAndWrongAnswersDoNotExtendDeadline() {
        let start = Date(timeIntervalSince1970: 1000)
        var test = TimedWakeChallenge(typing: false, mathCount: 2, now: start)
        XCTAssertEqual(test.deadline, start.addingTimeInterval(10))
        XCTAssertEqual(test.submit(digits: "99", now: start.addingTimeInterval(9)), .incorrect)
        XCTAssertEqual(test.deadline, start.addingTimeInterval(10))
        XCTAssertEqual(test.submit(digits: String(test.left + test.right), now: start.addingTimeInterval(10)), .timedOut)
        XCTAssertEqual(test.answered, 0)
        XCTAssertEqual(test.resetCount, 1)
        XCTAssertEqual(test.deadline, start.addingTimeInterval(20))
        XCTAssertEqual(test.submit(digits: String(test.left + test.right), now: start.addingTimeInterval(11)), .correct)
        XCTAssertEqual(test.submit(digits: String(test.left + test.right), now: start.addingTimeInterval(12)), .correct)
        XCTAssertTrue(test.complete)
        XCTAssertNil(test.deadline)
        XCTAssertFalse(test.expireIfNeeded(now: start.addingTimeInterval(100)))
    }
    func testGradualVolumeStartsAtZeroAndNeverExceedsSelectedLevel() {
        XCTAssertEqual(AlarmSoundLevel.gain(level: 0.6, elapsed: 0, gradual: true), 0)
        XCTAssertEqual(AlarmSoundLevel.gain(level: 0.6, elapsed: 5, gradual: true), 0.3, accuracy: 0.0001)
        XCTAssertEqual(AlarmSoundLevel.gain(level: 0.6, elapsed: 10, gradual: true), 0.6)
        XCTAssertEqual(AlarmSoundLevel.gain(level: 0.6, elapsed: 100, gradual: true), 0.6)
        XCTAssertEqual(AlarmSoundLevel.gain(level: 0.6, elapsed: 0, gradual: false), 0.6)
    }
    func testTimeoutAlarmIDsAndSoundSnapshotSurvivePersistence() throws {
        var state = SavedState()
        var alarm = AlarmRecord(target: Date(), isTimer: true, ringtoneID: "classic-beep", soundFilename: "fade10-60-classic-beep.wav", soundName: "Classic Beep", typing: true, mathCount: 3, status: .needsChallenge)
        let nativeTimeout = UUID()
        alarm.challengeAlarmIDs = [nativeTimeout]
        alarm.playbackSoundFilename = "classic-beep.wav"; alarm.soundLevel = 0.6; alarm.gradualVolume = true
        state.alarms = [alarm]
        let restored = try JSONDecoder().decode(SavedState.self, from: JSONEncoder().encode(state)).validated()
        XCTAssertEqual(restored.alarms[0], alarm)
        XCTAssertTrue(restored.alarms[0].nativeAlarmIDs.contains(nativeTimeout))
        state.alarms[0].challengeAlarmIDs = [alarm.id]
        XCTAssertThrowsError(try state.validated())
    }
    func testTimeWheelCrossesNoonMidnightAndSupportsManualPeriodChanges() {
        XCTAssertEqual(AlarmTimeWheel.resolvedHour(previous: 11, selected: 0, use24Hour: false), 12)
        XCTAssertEqual(AlarmTimeWheel.resolvedHour(previous: 23, selected: 12, use24Hour: false), 0)
        XCTAssertEqual(AlarmTimeWheel.resolvedHour(previous: 12, selected: 23, use24Hour: false), 11)
        XCTAssertEqual(AlarmTimeWheel.resolvedHour(previous: 0, selected: 11, use24Hour: false), 23)
        XCTAssertEqual(AlarmTimeWheel.resolvedHour(previous: 7, selected: 19, use24Hour: false), 19)
        XCTAssertEqual(AlarmTimeWheel.resolvedHour(previous: 12, selected: 0, use24Hour: false), 0)
        XCTAssertEqual(AlarmTimeWheel.resolvedHour(previous: 23, selected: 12, use24Hour: true), 12)
    }
    func testSelectedCodeLengthsAndTimersSurviveEveryReset() {
        let start = Date(timeIntervalSince1970: 1000)
        for length in WakeTestOptions.codeLengths {
            for typingTime in [15, 30] {
                for mathTime in [5, 12] {
                    var test = TimedWakeChallenge(typing: true, mathCount: 2, codeLength: length,
                        typingTimeLimit: typingTime, mathTimeLimit: mathTime, now: start)
                    XCTAssertEqual(test.code.count, length)
                    XCTAssertEqual(test.deadline, start.addingTimeInterval(Double(typingTime)))
                    XCTAssertTrue(test.submit(code: test.code, now: start.addingTimeInterval(1)))
                    let firstDeadline = start.addingTimeInterval(Double(1 + mathTime))
                    XCTAssertEqual(test.deadline, firstDeadline)
                    XCTAssertEqual(test.submit(digits: String(test.left + test.right), now: start.addingTimeInterval(2)), .correct)
                    XCTAssertEqual(test.answered, 1)
                    let expiry = start.addingTimeInterval(Double(2 + mathTime))
                    XCTAssertTrue(test.expireIfNeeded(now: expiry))
                    XCTAssertEqual(test.code.count, length)
                    XCTAssertTrue(test.typingPending)
                    XCTAssertEqual(test.answered, 0)
                    XCTAssertEqual(test.deadline, expiry.addingTimeInterval(Double(typingTime)))
                }
            }
        }
    }
    func testWakeTestSettingsAreOptionalValidatedAndSnapshottedPerAlarm() throws {
        var state = SavedState()
        var alarm = AlarmRecord(target: Date(), isTimer: true, ringtoneID: "classic-beep", soundFilename: "classic-beep.wav", soundName: "Classic Beep", typing: true, mathCount: 3)
        alarm.typingCodeLength = 10; alarm.typingTimeLimit = 15; alarm.mathTimeLimit = 5
        state.alarms = [alarm]
        state.settings.typingCodeLength = 4; state.settings.typingTimeLimit = 30; state.settings.mathTimeLimit = 12
        let restored = try JSONDecoder().decode(SavedState.self, from: JSONEncoder().encode(state)).validated()
        XCTAssertEqual(restored.alarms[0].typingCodeLength, 10)
        XCTAssertEqual(restored.alarms[0].typingTimeLimit, 15)
        XCTAssertEqual(restored.alarms[0].mathTimeLimit, 5)
        XCTAssertEqual(restored.settings.typingCodeLength, 4)
        // An older installation has no new keys; defaults remain 8 / 30 / 10.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any])
        var settings = try XCTUnwrap(object["settings"] as? [String: Any])
        for key in ["typingCodeLength", "typingTimeLimit", "mathTimeLimit"] { settings.removeValue(forKey: key) }
        object["settings"] = settings
        let old = try JSONDecoder().decode(SavedState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(old.settings.typingCodeLength)
        XCTAssertNil(old.settings.typingTimeLimit)
        XCTAssertNil(old.settings.mathTimeLimit)
        state.settings.typingCodeLength = 3; XCTAssertThrowsError(try state.validated())
        state.settings.typingCodeLength = 11; XCTAssertThrowsError(try state.validated())
        state.settings.typingCodeLength = 4
        state.settings.typingTimeLimit = 14; XCTAssertThrowsError(try state.validated())
        state.settings.typingTimeLimit = 31; XCTAssertThrowsError(try state.validated())
        state.settings.typingTimeLimit = 15
        state.alarms[0].mathTimeLimit = 4; XCTAssertThrowsError(try state.validated())
        state.alarms[0].mathTimeLimit = 13; XCTAssertThrowsError(try state.validated())
    }
    func testFailedUnlockPreservesChallengeEvenWhileRecoveryIsScheduled() throws {
        let start = Date(timeIntervalSince1970: 1000)
        var alarm = AlarmRecord(target: start, isTimer: true, ringtoneID: "classic-beep", soundFilename: "classic-beep.wav", soundName: "Classic Beep", typing: false, mathCount: 3)
        let recovery = UUID()
        alarm.challengeAlarmIDs = [recovery]
        let result = AlarmReconciliation.reconcile([alarm], systemIDs: [recovery], stoppedIDs: [], now: start.addingTimeInterval(1))
        XCTAssertEqual(result.first?.status, .needsChallenge)
        XCTAssertEqual(result.first?.nativeAlarmIDs, [alarm.id, recovery])
        let dates = AlarmRecovery.dates(after: start)
        XCTAssertEqual(dates.map { $0.timeIntervalSince(start) }, [20, 40, 60])
        XCTAssertEqual(Set(dates).count, dates.count)
        XCTAssertTrue(dates.allSatisfy { $0 > start })
    }

    func testWeeklyAlarmsChooseSelectedDaysAndRejectInvalidDays() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Manila")!
        let monday = calendar.date(from: DateComponents(year: 2026, month: 11, day: 9, hour: 8))!
        let next = try AlarmRoutine.next(hour: 7, minute: 0, days: [2,4,6], now: monday, calendar: calendar)
        XCTAssertEqual(calendar.component(.weekday, from: next), 4)
        XCTAssertEqual(calendar.component(.hour, from: next), 7)
        let daily = try AlarmRoutine.next(hour: 7, minute: 0, days: Array(1...7), now: monday, calendar: calendar)
        XCTAssertEqual(calendar.component(.weekday, from: daily), 3)
        XCTAssertEqual(AlarmRoutine.summary([2,3,4,5,6]), "Weekdays")
        XCTAssertEqual(AlarmRoutine.summary([]), "Once")
        XCTAssertThrowsError(try AlarmRoutine.next(hour: 7, minute: 0, days: [0], now: monday))
        XCTAssertThrowsError(try AlarmRoutine.next(hour: 7, minute: 0, days: [2,2], now: monday))
    }
    func testSavedOneShotIsRetainedAndDisabledWhileFinishedTimerIsRemoved() throws {
        let now = Date()
        var saved = AlarmRecord(target: now.addingTimeInterval(-30), isTimer: false, ringtoneID: "classic-beep", soundFilename: "classic-beep.wav", soundName: "Classic Beep", typing: false, mathCount: 0)
        saved.name = "Morning routine"; saved.repeatDays = []; saved.enabled = true
        var timer = saved; timer.id = UUID(); timer.isTimer = true
        let result = AlarmReconciliation.reconcile([saved, timer], systemIDs: [], stoppedIDs: [], now: now)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].name, "Morning routine")
        XCTAssertFalse(result[0].isEnabled)
        var state = SavedState(); state.alarms = result
        XCTAssertEqual(try JSONDecoder().decode(SavedState.self, from: JSONEncoder().encode(state)).validated(), state)
    }

    func testRecurringAlarmAdvancesOnlyWhenSystemStillOwnsItsSchedule() {
        let now = Date()
        var alarm = AlarmRecord(target: now.addingTimeInterval(-60), isTimer: false, ringtoneID: "classic-beep", soundFilename: "classic-beep.wav", soundName: "Classic Beep", typing: false, mathCount: 0)
        alarm.repeatDays = Array(1...7); alarm.clockHour = 7; alarm.clockMinute = 0
        let active = AlarmReconciliation.reconcile([alarm], systemIDs: [alarm.id], stoppedIDs: [], now: now, alertingIDs: [alarm.id])
        XCTAssertEqual(active[0].target, alarm.target)
        let next = AlarmReconciliation.reconcile([alarm], systemIDs: [alarm.id], stoppedIDs: [], now: now)
        XCTAssertGreaterThan(next[0].target, now)
        let missing = AlarmReconciliation.reconcile([alarm], systemIDs: [], stoppedIDs: [], now: now)
        XCTAssertEqual(missing[0].status, .notScheduled)
        XCTAssertTrue(missing[0].isEnabled)
    }

    func testExactDuplicateCopiesDefinitionButNeverSharesNativeOwnership() throws {
        let now = Date()
        var alarm = AlarmRecord(target: now.addingTimeInterval(-100), isTimer: false, ringtoneID: "siren", soundFilename: "siren.wav", soundName: "Siren", typing: true, mathCount: 7)
        alarm.name = ""; alarm.enabled = false; alarm.engine = "systemAlarm"
        alarm.repeatDays = [2,4,6]; alarm.clockHour = 7; alarm.clockMinute = 15
        alarm.typingCodeLength = 10; alarm.typingTimeLimit = 15; alarm.mathTimeLimit = 12
        alarm.soundLevel = 0.6; alarm.gradualVolume = true; alarm.challengeAlarmIDs = [UUID()]
        let duplicate = try alarm.duplicated(now: now)
        XCTAssertNotEqual(duplicate.id, alarm.id)
        XCTAssertEqual(duplicate.name, "")
        XCTAssertEqual(duplicate.displayName, "")
        XCTAssertEqual(duplicate.accessibleName, "Alarm")
        XCTAssertEqual(duplicate.engine, "systemAlarm")
        XCTAssertEqual(duplicate.enabled, false)
        XCTAssertEqual(duplicate.mathCount, 7)
        XCTAssertEqual(duplicate.typingCodeLength, 10)
        XCTAssertEqual(duplicate.typingTimeLimit, 15)
        XCTAssertEqual(duplicate.mathTimeLimit, 12)
        XCTAssertEqual(duplicate.soundLevel, 0.6)
        XCTAssertEqual(duplicate.gradualVolume, true)
        XCTAssertEqual(duplicate.days, alarm.days)
        XCTAssertNil(duplicate.challengeAlarmIDs)
        XCTAssertGreaterThan(duplicate.target, now)
        var state = SavedState(); state.alarms = [alarm, duplicate]
        XCTAssertEqual(try JSONDecoder().decode(SavedState.self, from: JSONEncoder().encode(state)).validated(), state)
    }
    func testRemovedAudioPreferenceDecodesForSystemMigrationWithoutLosingRecords() throws {
        let now = Date()
        var alarm = AlarmRecord(target: now.addingTimeInterval(30), isTimer: true, ringtoneID: "siren", soundFilename: "siren.wav", soundName: "Siren", typing: false, mathCount: 0)
        alarm.engine = "continuousAudio"
        var state = SavedState(); state.alarms = [alarm]
        let decoded = try JSONDecoder().decode(SavedState.self, from: JSONEncoder().encode(state)).validated()
        XCTAssertTrue(decoded.alarms[0].requiresSystemMigration)
        let pending = AlarmReconciliation.reconcile(decoded.alarms, systemIDs: [], stoppedIDs: [], now: now.addingTimeInterval(60))
        XCTAssertEqual(pending, [alarm]) // Migration owns the record until AlarmKit accepts it.
        var migrated = alarm; migrated.engine = nil
        XCTAssertFalse(migrated.requiresSystemMigration)
        let installed = AlarmReconciliation.reconcile([migrated], systemIDs: [alarm.id], stoppedIDs: [], now: now)
        XCTAssertEqual(installed[0].status, .scheduled)
    }
    func testTimerDuplicateRestartsDefinitionWithIndependentAlertOwnership() throws {
        let now = Date()
        var timer = AlarmRecord(target: now.addingTimeInterval(40), isTimer: true, ringtoneID: "siren", soundFilename: "siren.wav", soundName: "Siren", typing: true, mathCount: 2)
        timer.durationSeconds = 1800; timer.soundLevel = 0.6; timer.gradualVolume = true
        timer.challengeAlarmIDs = [UUID()]
        let copy = try timer.duplicated(now: now)
        XCTAssertNotEqual(copy.id, timer.id)
        XCTAssertEqual(copy.target, now.addingTimeInterval(1800))
        XCTAssertEqual(copy.durationSeconds, 1800)
        XCTAssertEqual(copy.mathCount, 2); XCTAssertTrue(copy.typing)
        XCTAssertEqual(copy.soundLevel, 0.6); XCTAssertEqual(copy.gradualVolume, true)
        XCTAssertNil(copy.challengeAlarmIDs)
        XCTAssertEqual(copy.accessibleName, "Timer")
        var state = SavedState(); state.alarms = [timer, copy]
        XCTAssertNoThrow(try state.validated())
        state.alarms[0].durationSeconds = 0
        XCTAssertThrowsError(try state.validated())
    }
    func testListOrderFollowsDisplayedTimeRatherThanNextOccurrence() throws {
        let now = Date()
        var nine = AlarmRecord(target: now, isTimer: false, ringtoneID: "siren", soundFilename: "siren.wav", soundName: "Siren", typing: false, mathCount: 0)
        nine.clockHour = 9
        nine.clockMinute = 0
        var four = nine
        four.id = UUID()
        four.target = now.addingTimeInterval(86_400)
        four.clockHour = 4
        let copy = try four.duplicated(now: now)
        var timer = nine
        timer.id = UUID()
        timer.isTimer = true
        let records = [nine, four, copy, timer]
        XCTAssertEqual(AlarmRecord.listOrder(records, timers: false).map(\.id), [four.id, copy.id, nine.id])
        XCTAssertEqual(AlarmRecord.listOrder(records, timers: true).map(\.id), [timer.id])
    }

    func testPrimaryAndRecoveryAlertsQueueOneSessionForEachAlarm() throws {
        let now = Date()
        var first = AlarmRecord(target: now, isTimer: false, ringtoneID: "siren", soundFilename: "siren.wav", soundName: "Siren", typing: true, mathCount: 0)
        first.nativePrimaryID = UUID()
        first.challengeAlarmIDs = [UUID(), UUID()]
        let oldAlerts = Set(first.nativeAlarmIDs)
        let detected = AlarmReconciliation.reconcile([first], systemIDs: oldAlerts, stoppedIDs: [], now: now, alertingIDs: oldAlerts)
        XCTAssertEqual(detected.map(\.status), [.needsChallenge])
        XCTAssertEqual(AlarmReconciliation.nextPending(detected, savedOwner: nil, alertingIDs: oldAlerts)?.id, first.id)

        var copy = try first.duplicated(now: now)
        XCTAssertNil(copy.nativePrimaryID)
        XCTAssertNil(copy.challengeAlarmIDs)
        copy.target = now.addingTimeInterval(-60)
        copy.nativePrimaryID = UUID()
        let bothAlerts = oldAlerts.union(copy.nativeAlarmIDs)
        let queued = AlarmReconciliation.reconcile(detected + [copy], systemIDs: bothAlerts, stoppedIDs: [], now: now, alertingIDs: bothAlerts)
        XCTAssertEqual(AlarmReconciliation.nextPending(queued, savedOwner: first.id, alertingIDs: bothAlerts)?.id, first.id)

        var rearmed = first
        rearmed.target = now.addingTimeInterval(86_400)
        rearmed.nativePrimaryID = UUID()
        rearmed.challengeAlarmIDs = nil
        let afterCompletion = AlarmReconciliation.reconcile([rearmed, queued[1]], systemIDs: bothAlerts.union(rearmed.nativeAlarmIDs),
                                                             stoppedIDs: [], now: now, alertingIDs: bothAlerts)
        XCTAssertEqual(afterCompletion.first?.status, .scheduled)
        XCTAssertEqual(AlarmReconciliation.nextPending(afterCompletion, savedOwner: nil, alertingIDs: bothAlerts)?.id, copy.id)
        XCTAssertNil(AlarmReconciliation.nextPending([rearmed], savedOwner: nil, alertingIDs: oldAlerts))
    }

    func testUnscheduledAlarmCannotCreateWakeTestsJustByPassingItsTime() {
        let now = Date()
        let alarm = AlarmRecord(target: now.addingTimeInterval(-60), isTimer: false, ringtoneID: "siren",
                                soundFilename: "siren.wav", soundName: "Siren", typing: true, mathCount: 0, status: .notScheduled)
        let records = AlarmReconciliation.reconcile([alarm], systemIDs: [], stoppedIDs: [], now: now)
        XCTAssertEqual(records.first?.status, .notScheduled)
        XCTAssertNil(AlarmReconciliation.nextPending(records, savedOwner: nil, alertingIDs: []))
    }

    func testSystemRecoveryKeepsTimerUntilTestsCompleteAfterUnsuccessfulUnlock() {
        let now = Date()
        var timer = AlarmRecord(target: now.addingTimeInterval(-30), isTimer: true, ringtoneID: "siren", soundFilename: "siren.wav", soundName: "Siren", typing: false, mathCount: 2)
        let backup = UUID(); timer.challengeAlarmIDs = [backup]
        let stopped = AlarmReconciliation.reconcile([timer], systemIDs: [backup], stoppedIDs: [timer.id], now: now)
        XCTAssertEqual(stopped.count, 1)
        XCTAssertEqual(stopped[0].status, .needsChallenge)
        XCTAssertEqual(stopped[0].challengeAlarmIDs, [backup])
        let later = AlarmReconciliation.reconcile(stopped, systemIDs: [backup], stoppedIDs: [], now: now.addingTimeInterval(15), alertingIDs: [backup])
        XCTAssertEqual(later[0].status, .needsChallenge)
        XCTAssertEqual(later[0].id, timer.id)
    }
}

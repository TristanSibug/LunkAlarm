# LunkAlarm 2.0.2 — iOS Alarm Timing and Cleaner Alarm Cards

This patch adds safeguards against early one-time alarms on iPhone and makes repeat schedules easier to read.

### What's changed on iOS

- LunkAlarm checks that iOS accepted the requested time when you save a one-time alarm.
- When the app refreshes, it clears outdated alerts and tries to repair one-time alarms whose system schedule differs from the saved time.
- Early alerts no longer start wake-up tests before a one-time alarm is due.
- One-time alarm cards leave the repeat area blank. Repeating alarms show only the selected days, such as **Tue · Fri**, or **Daily** for all seven days.

Open LunkAlarm once after updating so it can check your saved alarms.

### Downloads

- **iOS 26 or later** · Sign and install `LunkAlarm-iOS-2.0.2-unsigned.ipa` using your usual sideloading method.
- **Android 8.0 or later** · Install `LunkAlarm-Android-2.0.2.apk` over your signed 2.0.1 installation. Android functionality is unchanged.
- **Website** · [Open LunkAlarm in your browser](https://alarm.tjesibug.online).

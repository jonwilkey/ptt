# Phones

Add or replace a family phone, and run the release device tests. Hand the person
[../how-to-use.md](../how-to-use.md) (one printed page) when their phone is done.

Commands run on the server as in [operations.md](operations.md) ("Conventions"). Define `dc` first
(`dc: command not found` means it is not defined in this shell):

```sh
ssh <parent>@ptt-prod                   # from a machine on the tailnet
dc() { sudo docker compose -f /opt/ptt/compose.yaml "$@"; }
```

## Add or replace a phone

Before you start, `scripts/doctor.sh` exits 0 (no FAIL; every WARN or SKIP has a known reason,
see [../setup.md](../setup.md) section 8). To publish an android release, see
[operations.md](operations.md) "Android release".

1. Get the signed release APK. The server serves the APK only to enrolled phones, so a new phone
   takes it from the GitHub Release. Download `ptt-<version>.apk` and its `.sha256` file to a
   computer and check it with `sha256sum -c`.
2. If the phone already has Family PTT (a hand-me-down, or a phone being re-enrolled), uninstall it
   first (Settings, Apps, Family PTT, Uninstall). Its device key is lost on uninstall. Remove the
   device it replaces from an admin phone (Settings, Devices, Remove), which takes it off the signed
   roster. Without an admin phone at hand, `dc exec pttd /pttd admin revoke <device-id>` (ids from
   `admin devices`) revokes only its token. See [operations.md](operations.md) "Lost or stolen
   phone".
3. Get the APK on the phone (cable copy, or open the Release page in its browser) and open it. Allow
   "Install unknown apps" for the app you opened it from when asked.
4. Open Family PTT. On "Set up this phone", enter "Phone name", tap "Scan QR code", and scan. On an
   admin phone open Settings: Add device. Choose "A new person" (enter "Their name"; switch on "Make
   them an admin" for a parent) or "Another phone for someone in the family" ("Whose phone is it?").
   Tap "Show QR code". The code works for one phone and for 24 hours; leaving the screen cancels it.
   Stay on the Add device screen until "Added <name>'s phone" appears.
   - If the phone shows "Waiting for an admin to approve this phone", tap "Check now". "Start over"
     forgets the setup and needs a new QR.
5. Tap Setup (it reads "Setup, needs attention" until done). For every row that is not OK, tap
   "Open settings", fix, and come back. The list rechecks. If Android refuses a permission as a
   restricted setting (Android 13 and later restrict some permissions for apps installed from an
   APK file), open Settings, Apps, Family PTT, the three-dot menu, "Allow restricted settings",
   confirm, and try the row again. Rows, in order:
   - Notifications: allow.
   - Notifications on the lock screen: allow this app's notifications on the lock screen (the app can
     only guess, so check it by hand).
   - Microphone: allow.
   - Full-screen alerts: allow.
   - Do Not Disturb access: grant it.
   - Urgent pages ignore Do Not Disturb: if it stays red after the grant, turn on Override Do Not
     Disturb for urgent pages in the setting that opens.
   - Ignore battery optimizations: allow.
   - Manufacturer background settings: informational. On Pixels there is nothing to do.
   - Install unknown apps: allow (needed for self-updates).
   - Phone calls: tap Allow (answering a call page places the call).
   - SMS: tap Allow (a text page sends its message as an SMS).
   - Foreground service types: informational.
6. Add the widget: long-press the home screen, Widgets, "Family PTT". Check that its row for the
   other people shows Page and Urgent.
7. At the bottom of the Setup screen, under "Test alert", tap "Test normal page" and lock the phone
   before the countdown ends. Check that it rings and that tapping the notification answers on the
   locked phone. Repeat with "Test urgent page". It must show the full-screen Answer.
8. Page another family member from the widget, answer on their phone, talk both ways, End.
9. Give the person [../how-to-use.md](../how-to-use.md).

Check on the server:

- `dc exec pttd /pttd admin devices` lists the phone (columns ID, PERSON, ADMIN, NAME, VERSION, LAST
  SEEN, REVOKED) with the right person and ADMIN, and not REVOKED. `dc exec pttd /pttd admin status`
  shows the version, 0 active pages and `app latest: <version>`.
- Next day, the hourly phone heartbeat (`ptt-phones` in Healthchecks) is green. A failing ping lists
  a person, device and reason; see [operations.md](operations.md) "A phone is reported by
  ptt-phones".

## Self-update check

After an android release, phones update within a day or on the next app start. Tapping "Update" on
the "Update required" screen, or on the "Update ready" notification, updates at once. Pass when the
VERSION column of `admin devices` shows the new version and the phone kept its enrollment, with no
re-install. Home shows the installed version and a "Check for update" button that runs the check
at once, ignoring the 6-hour limit, and opens the install prompt directly, like the "Update
required" button; use it when the daily update has failed.

## Release device tests

Run these on both phone models before a release that touches alerting, answering or audio
([../spec.md](../spec.md) "Testing"). Use the release APK. Package name for adb: `com.example.ptt`.
Time with a stopwatch on video (phone camera at 60 fps, both phones in frame) so the times are
measured, not remembered. The "Pass (spec)" line of each test is the checkbox from `docs/spec.md`
(Release acceptance targets), verbatim. "Measured as" lines are this runbook's method, not spec.

For the adb steps, enable USB debugging in Developer options on each phone, and turn it off again
after the tests.

### 1. Page to a sleeping phone alerts within 5 s (19 of 20)

Pass (spec): A page to an idle phone in Doze starts alerting within 5 s in at least 19 of 20 tries.

Measured as: receiver plugged in via adb, screen off. Run `adb shell dumpsys battery unplug` (a
charging phone leaves Doze), then `adb shell dumpsys deviceidle force-idle`, confirm with
`adb shell dumpsys deviceidle get deep` (IDLE), then page it from the other phone with Page. Time from the tap to ringing. 20 tries per receiving model, re-forcing idle each time. Repeat
20 tries with `adb shell am set-standby-bucket com.example.ptt restricted`.

Restore each phone afterwards:

```
adb shell dumpsys deviceidle unforce
adb shell dumpsys battery reset
adb shell am set-standby-bucket com.example.ptt active
adb shell am get-standby-bucket com.example.ptt
```

The last command should print `10` (active).

### 2. Urgent audible at max volume with silent mode and DND on

Pass (spec): Urgent pages are audible at max volume with silent mode and DND on.

Measured as: set silent mode and then Do Not Disturb on, phone locked. Send Urgent from the other
phone, 3 tries per model; it should ring audibly each time, with the full-screen Answer. Check also
with vibrate mode.

### 3. An alert never stops before it is answered, acknowledged or cancelled

Pass (spec): An alert never stops before it is answered, acknowledged, or cancelled (normal: until
15 min).

Measured as: page normal and leave it unanswered, phone locked. It should ring continuously until 15
minutes, then become "Missed page from <name>". Repeat with Urgent and leave it unanswered for
20 minutes (past the 15 minutes of a normal page): it must not stop on its own. Tapping Acknowledged
or cancelling from the sender must stop it. Once per model.

### 4. Sender sees Acknowledged within 3 s

Pass (spec): The sender sees Acknowledged within 3 s of the receiver tapping it.

Measured as: page; the receiver taps Acknowledged. Time to the word "Acknowledged" on the sender.
10 tries per model.

### 5. One tap from the notification to the talk screen, locked phone included

Pass (spec): The receiver reaches the talk screen in one tap from the notification, including on a
locked phone.

Measured as: page a phone that is (a) unlocked, (b) locked with the screen on, (c) locked with the
screen off, (d) an urgent page (full-screen Answer). 3 tries per case and model.

### 6. Answer reaches the sender within 3 s on cellular

Pass (spec): The answer reaches the sender within 3 s on cellular.

Measured as: turn Wi-Fi off on both phones. Page; the receiver answers. Time to "Answered" on the
sender. 10 tries per model.

### 7. Mouth-to-ear delay under 700 ms on LTE (two phones in the Seattle area)

Pass (spec): Live voice mouth-to-ear delay under 700 ms on LTE between two Seattle-area phones.

Measured as: both phones on cellular. Film both phones with a loud clap near the talker (240 fps if
possible). Delay is the frame gap between the clap on the talker and its sound on the listener,
minus the speaker's own latency. 10 claps; compare the median with 700 ms. The spec sets no
per-clap cap.

### 8. No duplicate pages after forced retries

Pass (spec): No duplicate pages after forced retries.

Measured as: page, then force retries: turn airplane mode on for 5 s right after tapping Page, then
off; repeat 5 times. The receiver should see exactly one ringing page each time and `admin status`
shows 0 active pages afterwards.

### 9. No audio or page record remains after a session

Pass (spec): After a session ends, no audio or page record remains on either phone or on the server.

Measured as, after a talk ends and End is tapped:

- Server: `dc exec pttd /pttd admin status` shows 0 active sessions and 0 active pages. A tombstone
  with just the page ID may remain up to 24 h; no command lists page rows (gap).
- Release build phone: `adb shell run-as` does not work on release builds, and the manifest sets
  `allowBackup="false"`, so `adb backup` is ruled out too. A release build only allows the Settings
  check: Settings, Apps, Family PTT, Storage shows "Cache" at 0 after the session (clear it first to
  compare).
- File-level check: install a debug build on a spare phone, enroll it, run a session, then
  `adb shell run-as com.example.ptt find files cache -type f` and confirm no audio files. Afterwards
  remove the debug spare phone: Settings, Devices, revoke it, or `admin revoke <device-id>`.

### 10. Idle battery under 1% per day

Pass (spec): Idle battery drain from the app under 1% per day (Android battery usage screen).

Measured as: both phones fully charged, app set up, otherwise idle, for 24 h. Settings, Battery,
Battery usage shows Family PTT under 1%.

### 11. Call back and Open message on a locked phone

Spec (Testing, device tests; not an acceptance target): Call and text pages, normal and urgent, to
a locked phone: Call back places the call after the unlock, and Open message opens the thread with
the sender in the default SMS app; the sent text appears in the sender's own thread. The sender's
side of a text page is test 12.

Before you start: both phones' numbers are set on the admin screen (signed roster), and the sender
runs a release with the Talk/Call/Text chooser.

Measured as, per model, with the receiver locked (screen off) unless a case says otherwise:

- [ ] Normal call page: the notification reads "<name> wants a call back". Tap it (or its
  **Call back** button): Android asks to unlock; after the unlock the call to the sender is placed
  with no further tap, the alert stops, and the sender's status screen shows "<name> is calling you".
- [ ] Urgent call page: the full-screen screen shows "<name> wants a call back" and **Call back**;
  the same unlock, call and stop follow.
- [ ] Normal and urgent text page: "<name> sent you a text" and **Open message**; after the unlock the
  default SMS app opens on the thread with the sender, and the sender sees "<name> opened your text".
- [ ] Unlocked phone: the tap goes straight to the dialer or SMS app (no unlock prompt).
- [ ] Cancel the unlock (Back on the PIN screen): nothing is sent, the page keeps ringing, and the
  sender still sees it as not answered. Tapping again offers the unlock again.
- [ ] Page ends while the PIN screen is up: tap Call back, then have the sender press End before you
  unlock. After the unlock no call is placed and no answer is sent; "Page cancelled" (or, for a
  missed page, "Missed call request from <name>") stays.
- [ ] Without `CALL_PHONE` (Settings, Apps, Family PTT, Permissions, Phone, Don't allow): Call back
  opens the dialer with the sender's number filled in, and the call is not placed until you press
  call. The setup checklist's Phone calls row is red and the widget shows the warning badge.
- [ ] Missed call page (normal, left 15 min): "Missed call request from <name>" stays; tapping it
  asks to unlock, then places the call (or opens the prefilled dialer). A missed text page reads
  "Missed text from <name>" and opens the thread.
- [ ] Restricted settings: on a phone where Family PTT was installed by opening the APK file, tap
  **Allow** on the checklist's Phone calls row and record here whether Android showed the permission
  dialog or refused at once (the row then says it was restricted). If restricted, follow the row's
  text (Open settings, the menu at the top right, Allow restricted settings, then Permissions, Phone,
  Allow) and record that the row turns green.
  Pixel model A: ______  Pixel model B: ______

Perf: the "one tap from the notification" target (test 5) is now an unlock and then a handoff. On
each Pixel, time from the tap on a locked phone's call notification (PIN entry included, typed at
a steady pace) to the dialer's in-call screen, 3 tries, and record it next to test 5's tap to talk
screen time:

| Model | Test 5: tap to talk screen | Tap to dialer (call page) |
| --- | --- | --- |
| Pixel model A | | |
| Pixel model B | | |

### 12. Sending a text page

Spec (Testing, device tests; not an acceptance target): the sent text appears in the sender's own
thread. Spec "Call and text pages": the SMS goes first, from the sender's own number on the default
SMS subscription; if it fails, the screen shows the error and no page is sent.

Before you start: both phones' numbers are set on the admin screen (signed roster), and the
sender's setup checklist SMS row is green.

Measured as, per model (each phone in turn as the sender):

- [ ] Normal text page: Page, Text, type a message, Send. The compose screen closes and the status
  screen shows "Text page to <name>". The receiver gets the SMS (it may land just after the page)
  and the notification "<name> sent you a text"; Open message lands in that same thread, and the
  sender's status screen shows "<name> opened your text" and closes.
- [ ] Urgent text page from the widget (locked sender): the widget asks to unlock first, then the
  chooser, then the compose screen. The receiver gets the urgent full-screen screen with
  **Open message**.
- [ ] Sender's own thread: open the sender's SMS app; the message shows in its thread with the
  receiver, as sent.
- [ ] Long message (over 160 characters, or 70 with an emoji): it arrives whole, and the page is
  sent only after it went.
- [ ] SMS failure: turn on airplane mode on the sender (Wi-Fi off), Text, Send. The screen shows
  "The text was not sent: ..." and keeps the message; the receiver gets no page. Turn airplane
  mode off and Send again: the text and the page go.
- [ ] Without `SEND_SMS` (Settings, Apps, Family PTT, Permissions, SMS, Don't allow): Send says to
  allow SMS in Setup and sends nothing. The setup checklist's SMS row is red and the widget shows
  the warning badge.
- [ ] Restricted settings: on a phone where Family PTT was installed by opening the APK file, tap
  **Allow** on the checklist's SMS row and record whether Android showed the permission dialog or
  refused at once (the row then says it was restricted). If restricted, follow the row's text
  (Open settings, the menu at the top right, Allow restricted settings, then Permissions, SMS,
  Allow) and record that the row turns green.
  Pixel model A: ______  Pixel model B: ______

### Manual items not covered by a target

- [ ] Bluetooth headset connected and disconnected in the middle of a session: audio moves and talk
  continues.
- [ ] Silent, vibrate and Do Not Disturb modes with a normal page (target 2 covers urgent).
- [ ] Page from the widget with the app swiped away from Recents.
- [ ] 300 ms delay and 5% frame loss: the spec's impairment setting exists only in debug builds, so
  this is run on a debug build on a spare phone, not on the release APK. Set it with
  `adb shell am broadcast -a com.example.ptt.debug.IMPAIR -n com.example.ptt/.net.ImpairmentReceiver --ei delay_ms 300 --ei loss_pct 5`
  and clear it with the same command using `--ei delay_ms 0 --ei loss_pct 0`.

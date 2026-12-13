# Emulator runbook

A fast local loop for checking an app change on an Android emulator against a local `pttd` with fake
FCM. It is built for an agent that drives the device over adb (UI tree and screenshots) but works by
hand too. Scripts: `scripts/emulator.sh`, `scripts/dev-server.sh`, `scripts/emulator-smoke.sh`; each
prints its commands with `--help`. State lives in `.scratch/` (gitignored).

## One-time setup

1. `/dev/kvm` must be readable and writable. If not: `sudo usermod -aG kvm $USER`, then `wsl --shutdown`
   from Windows and reopen the shell.
2. `scripts/emulator.sh setup` installs the SDK `emulator` and the API 36 `google_apis` x86_64 system
   image, and creates the AVD `ptt-a` (pixel_7, 2048 MB RAM, hardware keyboard). It is idempotent.

Why API 36 and headless: the machine has no X libraries for the windowed emulator, so it runs with
`-no-window -gpu swiftshader_indirect`. The API 37 image does not work headless (SurfaceFlinger
crash-loops and `screencap` prints an assertion instead of a PNG), so the AVD uses API 36.

## The daily loop

1. Build the APK first, in `android/`: `./gradlew :app:assembleDebug` (see Memory below).
2. `scripts/dev-server.sh start` (add `--fresh` to wipe the database). It builds `pttd`, starts it on
   `localhost:8080` with fake FCM and waits for `/healthz`.
3. `scripts/emulator.sh start` boots the AVD (about 20 s) and runs `adb reverse tcp:8080 tcp:8080`, so the
   app's `http://localhost:8080` reaches the host. Then `scripts/emulator.sh install` and `launch`
   (`install` takes an optional APK path, default `android/app/build/outputs/apk/debug/app-debug.apk`;
   `reset-app` clears the app's data and re-grants the notification permission).
4. Enroll: `scripts/dev-server.sh bootstrap admin` writes the `pttenroll1:` line to
   `.scratch/dev-server/enroll-admin.txt` (it refuses once an admin exists; use `start --fresh`). In the app,
   `emulator.sh tap "Pasted QR text (debug)"`, `emulator.sh type "$(cat .scratch/dev-server/enroll-admin.txt)"`,
   `adb shell input keyevent KEYCODE_BACK` to hide the keyboard, then `emulator.sh tap "Enroll from pasted text"`
   and `emulator.sh wait-text "Roster version: 1"`.
5. Fake pages: `emulator.sh push type=debug_page level=urgent from_name=Mom page_id=<uuid>`, then
   `emulator.sh notifications` (tag, channel, importance, fullscreen yes/no). `push type=page_cancel
   page_id=<uuid> reason=missed` does not remove the notification: it replaces it with a `page_status`
   "Missed page" one with the same tag. See android/README.md, "Testing alerts without Firebase".
6. Look at the app: `emulator.sh ui` lists text and content descriptions with centre coordinates and
   `[click]`; `tap <text>` taps a node found by exact text (exit 1 listing visible texts if absent or
   ambiguous, `--first` to take the first); `wait-text <text> [secs]`; `shot out.png` takes a screenshot.
   Never use fixed coordinates: the layout shifts (for example after typing). `type` handles only ASCII
   and cannot enter a literal `%s` (adb turns it into a space).
7. `dev-server.sh logs [n]`, `status` and `fake-fcm` (recorded fake pushes from the server) help when something
   does not arrive.
8. Done: `scripts/emulator.sh stop` and `scripts/dev-server.sh stop`.

Screens with FLAG_SECURE (loading, enrollment, Settings > Add device) capture as black screenshots. Use
`ui` for those; it still works. Password fields are shown as `<hidden>`.

## Smoke test

`PTT_APK=<path> scripts/emulator-smoke.sh [--keep-server]` runs the whole path on a fresh database:
install, reset, enroll through the UI, fake urgent page (full-screen intent present), cancel (urgent
notification replaced by the missed status), screenshot to `.scratch/emulator/smoke-*.png`. It prints one
PASS or FAIL line per step with seconds and exits 0 only if all pass. A cold run takes about 40 s, a warm
one (emulator already booted) about 16 s. It leaves the emulator running and stops the server unless
`--keep-server`.

## Memory rules

The WSL VM has 16 GB, and a Gradle build is the big consumer.

- Build the APK before starting the emulator, and stop Gradle daemons (`scripts/stop-daemons.sh`).
- One emulator at a time by default (about 2 GB each). Never run a Gradle build alongside two emulators.
- `emulator.sh start` warns when less than 4 GB is available.
- `emulator.sh stop` when done; the emulator outlives the shell.

## What the emulator cannot verify

Doze and battery timing, Do Not Disturb and silent mode on real phones, cellular networks, real latency,
battery cost and real audio. Run the "Release device tests" in [phones.md](phones.md) before a release
that touches alerting, answering or audio.

## Two emulators

A sender-to-receiver test (a page from A rings B) needs a second AVD and a second enrolled device. Check
free memory first (two emulators take about 4 GB) and build the APK before starting either.

1. `scripts/emulator.sh setup ptt-b`, then start both AVDs and address each with `ANDROID_SERIAL`
   (`emulator-5554`, `emulator-5556`). Enroll A as the bootstrap admin as above.
2. On A, open the admin's Add device screen for the new person. It is FLAG_SECURE, so `emulator.sh shot` is
   black, but the emulator console captures its own framebuffer:
   `adb -s emulator-5554 emu screenrecord screenshot <png>`. Decode the QR in that PNG (for example with
   the zxing `core` jar already in `~/.gradle/caches`) to get the `pttenroll1:` line, and enroll B by
   pasting it as in step 4 of the daily loop. Delete the PNG and the decoded line afterwards.
3. Debug builds have no Firebase, so neither device registers an FCM token, and the server ends a page at
   once when nobody can be reached. On the dev database only, give each device a placeholder `fcm_token`.
   The server then records every push in fake FCM (`dev-server.sh fake-fcm`, `/internal/fake-fcm`).
4. Relay each recorded push to the emulator whose device it names, as a `FakePushReceiver` broadcast
   (`ANDROID_SERIAL=<serial> emulator.sh push key=value...`, every field of the push's data map). Pages
   then take the real signed-envelope path, including `delivered` and `page_answered`. There is no relay
   script in `scripts/` yet; a short loop that polls `/internal/fake-fcm` and remembers what it has sent
   is enough.

Emulator-to-emulator voice calls to the console numbers (+1555521xxxx) can drop after a few seconds, so a
call handoff is checked by the dial intent (logcat), not by the other emulator ringing. SMS between the two
emulators reports "Success" on the sender but never reaches the receiver's modem; inject the same text on
the receiver from its console (`adb -s <serial> emu sms send <sender number> <text>`) and leave real
delivery to the phones.md device tests.

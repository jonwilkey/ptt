# Family rollout (Milestone 7)

Move every family phone from a debug or locally signed build onto the signed release APK, with both
parents as admins, then prove the release acceptance targets in [../spec.md](../spec.md) ("Testing").
Hand the family [../how-to-use.md](../how-to-use.md) (one printed page) when their phone is done.

The old builds cannot be updated in place (the signature differs), and device keys are lost on
uninstall, so the plan is: reset the family once, uninstall on every phone, install the release APK,
re-enroll. Commands run on the server as in [operations.md](operations.md) ("Conventions"):

```sh
ssh <parent>@ptt-prod                   # from a machine on the tailnet
dc() { sudo docker compose -f /opt/ptt/compose.yaml "$@"; }
```

## a. Before

1. `scripts/doctor.sh` exits 0 (no FAIL; every WARN or SKIP has a known reason, see
   [../setup.md](../setup.md) section 8).
2. Publish the Android release (details: [operations.md](operations.md) "Android release",
   [../operations.md](../operations.md) "Publishing an APK"):
   - Merge, or confirm already merged, the android release-please PR. For 0.6.0 that is release PR
     #75. Before merging any release PR an admin closes and reopens it, so `ci` starts and the
     required checks report (ADR 0005). `scripts/pr-status.sh <pr>` shows its checks.
   - `android-release` runs `build` (environment `release`): approve it in the Actions UI. It signs
     the APK and checks the certificate and version code.
   - Then `attach` puts `ptt-<version>.apk` and `.sha256` on the GitHub Release, and `publish`
     (environment `production`) waits for a second approval and puts the APK on the server.
   - Confirm: the GitHub Release lists the two assets; `dc exec pttd /pttd admin status` shows
     `app latest: <version>`. The first phone's APK comes from the GitHub Release (the server only
     serves the APK to already enrolled phones).
3. Download `ptt-<version>.apk` from the Release to a computer, check it against the `.sha256` file
   (`sha256sum -c`), and have it ready to copy to each phone (cable or the phone's browser).

## b. Second admin's operator access

Both parents are admins of the family in the app (section d). They also need operator access. Each
item points at the existing procedure. Do them with the first admin present.

| Access | Procedure |
| --- | --- |
| Age key (decrypt secrets) | They create a key ([../setup.md](../setup.md) section 1) and send the public key to you. Add it to `.sops.yaml`, then `sops updatekeys <file>` for every file ([../setup.md](../setup.md) section 1; [../../infra/secrets/README.md](../../infra/secrets/README.md)). The re-encrypted files are committed through a PR |
| Tailscale SSH | In the Tailscale console (Users > Invite) invite them to the tailnet first. Then [../setup.md](../setup.md) 2.3: `TAILSCALE_ADMIN_LOGINS` and `scripts/tailscale-policy-sync.sh --apply`. Check their login is in the policy first |
| Server SSH key | Tofu ignores `user_data` changes on the running server (`infra/tofu/prod/main.tf`), so Ansible manages users. Add `{name, ssh_keys}` to `base_admin_users` in the `ANSIBLE_SITE_VARS` field (`sops edit infra/secrets/github.sops.yaml`; keep `infra/ansible/inventory/group_vars/prod/site.yml` in step). Push it: `scripts/gh-secrets-sync.sh --apply --only ANSIBLE_SITE_VARS`. Apply it: `gh workflow run infra.yml --ref main` and approve `ansible (site.yml)`, or `ansible-playbook -i inventory/prod.yml site.yml --tags base` ([../../infra/ansible/README.md](../../infra/ansible/README.md)). Also add them to `TOFU_ADMIN_USERS` so a rebuilt VPS creates them |
| GitHub admin and required reviewer | Add them first in the repo Settings > Collaborators > Add people (personal repo: a collaborator cannot be admin; the reviewer role only needs collaborator). Then [../setup.md](../setup.md) 4.1: `GITHUB_ADMIN_LOGINS`, then `scripts/github-configure.sh --apply` (it only sets the environment reviewers on `production` and `release`; `maintenance` has none) |
| Healthchecks team and email | [../setup.md](../setup.md) 2.5 ("Both admins take part"). After they add their email integration, run `scripts/healthchecks-sync.sh --apply` |
| Password-manager vault (keys) | Each admin stores their own `~/.config/sops/age/keys.txt` in their password manager ([../setup.md](../setup.md) section 1); the CI age key is saved per [../setup.md](../setup.md) 4.4 step 1. The keystore is in `github.sops.yaml`, which is encrypted to the admin age keys only, so with both admins as recipients either can recover it from sops |

Verify: before running `scripts/doctor.sh` they run `scripts/secrets-fill-local.sh` to create the
local config files. Then `scripts/doctor.sh` from their own machine shows 0 FAIL.

## c. Reset and first admin

Warning: `--reset` revokes every device. Every phone, including yours, must re-enroll. Do it only
when you are ready to do all phones in one sitting.

1. On the first admin's phone, uninstall the old debug build first (long-press the app, Uninstall).
2. On the server:

   ```sh
   dc exec pttd /pttd admin bootstrap --reset <parent>
   ```

   It prints a WARNING, then "Enrollment code for <parent> (valid 24h0m0s, single use)" and a QR.
3. Install the release APK on that phone (section d, steps 2 and 3) and scan the QR from the
   terminal. This phone is now the first admin.
4. `dc exec pttd /pttd admin devices` lists exactly one device, ADMIN yes.

## d. Per phone (repeat for each person)

Phones: a Pixel 10a and the older Pixel.

1. Uninstall the old Family PTT build (Settings, Apps, Family PTT, Uninstall). Skip on a new phone.
2. Get the APK on the phone (cable copy, or open the Release page in its browser) and open it.
   Allow "Install unknown apps" for the app you opened it from when asked.
3. Open Family PTT. On "Set up this phone", enter "Phone name", tap "Scan QR code", and scan.
   - First admin phone: the QR from section c.
   - Everyone else: on an admin phone open Settings: Add device. Choose "A new person" (enter
     "Their name"; switch on "Make them an admin" for the second parent) or "Another phone for
     someone in the family" ("Whose phone is it?"). Tap "Show QR code". The code works for one phone
     and for 24 hours; leaving the screen cancels it. Stay on the Add device screen until "Added
     <name>'s phone" appears.
   - If the phone shows "Waiting for an admin to approve this phone", tap "Check now"; "Start over"
     forgets the setup and needs a new QR.
4. Tap Setup (it reads "Setup, needs attention" until done). For every row that is not OK, tap
   "Open settings", fix, and come back; the list rechecks. Rows, in order:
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
   - Foreground service types: informational.
5. Add the widget: long-press the home screen, Widgets, "Family PTT". Check that its row for the
   other people shows Page and Urgent.
6. At the bottom of the Setup screen, under "Test alert", tap "Test normal page", lock the phone before the countdown ends, check it
   rings and that tapping the notification answers on the locked phone. Repeat with "Test urgent
   page": it must show the full-screen Answer.
7. Page another family member from the widget, answer on their phone, talk both ways, End.
8. Give the person [../how-to-use.md](../how-to-use.md).

| Person | Phone model | Admin | Checklist green | Widget | Test alert (both) | Two-way page |
| --- | --- | --- | --- | --- | --- | --- |
|  |  |  |  |  |  |  |
|  |  |  |  |  |  |  |
|  |  |  |  |  |  |  |

## e. After

- `dc exec pttd /pttd admin devices` lists every phone (columns ID, PERSON, ADMIN, NAME, VERSION,
  LAST SEEN, REVOKED) with the right people, both parents ADMIN, none REVOKED. `dc exec pttd /pttd
  admin status` shows the version, 0 active pages and `app latest: <version>`.
- Next day: the hourly phone heartbeat (`ptt-phones` in Healthchecks) should be green. A failing ping
  lists a person, device and reason; see [operations.md](operations.md) "A phone is reported by
  ptt-phones".
- Self-update test: possible once the release after 0.6.0 is published (merge its release PR as in
  section a). The phones update within a day or on the next app start; or tap "Update" on the
  "Update required" screen, or the "Update ready" notification. Pass: the VERSION column of `admin
  devices` shows the new version and the phone kept its enrollment, with no re-install.

## f. Acceptance tests

Run on both phone models (Pixel 10a and the older Pixel) with the release APK. Package name for adb:
`com.example.ptt`. Record each result in the table at the end. Timings: use a stopwatch on video
(phone camera at 60 fps, both phones in frame) so the times are measured, not remembered. The
"Pass (spec)" line of each test is the checkbox from `docs/spec.md` (Release acceptance targets),
verbatim. "Measured as" lines are this runbook's method, not spec.

For the adb steps: enable USB debugging in Developer options on each phone, and turn it off again
after the tests.

### 1. Page to a sleeping phone alerts within 5 s (19 of 20)

Pass (spec): A page to an idle phone in Doze starts alerting within 5 s in at least 19 of 20 tries.

Measured as: receiver plugged in via adb, screen off. Run `adb shell dumpsys battery unplug` (a charging phone leaves Doze), then
`adb shell dumpsys deviceidle force-idle`,
confirm with `adb shell dumpsys deviceidle get deep` (IDLE), then page it from the other phone with
Page. Time from the tap to ringing. 20 tries per receiving model, re-forcing idle each time. Repeat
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

Both phones fully charged, app set up, otherwise idle, for 24 h. Pass: Settings, Battery, Battery
usage shows Family PTT under 1%.

### Results

| Target | Phone(s) | Date | Result | Notes |
| --- | --- | --- | --- | --- |
| 1 Doze alert 5 s |  |  |  |  |
| 2 Urgent in silent/DND |  |  |  |  |
| 3 Alert never stops early |  |  |  |  |
| 4 Acknowledged in 3 s |  |  |  |  |
| 5 One tap to talk |  |  |  |  |
| 6 Answer in 3 s on cellular |  |  |  |  |
| 7 Delay under 700 ms on LTE |  |  |  |  |
| 8 No duplicate pages |  |  |  |  |
| 9 Nothing recorded |  |  |  |  |
| 10 Battery under 1% per day |  |  |  |  |

### Manual items not covered by a target

- [ ] Bluetooth headset connected and disconnected in the middle of a session: audio moves and talk
  continues.
- [ ] Silent, vibrate and Do Not Disturb modes with a normal page (targets 2 covers urgent).
- [ ] Page from the widget with the app swiped away from Recents.
- [ ] 300 ms delay and 5% frame loss: the spec's impairment setting exists only in debug builds, so
  this is run on a debug build on a spare phone, not on the release APK. Set it with
  `adb shell am broadcast -a com.example.ptt.debug.IMPAIR -n com.example.ptt/.net.ImpairmentReceiver --ei delay_ms 300 --ei loss_pct 5`
  and clear it with the same command using `--ei delay_ms 0 --ei loss_pct 0`.

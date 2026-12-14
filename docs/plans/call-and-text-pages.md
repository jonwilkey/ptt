# Plan: call and text pages

Implements [ADR 0022](../adr/0022-call-and-text-pages.md) and
[ADR 0023](../adr/0023-phone-numbers-in-the-signed-roster.md), as specified in docs/spec.md and
docs/protocol.md §4, §6, §7, §8 and §11 (PR #218).

## What changes

A page gains a kind (`talk`, `call`, `text`). Call and text pages alert like a talk page, and
answering one unlocks the phone and hands off to the dialer or the SMS app. Family phone numbers
live in the signed roster (format 2). The server accepts and stores a page's kind, ends a call or
text page on its first `answer`, and refuses a WebSocket `join` for one.

## PRs in landing order

| PR | Package | Change | Depends on | Ships in |
|---|---|---|---|---|
| S1 | server | Roster format 2 (`phones`) | none | server release |
| S2 | server | Page kind on create (envelope format 2, `kind`, `active_pages.kind`) | none | server release |
| S3 | server | `answer` ends a call or text page; `join` refused | S2 | server release |
| A1 | android | Roster model reads and writes format 2 | none | android release 1 |
| A2 | android | Admin tools set, change and clear a person's number | A1 | android release 1 |
| A3 | android | Receiver parses envelope format 2 and keeps the kind (Room v2) | A1 | android release 2 |
| A4 | android | Receiver notification, unlock, answer and handoff; `CALL_PHONE` | A3 | android release 2 |
| A5 | android | Sender chooser, Call and the status screen | A4, S2, S3 | android release 3 |
| A6 | android | Sender Text: compose, `SmsManager`, `SEND_SMS` | A5 | android release 3 |

No spike: the `SmsManager` reference settles that an SMS sent by a non-default SMS app lands in the
sender's own thread (ADR 0022, Consequences).

### Dependency graph

```
trunk ─┬─ S1
       ├─ S2 ── S3
       └─ A1 ─┬─ A2
              └─ A3 ── A4 ── A5 ── A6
                              ▲
                         S2,S3 ┘
```

- S1, S2 and A1 are independent and branch from trunk. S1 and S2 touch disjoint server files.
  Only one Gradle build runs at a time (CLAUDE.md), so the android chain is serial anyway.
- **Superseded for releases by [ADR 0024](../adr/0024-call-and-text-pages-ship-in-one-android-release.md):**
  A1-A6 ship as one Android release after the server release; the gates below still order merges.
- **Deploy gates, not merge gates.** S1 is deployed before an admin enters the first number. S2
  and S3 are deployed before android release 3 is installed anywhere. Each android release is on
  every family phone before the next one goes out (ADR 0022) and before an admin enters the first
  number (ADR 0023).
- Release 2 and release 3 each touch alerting or answering, so the phones.md release device tests
  run before each one (CLAUDE.md).

### Files each PR may touch

| PR | Files |
|---|---|
| S1 | `server/internal/roster/roster.go`, its tests, roster test fixtures |
| S2 | `server/migrations/00006_page_kind.sql`, `server/internal/db/queries/` (active pages), regenerated `server/internal/db/sqlcdb/`, `server/internal/pages/envelope.go`, `server/internal/pages/service.go`, their tests |
| S3 | `server/internal/pages/actions.go`, `server/internal/ws/session.go`, their tests |
| A1 | `crypto/Roster.kt`, `crypto/RosterVerifier.kt`, `crypto/RosterEditor.kt`, their tests |
| A2 | `setup/AdminScreens.kt`, `setup/AdminViewModels.kt`, their tests |
| A3 | `crypto/PageEnvelope.kt`, `alert/AlertModels.kt`, `push/PushDispatcher.kt`, `data/Entities.kt`, `data/PttDatabase.kt`, `app/schemas/` (v2 JSON), their tests |
| A4 | a new `handoff/` package (`Handoff.kt`, `HandoffActivity.kt`), `alert/PageNotifier.kt`, `alert/AlertActionReceiver.kt`, `alert/LostPages.kt`, the urgent full-screen activity, `setup/SetupChecklist.kt`, `setup/SystemProbe.kt`, `AndroidManifest.xml`, `docs/runbooks/phones.md`, their tests |
| A5 | `handoff/ChooserScreen.kt` and `handoff/PageStatusScreen.kt` (new), `widget/FamilyWidget.kt`, `talk/FamilyScreen.kt`, `talk/SendActivity.kt`, `talk/SendViewModel.kt`, `talk/PageSender.kt`, `alert/SenderWaiting.kt`, their tests |
| A6 | `handoff/ComposeScreen.kt` and `handoff/SmsSender.kt` (new), `talk/SendViewModel.kt`, `setup/SetupChecklist.kt`, `setup/SystemProbe.kt`, `AndroidManifest.xml`, `docs/runbooks/phones.md`, their tests |

Android paths are relative to `android/app/src/main/kotlin/com/example/ptt/` unless they start with
`app/` or name the manifest. New call and text code goes in the `handoff` package (spec, Android
app packages table).

**Restricted settings.** Android 13 and later can refuse `CALL_PHONE` and `SEND_SMS` to an app
installed from an APK file until the user allows restricted settings (ADR 0022). A4 and A6 each
handle this for their permission: the checklist row tells "refused, restricted" apart from
"not yet asked" (a permanently denied request whose system dialog never showed) and its text and
"Open settings" lead to the app's info page with the "Allow restricted settings" step. Each live
box installs the APK on the emulator the way phones.md does (open the file, not `adb install`) to
see whether the restriction applies.

---

## S1. Server: roster format 2

- [ ] **Depends on:** nothing.
- [ ] **Files:** listed above.
- [ ] **Data shape:** `roster.Roster` gains `Phones map[string]string` (user id → E.164), nil for
  format 1. Two format constants replace `Format`: `FormatDevices = 1`, `FormatPhones = 2`.
  `Parse` picks its exact key set by `format` (`wire.StrictObject` with or without `phones`),
  then checks `phones` with `wire.StrictMap(…, wire.ValidUUID)`. Each value matches
  `^\+[1-9][0-9]{6,14}$`, each key is a `user_id` in `devices`, and the map is non-empty.
- [ ] **Change:** `Parse` accepts format 2. `Publish` and storage are unchanged.
- [ ] **Result you see:** `POST /v1/roster` accepts a well-formed format 2 roster. It rejects with
  `roster_invalid` a format 1 roster with `phones`, a format 2 roster without `phones` or with an
  empty one, an unknown key, a bad number, or a key that is not a listed user.
- [ ] **Unit:** a table test, one row per protocol §4 rule above, plus an existing format 1 roster
  that still parses unchanged.
- [ ] **Live:** `scripts/dev-server.sh`, then publish a signed format 2 roster and one bad variant;
  `GET` the roster back byte-for-byte.
- [ ] **Perf:** n/a. A parse of a handful of extra fields.

## S2. Server: page kind on create

- [ ] **Depends on:** nothing.
- [ ] **Data shape:** `type Kind string` in `pages`, with `KindTalk`, `KindCall`, `KindText` and
  `func (k Kind) EndsOnAnswer() bool` (true for call and text). `Envelope.Kind Kind`, set to
  `KindTalk` for format 1. `CreateRequest.Kind Kind` with `json:"kind,omitempty"`, defaulted to
  `KindTalk` in `checkRequest`. Migration 00006 adds
  `kind TEXT NOT NULL DEFAULT 'talk' CHECK (kind IN ('talk','call','text'))` to `active_pages`.
  The column is chosen over re-parsing the stored envelope because the idempotency check
  ("same body", service.go:213) compares it and S3 branches on it.
- [ ] **Change:** `ParseEnvelope` accepts format 2: the format 1 keys plus `kind`, which must be
  `call` or `text` (`talk` in format 2 is malformed). `checkRequest` requires the envelope's kind
  to equal the request's. `Create` stores it; the idempotent replay compares it.
- [ ] **Result you see:** a create with no `kind` behaves exactly as today. `kind: "call"` with a
  format 2 envelope returns `201`. A mismatch, `kind: "talk"` with a format 2 envelope, or a
  replay with a different kind is refused as protocol §6 says.
- [ ] **Unit:** envelope parse table (format 1, format 2 call and text, format 2 talk, format 2
  with no kind, an unknown kind); create, replay and mismatch tests in the service.
- [ ] **Live:** dev server: create a call page with a hand-built signed envelope; inspect the row's
  `kind` in SQLite. Run the migration on a copy of a database with an in-flight page.
- [ ] **Perf:** n/a.

## S3. Server: answer ends a call or text page

- [ ] **Depends on:** S2.
- [ ] **Data shape:** none new; branches on `ActivePage.Kind` via `Kind.EndsOnAnswer()`.
- [ ] **Change:** `Service.Answer` on a page whose kind ends on answer sends the §8 `answer`
  pushes (`page_answered` to the sender, `page_cancel answered_elsewhere` to the other recipient
  devices), then calls `endPage` (delete and tombstone). `conn.onJoin` refuses such a page with
  `not_found`, as a refused join does today.
- [ ] **Result you see:** answering a call page returns success and the page is gone; a second
  `answer` from any device gets `410 page_ended`; a `join` on its session id gets
  `error {code: "not_found"}`. Talk pages are unchanged.
- [ ] **Unit:** service tests for first answer, repeat answer and another device's answer; a ws
  test for the refused join; the existing talk-page answer tests pass unchanged.
- [ ] **Live:** dev server with two enrolled emulator devices is not possible until A3, so drive
  it with the server's HTTP test client: create, answer, answer again, join.
- [ ] **Perf:** n/a.

## A1. Android: roster format 2 in the model

- [ ] **Depends on:** nothing.
- [ ] **Data shape:** `Roster(version, issuedAt, devices, phones: Map<String, String> = emptyMap())`
  with `fun phoneOf(userId: String): String?`. `toPayload()` writes format 1 when `phones` is
  empty and format 2 otherwise, with `phones` keys sorted so the payload is canonical. The parser
  picks its `exactly(...)` key set by format and checks the §4 rules (E.164 regex, non-empty,
  keys are listed users). `RosterEditor` carries `phones` through every edit and drops the entry
  of a user whose last device is removed.
- [ ] **Change:** the app accepts, verifies and stores format 2 rosters. Nothing in the UI changes.
- [ ] **Result you see:** a phone on this build keeps receiving roster updates after a format 2
  roster is published.
- [ ] **Unit:** parse table mirroring S1's (same fixtures where possible, so server and app agree);
  round trip `parse(toPayload())`; editor drops a removed user's number; a roster with no numbers
  still serializes to the exact format 1 bytes it does today.
- [ ] **Live:** emulator + dev server (docs/runbooks/emulator.md): publish a format 2 roster from a
  test admin key; the emulator's roster sync accepts it (logcat) and the family list is unchanged.
- [ ] **Perf:** n/a.

## A2. Android: admin sets a person's number

- [ ] **Depends on:** A1.
- [ ] **Data shape:** an admin view-model action `setPhone(userId: String, number: String?)` that
  validates E.164 and publishes the next roster through `RosterEditor`; the screen state carries a
  per-person `phone: String?` and a validation error.
- [ ] **Change:** the admin tools show each person's number and let an admin set, change or clear
  it. Saving publishes a new signed roster.
- [ ] **Result you see:** set a number on the emulator's admin tools; the server's stored roster is
  format 2 with that entry; clear it and the next roster is format 1 again.
- [ ] **Unit:** view-model tests for set, change, clear, invalid input and publish failure.
- [ ] **Live:** emulator: set, change, clear; read the roster back from the dev server each time.
- [ ] **Perf:** n/a.
- [ ] **Operator review before merge** (changes an interaction).

## A3. Android: receiver keeps the page's kind

- [ ] **Depends on:** A1.
- [ ] **Data shape:** `enum class PageKind(val wire: String) { TALK("talk"), CALL("call"),
  TEXT("text") }` with `val handsOff: Boolean`. `EnvelopePayload.kind: PageKind` (TALK for
  format 1); its builder writes format 1 for TALK and format 2 otherwise. `IncomingPage.kind` and
  `ActivePageEntity.kind` (Room column `kind TEXT NOT NULL DEFAULT 'talk'`). `PttDatabase.VERSION`
  becomes 2 with the app's **first** real `Migration(1, 2)` and the exported v2 schema.
- [ ] **Change:** format 2 envelopes are accepted and their kind flows from the push to the stored
  page. Alerting is unchanged in this PR: a call or text page alerts and answers as a talk page
  until A4 lands, which is acceptable because A3 and A4 ship in one release.
- [ ] **Result you see:** a format 2 page alerts on the emulator instead of being dropped as
  malformed; its `active_page` row has the right kind.
- [ ] **Unit:** envelope parse and build tables matching S2's; a Room migration test (v1 database
  with a row → v2 with `kind = 'talk'`).
- [ ] **Live:** emulator + dev server: send a hand-built format 2 call page; it alerts; inspect the
  row with `adb shell run-as`.
- [ ] **Perf:** n/a.

## A4. Android: receiver handoff

- [ ] **Depends on:** A3.
- [ ] **Data shape:** `sealed interface Handoff { data class Call(val number: String?);
  data class Text(val number: String?) }` and
  `fun handoffFor(kind: PageKind, fromUser: String, roster: Roster): Handoff?` (null for TALK).
  One `Handoff.intent(canCall: Boolean): Intent` maps to `ACTION_CALL`, `ACTION_DIAL` without
  `CALL_PHONE`, or `ACTION_SENDTO smsto:`. The answer path is one function: `requestDismissKeyguard`
  → on success, enqueue `answer` in the outbox → start the handoff intent; on cancel, do nothing
  and keep alerting.
- [ ] **Change:** notification and urgent full-screen text and button ("wants a call back" /
  **Call back**, "sent you a text" / **Open message**); the unlock-answer-handoff path; Missed page
  notifications ("Missed call request from …", "Missed text from …") hand off from the receiver's
  own roster; `CALL_PHONE` joins the setup checklist and the widget warning badge, with the
  restricted-settings case above. `HandoffActivity` shows over the lock screen and owns the
  unlock-answer-handoff path (spec, `handoff` package).
- [ ] **Result you see:** on the emulator, a locked phone with a call page shows **Call back**;
  tapping asks to unlock, then the dialer places the call; cancelling the unlock leaves it
  ringing. A text page opens the SMS app on the sender's thread. Without `CALL_PHONE`, the dialer
  opens with the number filled in.
- [ ] **Unit:** `handoffFor` table (each kind, with and without a number); intent mapping;
  answer-path tests with fake keyguard (success, cancel) asserting that `answer` is enqueued only
  after unlock; checklist item.
- [ ] **Live:** emulator, all four cases above, locked and unlocked, plus a missed call page.
  Install the APK by opening the file (as phones.md does) and grant `CALL_PHONE` from the
  checklist; record whether Android restricted it and that the row's guidance gets it granted.
- [ ] **Device:** add call-back and open-message cases to docs/runbooks/phones.md "Release device
  tests" in this PR; run the full release device tests before release 2.
- [ ] **Perf:** the existing target "one tap from the notification", now an unlock and then a
  handoff. Measure tap to dialer on a Pixel; record it next to test 5's baseline.
- [ ] **Operator review before merge** (changes an interaction).

## A5. Android: sender chooser and Call

- [ ] **Depends on:** A4 (release 2 on every phone), S2 and S3 deployed.
- [ ] **Data shape:** `PageSender.send(toUser, level, kind: PageKind, endCurrent)`; the request
  carries `kind` and the envelope format follows from it (A3). The chooser state per person is
  `ChooserOptions(talk = true, call: Boolean, text: Boolean)`, where call and text need
  `roster.phoneOf` for both the person and the sender. The status screen is driven by the
  existing sender page state (`ActivePageEntity`) and never starts `TalkService` or the socket.
- [ ] **Change:** widget Page and Urgent and their Home equivalents open the chooser (Talk, Call,
  Text, with Text disabled until A6). Talk opens the talk screen as today. Call sends the page and
  opens the status screen, which ends on `page_answered` ("<name> is calling you").
- [ ] **Result you see:** two emulators: Call from A reaches B; B's Call back ends A's status
  screen with "… is calling you" and dials A. Call is greyed out for a person with no number.
- [ ] **Unit:** chooser enablement table; `PageSender` builds the right request and envelope per
  kind; the status screen's view-model over each page state; no `TalkService` start for CALL.
- [ ] **Live:** two emulators + dev server, normal and urgent; confirm with logcat that no
  WebSocket opens on the sender.
- [ ] **Perf:** the sender's "Acknowledged within 3 s" target (phones.md test 4) still holds via FCM
  only; measure on the Pixels.
- [ ] **Operator review before merge** (changes an interaction).

## A6. Android: sender Text

- [ ] **Depends on:** A5.
- [ ] **Data shape:** `interface SmsSender { suspend fun send(number: String, text: String):
  SmsResult }` with `sealed interface SmsResult { Sent; data class Failed(val reason: String) }`,
  implemented over `SmsManager.divideMessage` and the sent `PendingIntent` of every part. The
  composed text lives only in the compose view-model's state: never in Room, the outbox, the logs
  or a saved-state bundle that is written to disk.
- [ ] **Change:** Text opens the compose screen; Send sends the SMS on the default subscription and
  posts the page only after every part reports sent; a failure shows the error and posts no page.
  `SEND_SMS` joins the setup checklist, with the restricted-settings case (Restricted settings,
  above).
- [ ] **Result you see:** two emulators (emulator-to-emulator SMS works on the console port
  numbers): the text arrives, then the page; B's Open message lands in that thread.
- [ ] **Unit:** compose view-model with a fake `SmsSender` (sent → page posted; failure → no page;
  long message → all parts awaited); a test that the text never reaches the outbox entity.
- [ ] **Live:** two emulators as above, plus airplane mode on the sender to see the failure path.
  Check that the sent text shows in the sender emulator's own Messages thread. Install the APK by
  opening the file and grant `SEND_SMS` from the checklist; record whether Android restricted it.
- [ ] **Device:** add the text cases to docs/runbooks/phones.md; run the full release device tests
  before release 3.
- [ ] **Perf:** n/a beyond A5's.
- [ ] **Operator review before merge** (changes an interaction).

## Still unproven

- Which permissions restricted settings cover, and which install methods are exempt. Google's own
  pages don't list them; the SMS coverage rests on secondary reports, and `CALL_PHONE` is
  unconfirmed. A4's and A6's live boxes observe it on the emulator, and the release device tests
  observe it on the Pixels; the checklist handling covers either outcome.
- Whether the emulator's dialer and SMS app behave like the Pixels' for `ACTION_CALL` and
  `smsto:` handoff after `requestDismissKeyguard`. A4's live box covers the emulator only; the
  device tests cover the phones.
- A2's number entry is a plain E.164 text field. A contacts picker would be friendlier, but that's
  a product call for the operator, outside this plan.

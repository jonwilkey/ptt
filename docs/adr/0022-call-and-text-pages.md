# 0022. Call and text pages hand off to the phone's own Phone and SMS apps

- Status: Accepted; the sender's text flow and `SEND_SMS` are replaced by
  [ADR 0025](0025-text-page-without-sending-sms.md) (the app sends no SMS)
- Date: 2026-12-12

## Context

A page always leads to a push-to-talk session today. The family also wants to page someone
persistently, at normal or urgent level, when a phone call or a text message suits the
conversation better than a walkie-talkie. The receiver should be alerted until they respond, and
responding should take them straight into a call or a text thread with the sender.

This deviates from three parts of the spec:

- The non-goal "Text messages" and the Purpose line "this app has no texting". They assumed that
  texting meant building a messenger with its own storage.
- The decisions-table row **Widget**: "Two buttons per family member, Page and Urgent; each sends
  the page and opens the talk screen". With three kinds of page, the first tap can no longer say
  what happens next.
- The spec's permissions table, which needs `CALL_PHONE` and `SEND_SMS`.

The phone numbers that a call or a text needs are a separate decision
([ADR 0023](0023-phone-numbers-in-the-signed-roster.md)).

## Decision

**A page has a kind: `talk`, `call` or `text`.** Talk is today's page, unchanged. Alerting is the
same for all three kinds: the same levels, sounds, repeats, Acknowledged action, timers and
missed-page rules. Only the sender's next step and the receiver's answer differ.

**Sender flow.**

- Each widget button (Page, Urgent) and its Home equivalent opens a small chooser with three large
  buttons: **Talk**, **Call** and **Text**. Every page now takes two taps. That includes talk,
  which keeps one design for all three kinds.
- Talk opens the talk screen as today.
- **Call** sends the page at once and opens a status screen. The status screen shows the page's
  progress and End, but has no hold-to-talk. It never starts the microphone service and never opens
  the WebSocket.
- **Text** opens a compose screen in the app. On **Send**, the app sends the message as an SMS with
  Android's `SmsManager`, on the phone's default SMS subscription, split into parts if it is long.
  It posts the page only after Android reports that the SMS was sent; if sending fails, it shows
  the error and sends no page. The status screen follows.
- Call and Text are disabled for a person unless the roster holds a phone number for both that
  person and the sender ([ADR 0023](0023-phone-numbers-in-the-signed-roster.md)).

**Receiver flow.**

- The notification and the urgent full-screen screen say "wants a call back" or "sent you a text",
  and their button says **Call back** or **Open message** instead of Answer.
- That tap first asks Android to unlock the phone (`requestDismissKeyguard`). Once it is unlocked,
  the app sends `answer` through the outbox, then hands off:
  - call: `ACTION_CALL` to the sender's number, which places the call with no further tap. Without
    the `CALL_PHONE` permission it falls back to `ACTION_DIAL`, which needs one more tap.
  - text: `ACTION_SENDTO` with `smsto:` and the sender's number, which opens the conversation in
    the default SMS app, whichever app that is.
- If the unlock is cancelled, nothing is sent and the page keeps alerting.
- Acknowledged works as it does for a talk page.
- The "Missed page" notification of a call or text page offers the same handoff, using the number
  from the receiver's own roster, since the server no longer knows the page.

**Server.**

- `kind` is part of `POST /v1/pages` and of the signed envelope, and the two must match.
- For a call or text page, `answer` ends the page at once: the page is deleted and leaves its
  tombstone. No session ever exists, so the server refuses a WebSocket `join` for these pages.
- The sender learns progress and the answer from FCM `page_state` and `page_answered`, as a sender
  whose socket is not live does today.

**Nothing new is stored.** The message text exists in the app's memory only while it is composed.
It is never written to the app's database, its outbox or its logs, and it never reaches our server,
not even encrypted. After sending, it lives only in the SMS store that belongs to the user's SMS
app, like any text they send. The page's own kind is metadata of the in-flight page and is deleted
with it.

**Permissions.** `CALL_PHONE` (receiver: place the call) and `SEND_SMS` (sender: send the text) are
runtime permissions. They join the setup checklist, and a missing one raises the widget's warning
badge like any other checklist item.

## Consequences

- Talk pages take one more tap than before, accepted for one consistent chooser.
- Text goes out as plain SMS, never RCS, because Android offers RCS to no app but the default SMS
  app. There are no read receipts or typing indicators, and long messages are split. Since API 19,
  Android itself writes an SMS that an app other than the default SMS app sends with `SmsManager`
  to the system's SMS store (the `SmsManager.sendTextMessage` reference), so it appears in the
  sender's own thread in whatever SMS app they use. The app's minimum SDK is 29, so no spike is
  needed.
- Android 13 and later apply "restricted settings" to apps installed by opening an APK file, which
  is how a phone gets the app (docs/runbooks/phones.md), and Android 15 reportedly extends them to
  the SMS permissions. A refused `SEND_SMS` or `CALL_PHONE` request is then fixed in the app's
  system settings with **Allow restricted settings**. The setup checklist detects the refusal and
  says so, and phones.md describes the fix.
- The SMS can arrive after the page. The receiver may open the thread before the message lands; it
  appears there when it arrives.
- Handing off always unlocks the phone first, even though a talk page answers over the lock screen.
  This keeps one path that works for every SMS app, which never shows over the lock screen, and
  for every dialer.
- The call back is an ordinary incoming call to the sender. The app does not try to override the
  sender's own Do Not Disturb or silent mode.
- Envelope format 2 is new. An app that predates it drops a format 2 envelope as malformed, so a
  call or text page to an old app would show "Not delivered yet". Talk pages keep envelope format 1
  so that they still reach older apps. The Android work therefore ships in order:
  1. the roster phone field;
  2. the receiver (parsing format 2, handoff);
  3. the sender (chooser, compose and status screens).

  Each release is installed on every family phone before the next one goes out. (Amended by
  [ADR 0024](0024-call-and-text-pages-ship-in-one-android-release.md): the three ship as one
  Android release, after the server.)
- The release device tests gain call-back and open-message cases (docs/runbooks/phones.md).

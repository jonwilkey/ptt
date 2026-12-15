# 0025. A text page says "I sent you a text"; the app sends no SMS

- Status: Accepted
- Date: 2026-12-14
- Amends: [ADR 0022](0022-call-and-text-pages.md) (sender's text flow, `SEND_SMS`)

## Context

ADR 0022 had the sender type the message on a compose screen, and the app sent it as an SMS with
`SmsManager`, which needs the `SEND_SMS` permission. Android 0.9.0 shipped it, and it worked, but:

- `SEND_SMS` is in Google's restricted SMS and Call Log permission group. On a phone where the app
  was installed by opening the APK file, Android refuses it until the user turns on **Allow
  restricted settings** for the app. No other permission the app uses needed that.
- Google Play Protect then classed the app as harmful and prompted the family to uninstall it. An
  app that installs packages, records audio in the background, places calls and sends SMS without
  the user's SMS app matches the pattern of SMS fraud and spyware. Google does not publish how it
  scores apps, but `SEND_SMS` was the change that coincided with the warning, and it is the only
  restricted permission the app holds.

In practice the family uses a text page differently: the sender has already texted the receiver
in their usual SMS app, the receiver has not replied, and it is now urgent. The page only needs to
get the receiver to open that thread.

## Decision

1. **Text (sender)** works like Call: choosing Text sends the page at once and opens the status
   screen. The app never takes, holds or sends message text. The compose screen and its
   `SmsManager` send are removed.
2. The app no longer requests `SEND_SMS`: it leaves the manifest and the setup checklist, so the
   heartbeat's checklist object no longer carries the `send_sms` key.
3. The receiver is unchanged: "Dad sent you a text", then **Open message** unlocks, answers and
   opens the thread with the sender in the default SMS app (`ACTION_SENDTO`, `smsto:`).
4. Text still requires a phone number for both people in the roster, as Call does
   ([ADR 0023](0023-phone-numbers-in-the-signed-roster.md)): the receiver's thread is with the
   sender's number, and the sender's text went to the receiver's.

## Consequences

- The app holds no restricted permission, so no phone needs **Allow restricted settings** for it
  and Play Protect's main reason to flag the app is gone. Phones that already granted `SEND_SMS`
  lose it on uninstall; an update keeps the grant, but the app no longer declares or uses it.
- A text page is a reminder, not a message: if the sender forgot to text first, the receiver
  opens a thread with nothing new in it. The receiver can still reply, so this is accepted.
- The text goes out however the sender's own SMS app sends it, including RCS, and it never passes
  through this app.
- A phone on 0.9.0 still sends `send_sms` in its checklist until it updates. The server does not
  interpret keys, so this needs no server change.
- The release device tests for the sender's text page shrink to the same checks as a call page
  (docs/runbooks/phones.md).

# 0017. Per-phone alert settings; the app plays page sounds and vibration itself

- Status: Accepted. Amended by [0019](0019-alert-repeat-sliders.md): repeat and urgent gap are sliders.
- Date: 2026-11-30

## Context

The spec's Alert levels table gives "defaults, adjustable in settings", but the app has no settings
screen and hard-codes every value. The family wants to choose, on each phone, the sound, vibration
and repeat frequency of normal and urgent pages.

Sound and vibration are split today:

- A normal page's sound and short vibration come from the `page_normal` notification channel.
  `AlertEngine` re-posts the notification every 30 s, and vibrates itself only when silent mode or
  Do Not Disturb has silenced the channel.
- An urgent page's tone is looped by `AlertService`, with a 3 s gap on the alarm stream at max
  volume. Its vibration is looped by `AndroidAlertVibrator`. The `page_urgent` channel also carries
  the long vibration pattern.

Android freezes a channel's sound and vibration once the channel exists. The app cannot change them
afterwards, so a setting cannot change what a channel plays. Spec "Alerting mechanics" describes
the channel-driven normal page.

## Decision

Alert settings are per phone. They live in the phone's DataStore and govern how that phone alerts
for incoming pages. They are not synced and not sent to the server, and the protocol does not
change.

| Setting | Normal | Urgent |
| --- | --- | --- |
| Sound | Off, or any sound from Android's sound picker. Default: the system default notification sound (what `page_normal` plays today) | Off, or any sound from the picker. Default: the bundled urgent tone |
| Vibration | Off / Short / Long. Default: Short | Off / Short / Long. Default: Long |
| Repeat | Once / every 15 s / 30 s / 60 s. Default: 30 s | Gap between rounds: none / 3 s / 10 s. Default: 3 s |

- Short and Long are today's `NORMAL_VIBRATION` and `URGENT_VIBRATION` patterns.
- Urgent cannot be fully silent. The settings screen refuses sound Off together with vibration
  Off, and the engine treats that stored combination as the defaults.
- Fixed regardless of settings:
  - urgent pages bypass silent mode and Do Not Disturb, raise the alarm volume to max, and show the
    full-screen intent;
  - a normal page in silent mode or Do Not Disturb only vibrates, and does nothing when its
    vibration is Off;
  - a normal page is missed after 15 minutes.
- The app plays every page sound and vibration itself, from `AlertEngine`, so that settings take
  effect without channel changes:
  - Normal pages play on the notification usage; urgent pages on the alarm usage.
  - The notification channels become carriers of visibility only. They are new channels without
    sound or vibration, at the same importance (heads-up), with the same lock-screen visibility and
    the same DND bypass for urgent: `page_normal_v2` and `page_urgent_v2`. The old `page_normal`
    and `page_urgent` channels are deleted.
  - A picked sound that can no longer be opened falls back to that level's default.
  - One round of a sound plays for at most 10 s, so a long ringtone cannot swallow the gap or the
    repeat interval.
- The settings screen ("Settings: Alerts" on Home) is open to every user, not only admins. Like the
  rest of settings, it is never reachable over the lock screen.

## Consequences

- A phone's alert behaviour can now differ from the spec table. The table states the defaults and
  the rules that settings cannot change.
- Moving sound and vibration out of the channels means a user who customised the old channels in
  Android's notification settings loses those customisations once. The family's phones have none.
- Android's own per-channel sound and vibration controls stop mattering for pages. The app's
  settings screen is the one place to change them, and it is the one the family will look for.
- Test alert (spec, Setup checklist) must use the current settings, so that it previews them.
- Release device tests 1–3 in [phones.md](../runbooks/phones.md) cover this change, so it must
  pass them before release (CLAUDE.md).

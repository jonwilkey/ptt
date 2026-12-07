# 0019. Alert repeat and urgent gap are sliders

- Status: Accepted
- Date: 2026-12-07
- Amends: [0017](0017-per-phone-alert-settings.md), the Repeat row of its settings table

## Context

ADR 0017 offers fixed choices for how often a page repeats: Once / 15 s / 30 s / 60 s for normal
pages, and a gap of none / 3 s / 10 s between rounds of the urgent sound. The family wants finer
control, picked with a slider.

## Decision

| Setting | Normal | Urgent |
| --- | --- | --- |
| Repeat | Slider: Once, then every 5 s to 60 s in 5 s steps. Default: 30 s | Gap between rounds, slider: None, then 1 s to 10 s in 1 s steps. Default: 3 s |

- The slider's left end is Once (normal) or None (urgent). The label above it shows the current
  value while the user drags. The setting is saved when the drag ends.
- A normal round that starts while the previous round's sound still plays stops that sound first,
  so short intervals never overlap two sounds. A sound round still plays for at most 10 s.
- Stored values from ADR 0017's choices keep their meaning (15 s stays 15 s, S3 stays 3 s). A stored value
  that is not a step snaps to the nearest step, clamped to the range; an unreadable one reads as the
  default.

Everything else in ADR 0017 stands.

## Consequences

- An interval of 5 or 10 s can cut a long normal sound short at every round. That is the user's
  choice and is audible in Test alert.
- Repeat and gap are now stored as seconds, which older app versions cannot read. A phone
  downgraded to one of them falls back to the default repeat and gap.
- Release device tests 1–3 in [phones.md](../runbooks/phones.md) cover this change.

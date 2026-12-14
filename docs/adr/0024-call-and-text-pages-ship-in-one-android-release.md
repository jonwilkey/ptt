# 0024. Call and text pages ship in one Android release

- Status: Accepted
- Date: 2026-12-13
- Amends: [ADR 0022](0022-call-and-text-pages.md) (rollout order)

## Context

ADR 0022 shipped the Android work for call and text pages in three releases (the roster phone
field, then the receiver, then the sender), each installed on every family phone before the next
went out. The order exists because an app that predates envelope format 2 drops a call or text
page as malformed: if a sender could page a phone that had not yet updated, that page would show
"Not delivered yet".

All of that work (plan steps A1-A6) reached `main` together, and release-please cut one Android
release for it. Shipping it as three releases would mean three rounds of the release device tests
and three waits for every phone to update, for a family of a few phones that self-update within a
day.

## Decision

1. The server release with roster format 2, page kinds and ending on answer (plan steps S1-S3)
   deploys first.
2. The roster phone field, the receiver and the sender then ship in **one** Android release. The
   phones.md release device tests, including the call back and send a text cases, run before it.
3. ADR 0023's gate is unchanged: no admin enters a phone number until every family phone runs
   that release.

## Consequences

- One round of device tests and one update wait instead of three.
- Until every phone has updated, a phone on the new release can send a call or text page to a
  phone that has not. The sender sees "Not delivered yet" and can page again or call directly.
  Talk pages keep envelope format 1 and reach every phone throughout.
- Without phone numbers in the roster the Call and Text choices cannot be used, so ADR 0023's gate
  also limits this window in practice: it ends when the admin enters the first number.
- The heartbeat checklist turns red on any phone that has not granted `CALL_PHONE` or `SEND_SMS`
  once it runs the release, so both permission alerts arrive together.

# 0016. Retire talk protocol 1

- Status: Accepted
- Date: 2026-11-29

## Context

The talk WebSocket negotiates an integer `protocol` in `hello` ([protocol.md](../protocol.md)
§11.1). Protocol 1 is live talk only. Protocol 2 adds clip fallback (§13) and shipped in server
0.4.0 and android 0.4.0, both on 2026-11-02.

Every family phone runs android 0.6.x. A server rollback goes to the previous release only, and
that release is never older than server 0.5.x. No peer that speaks only protocol 1 remains.

§11.1 requires a new server to keep serving the previous protocol, and a new app to keep speaking
it, for 30 days after a bump, so that a rollback or a phone that has not updated keeps working.
For protocol 2 that window runs to 2026-12-02, but it has no users. The server still carries about 18 `protocol >= 2`
branches in `server/internal/ws`, and the app still carries a protocol-1 path in `TalkSocket` and
`TalkSessionController`. §13.1 still specifies mixed sessions with one protocol-1 peer.

## Decision

Protocol 2 is the minimum. This ends the 30-day window for protocol 2 early, on 2026-11-29,
because no peer that speaks only protocol 1 remains. `pttd admin devices` lists the version of every
phone, so this can be checked before the server change deploys.

- `hello` keeps its integer `protocol` field in both directions, so a future protocol 3 can
  negotiate.
- The client sends the highest protocol it speaks. The server replies `min(client's, its own
  highest)`, as before.
- The server closes a `hello` whose `protocol` is below 2 with `4400` (`protocol_error`), the code
  for a malformed `hello`.
- A client treats a server `hello` reply whose `protocol` is below 2 as a protocol error and
  closes the socket.
- The mixed-session rules of §13.1 for a protocol-1 peer are removed. Every socket behaves as a
  protocol-2 socket does today.
- The 30-day rule of §11.1 still applies to the next protocol bump.

## Consequences

- docs/protocol.md describes protocol 2 only. §11.12 and §13.1 keep their headings so that
  section references stay valid.
- The server loses its protocol-1 branches (relay without a buffer, the unbuffered state, the
  `no_peer` refusal for a protocol-1 talker, the `floor_request` without `clip`) in one PR. That change
  deploys first and is tested on two phones before the app change merges.
- The app loses its protocol-1 path (the `protocol2` flag and the fallback to protocol 1) in a
  second PR.
- A rollback must not go below server 0.4.0 or android 0.4.0. No rollback path does: a rollback
  goes to the previous release only.

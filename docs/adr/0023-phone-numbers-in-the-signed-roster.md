# 0023. Family phone numbers live in the signed roster

- Status: Accepted
- Date: 2026-12-12

## Context

Call and text pages ([ADR 0022](0022-call-and-text-pages.md)) need phone numbers. The receiver
needs the sender's number to call back or to open their text thread, and the sender needs the
receiver's number to send the SMS.

The decisions-table row **Server data** reads "Accounts, devices, the signed family roster, and
in-flight pages only; no audio, history, or message metadata". It does not list phone numbers.

Three places could hold them:

1. **Each phone's settings**, picked from Android contacts per family member. The server would never
   see a number, but every phone would need setup for every other person, and the numbers could
   disagree between phones.
2. **The sender's own number inside the page**, encrypted with the session key, plus a local
   contact link for texts. The server would not see numbers either, but it is more crypto and
   still needs the per-phone links for texts.
3. **The signed roster**, entered once by an admin. Every phone gets every number with no setup.
   The admin's signature means a compromised server cannot send a call back or a text to another
   number. The cost is that the server can read the family's phone numbers.

## Decision

Phone numbers live in the signed family roster (option 3).

- Roster **format 2** adds an optional top-level `phones` object that maps a `user_id` to that
  person's number in E.164 form (`+` then 7 to 15 digits, the first not `0`). Every key must be the
  `user_id` of at least one device in `devices`. A person without a number has no entry.
- An admin sets, changes or clears a person's number in the app's admin tools. That publishes a new
  roster as any other roster change does: the next version, signed by that admin.
- A roster with no `phones` entries is published as **format 1**, exactly as today. A format 2
  roster appears only once an admin sets the first number, so older apps keep accepting rosters
  until then.
- The server checks a format 2 roster's `phones` like the rest of the payload (well-formed, keys
  are users in `devices`) and stores the roster as it does today. It adds no column or table for
  numbers.
- The Server data row now reads "Accounts, devices, the signed family roster (including family
  phone numbers), and in-flight pages only".

## Consequences

- No per-phone setup, and every phone shows the same numbers.
- The server, and anyone who obtains its database or a backup of it, can read the family's phone
  numbers alongside their names. We accept this: the numbers are no more sensitive than the names
  the server already holds, and the server cannot alter them.
- An older app rejects a format 2 roster and would stop receiving roster updates, revocations
  included. The app release that understands format 2 goes onto every family phone before an admin
  enters the first number.
- Changing a number needs an admin phone, as any roster change does.

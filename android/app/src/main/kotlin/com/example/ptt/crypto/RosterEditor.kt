package com.example.ptt.crypto

/**
 * Admin-side roster construction (docs/protocol.md sections 4 and 5). Every result is sorted by id,
 * has `version` one higher than its base, and is checked for well-formedness before it can be signed.
 */
object RosterEditor {
    /** Roster version 1 for the bootstrap phone: only itself, as an admin. */
    fun bootstrap(self: RosterDevice, issuedAt: Long): Roster {
        ensure(self.admin) { "the bootstrap device must be an admin" }
        return Roster(1, issuedAt, listOf(self)).also { it.requireWellFormed() }
    }

    /** [current] plus [device], as version+1. The device id must not already be listed. */
    fun addDevice(current: Roster, device: RosterDevice, issuedAt: Long): Roster {
        ensure(current.find(device.id) == null) { "device is already in the roster" }
        return next(current, issuedAt, (current.devices + device).sortedBy { it.id })
    }

    /**
     * [current] without [deviceId], as version+1. At least one admin must remain. If it was its
     * user's last device, that user's phone number is dropped too.
     */
    fun removeDevice(current: Roster, deviceId: String, issuedAt: Long): Roster {
        ensure(current.find(deviceId) != null) { "device is not in the roster" }
        return next(current, issuedAt, current.devices.filter { it.id != deviceId })
    }

    /**
     * [current] with [userId]'s phone number set to [number] (null clears it), as version+1. [userId] must
     * be a listed user; [number] must be E.164 (checked with the rest of the roster).
     */
    fun setPhone(current: Roster, userId: String, number: String?, issuedAt: Long): Roster {
        require(current.devices.any { it.userId == userId }) { "user is not in the roster" }
        val phones = if (number == null) current.phones - userId else current.phones + (userId to number)
        return next(current, issuedAt, current.devices, phones)
    }

    /**
     * Signs [roster] as [signerId] with [keys]. The signer must be listed as an admin in [roster]
     * itself (a roster whose signer is not in it could never be accepted by a first-roster check), and
     * [keys] must be that entry's keys.
     */
    fun sign(roster: Roster, signerId: String, keys: DeviceKeys): SignedObject {
        val entry = roster.find(signerId)
        ensure(entry != null && entry.admin) { "signer is not an admin in the roster" }
        ensure(entry.ed25519.contentEquals(keys.ed25519Public)) { "signing keys do not match the roster entry" }
        return keys.signObject(Contexts.ROSTER, signerId, roster.encodePayload())
    }

    /**
     * Version+1 of [current] with [devices] and [phones] (by default [current]'s), except the numbers of
     * users left with no device (a roster never lists a number for a user with no device).
     */
    private fun next(
        current: Roster,
        issuedAt: Long,
        devices: List<RosterDevice>,
        phones: Map<String, String> = current.phones
    ): Roster {
        val users = devices.mapTo(HashSet()) { it.userId }
        val kept = phones.filterKeys { it in users }
        return Roster(current.version + 1, issuedAt, devices, kept).also { it.requireWellFormed() }
    }
}

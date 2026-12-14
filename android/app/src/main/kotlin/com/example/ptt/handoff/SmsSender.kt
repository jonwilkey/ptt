package com.example.ptt.handoff

import android.Manifest
import android.app.Activity
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.Build
import android.telephony.SmsManager
import android.util.Log
import androidx.core.content.ContextCompat
import java.util.UUID
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.ReceiveChannel
import kotlinx.coroutines.withTimeoutOrNull

/** How sending a text page's SMS ended. */
sealed interface SmsResult {
    /** Android reported every part of the message sent. */
    data object Sent : SmsResult

    /** Not sent, or not all of it: [reason] is a short readable phrase (one of [SmsSender]'s constants or a code). */
    data class Failed(val reason: String) : SmsResult
}

/**
 * Sends a text page's message as an ordinary SMS from this phone's own number (spec "Call and text pages",
 * ADR 0022). Neither the number nor the text is logged or stored by the implementation.
 */
interface SmsSender {
    suspend fun send(number: String, text: String): SmsResult

    companion object {
        /** `SEND_SMS` is not granted (or Android refused the send for it): the setup checklist fixes it. */
        const val NO_PERMISSION = "SMS is not allowed"
        const val TIMEOUT = "no answer from the phone's SMS service"
        const val NO_SMS = "this phone cannot send SMS"
    }
}

/** How long a send may take before it counts as failed: the radio normally answers in seconds. */
internal const val SMS_TIMEOUT_MS = 60_000L

/**
 * Waits for the sent result of each of [parts] parts on [results] (the result codes of their sent intents):
 * [SmsResult.Sent] only if every part reports [Activity.RESULT_OK]; the first other code is the failure; and
 * [timeoutMs] without all of them is [SmsSender.TIMEOUT].
 */
internal suspend fun awaitParts(results: ReceiveChannel<Int>, parts: Int, timeoutMs: Long = SMS_TIMEOUT_MS): SmsResult =
    withTimeoutOrNull(timeoutMs) {
        repeat(parts) {
            val code = results.receive()
            if (code != Activity.RESULT_OK) return@withTimeoutOrNull SmsResult.Failed(smsFailure(code))
        }
        SmsResult.Sent
    } ?: SmsResult.Failed(SmsSender.TIMEOUT)

/** A sent intent's result code as a phrase for the compose screen's error. */
internal fun smsFailure(code: Int): String = when (code) {
    SmsManager.RESULT_ERROR_GENERIC_FAILURE -> "the phone could not send it"
    SmsManager.RESULT_ERROR_RADIO_OFF -> "the phone's radio is off (airplane mode?)"
    SmsManager.RESULT_ERROR_NULL_PDU -> "the message could not be encoded"
    SmsManager.RESULT_ERROR_NO_SERVICE -> "no mobile service"
    RESULT_ERROR_LIMIT_EXCEEDED -> "Android's SMS sending limit was reached"
    RESULT_RADIO_NOT_AVAILABLE -> "the phone's radio is not available"
    RESULT_NETWORK_REJECT -> "the mobile network refused it"
    else -> "SMS error $code"
}

// SmsManager constants from newer API levels than the minimum; the values are fixed by the platform.
private const val RESULT_ERROR_LIMIT_EXCEEDED = 5
private const val RESULT_RADIO_NOT_AVAILABLE = 9
private const val RESULT_NETWORK_REJECT = 10

/**
 * [SmsSender] over [SmsManager] on the phone's default SMS subscription: the message is split with
 * `divideMessage` and sent as one multipart SMS, each part with its own sent [PendingIntent], delivered to a
 * receiver registered for this send only (not exported, a unique action). Android writes the sent message to
 * the system SMS store, so it shows in the sender's own thread in their SMS app.
 */
class AndroidSmsSender(private val context: Context) : SmsSender {
    @Suppress("ReturnCount")
    override suspend fun send(number: String, text: String): SmsResult {
        if (context.checkSelfPermission(Manifest.permission.SEND_SMS) != PackageManager.PERMISSION_GRANTED) {
            return SmsResult.Failed(SmsSender.NO_PERMISSION)
        }
        val manager = manager() ?: return SmsResult.Failed(SmsSender.NO_SMS)
        val action = "${context.packageName}.SMS_SENT.${UUID.randomUUID()}"
        val results = Channel<Int>(Channel.UNLIMITED)
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                results.trySend(resultCode)
            }
        }
        ContextCompat.registerReceiver(context, receiver, IntentFilter(action), ContextCompat.RECEIVER_NOT_EXPORTED)
        return try {
            val parts = manager.divideMessage(text)
            val sent = ArrayList(
                parts.indices.map { index ->
                    PendingIntent.getBroadcast(
                        context,
                        index,
                        Intent(action).setPackage(context.packageName),
                        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_ONE_SHOT
                    )
                }
            )
            manager.sendMultipartTextMessage(number, null, parts, sent, null)
            // The reason only: never the number or the text.
            awaitParts(results, parts.size).also { if (it is SmsResult.Failed) Log.w(TAG, "not sent: ${it.reason}") }
        } catch (e: CancellationException) {
            throw e
        } catch (_: SecurityException) {
            SmsResult.Failed(SmsSender.NO_PERMISSION)
        } catch (@Suppress("TooGenericExceptionCaught") e: RuntimeException) {
            // A bad number, no SMS on this phone, or whatever a phone maker's SmsManager throws: never a crash of
            // the app scope. The type only: an exception's message could quote the number.
            Log.w(TAG, "SMS refused: ${e.javaClass.simpleName}")
            SmsResult.Failed(SmsSender.NO_SMS)
        } finally {
            context.unregisterReceiver(receiver)
        }
    }

    private fun manager(): SmsManager? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
        context.getSystemService(SmsManager::class.java)
    } else {
        @Suppress("DEPRECATION")
        SmsManager.getDefault()
    }

    private companion object {
        const val TAG = "SmsSender"
    }
}

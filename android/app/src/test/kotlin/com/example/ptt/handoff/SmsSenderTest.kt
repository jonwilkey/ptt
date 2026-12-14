package com.example.ptt.handoff

import android.Manifest
import android.app.Activity
import android.app.Application
import android.telephony.SmsManager
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
class SmsSenderTest {
    private val app: Application = ApplicationProvider.getApplicationContext()

    @Test
    fun sentOnlyWhenEveryPartReportsOk() = runTest {
        val results = Channel<Int>(Channel.UNLIMITED)
        var result: SmsResult? = null
        launch { result = awaitParts(results, 3) }
        results.send(Activity.RESULT_OK)
        results.send(Activity.RESULT_OK)
        runCurrent()
        // Two of three parts are not enough.
        assertNull(result)
        results.send(Activity.RESULT_OK)
        runCurrent()
        assertEquals(SmsResult.Sent, result)
    }

    @Test
    fun theFirstFailedPartIsTheFailure() = runTest {
        val results = Channel<Int>(Channel.UNLIMITED)
        results.send(Activity.RESULT_OK)
        results.send(SmsManager.RESULT_ERROR_NO_SERVICE)
        results.send(SmsManager.RESULT_ERROR_RADIO_OFF)
        assertEquals(SmsResult.Failed("no mobile service"), awaitParts(results, 3))
    }

    @Test
    fun partsThatNeverReportTimeOut() = runTest {
        val results = Channel<Int>(Channel.UNLIMITED)
        var result: SmsResult? = null
        launch { result = awaitParts(results, 2, timeoutMs = 1_000) }
        results.send(Activity.RESULT_OK)
        advanceTimeBy(999)
        assertNull(result)
        advanceTimeBy(2)
        assertEquals(SmsResult.Failed(SmsSender.TIMEOUT), result)
    }

    @Test
    fun resultCodesReadAsPhrases() {
        assertEquals("the phone's radio is off (airplane mode?)", smsFailure(SmsManager.RESULT_ERROR_RADIO_OFF))
        assertEquals("the phone could not send it", smsFailure(SmsManager.RESULT_ERROR_GENERIC_FAILURE))
        assertEquals("SMS error 99", smsFailure(99))
    }

    @Test
    fun withoutThePermissionNothingIsSent() = runTest {
        shadowOf(app).denyPermissions(Manifest.permission.SEND_SMS)
        assertEquals(SmsResult.Failed(SmsSender.NO_PERMISSION), AndroidSmsSender(app).send("+15550101", "Hi"))
        assertNull(shadowOf(app.getSystemService(SmsManager::class.java)).lastSentMultipartTextMessageParams)
    }

    @Test
    fun aPhoneWithoutSmsFailsAndLeavesNoReceiverBehind() = runTest {
        // Robolectric's SmsManager has no SMS service, like a phone or tablet without telephony.
        shadowOf(app).grantPermissions(Manifest.permission.SEND_SMS)
        assertEquals(SmsResult.Failed(SmsSender.NO_SMS), AndroidSmsSender(app).send("+15550101", "Hi"))
        val actions = shadowOf(app).registeredReceivers.flatMap { wrapper ->
            val filter = wrapper.intentFilter
            (0 until filter.countActions()).map { filter.getAction(it) }
        }
        assertTrue(actions.none { it.contains("SMS_SENT") })
    }
}

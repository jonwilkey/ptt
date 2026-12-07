package com.example.ptt.update

import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Column
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.datastore.preferences.core.PreferenceDataStoreFactory
import com.example.ptt.BuildConfig
import com.example.ptt.MainActivity
import com.example.ptt.R
import com.example.ptt.data.SettingsRepository
import com.example.ptt.net.ApiResult
import com.example.ptt.net.AppLatestResponse
import com.example.ptt.net.PttApi
import com.example.ptt.outbox.FakePttApi
import java.io.File
import java.time.Clock
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import org.junit.After
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

@RunWith(RobolectricTestRunner::class)
class AppVersionSectionTest {
    @get:Rule
    val tmp = TemporaryFolder()

    @get:Rule
    val compose = createAndroidComposeRule<MainActivity>()

    /** The server's answers to the update checks, one per check, held back until the test sends them. */
    private val answers = Channel<ApiResult<AppLatestResponse>>(Channel.UNLIMITED)
    private val api = object : PttApi by FakePttApi() {
        override suspend fun getAppLatest() = answers.receive()
    }
    private val upToDate = ApiResult.Success(AppLatestResponse("0.4.0", 4000, "00", 1, 0, "/v1/app/apk/0.4.0"))
    private val packages = object : PackageFacts {
        override fun installed() = ApkFacts("com.example.ptt", 4000, listOf("c1"))

        override fun archive(file: File): ApkFacts? = null
    }

    @After
    fun tearDown() {
        InstallPrompt.clearDirect()
    }

    private fun str(id: Int, vararg args: Any) = compose.activity.getString(id, *args)

    /** The check finishes on DataStore's thread after the server answers, which Compose's idle wait does not see. */
    private fun awaitText(text: String) =
        compose.waitUntil(5_000) { compose.onAllNodesWithText(text).fetchSemanticsNodes().isNotEmpty() }

    private fun show() {
        val settings = SettingsRepository(PreferenceDataStoreFactory.create { tmp.newFile("s.preferences_pb") })
        val checker = UpdateChecker(
            api,
            settings,
            packages,
            ApkInstaller { _, _ -> true },
            { false },
            Clock.systemUTC(),
            File(tmp.root, "update"),
            Dispatchers.Unconfined
        )
        val updates =
            UpdateViewModel(MinSupported(settings, 4000), checker, CoroutineScope(Job() + Dispatchers.Unconfined))
        compose.activity.setContent { Column { AppVersionSection(updates) } }
    }

    @Test(timeout = 60_000)
    fun showsTheVersionAndTheButtonChecksAndSaysWhenNothingIsNewer() {
        show()
        compose.onNodeWithText("Version ${BuildConfig.VERSION_NAME}").assertExists()
        compose.onNodeWithText(str(R.string.update_checking)).assertDoesNotExist()

        compose.onNodeWithText(str(R.string.home_check_update)).performClick()
        compose.onNodeWithText(str(R.string.update_checking)).assertExists()
        compose.onNodeWithText(str(R.string.home_check_update)).assertIsNotEnabled()

        answers.trySend(upToDate)
        awaitText(str(R.string.update_status_current))
        compose.onNodeWithText(str(R.string.update_checking)).assertDoesNotExist()
        compose.onNodeWithText(str(R.string.home_check_update)).assertIsEnabled()
    }

    @Test(timeout = 60_000)
    fun aFailedCheckIsReportedAndCanBeRetried() {
        show()
        compose.onNodeWithText(str(R.string.home_check_update)).performClick()
        answers.trySend(ApiResult.Retryable(status = 503))
        awaitText(str(R.string.update_status_failed))

        compose.onNodeWithText(str(R.string.home_check_update)).performClick()
        compose.onNodeWithText(str(R.string.update_checking)).assertExists()
        answers.trySend(upToDate)
        awaitText(str(R.string.update_status_current))
        compose.onNodeWithText(str(R.string.update_status_failed)).assertDoesNotExist()
    }
}

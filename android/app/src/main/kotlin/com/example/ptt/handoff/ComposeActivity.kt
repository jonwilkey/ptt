package com.example.ptt.handoff

import android.content.Context
import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.lifecycle.lifecycleScope
import com.example.ptt.talk.SendRequest
import com.example.ptt.ui.theme.PttTheme
import dagger.hilt.android.AndroidEntryPoint
import kotlinx.coroutines.launch

/** The intent contract of [ComposeActivity]: compose a [level] text page to one person. */
object ComposeIntents {
    const val EXTRA_USER_ID = "com.example.ptt.extra.COMPOSE_USER_ID"
    const val EXTRA_LEVEL = "com.example.ptt.extra.COMPOSE_LEVEL"

    /** Display only; absent if the opener could not name the person. */
    const val EXTRA_NAME = "com.example.ptt.extra.COMPOSE_NAME"

    fun intent(context: Context, toUser: String, level: String, name: String?): Intent =
        Intent(context, ComposeActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            .putExtra(EXTRA_USER_ID, toUser)
            .putExtra(EXTRA_LEVEL, level)
            .apply { if (name != null) putExtra(EXTRA_NAME, name) }

    internal fun request(intent: Intent): SendRequest? {
        val userId = intent.getStringExtra(EXTRA_USER_ID)
        val level = intent.getStringExtra(EXTRA_LEVEL)
        return if (userId != null && level != null) {
            SendRequest(userId, level, intent.getStringExtra(EXTRA_NAME))
        } else {
            null
        }
    }
}

/**
 * Hosts [ComposeScreen], opened by choosing Text in the chooser (on the Family screen, or from the widget after
 * the unlock). Not exported, not in Recents, and never over the lock screen. It finishes once the text page is
 * sent (the status screen opens instead), or on Close. Process death loses the message: it is never saved.
 */
@AndroidEntryPoint
class ComposeActivity : ComponentActivity() {
    private val viewModel: ComposeViewModel by viewModels()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        val request = ComposeIntents.request(intent)
        if (request == null) {
            finishAndRemoveTask()
            return
        }
        viewModel.open(request)
        lifecycleScope.launch { viewModel.events.collect { finishAndRemoveTask() } }
        setContent {
            PttTheme {
                val ui by viewModel.ui.collectAsState()
                val confirm by viewModel.confirm.collectAsState()
                BackHandler(onBack = viewModel::close)
                ComposeScreen(ui, viewModel::edit, viewModel::send, viewModel::close)
                confirm?.let { EndPageDialog(it.peerName, viewModel::confirmEnd, viewModel::dismissConfirm) }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        ComposeIntents.request(intent)?.let(viewModel::open)
    }
}

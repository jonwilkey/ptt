package com.example.ptt.setup

import android.Manifest
import android.content.ActivityNotFoundException
import android.content.Context
import androidx.activity.compose.LocalActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.core.app.ActivityCompat
import androidx.hilt.lifecycle.viewmodel.compose.hiltViewModel
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import com.example.ptt.R
import com.example.ptt.talk.TestAlertSection
import com.example.ptt.talk.TestAlertViewModel

private const val GREEN_ARGB = 0xFF1B7F3BL
private const val RED_ARGB = 0xFFB3261EL
private const val GREEN_DARK_ARGB = 0xFF6FCF8BL
private const val RED_DARK_ARGB = 0xFFFFB4AAL
private const val DARK_LUMINANCE = 0.5f
private val Green = Color(GREEN_ARGB)
private val Red = Color(RED_ARGB)
private val GreenDark = Color(GREEN_DARK_ARGB)
private val RedDark = Color(RED_DARK_ARGB)

@Composable
fun ChecklistScreen(viewModel: SetupViewModel, onBack: () -> Unit) {
    // Recheck whenever the user comes back from a Settings page.
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) { viewModel.refreshChecklist() }
    val state by viewModel.checklistState.collectAsState()
    val context = LocalContext.current
    Column(
        modifier = Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        Text(stringResource(R.string.setup_title), style = MaterialTheme.typography.headlineMedium)
        Text(stringResource(R.string.setup_intro))
        state.rows.forEach { row ->
            if (row.item == ChecklistItem.CALL_PHONE) {
                CallPhoneRow(row, viewModel::refreshChecklist) { open(context, row.item) }
            } else {
                ChecklistRowView(row) { open(context, row.item) }
            }
        }
        val testAlert: TestAlertViewModel = hiltViewModel()
        val testState by testAlert.state.collectAsState()
        TestAlertSection(testState, testAlert::start, testAlert::cancel)
        TextButton(onClick = onBack) { Text(stringResource(R.string.back)) }
    }
}

/**
 * The `CALL_PHONE` row asks for the permission itself and remembers how the request ended, so it can tell a
 * refusal in the dialog from Android's restricted settings, which refuse without showing one (ADR 0022). Both
 * lead to the app's info page; the restricted case explains the "Allow restricted settings" step.
 */
@Composable
private fun CallPhoneRow(row: ChecklistRow, onChanged: () -> Unit, onOpen: () -> Unit) {
    val context = LocalContext.current
    val activity = LocalActivity.current
    val permission = Manifest.permission.CALL_PHONE
    val rationale = { activity?.let { ActivityCompat.shouldShowRequestPermissionRationale(it, permission) } == true }
    // Saved: the result can arrive in a new activity (rotation, or process death behind the dialog).
    var rationaleBefore by rememberSaveable { mutableStateOf(false) }
    val request = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        val outcome = PermissionRequests.outcome(granted, rationaleBefore, rationale())
        PermissionRequests.record(context, permission, outcome)
        onChanged()
    }
    val ask = {
        rationaleBefore = rationale()
        request.launch(permission)
    }
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        RowHeader(row)
        val detail = when (row.permission) {
            PermissionState.NOT_ASKED -> R.string.check_call_phone_not_asked
            PermissionState.DENIED -> R.string.check_call_phone_denied
            PermissionState.RESTRICTED -> R.string.check_call_phone_restricted
            PermissionState.GRANTED, null -> null
        }
        if (detail != null) Text(stringResource(detail))
        when (row.permission) {
            PermissionState.NOT_ASKED -> OutlinedButton(onClick = ask) { Text(stringResource(R.string.check_allow)) }

            PermissionState.DENIED -> {
                OutlinedButton(onClick = ask) { Text(stringResource(R.string.check_allow)) }
                OutlinedButton(onClick = onOpen) { Text(stringResource(R.string.open_settings)) }
            }

            PermissionState.RESTRICTED -> {
                OutlinedButton(onClick = onOpen) { Text(stringResource(R.string.open_settings)) }
                TextButton(onClick = ask) { Text(stringResource(R.string.check_ask_again)) }
            }

            PermissionState.GRANTED, null -> Unit
        }
    }
}

@Composable
private fun RowHeader(row: ChecklistRow) {
    Text(stringResource(row.item.title), style = MaterialTheme.typography.titleMedium)
    // The status is always spelled out: colour is never the only signal.
    val dark = MaterialTheme.colorScheme.surface.luminance() < DARK_LUMINANCE
    val (label, color) = when (row.status) {
        RowStatus.PASS -> R.string.status_ok to if (dark) GreenDark else Green
        RowStatus.FAIL -> R.string.status_fail to if (dark) RedDark else Red
        RowStatus.UNKNOWN -> R.string.status_unknown to MaterialTheme.colorScheme.onSurfaceVariant
        RowStatus.INFO -> R.string.status_info to MaterialTheme.colorScheme.onSurfaceVariant
    }
    Text(stringResource(label), color = color, style = MaterialTheme.typography.labelLarge)
    Text(stringResource(row.item.why))
}

@Composable
private fun ChecklistRowView(row: ChecklistRow, onOpen: () -> Unit) {
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        RowHeader(row)
        row.oem.forEach { Text(stringResource(it.title) + ": " + stringResource(it.instructions)) }
        if (row.item != ChecklistItem.FOREGROUND_SERVICES && row.status != RowStatus.PASS) {
            OutlinedButton(onClick = onOpen) { Text(stringResource(R.string.open_settings)) }
        }
    }
}

private fun open(context: Context, item: ChecklistItem) {
    try {
        context.startActivity(ChecklistLinks.intentFor(item, context.packageName))
    } catch (_: ActivityNotFoundException) {
        // Some phones lack the specific page: the app's own settings page always exists.
        try {
            context.startActivity(ChecklistLinks.appDetails(context.packageName))
        } catch (_: ActivityNotFoundException) {
            // Nothing more to try.
        }
    }
}

package com.example.ptt.update

import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.res.stringResource
import com.example.ptt.BuildConfig
import com.example.ptt.R

/** Home's installed version and a "Check for update" button, for when the daily update has not arrived. */
@Composable
fun AppVersionSection(updates: UpdateViewModel) {
    val status by updates.status.collectAsState()
    Text(stringResource(R.string.home_app_version, BuildConfig.VERSION_NAME))
    OutlinedButton(onClick = updates::updateNow, enabled = status != UpdateOutcome.Running) {
        Text(stringResource(R.string.home_check_update))
    }
    updateStatusText(status, R.string.update_status_current)?.let { Text(stringResource(it)) }
}

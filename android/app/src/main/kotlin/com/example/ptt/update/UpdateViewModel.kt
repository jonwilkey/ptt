package com.example.ptt.update

import androidx.lifecycle.ViewModel
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch

/** Drives the update buttons on home and "Update required". The check runs on the application scope. */
@HiltViewModel
class UpdateViewModel @Inject constructor(
    minSupported: MinSupported,
    private val checker: UpdateChecker,
    private val scope: CoroutineScope
) : ViewModel() {
    /** Whether this app is older than the server's minimum. */
    val required: Flow<Boolean> = minSupported.required

    val status: StateFlow<UpdateOutcome?> = checker.status

    /**
     * An update button: the check at once, and the install confirmation opened directly when one is needed.
     * A press during a run leaves the flag to that run.
     */
    fun updateNow() {
        InstallPrompt.expectDirect()
        scope.launch {
            when (checker.check()) {
                is UpdateOutcome.Installing, UpdateOutcome.Running -> Unit
                else -> InstallPrompt.clearDirect()
            }
        }
    }
}

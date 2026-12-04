package com.clipulse.android.ui.components

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.clipulse.android.R
import com.clipulse.android.data.model.AccountSetup
import com.clipulse.android.ui.common.DateDisplay
import com.clipulse.android.ui.common.SETUP_ADDRESS
import com.clipulse.android.ui.common.shareSetupLink

/**
 * For an account with nothing synced: what to do on the Mac, the link to send there, and another
 * look. The same steps in the same order as the iPhone's card.
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
fun SetupCard(
    setup: AccountSetup,
    isChecking: Boolean,
    onCheckAgain: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    Card(modifier = modifier.fillMaxWidth()) {
        Column(modifier = Modifier.padding(16.dp)) {
            val steps: List<String> = when (setup) {
                is AccountSetup.NoComputer -> {
                    SetupTitle(stringResource(R.string.setup_title))
                    SetupNote(stringResource(R.string.setup_body))
                    listOf(
                        stringResource(R.string.setup_step_install, SETUP_ADDRESS),
                        if (setup.signInEmail != null) {
                            stringResource(R.string.setup_step_sign_in, setup.signInEmail)
                        } else {
                            stringResource(R.string.setup_step_sign_in_same_account)
                        },
                        stringResource(R.string.setup_step_use),
                    )
                }
                is AccountSetup.NothingSent -> {
                    SetupTitle(stringResource(R.string.setup_waiting_title, setup.computerName))
                    val locale = LocalConfiguration.current.locales[0]
                    val lastSeen = setup.lastSeenAt?.let { DateDisplay.dateTime(it, locale) }
                    if (lastSeen != null) {
                        SetupNote(stringResource(R.string.card_last_seen, lastSeen))
                    }
                    listOf(
                        stringResource(R.string.setup_waiting_step_open),
                        stringResource(R.string.setup_step_use),
                    )
                }
            }
            Spacer(Modifier.height(12.dp))
            steps.forEachIndexed { index, step ->
                // One TalkBack stop for each step: the number and its sentence.
                Row(modifier = Modifier.semantics(mergeDescendants = true) {}.padding(vertical = 4.dp)) {
                    Text("${index + 1}.", style = MaterialTheme.typography.bodyMedium, modifier = Modifier.width(24.dp))
                    Text(step, style = MaterialTheme.typography.bodyMedium)
                }
            }
            Spacer(Modifier.height(12.dp))
            // Wraps: translated labels at large font scale do not fit one row.
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                // The first button is the next thing to do.
                if (setup is AccountSetup.NoComputer) {
                    Button(onClick = { shareSetupLink(context) }) { Text(stringResource(R.string.setup_send_link)) }
                    OutlinedButton(onClick = onCheckAgain, enabled = !isChecking) { Text(stringResource(R.string.setup_check_again)) }
                } else {
                    Button(onClick = onCheckAgain, enabled = !isChecking) { Text(stringResource(R.string.setup_check_again)) }
                    OutlinedButton(onClick = { shareSetupLink(context) }) { Text(stringResource(R.string.setup_send_link)) }
                }
            }
        }
    }
}

@Composable
private fun SetupTitle(text: String) {
    Text(text, style = MaterialTheme.typography.titleMedium, modifier = Modifier.semantics { heading() })
}

@Composable
private fun SetupNote(text: String) {
    Text(
        text,
        style = MaterialTheme.typography.bodyMedium,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
        modifier = Modifier.padding(top = 4.dp),
    )
}

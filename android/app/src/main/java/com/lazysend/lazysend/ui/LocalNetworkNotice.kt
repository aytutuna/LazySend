package com.lazysend.lazysend.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import com.lazysend.lazysend.R

/**
 * What a phone on Android 17 or later says while it may not reach other devices on the network. Without that permission it can neither
 * pair with a computer, nor send to one, nor be found by one. Allow asks again; when the system no longer shows its question, the
 * settings of the app are the way.
 */
@Composable
fun LocalNetworkNotice(denied: Boolean, onAllow: () -> Unit, onSettings: () -> Unit) {
    if (!denied) return
    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(stringResource(R.string.local_network_off), color = MaterialTheme.colorScheme.error)
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Button(onClick = onAllow) { Text(stringResource(R.string.allow)) }
            OutlinedButton(onClick = onSettings) { Text(stringResource(R.string.open_settings)) }
        }
    }
}

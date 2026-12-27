package com.stepanok.bulava.ui.main

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.stepanok.bulava.link.LinkState
import com.stepanok.bulava.link.Unreached
import com.stepanok.bulava.resources.*
import com.stepanok.bulava.ui.components.BulavaButton
import com.stepanok.bulava.ui.components.ButtonKind
import com.stepanok.bulava.ui.components.SectionHeader
import com.stepanok.bulava.ui.theme.Bulava
import com.stepanok.bulava.ui.theme.Metrics
import org.jetbrains.compose.resources.stringResource

@Composable
internal fun AwayQuestion(answer: (Boolean) -> Unit) {
    val c = Bulava.colors
    Column(Modifier.fillMaxSize().background(c.background).statusBarsPadding().navigationBarsPadding()
        .verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.Center) {
        SectionHeader(stringResource(Res.string.away_title))
        Column(Modifier.padding(horizontal = Metrics.gutter).padding(bottom = 24.dp)) {
            Text(stringResource(Res.string.away_question), style = Bulava.type.title, color = c.text,
                modifier = Modifier.semantics { heading() })
            Spacer(Modifier.height(16.dp))
            Text(stringResource(Res.string.settings_privacy), style = Bulava.type.body, color = c.textSecondary)
            Spacer(Modifier.height(12.dp))
            Text(stringResource(Res.string.away_power), style = Bulava.type.callout, color = c.textSecondary)
            Spacer(Modifier.height(24.dp))
            BulavaButton(stringResource(Res.string.away_allow), { answer(true) }, Modifier.fillMaxWidth())
            Spacer(Modifier.height(8.dp))
            BulavaButton(stringResource(Res.string.away_home), { answer(false) }, Modifier.fillMaxWidth(),
                kind = ButtonKind.Secondary)
        }
    }
}

@Composable
internal fun connectedLine(link: LinkState.Connected): String =
    stringResource(if (link.away) Res.string.away_connected else Res.string.status_connected, link.desktop.name)

/** [language] is that of the words around it, which follow the Mac's and not the phone's. */
internal expect fun offlineTime(ms: Long, language: String): String

@Composable
internal fun offlineCopy(why: Unreached, mac: String, pairing: Boolean = false): Pair<String, String> =
    when (why) {
        Unreached.Silent -> stringResource(Res.string.status_offline, mac) to
            stringResource(if (pairing) Res.string.pairing_silent else Res.string.status_offline_body)
        Unreached.OlderMac -> stringResource(Res.string.status_offline, mac) to stringResource(Res.string.older_mac_body)
        Unreached.NoInternet -> stringResource(Res.string.no_net) to stringResource(Res.string.no_net_body)
        Unreached.RelayDown -> stringResource(Res.string.server_down) to stringResource(Res.string.server_down_body)
        is Unreached.MacGone -> {
            val since = why.sinceMs
            val title = if (since == null) stringResource(Res.string.mac_gone)
                else stringResource(Res.string.mac_since, offlineTime(since, stringResource(Res.string.language_tag)))
            title to stringResource(Res.string.mac_gone_body)
        }
        is Unreached.HomeOnly -> stringResource(if (why.asked) Res.string.home_pending else Res.string.home_only) to
            stringResource(Res.string.home_body)
    }

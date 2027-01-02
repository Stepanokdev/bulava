package com.stepanok.bulava.ui.chat

import androidx.compose.animation.core.*
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.stepanok.bulava.link.*
import com.stepanok.bulava.resources.*
import com.stepanok.bulava.state.AppController
import com.stepanok.bulava.ui.components.*
import com.stepanok.bulava.ui.main.offlineTime
import com.stepanok.bulava.ui.system.systemClickable
import com.stepanok.bulava.ui.theme.*
import kotlinx.coroutines.delay
import org.jetbrains.compose.resources.stringResource

internal expect fun runMotionAllowed(): Boolean

@Composable
private fun pulse(active: Boolean): Modifier {
    if (!active || !runMotionAllowed()) return Modifier
    val opacity by rememberInfiniteTransition().animateFloat(
        initialValue = 1f, targetValue = 0.45f,
        animationSpec = infiniteRepeatable(tween(1200), RepeatMode.Reverse),
    )
    return Modifier.graphicsLayer { alpha = opacity }
}

private val RunStop.active get() = state == "running" || state == "delivered"

@Composable
internal fun RunStrip(run: ChatRun, onClick: () -> Unit) {
    val c = Bulava.colors
    Row(Modifier.fillMaxWidth().heightIn(min = Metrics.touch).systemClickable(onClick = onClick),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        if (run.stops.isNotEmpty()) {
            Row(Modifier.width((run.stops.size * 14).coerceAtMost(84).dp),
                horizontalArrangement = Arrangement.spacedBy(2.dp)) {
                for (stop in run.stops) {
                    val color = if (stop.state == "queued") c.lineStrong else toneColor(stop.tone)
                    Spacer(Modifier.weight(1f).height(6.dp).then(pulse(run.live && stop.active))
                        .background(color, CircleShape))
                }
            }
        }
        Text(run.current.orEmpty(), style = Bulava.type.meta, color = c.textSecondary,
            modifier = Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis)
        Text(stringResource(Res.string.run_show), style = Bulava.type.meta, color = c.accentEmphasis)
    }
}

@Composable
fun RunScreen(controller: AppController, chatID: String, onBack: () -> Unit) {
    val chats by controller.chats.collectAsState()
    val link by controller.link.state.collectAsState()
    val state = chats[chatID]?.state
    val run = state?.run
    val c = Bulava.colors
    Column(Modifier.fillMaxSize().background(c.background).statusBarsPadding()) {
        ScreenBar(stringResource(Res.string.run_menu), onBack)
        Column(Modifier.align(Alignment.CenterHorizontally).widthIn(max = 560.dp).fillMaxWidth()
            .verticalScroll(rememberScrollState()).navigationBarsPadding()
            .padding(horizontal = Metrics.gutter, vertical = 20.dp)) body@{
            if (link !is LinkState.Connected) {
                Text(stringResource(if (state == null) Res.string.run_offline else Res.string.context_stale),
                    style = Bulava.type.meta, color = c.orange, modifier = Modifier.padding(bottom = 12.dp))
                if (state == null) return@body
            }
            if (run == null) {
                Text(stringResource(if (state == null) Res.string.report_loading else Res.string.run_empty),
                    style = Bulava.type.callout, color = c.textSecondary)
                return@body
            }
            run.pipeline?.takeIf { it.isNotBlank() }?.let {
                Text(it, style = Bulava.type.title, color = c.text, modifier = Modifier.semantics { heading() })
                Spacer(Modifier.height(12.dp))
            }
            Row(Modifier.semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite }) {
                StatusDot(run.tone, Modifier.padding(top = 7.dp))
                Spacer(Modifier.width(10.dp))
                Column {
                    Text(run.sentence, style = Bulava.type.bodyStrong, color = c.text)
                    run.detail?.let { Text(it, style = Bulava.type.caption, color = c.textSecondary) }
                }
            }
            Hairline(Modifier.padding(vertical = 20.dp))
            run.stops.forEachIndexed { index, stop ->
                StopRow(stop, run.live, index < run.stops.lastIndex)
            }
            run.startedAtMs?.let { RunTime(controller, it, run.lastAtMs, run.live) }
        }
    }
}

@Composable
private fun StopRow(stop: RunStop, live: Boolean, next: Boolean) {
    val c = Bulava.colors
    val finished = stop.state in listOf("done", "verified", "skipped", "unavailable")
    val line = if (finished) c.green.copy(alpha = 0.45f) else c.lineStrong
    Row(Modifier.fillMaxWidth().drawBehind {
        if (next) {
            val x = 10.dp.toPx()
            drawLine(line, Offset(x, 24.dp.toPx()), Offset(x, size.height - 2.dp.toPx()), Metrics.hairline.toPx())
        }
    }) {
        StopGlyph(stop, live)
        Column(Modifier.weight(1f).padding(start = 12.dp, bottom = 20.dp).heightIn(min = 20.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)) {
            for (step in stop.steps) {
                Column(Modifier.padding(start = if (stop.steps.size > 1) 12.dp else 0.dp)
                    .semantics(mergeDescendants = true) {}) {
                    Text(step.title, style = Bulava.type.bodyStrong, color = c.text)
                    step.round?.let { Text(it, style = Bulava.type.meta, color = c.textSecondary) }
                    Text(step.label, style = Bulava.type.caption, color = toneColor(step.tone))
                    step.note?.let { Text(it, style = Bulava.type.meta, color = c.textFaint) }
                }
            }
        }
    }
}

@Composable
private fun StopGlyph(stop: RunStop, live: Boolean) {
    val c = Bulava.colors
    val tint = toneColor(stop.tone)
    Box(Modifier.size(20.dp), contentAlignment = Alignment.Center) {
        when (stop.state) {
            "running", "delivered" -> StatusDot(stop.tone, pulse(live), 11.dp)
            "done", "verified", "failed" -> Icon(
                if (stop.state == "failed") Icons.Close else Icons.Check, null,
                Modifier.fillMaxSize().background(tint, CircleShape).padding(3.dp), tint = c.background)
            "retrying" -> Icon(Icons.Refresh, null,
                Modifier.fillMaxSize().background(c.orangeSoft, CircleShape).padding(3.dp), tint = tint)
            else -> Canvas(Modifier.fillMaxSize()) {
                val waiting = stop.state == "waiting" || stop.state == "parked"
                val dash = if (stop.state in listOf("skipped", "unavailable", "cancelled"))
                    PathEffect.dashPathEffect(floatArrayOf(2.dp.toPx(), 2.dp.toPx())) else null
                drawCircle(if (waiting) tint else c.lineStrong, radius = 9.dp.toPx(),
                    style = Stroke(1.5.dp.toPx(), pathEffect = dash))
                if (waiting) for (x in listOf(8.dp.toPx(), 12.dp.toPx())) {
                    drawLine(tint, Offset(x, 7.dp.toPx()), Offset(x, 13.dp.toPx()), 2.dp.toPx())
                }
            }
        }
    }
}

@Composable
private fun RunTime(controller: AppController, start: Long, last: Long?, live: Boolean) {
    val end by produceState(if (live) controller.nowMs() else last, start, last, live) {
        if (!live) value = last
        while (live) {
            value = controller.nowMs()
            delay(1000)
        }
    }
    val time = offlineTime(start, stringResource(Res.string.language_tag))
    val duration = end?.let { (it - start).coerceAtLeast(0L) }
    val suffix = when {
        duration == null -> ""
        duration < 60000 || duration >= 3600000 -> " · " + elapsed(duration)
        else -> " · " + stringResource(Res.string.run_minutes, duration / 60000)
    }
    Text(stringResource(Res.string.run_started, time) + suffix, style = Bulava.type.meta, color = Bulava.colors.textFaint)
}

@Composable
internal fun PlaceBar(
    place: ChatPlace, chatTitle: String, controller: AppController,
    onAutomation: (String) -> Unit, onDiff: (String, String) -> Unit, onReport: (String, String) -> Unit,
) {
    val c = Bulava.colors
    val title = place.title?.takeIf { it.isNotBlank() }
    val id = place.automationID
    Row(Modifier.fillMaxWidth().background(c.surface).padding(horizontal = Metrics.gutter),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Column(Modifier.weight(1f).heightIn(min = Metrics.touch)
            .then(if (id != null && title != null) Modifier.systemClickable { onAutomation(id) } else Modifier)
            .padding(vertical = 6.dp), verticalArrangement = Arrangement.Center) {
            if (title != null) Text(title, style = Bulava.type.meta, color = if (id != null) c.accentEmphasis else c.text)
            if (place.line.isNotBlank()) Text(place.line, style = Bulava.type.meta, color = c.textSecondary)
        }
        place.changes?.let { action ->
            val ref = action.target
            val name = title ?: chatTitle
            if (action.kind == "diff" && ref != null) {
                BulavaButton(action.label, { onDiff(ref, name) }, Modifier.widthIn(max = 144.dp),
                    kind = ButtonKind.Quiet, enabled = controller.link.isConnected && action.disabledReason == null)
            } else {
                MacActions(listOf(action), onInvoke = { a, input -> controller.invokeNow(a, input) },
                    onReport = { a -> a.target?.let { onReport(it, name) } },
                    enabled = controller.link.isConnected, modifier = Modifier.widthIn(max = 144.dp))
            }
        }
    }
    Hairline()
}

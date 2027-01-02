package com.stepanok.bulava.ui.automations

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.semantics.*
import androidx.compose.ui.state.ToggleableState
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.stepanok.bulava.link.*
import com.stepanok.bulava.resources.*
import com.stepanok.bulava.state.AppController
import com.stepanok.bulava.state.AppController.Asked
import com.stepanok.bulava.ui.components.*
import com.stepanok.bulava.ui.system.*
import com.stepanok.bulava.ui.theme.Bulava
import com.stepanok.bulava.ui.theme.Icons
import com.stepanok.bulava.ui.theme.Metrics
import com.stepanok.bulava.ui.theme.toneColor
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlin.uuid.ExperimentalUuidApi
import kotlin.uuid.Uuid
import org.jetbrains.compose.resources.stringResource

private class Reading<T : Any>(val controller: AppController, val scope: CoroutineScope) {
    var data by mutableStateOf<T?>(null)
    var failure by mutableStateOf<Asked.Refused?>(null)
    var reload by mutableIntStateOf(0)
    private val pending = mutableStateMapOf<String, Boolean>()
    private val accepted = mutableStateMapOf<String, Boolean>()

    fun checked(a: Automation) = pending[a.id] ?: accepted[a.id] ?: a.enabled
    fun changing(a: Automation) = a.id in pending

    fun switch(a: Automation, on: Boolean) {
        if (changing(a)) return
        pending[a.id] = on
        scope.launch {
            when (val answer = controller.setAutomation(a.id, on)) {
                is Asked.Done -> accepted[a.id] = on
                is Asked.Refused -> controller.sayRefused(answer)
            }
            pending.remove(a.id)
            reload++
        }
    }

    suspend fun poll(read: suspend (Boolean) -> Asked<T>) {
        val generation = reload
        while (true) {
            val answer = read(data != null)
            if (generation != reload) return
            when (answer) {
                is Asked.Done -> {
                    data = answer.value
                    failure = null
                    accepted.clear()
                }
                is Asked.Refused -> {
                    failure = answer
                    if (answer.code == ErrorCodes.NOT_FOUND) return
                }
            }
            delay(4_000)
        }
    }
}

@Composable
private fun <T : Any> Reading<T>.Frame(
    onBack: () -> Unit,
    bar: @Composable () -> Unit,
    content: @Composable (T) -> Unit,
) {
    val c = Bulava.colors
    val value = data
    val gone = failure?.code == ErrorCodes.NOT_FOUND
    Column(Modifier.fillMaxSize().background(c.background).statusBarsPadding().navigationBarsPadding(),
        horizontalAlignment = Alignment.CenterHorizontally) {
        Column(Modifier.widthIn(max = 560.dp).fillMaxSize()) {
            if (gone) ScreenBar(stringResource(Res.string.automation_title), onBack) else bar()
            if (value == null || gone) {
                Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(32.dp),
                    verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterVertically),
                    horizontalAlignment = Alignment.CenterHorizontally) {
                    if (failure == null) CircularProgressIndicator(Modifier.size(24.dp), color = c.accent, strokeWidth = 2.dp)
                    val label = when {
                        gone -> Res.string.automation_gone
                        failure != null -> Res.string.automation_offline
                        else -> Res.string.automation_loading
                    }
                    Text(stringResource(label), style = Bulava.type.callout, color = c.textSecondary, textAlign = TextAlign.Center)
                    if (gone) BulavaButton(stringResource(Res.string.cd_back), onBack)
                }
            } else {
                if (failure != null) Text(stringResource(Res.string.context_stale), style = Bulava.type.meta,
                    color = c.orange, modifier = Modifier.padding(horizontal = Metrics.gutter, vertical = 8.dp))
                Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(bottom = 24.dp)) {
                    content(value)
                }
            }
        }
    }
}

@Composable
private fun Reading<*>.Toggle(a: Automation) {
    val on = checked(a)
    val enabled = !changing(a)
    Box(Modifier.defaultMinSize(minWidth = Metrics.touch, minHeight = Metrics.touch)
        .systemClickable(enabled = enabled, role = Role.Switch) { switch(a, !on) }
        .semantics {
            contentDescription = a.name
            toggleableState = ToggleableState(on)
        }, contentAlignment = Alignment.Center) {
        SystemSwitch(on, { switch(a, it) }, enabled = enabled, modifier = Modifier.clearAndSetSemantics {})
    }
}

@Composable
fun AutomationsScreen(
    controller: AppController,
    onBack: () -> Unit,
    onOpen: (id: String) -> Unit,
    onNew: (productID: String?) -> Unit,
    onOpenChat: (ChatSummary) -> Unit,
    onOpenDiff: (ref: String, title: String) -> Unit,
    onOpenReport: (target: String, title: String) -> Unit,
) {
    val scope = rememberCoroutineScope()
    val list = remember(controller) { Reading<Automations>(controller, scope) }
    LaunchedEffect(list, list.reload) { list.poll { controller.automations() } }
    val create = stringResource(Res.string.automation_new)
    val c = Bulava.colors
    list.Frame(onBack, bar = {
        ScreenBar(stringResource(Res.string.automation_title), onBack) {
            if (list.data?.canCreate == true) IconAction(Icons.Plus, create, { onNew(null) }, tint = c.accentEmphasis)
        }
    }) { page ->
        if (page.waiting.isNotEmpty()) {
            SectionHeader(stringResource(Res.string.automation_waiting), Modifier.semantics { heading() })
            for (run in page.waiting) key(run.id) {
                list.Run(run, onOpenChat, onOpenDiff, onOpenReport, onOpen)
            }
        }
        if (page.waiting.isEmpty() && page.groups.all { it.automations.isEmpty() }) {
            Column(Modifier.fillMaxWidth().padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(16.dp)) {
                Text(stringResource(Res.string.automation_empty), style = Bulava.type.callout,
                    color = c.textSecondary, textAlign = TextAlign.Center)
                if (page.canCreate) BulavaButton(create, { onNew(null) }, icon = Icons.Plus)
            }
        } else for (group in page.groups) key(group.productID) {
            Row(Modifier.fillMaxWidth().padding(start = Metrics.gutter, end = 4.dp, top = 8.dp)
                .heightIn(min = Metrics.touch), verticalAlignment = Alignment.CenterVertically) {
                Eyebrow(group.product, Modifier.weight(1f).semantics { heading() })
                if (page.canCreate) IconAction(Icons.Plus, "$create · ${group.product}", { onNew(group.productID) },
                    tint = c.accentEmphasis, size = 19.dp)
            }
            for (a in group.automations) key(a.id) {
                list.Summary(a) { onOpen(a.id) }
            }
        }
    }
}

@Composable
private fun Reading<*>.Summary(a: Automation, open: () -> Unit) {
    val c = Bulava.colors
    Row(Modifier.fillMaxWidth().padding(horizontal = Metrics.gutter), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f).heightIn(min = Metrics.touch).systemClickable(pressedFill = c.surfaceMuted, onClick = open)
            .padding(end = 12.dp, top = 12.dp, bottom = 12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                if (a.waiting > 0) {
                    val waiting = stringResource(Res.string.automation_waiting)
                    StatusDot("attention", Modifier.semantics { contentDescription = waiting })
                    Spacer(Modifier.width(8.dp))
                }
                Text(a.name, style = Bulava.type.bodyStrong, color = if (checked(a)) c.text else c.textSecondary)
            }
            Text(join(a.line, a.folder), style = Bulava.type.caption, color = c.textSecondary)
            if (a.recent.isNotEmpty()) {
                FlowRowCompat(Modifier.semantics { contentDescription = a.recent.joinToString(", ") { it.label } }, 4.dp) {
                    for (dot in a.recent) Box(Modifier.size(7.dp, 12.dp), contentAlignment = Alignment.Center) {
                        if (dot.quiet) StatusDot(dot.tone, Modifier.alpha(0.45f), 5.dp)
                        else StatusDot(dot.tone, size = 7.dp)
                    }
                }
            }
            if (a.status.isNotBlank()) Text(a.status, style = Bulava.type.meta, color = toneColor(a.statusTone))
        }
        Toggle(a)
    }
    Hairline(Modifier.padding(start = Metrics.gutter))
}

private fun join(first: String, second: String?) = listOfNotNull(first, second).filter { it.isNotBlank() }.joinToString(" · ")

@Composable
fun AutomationScreen(
    controller: AppController,
    id: String,
    onBack: () -> Unit,
    onEdit: () -> Unit,
    onOpenChat: (ChatSummary) -> Unit,
    onOpenDiff: (ref: String, title: String) -> Unit,
    onOpenReport: (target: String, title: String) -> Unit,
) {
    key(controller, id) {
        val scope = rememberCoroutineScope()
        val detail = remember { Reading<AutomationPage>(controller, scope) }
        LaunchedEffect(detail.reload) { detail.poll { seen -> controller.automation(id, seen) } }
        detail.Frame(onBack, bar = {
            val a = detail.data?.automation
            if (a == null) ScreenBar(stringResource(Res.string.automation_title), onBack)
            else detail.Header(a, onBack)
        }) { page ->
            detail.Controls(page, onEdit)
            for (fact in page.facts) FactRow(fact)
            Brief(page)
            SectionHeader(stringResource(Res.string.automation_runs), Modifier.semantics { heading() })
            if (page.runs.isEmpty()) {
                Text(stringResource(Res.string.automation_no_runs), style = Bulava.type.callout,
                    color = Bulava.colors.textSecondary, modifier = Modifier.padding(horizontal = Metrics.gutter))
            }
            for (line in page.runs) key(line.runs.lastOrNull()?.id, line.quiet != null) {
                var expanded by remember { mutableStateOf(false) }
                line.quiet?.let { label ->
                    Row(Modifier.fillMaxWidth().heightIn(min = Metrics.touch)
                        .systemClickable(pressedFill = Bulava.colors.surfaceMuted) { expanded = !expanded }
                        .semantics { toggleableState = ToggleableState(expanded) }
                        .padding(horizontal = Metrics.gutter, vertical = 10.dp),
                        verticalAlignment = Alignment.CenterVertically) {
                        Icon(if (expanded) Icons.ChevronDown else Icons.ChevronRight, null,
                            Modifier.size(18.dp), tint = Bulava.colors.textSecondary)
                        Text(label, style = Bulava.type.caption, color = Bulava.colors.textSecondary,
                            modifier = Modifier.weight(1f).padding(start = 8.dp))
                    }
                }
                if (line.quiet == null || expanded) {
                    for (run in line.runs) key(run.id) {
                        detail.Run(run, onOpenChat, onOpenDiff, onOpenReport)
                    }
                }
            }
        }
    }
}

@Composable
private fun Reading<AutomationPage>.Header(a: Automation, onBack: () -> Unit) {
    val c = Bulava.colors
    var menu by remember { mutableStateOf(false) }
    var confirm by remember { mutableStateOf(false) }
    var deleting by remember { mutableStateOf(false) }
    val delete = stringResource(Res.string.automation_delete)
    Row(Modifier.fillMaxWidth().heightIn(min = 56.dp).padding(horizontal = 4.dp),
        verticalAlignment = Alignment.CenterVertically) {
        IconAction(Icons.Back, stringResource(Res.string.cd_back), onBack)
        Column(Modifier.weight(1f).heightIn(max = 144.dp).verticalScroll(rememberScrollState())
            .padding(horizontal = 4.dp, vertical = 8.dp)) {
            Text(a.name, style = Bulava.type.headline, color = c.text, modifier = Modifier.semantics { heading() })
            Text(a.line, style = Bulava.type.caption, color = c.textSecondary)
        }
        Box {
            if (deleting) {
                Box(Modifier.size(Metrics.touch), contentAlignment = Alignment.Center) {
                    CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp, color = c.accent)
                }
            } else IconAction(Icons.Dots, stringResource(Res.string.cd_more), { menu = true })
            DropdownMenu(menu, { menu = false }, containerColor = c.surface) {
                DropdownMenuItem(text = { Text(delete, style = Bulava.type.callout, color = c.red) },
                    onClick = { menu = false; confirm = true }, modifier = Modifier.heightIn(min = Metrics.touch))
            }
        }
    }
    Hairline()
    if (confirm) SystemAlert(delete, stringResource(Res.string.automation_delete_body), listOf(
        AlertButton(stringResource(Res.string.action_cancel), AlertButton.Style.Cancel) { confirm = false },
        AlertButton(delete, AlertButton.Style.Destructive) {
            confirm = false
            deleting = true
            scope.launch {
                when (val answer = controller.deleteAutomation(a.id)) {
                    is Asked.Done -> onBack()
                    is Asked.Refused -> {
                        deleting = false
                        controller.sayRefused(answer)
                        reload++
                    }
                }
            }
        },
    ), onDismiss = { confirm = false })
}

@OptIn(ExperimentalUuidApi::class)
@Composable
private fun Reading<AutomationPage>.Controls(page: AutomationPage, edit: () -> Unit) {
    val a = page.automation
    val c = Bulava.colors
    var retry by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth().padding(horizontal = Metrics.gutter, vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(stringResource(if (checked(a)) Res.string.automation_on else Res.string.automation_off),
                style = Bulava.type.callout, color = c.text, modifier = Modifier.weight(1f))
            Toggle(a)
        }
        FlowRowCompat {
            BulavaButton(stringResource(Res.string.automation_run), onClick = {
                if (!busy) {
                    busy = true
                    val request = retry ?: Uuid.random().toString().uppercase()
                    scope.launch {
                        when (val answer = controller.runAutomation(a.id, request)) {
                            is Asked.Done -> retry = null
                            is Asked.Refused -> {
                                retry = request.takeIf { answer.code == ErrorCodes.TIMEOUT || answer.code == ErrorCodes.OFFLINE }
                                controller.sayRefused(answer)
                            }
                        }
                        busy = false
                        reload++
                    }
                }
            }, busy = busy)
            BulavaButton(stringResource(Res.string.action_edit), edit, kind = ButtonKind.Secondary)
        }
        page.paused?.let { reason ->
            Column(Modifier.fillMaxWidth().background(c.orangeSoft, RoundedCornerShape(Metrics.radiusControl))
                .padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(reason, style = Bulava.type.callout, color = c.orange)
                BulavaButton(stringResource(Res.string.automation_resume), { switch(a, true) },
                    kind = ButtonKind.Secondary, enabled = !changing(a) && !checked(a))
            }
        }
    }
}

@Composable
private fun FactRow(fact: Fact) {
    val color = if (fact.tone == "neutral") Bulava.colors.textSecondary else toneColor(fact.tone)
    Row(Modifier.fillMaxWidth().padding(horizontal = Metrics.gutter, vertical = 6.dp)) {
        Icon(factIcon(fact.icon), null, Modifier.padding(top = 2.dp).size(17.dp), tint = color)
        Column(Modifier.weight(1f).padding(start = 10.dp)) {
            Text(fact.text, style = Bulava.type.callout, color = color)
            fact.detail?.let { Text(it, style = Bulava.type.caption, color = Bulava.colors.textSecondary) }
        }
    }
}

@Composable
private fun Brief(page: AutomationPage) {
    var expanded by remember(page.brief) { mutableStateOf(false) }
    var long by remember(page.brief) { mutableStateOf(false) }
    SectionHeader(stringResource(Res.string.automation_brief), Modifier.semantics { heading() })
    Column(Modifier.fillMaxWidth().padding(horizontal = Metrics.gutter)) {
        if (page.revision > 1) Text(stringResource(Res.string.automation_version, page.revision),
            style = Bulava.type.meta, color = Bulava.colors.textFaint, modifier = Modifier.padding(bottom = 6.dp))
        SelectionContainer {
            Text(page.brief, style = Bulava.type.body, color = Bulava.colors.text,
                maxLines = if (expanded) Int.MAX_VALUE else 8, overflow = TextOverflow.Ellipsis,
                onTextLayout = { if (!expanded) long = it.hasVisualOverflow })
        }
        if (long) BulavaButton(stringResource(if (expanded) Res.string.automation_less else Res.string.automation_all),
            { expanded = !expanded }, kind = ButtonKind.Quiet)
    }
}

@Composable
private fun Reading<*>.Run(
    run: AutomationRun,
    chat: (ChatSummary) -> Unit,
    diff: (String, String) -> Unit,
    report: (String, String) -> Unit,
    open: ((String) -> Unit)? = null,
) {
    val c = Bulava.colors
    Column(Modifier.fillMaxWidth().padding(horizontal = Metrics.gutter, vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp)) {
        if (open != null) {
            Row(Modifier.fillMaxWidth().heightIn(min = Metrics.touch)
                .systemClickable(pressedFill = c.surfaceMuted) { open(run.automationID) },
                verticalAlignment = Alignment.CenterVertically) {
                Text(run.automation, style = Bulava.type.headline, color = c.text, modifier = Modifier.weight(1f))
                Icon(Icons.ChevronRight, null, Modifier.size(18.dp), tint = c.textFaint)
            }
        }
        Row(verticalAlignment = Alignment.CenterVertically) {
            StatusDot(run.state.tone)
            Text(run.state.label, style = Bulava.type.bodyStrong, color = toneColor(run.state.tone),
                modifier = Modifier.padding(start = 8.dp))
        }
        Text(join(run.at, run.reason), style = Bulava.type.caption, color = c.textSecondary)
        run.gist?.let {
            Text(it, style = Bulava.type.callout, color = c.text, maxLines = 4, overflow = TextOverflow.Ellipsis)
        }
        if (run.writingReport == true) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 2.dp, color = c.accent)
                Text(stringResource(Res.string.automation_writing), style = Bulava.type.caption,
                    color = c.textSecondary, modifier = Modifier.padding(start = 8.dp))
            }
        }
        if (run.actions.isNotEmpty()) MacActions(run.actions,
            onInvoke = { action, input -> controller.invokeNow(action, input).also { reload++ } },
            onChat = run.chat?.let { summary -> { _: Action -> chat(summary) } },
            onDiff = { action -> action.target?.let { diff(it, run.automation) } },
            onReport = { action -> action.target?.let { report(it, run.automation) } },
            modifier = Modifier.padding(top = 4.dp))
    }
    Hairline(Modifier.padding(start = Metrics.gutter))
}

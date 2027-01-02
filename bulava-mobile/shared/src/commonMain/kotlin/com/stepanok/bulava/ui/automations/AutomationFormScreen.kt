@file:OptIn(kotlin.uuid.ExperimentalUuidApi::class, androidx.compose.material3.ExperimentalMaterial3Api::class)

package com.stepanok.bulava.ui.automations

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.material3.TimePicker
import androidx.compose.material3.TimePickerDefaults
import androidx.compose.material3.TimePickerLayoutType
import androidx.compose.material3.rememberTimePickerState
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.Saver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.backhandler.BackHandler
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.semantics.*
import androidx.compose.ui.state.ToggleableState
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.stepanok.bulava.link.*
import com.stepanok.bulava.resources.*
import com.stepanok.bulava.state.AppController
import com.stepanok.bulava.state.AppController.Asked
import com.stepanok.bulava.ui.components.*
import com.stepanok.bulava.ui.components.Card
import com.stepanok.bulava.ui.system.*
import com.stepanok.bulava.ui.theme.Bulava
import com.stepanok.bulava.ui.theme.Icons
import com.stepanok.bulava.ui.theme.Metrics
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlin.uuid.Uuid
import org.jetbrains.compose.resources.stringResource

private val formSaver = Saver<AutomationForm?, String>(
    save = { it?.let { form -> LinkJson.encodeToString(AutomationForm.serializer(), form) } },
    restore = { LinkJson.decodeFromString(AutomationForm.serializer(), it) },
)

private val AutomationForm.place get() = places.find { it.productID == productID }
private val AutomationForm.folder get() = place?.folders?.find { it.id == projectID }
private fun AutomationForm.allowed() = if (folder?.git == false) copy(mode = "job") else this

private fun AutomationForm.request(key: String, create: Boolean) = AutomationSave(
    id = key, new = create, productID = productID, projectID = projectID, name = name, brief = brief,
    revision = revision, `when` = `when`, mode = mode, confirmFirst = confirmFirst, report = report,
    pipeline = pipeline?.selected,
)

@OptIn(androidx.compose.ui.ExperimentalComposeUiApi::class)
@Composable
fun AutomationFormScreen(
    controller: AppController,
    id: String?,
    productID: String?,
    onBack: () -> Unit,
    onSaved: (id: String) -> Unit,
) {
    val c = Bulava.colors
    val focus = LocalFocusManager.current
    val scroll = rememberScrollState()
    val scope = rememberCoroutineScope()
    val key = rememberSaveable(id, productID) { id ?: Uuid.random().toString().uppercase() }
    var original by rememberSaveable(key, stateSaver = formSaver) { mutableStateOf<AutomationForm?>(null) }
    var draft by rememberSaveable(key, stateSaver = formSaver) { mutableStateOf<AutomationForm?>(null) }
    var error by rememberSaveable(key) { mutableStateOf<String?>(null) }
    var conflict by rememberSaveable(key) { mutableStateOf(false) }
    var discard by rememberSaveable(key) { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var retry by remember { mutableIntStateOf(0) }
    val offline = stringResource(Res.string.automation_form_offline)

    suspend fun failed(r: Asked.Refused) {
        error = r.message.ifBlank { offline }
        scroll.scrollTo(0)
    }

    LaunchedEffect(key, retry) {
        if (draft != null) return@LaunchedEffect
        error = null
        when (val r = controller.automationForm(id, productID)) {
            is Asked.Done -> {
                original = r.value.allowed()
                draft = original
            }
            is Asked.Refused -> failed(r)
        }
    }

    fun save(keepMine: Boolean? = null) {
        val current = draft ?: return
        if (busy) return
        focus.clearFocus(force = true)
        busy = true
        conflict = false
        error = null
        scope.launch {
            try {
                var sending = current
                if (keepMine != null) {
                    when (val r = controller.automationForm(id, productID)) {
                        is Asked.Refused -> return@launch failed(r)
                        is Asked.Done -> {
                            val fresh = r.value
                            original = original?.copy(brief = fresh.brief, revision = fresh.revision)
                            sending = current.copy(revision = fresh.revision,
                                brief = if (keepMine) current.brief else fresh.brief)
                            draft = sending
                            if (!keepMine) {
                                scroll.scrollTo(0)
                                return@launch
                            }
                        }
                    }
                }
                when (val r = controller.saveAutomation(sending.request(key, id == null))) {
                    is Asked.Done -> onSaved(r.value.id)
                    is Asked.Refused -> if (r.code == ErrorCodes.CONFLICT) conflict = true else failed(r)
                }
            } finally {
                busy = false
            }
        }
    }

    fun leave() {
        if (busy) return
        focus.clearFocus(force = true)
        if (draft != original) discard = true else onBack()
    }

    // Register after the app's stack handler, including when restoring an edited draft.
    var mounted by remember { mutableStateOf(false) }
    LaunchedEffect(Unit) { mounted = true }
    if (mounted) {
        @Suppress("DEPRECATION")
        BackHandler(enabled = busy || draft != original) { leave() }
    }
    val form = draft
    Column(Modifier.fillMaxSize().background(c.background).statusBarsPadding().imePadding(),
        horizontalAlignment = Alignment.CenterHorizontally) {
        ScreenBar(stringResource(if (id == null) Res.string.automation_form_new else Res.string.action_edit), ::leave) {
            BulavaButton(stringResource(Res.string.action_save), { save() }, busy = busy,
                enabled = !busy && form != null && form.name.isNotBlank() && form.brief.isNotBlank() && form.folder != null)
        }
        if (form == null && error == null) {
            Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                CircularProgressIndicator(Modifier.size(24.dp), strokeWidth = 2.dp, color = c.accent)
            }
        } else {
            Column(Modifier.widthIn(max = 560.dp).fillMaxWidth().weight(1f).verticalScroll(scroll)
                .navigationBarsPadding().padding(horizontal = Metrics.gutter).padding(bottom = 24.dp)) {
                error?.let {
                    Text(it, style = Bulava.type.callout, color = c.red,
                        modifier = Modifier.fillMaxWidth().semantics { liveRegion = LiveRegionMode.Polite }
                            .padding(vertical = 12.dp))
                }
                if (form == null) {
                    BulavaButton(stringResource(Res.string.action_try_again), { retry++ }, kind = ButtonKind.Secondary)
                } else if (form.places.isEmpty()) {
                    Note(stringResource(Res.string.drawer_no_products))
                } else {
                    Fields(controller, form, id == null) { if (!busy) draft = it.allowed() }
                }
            }
        }
    }
    if (discard) SystemAlert(stringResource(Res.string.automation_form_leave), null, listOf(
        AlertButton(stringResource(Res.string.action_cancel), AlertButton.Style.Cancel) { discard = false },
        AlertButton(stringResource(Res.string.automation_form_discard), AlertButton.Style.Destructive) {
            discard = false
            onBack()
        },
    )) { discard = false }
    if (conflict) SystemAlert(stringResource(Res.string.automation_form_conflict), null, listOf(
        AlertButton(stringResource(Res.string.automation_form_use)) { save(false) },
        AlertButton(stringResource(Res.string.automation_form_keep)) { save(true) },
    )) { conflict = false }
}

@Composable
private fun Fields(controller: AppController, f: AutomationForm, create: Boolean, change: (AutomationForm) -> Unit) {
    val name = stringResource(Res.string.automation_form_name)
    Heading(name)
    BulavaTextField(f.name, { change(f.copy(name = it)) }, "", Modifier.semantics { contentDescription = name },
        singleLine = true)
    Heading(stringResource(Res.string.automation_form_where))
    val place = f.place
    val missing = stringResource(Res.string.automation_form_missing)
    Menu(stringResource(Res.string.automation_form_product), f.places.map { Option(it.productID, it.name) },
        f.productID, missing) { next ->
        val product = f.places.first { it.productID == next }
        val folder = product.folders.find { it.id == product.folder } ?: product.folders.firstOrNull()
        change(f.copy(productID = next, projectID = folder?.id.orEmpty()))
    }
    Hairline()
    Menu(stringResource(Res.string.automation_form_folder), place?.folders.orEmpty().map { Option(it.id, it.name) },
        f.projectID, missing) { change(f.copy(projectID = it)) }

    val brief = stringResource(Res.string.automation_form_brief)
    Heading(brief)
    BulavaTextField(f.brief, { change(f.copy(brief = it)) }, "", Modifier.semantics { contentDescription = brief },
        minLines = 6)
    Heading(stringResource(Res.string.automation_form_when))
    val schedule = f.`when`
    if (schedule == null) {
        f.whenOnMac?.let { Text(it, style = Bulava.type.callout, color = Bulava.colors.text) }
        Note(stringResource(Res.string.automation_form_mac))
    } else {
        Schedule(controller, f, schedule) { change(f.copy(`when` = it)) }
    }

    Heading(stringResource(Res.string.automation_form_mode))
    val code = f.folder?.git != false
    if (!code) Note(stringResource(Res.string.automation_form_git))
    val modes = listOf(
        Option("branch", stringResource(Res.string.automation_form_branch), stringResource(Res.string.automation_form_merge)),
        Option("checkOnly", stringResource(Res.string.automation_form_check), stringResource(Res.string.automation_form_nothing)),
        Option("job", stringResource(Res.string.automation_form_job), stringResource(Res.string.automation_form_read)),
    )
    for (mode in modes) {
        Choice(mode, mode.id == f.mode, code || mode.id == "job") { change(f.copy(mode = mode.id)) }
    }
    if (create && f.mode == "job") Note(stringResource(Res.string.automation_form_extra))
    f.pipeline?.let { group ->
        Spacer(Modifier.height(12.dp))
        Hairline()
        Menu(group.title, group.options, group.selected.orEmpty(), group.selected ?: missing, always = true) {
            change(f.copy(pipeline = group.copy(selected = it)))
        }
    }
    Hairline()
    SwitchLine(stringResource(Res.string.automation_form_ask), f.confirmFirst) { change(f.copy(confirmFirst = it)) }
    Hairline()
    SwitchLine(stringResource(Res.string.automation_form_report), f.report ?: (f.mode != "job")) {
        change(f.copy(report = it))
    }
}

@Composable
private fun Heading(label: String) {
    Eyebrow(label, Modifier.padding(top = 20.dp, bottom = 8.dp).semantics { heading() })
}

@Composable
private fun Note(text: String) {
    Text(text, style = Bulava.type.caption, color = Bulava.colors.textSecondary,
        modifier = Modifier.padding(vertical = 6.dp))
}

@Composable
private fun SwitchLine(label: String, on: Boolean, set: (Boolean) -> Unit) {
    Row(Modifier.fillMaxWidth().heightIn(min = Metrics.touch)
        .systemClickable(role = Role.Switch) { set(!on) }
        .semantics { toggleableState = ToggleableState(on) }.padding(vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Text(label, Modifier.weight(1f).padding(end = 12.dp), style = Bulava.type.callout, color = Bulava.colors.text)
        SystemSwitch(on, set, Modifier.clearAndSetSemantics { })
    }
}

@Composable
private fun Choice(option: Option, checked: Boolean, enabled: Boolean, choose: () -> Unit) {
    val c = Bulava.colors
    val active = checked && enabled
    Row(Modifier.fillMaxWidth().heightIn(min = Metrics.touch).clip(RoundedCornerShape(Metrics.radiusControl))
        .then(if (active) Modifier.background(c.accentSoft) else Modifier)
        .systemClickable(enabled = enabled, role = Role.RadioButton, pressedFill = c.surfaceMuted, onClick = choose)
        .semantics { selected = checked }.padding(horizontal = 12.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) {
            Text(option.label, style = Bulava.type.bodyStrong,
                color = if (!enabled) c.textFaint else if (active) c.accentEmphasis else c.text)
            option.detail?.let { Text(it, style = Bulava.type.caption, color = c.textSecondary) }
            option.disabledReason?.let { Text(it, style = Bulava.type.caption, color = c.orange) }
        }
        if (checked) Icon(Icons.Check, null, Modifier.padding(start = 8.dp).size(20.dp), tint = c.accentEmphasis)
    }
}

@Composable
private fun Menu(
    title: String, options: List<Option>, value: String, fallback: String, always: Boolean = false,
    choose: (String) -> Unit,
) {
    val c = Bulava.colors
    val focus = LocalFocusManager.current
    var open by rememberSaveable { mutableStateOf(false) }
    val current = options.find { it.id == value }
    val editable = options.size > 1 || (options.isNotEmpty() && (always || current == null))
    val tap = if (editable) Modifier.systemClickable(pressedFill = c.surfaceMuted) {
        focus.clearFocus()
        open = true
    } else Modifier
    Row(Modifier.fillMaxWidth().heightIn(min = Metrics.touch).then(tap).padding(vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) {
            Text(title, style = Bulava.type.caption, color = c.textSecondary)
            Text(current?.label ?: fallback, style = Bulava.type.bodyStrong, color = c.text)
            current?.detail?.let { Text(it, style = Bulava.type.caption, color = c.textSecondary) }
            current?.disabledReason?.let { Text(it, style = Bulava.type.caption, color = c.orange) }
        }
        if (editable) Icon(Icons.ChevronDown, null, Modifier.size(20.dp), tint = c.textSecondary)
    }
    if (open) Dialog(onDismissRequest = { open = false }) {
        Card(Modifier.widthIn(max = 520.dp).fillMaxWidth()) {
            Column(Modifier.padding(12.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(title, Modifier.weight(1f).padding(start = 12.dp).semantics { heading() },
                        style = Bulava.type.headline, color = c.text)
                    IconAction(Icons.Close, stringResource(Res.string.action_close), { open = false })
                }
                Column(Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState())) {
                    options.forEachIndexed { i, option ->
                        if (option.section != options.getOrNull(i - 1)?.section) {
                            option.section?.let { Heading(it) }
                        }
                        Choice(option, option.id == value, option.disabledReason == null) {
                            open = false
                            if (option.id != value) choose(option.id)
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun Schedule(controller: AppController, f: AutomationForm, w: AutomationWhen, update: (AutomationWhen) -> Unit) {
    val c = Bulava.colors
    val kinds = listOf(
        Option("manual", stringResource(Res.string.automation_form_manual)),
        Option("hourly", stringResource(Res.string.automation_form_hourly)),
        Option("daily", stringResource(Res.string.automation_form_daily)),
        Option("weekdays", stringResource(Res.string.automation_form_weekdays)),
        Option("weekly", stringResource(Res.string.automation_form_weekly)),
        Option("biweekly", stringResource(Res.string.automation_form_biweekly)),
        Option("monthly", stringResource(Res.string.automation_form_monthly)),
    )
    Menu(stringResource(Res.string.automation_form_repeat), kinds, w.kind, w.kind) { kind ->
        val days = w.days.ifEmpty { listOf(f.weekOrder.firstOrNull() ?: 2) }
        update(w.copy(kind = kind, days = if (kind == "biweekly") days.take(1) else days))
    }
    if (w.kind == "manual") return
    Hairline()
    when (w.kind) {
        "hourly" -> Stepper(stringResource(Res.string.automation_form_hours), w.every, 12) { update(w.copy(every = it)) }
        "monthly" -> Stepper(stringResource(Res.string.automation_form_day), w.monthDay, 31) { update(w.copy(monthDay = it)) }
        "weekly", "biweekly" -> {
            val one = w.kind == "biweekly"
            FlowRowCompat(Modifier.fillMaxWidth().padding(vertical = 8.dp), spacing = 6.dp) {
                for (day in f.weekOrder) {
                    val on = day in w.days
                    val shape = RoundedCornerShape(Metrics.radiusChip)
                    Box(Modifier.sizeIn(minWidth = Metrics.touch, minHeight = Metrics.touch).clip(shape)
                        .background(if (on) c.accentSoft else c.field)
                        .border(Metrics.hairline, if (on) c.accent else c.line, shape)
                        .systemClickable(role = if (one) Role.RadioButton else Role.Checkbox) {
                            val days = when {
                                one -> listOf(day)
                                !on -> w.days + day
                                w.days.size > 1 -> w.days - day
                                else -> w.days
                            }
                            update(w.copy(days = days))
                        }.semantics {
                            if (one) selected = on else toggleableState = ToggleableState(on)
                        }.padding(6.dp), contentAlignment = Alignment.Center) {
                        Text(f.dayNames.getOrNull(day - 1) ?: day.toString(), style = Bulava.type.bodyStrong,
                            color = if (on) c.accentEmphasis else c.text)
                    }
                }
            }
        }
    }
    if (w.kind != "hourly") {
        var clock by rememberSaveable { mutableStateOf(false) }
        val time = listOf(w.hour, w.minute).joinToString(":") { it.toString().padStart(2, '0') }
        Row(Modifier.fillMaxWidth().heightIn(min = Metrics.touch).systemClickable { clock = true },
            verticalAlignment = Alignment.CenterVertically) {
            Text(stringResource(Res.string.automation_form_time), Modifier.weight(1f),
                style = Bulava.type.callout, color = c.text)
            Text(time, style = Bulava.type.bodyStrong, color = c.accentEmphasis)
            Icon(Icons.ChevronDown, null, Modifier.size(20.dp), tint = c.textSecondary)
        }
        if (clock) Dialog(onDismissRequest = { clock = false },
            properties = DialogProperties(usePlatformDefaultWidth = false)) {
            val state = rememberTimePickerState(w.hour, w.minute, is24Hour = true)
            Card(Modifier.widthIn(max = 360.dp).fillMaxWidth()) {
                Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(vertical = 16.dp),
                    horizontalAlignment = Alignment.CenterHorizontally) {
                    TimePicker(state, layoutType = TimePickerLayoutType.Vertical, colors = TimePickerDefaults.colors(
                        clockDialColor = c.field, clockDialSelectedContentColor = c.onAccent,
                        clockDialUnselectedContentColor = c.text, selectorColor = c.accent, containerColor = c.surface,
                        timeSelectorSelectedContainerColor = c.accentSoft, timeSelectorSelectedContentColor = c.accentEmphasis,
                        timeSelectorUnselectedContainerColor = c.field, timeSelectorUnselectedContentColor = c.text))
                    FlowRowCompat {
                        BulavaButton(stringResource(Res.string.action_cancel), { clock = false }, kind = ButtonKind.Quiet)
                        BulavaButton(stringResource(Res.string.action_ok), {
                            update(w.copy(hour = state.hour, minute = state.minute))
                            clock = false
                        })
                    }
                }
            }
        }
    }
    SwitchLine(stringResource(Res.string.automation_form_away), w.away) { update(w.copy(away = it)) }
    var preview by remember(w) { mutableStateOf<String?>(null) }
    LaunchedEffect(w) {
        delay(400)
        preview = controller.automationNext(w)
    }
    preview?.let { Note(it) }
}

@Composable
private fun Stepper(label: String, value: Int, max: Int, change: (Int) -> Unit) {
    val c = Bulava.colors
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(label, Modifier.weight(1f), style = Bulava.type.callout, color = c.text)
        val less = stringResource(Res.string.automation_form_less)
        Box(Modifier.size(Metrics.touch).systemClickable(enabled = value > 1) { change(value - 1) }
            .semantics { contentDescription = less }, contentAlignment = Alignment.Center) {
            Text("−", style = Bulava.type.title, color = if (value > 1) c.text else c.textFaint)
        }
        Box(Modifier.widthIn(min = 32.dp).semantics { liveRegion = LiveRegionMode.Polite },
            contentAlignment = Alignment.Center) {
            Text(value.toString(), style = Bulava.type.bodyStrong, color = c.text)
        }
        IconAction(Icons.Plus, stringResource(Res.string.automation_form_more), { change(value + 1) }, enabled = value < max)
    }
}

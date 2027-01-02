package com.stepanok.bulava.demo

import com.stepanok.bulava.link.Action
import com.stepanok.bulava.link.Attention
import com.stepanok.bulava.link.Automation
import com.stepanok.bulava.link.AutomationFolder
import com.stepanok.bulava.link.AutomationForm
import com.stepanok.bulava.link.AutomationGroup
import com.stepanok.bulava.link.AutomationPage
import com.stepanok.bulava.link.AutomationPlace
import com.stepanok.bulava.link.AutomationRun
import com.stepanok.bulava.link.AutomationSave
import com.stepanok.bulava.link.AutomationWhen
import com.stepanok.bulava.link.Automations
import com.stepanok.bulava.link.AutomationsSummary
import com.stepanok.bulava.link.ChatRun
import com.stepanok.bulava.link.ChatSummary
import com.stepanok.bulava.link.Fact
import com.stepanok.bulava.link.Option
import com.stepanok.bulava.link.OptionGroup
import com.stepanok.bulava.link.RunDot
import com.stepanok.bulava.link.RunLine
import com.stepanok.bulava.link.RunStep
import com.stepanok.bulava.link.RunStop
import com.stepanok.bulava.link.Status

/**
 * The demo Mac's automations: two that are there from the start — a weekly check that has been
 * running for a while, and a morning one that asks before it starts — and whatever the person makes.
 * Nothing here starts by itself: the clock of the demo is the person's own button.
 */
internal class DemoAutomations(
    private val t: DemoAutomationText,
    private val now: () -> Long,
    private val newID: () -> String,
    private val products: () -> List<Triple<String, String, String>>,
    private val chat: (String) -> ChatSummary?,
) {
    private class Auto(
        val id: String, var productID: String, var name: String, var brief: String, var on: Boolean,
        var whenIt: AutomationWhen, var mode: String, var confirmFirst: Boolean, var report: Boolean?,
        var pipeline: String, var revision: Int = 1,
    ) {
        val runs = mutableListOf<Run>()
    }

    private class Run(val id: String, val atMs: Long, val byHand: Boolean, var code: String, var gist: String?, var chatID: String?)

    private val all = mutableListOf<Auto>()
    /** Presses already taken, so one asked twice runs once. */
    private val pressed = mutableSetOf<String>()

    fun seed(linksProduct: String, linksName: String, linksBrief: String, linksChat: String, linksGist: String, morningProduct: String) {
        val t0 = now()
        all += Auto(LINKS, linksProduct, linksName, linksBrief, true, AutomationWhen("weekly", days = listOf(2), hour = 9),
            "checkOnly", confirmFirst = false, report = false, pipeline = "").also { a ->
            a.runs += Run("demo-run-links", t0 - 90 * MINUTE, false, "finished", linksGist, linksChat)
            for (week in 1..5) a.runs += Run("demo-run-links-$week", t0 - week * 7 * DAY, false, "nothing", t.quietGist, null)
        }
        all += Auto(MORNING, morningProduct, t.morningName, t.morningBrief, true, AutomationWhen("weekdays", hour = 8, minute = 30),
            "branch", confirmFirst = true, report = null, pipeline = "").also { a ->
            a.runs += Run(MORNING_RUN, t0 - 25 * MINUTE, false, "asks", null, null)
            a.runs += Run("demo-run-morning-1", t0 - DAY, false, "merged", t.morningGist, null)
            a.runs += Run("demo-run-morning-2", t0 - 2 * DAY, false, "skipped", t.skippedGist, null)
        }
    }

    // MARK: What is read

    fun summary() = AutomationsSummary(all.size, all.sumOf { a -> a.runs.count { it.code == "asks" } })

    fun attention(): List<Attention> = all.flatMap { a ->
        a.runs.filter { it.code == "asks" }.map { r ->
            Attention("run:${r.id}", a.productID, null, "automation", a.name, t.asksToStart, "attention", r.atMs,
                actions = buttons(r), automationID = a.id)
        }
    }

    fun list() = Automations(
        waiting = all.flatMap { a -> a.runs.filter { it.code == "asks" }.map { run(a, it) } },
        groups = products().mapNotNull { (id, name, _) ->
            all.filter { it.productID == id }.takeIf { it.isNotEmpty() }?.let { AutomationGroup(id, name, it.map(::row)) }
        },
        canCreate = true,
    )

    fun page(id: String): AutomationPage? = all.firstOrNull { it.id == id }?.let { a ->
        val quiet = a.runs.filter { it.code == "nothing" }
        AutomationPage(
            automation = row(a), product = products().firstOrNull { it.first == a.productID }?.second ?: "",
            facts = listOfNotNull(
                Fact(if (a.mode == "job") "tray" else "folder", if (a.mode == "job") t.ownFolder else folder(a)),
                Fact(if (a.mode == "branch") "branch" else "eye", when (a.mode) { "branch" -> t.modeBranch; "job" -> t.modeJob; else -> t.modeCheck }),
                Fact("ask", t.asksFirst).takeIf { a.confirmFirst },
                Fact("report", t.writesReport).takeIf { a.report ?: (a.mode != "job") },
                next(a.whenIt)?.takeIf { a.on }?.let { Fact("calendar", it) },
            ),
            brief = a.brief, revision = a.revision,
            runs = a.runs.filter { it.code != "nothing" }.map { RunLine(runs = listOf(run(a, it))) } +
                listOfNotNull(RunLine(t.quietRuns.replace("%d", "${quiet.size}"), quiet.map { run(a, it) }).takeIf { quiet.isNotEmpty() }),
        )
    }

    fun form(id: String?, productID: String?): AutomationForm? {
        val a = id?.let { wanted -> all.firstOrNull { it.id == wanted } ?: return null }
        val places = products().map { (pid, name, folder) -> AutomationPlace(pid, name, listOf(AutomationFolder("folder:$pid", folder)), "folder:$pid") }
        val product = a?.productID ?: productID?.takeIf { p -> places.any { it.productID == p } } ?: places.first().productID
        return AutomationForm(
            id = a?.id, productID = product, projectID = "folder:$product", name = a?.name ?: "", brief = a?.brief ?: "",
            revision = a?.revision ?: 0, `when` = a?.whenIt ?: AutomationWhen("daily", hour = 9), mode = a?.mode ?: "branch",
            confirmFirst = a?.confirmFirst ?: false, report = a?.report, places = places, dayNames = t.days,
            pipeline = pipelines(a?.pipeline ?: "", withDefault = true),
        )
    }

    fun next(w: AutomationWhen): String? {
        val time = "${w.hour}:${w.minute.toString().padStart(2, '0')}"
        return when (w.kind) { "manual" -> null; "hourly" -> t.nextHours.replace("%d", "${w.every}"); else -> t.nextAt.replace("%s", time) }
    }

    /** The pipelines a chat or an automation can go through. */
    fun pipelines(selected: String, withDefault: Boolean = false) = OptionGroup("pipeline", t.pipeline, listOfNotNull(
        Option("", t.asInChats).takeIf { withDefault },
        Option("review-team", t.pipeTeam, t.pipeTeamDetail, section = t.builtIn),
        Option("standard", t.pipeStandard, t.pipeStandardDetail, section = t.builtIn),
        Option("two-claudes", t.pipeMine, null, section = t.yours, disabledReason = t.pipeMineWhy),
    ), selected)

    // MARK: What is pressed

    /** Null is "not on the Mac any more"; false is a button that is no longer good. */
    fun set(id: String, on: Boolean): Boolean = all.firstOrNull { it.id == id }?.let { it.on = on; true } ?: false

    fun delete(id: String) { all.removeAll { it.id == id } }

    fun save(s: AutomationSave): Boolean {
        val old = all.firstOrNull { it.id == s.id }
        if (s.new && old != null) return true
        if (!s.new && old == null) return false
        if (old == null) {
            all += Auto(s.id, s.productID, s.name.trim(), s.brief.trim(), true, s.`when` ?: AutomationWhen("manual"), s.mode, s.confirmFirst, s.report, s.pipeline ?: "")
            return true
        }
        if (old.brief != s.brief.trim()) old.revision += 1
        old.productID = s.productID; old.name = s.name.trim(); old.brief = s.brief.trim()
        s.`when`?.let { old.whenIt = it }
        old.mode = s.mode; old.confirmFirst = s.confirmFirst; old.report = s.report; old.pipeline = s.pipeline ?: ""
        return true
    }

    /** What the demo needs to play a run: the automation's words, and where to put the result. */
    class Play(val automationID: String, val productID: String, val name: String, val brief: String, val started: (chatID: String) -> Unit, val finished: () -> Unit)

    /** Run now. Null when it is gone; a press already taken gives nothing to play. */
    fun run(id: String, requestID: String?): Pair<Boolean, Play?> {
        val a = all.firstOrNull { it.id == id } ?: return false to null
        if (requestID != null && !pressed.add(requestID)) return true to null
        return true to play(a, Run(newID(), now(), true, "preparing", null, null).also { a.runs.add(0, it) })
    }

    /** A button of a run: start or skip. Null when it is no longer good. */
    fun press(action: String): Pair<Boolean, Play?> {
        val (key, id) = action.split(":", limit = 2).let { it[0] to it.getOrElse(1) { "" } }
        val a = all.firstOrNull { x -> x.runs.any { it.id == id } } ?: return false to null
        val r = a.runs.first { it.id == id }
        if (r.code != "asks") return false to null
        if (key == "run.skip") { r.code = "skipped"; r.gist = t.skippedGist; return true to null }
        return true to play(a, r)
    }

    private fun play(a: Auto, r: Run) = Play(a.id, a.productID, a.name, a.brief,
        started = { r.chatID = it; r.code = "running" }, finished = { r.code = "finished"; r.gist = t.ranGist })

    // MARK: A chat's run, for the line under it

    /** The demo's work seen step by step: [step] of the three, or all done. */
    fun chatRun(startedAt: Long, step: Int, working: Boolean) = ChatRun(
        pipeline = t.pipeTeam, sentence = if (working) t.runSentence else t.runDone, tone = if (working) "active" else "good",
        live = working, strip = working, current = t.steps.getOrNull(step)?.takeIf { working }, startedAtMs = startedAt, lastAtMs = now(),
        stops = t.steps.mapIndexed { i, title ->
            val (state, tone) = when {
                !working || i < step -> "done" to "good"
                i == step -> "running" to "active"
                else -> "queued" to "neutral"
            }
            RunStop(state, tone, listOf(RunStep("s$i", title, state, t.states.getValue(state), tone)))
        },
    )

    // MARK: Pieces

    private fun folder(a: Auto) = products().firstOrNull { it.first == a.productID }?.third ?: ""

    private fun row(a: Auto) = Automation(
        id = a.id, productID = a.productID, name = a.name, line = line(a.whenIt), folder = folder(a), enabled = a.on,
        status = when {
            !a.on -> t.off
            a.runs.any { it.code == "asks" } -> t.asksToStart
            else -> next(a.whenIt) ?: t.byHand
        },
        statusTone = if (a.on && a.runs.any { it.code == "asks" }) "attention" else "neutral",
        recent = a.runs.take(14).reversed().map { RunDot(tone(it.code), it.code == "nothing", label(it)) },
        waiting = a.runs.count { it.code == "asks" },
    )

    private fun line(w: AutomationWhen): String {
        val time = "${w.hour}:${w.minute.toString().padStart(2, '0')}"
        return when (w.kind) {
            "manual" -> t.byHand
            "hourly" -> t.everyHours.replace("%d", "${w.every}")
            "weekdays" -> "${t.weekdays} $time"
            "weekly", "biweekly" -> w.days.joinToString(", ") { t.days.getOrElse(it - 1) { "" } } + " $time"
            "monthly" -> "${t.monthly.replace("%d", "${w.monthDay}")} $time"
            else -> "${t.daily} $time"
        }
    }

    private fun tone(code: String) = when (code) {
        "asks" -> "attention"; "preparing", "running" -> "active"; "merged", "finished" -> "good"; else -> "neutral"
    }

    private fun label(r: Run) = t.runStates[r.code] ?: r.code

    private fun run(a: Auto, r: Run) = AutomationRun(
        id = r.id, automationID = a.id, automation = a.name,
        state = Status(r.code, label(r), tone(r.code), tone(r.code) == "active"), atMs = r.atMs, at = ago(r.atMs),
        reason = if (r.byHand) t.byHand else t.onSchedule, gist = r.gist, chat = r.chatID?.let(chat), actions = buttons(r),
    )

    private fun buttons(r: Run): List<Action> = when {
        r.code == "asks" -> listOf(Action("run.start:${r.id}", t.startNow, "primary"), Action("run.skip:${r.id}", t.skip, "secondary"))
        r.chatID != null -> listOf(Action("run.open:${r.id}", t.openChat, "secondary", kind = "chat", target = r.chatID))
        else -> emptyList()
    }

    private fun ago(at: Long): String {
        val minutes = (now() - at) / MINUTE
        return when {
            minutes < 1 -> t.justNow
            minutes < 60 -> t.minutesAgo.replace("%d", "$minutes")
            minutes < 24 * 60 -> t.hoursAgo.replace("%d", "${minutes / 60}")
            else -> t.daysAgo.replace("%d", "${minutes / (24 * 60)}")
        }
    }

    companion object {
        const val LINKS = "demo-auto-links"
        const val MORNING = "demo-auto-morning"
        const val MORNING_RUN = "demo-run-morning"
        private const val MINUTE = 60_000L
        private const val DAY = 24 * 60 * MINUTE
    }
}

/** The automations' words in the demo, in the phone's language. */
internal class DemoAutomationText(
    val morningName: String, val morningBrief: String, val morningGist: String, val quietGist: String, val skippedGist: String,
    val ranGist: String, val quietRuns: String, val asksToStart: String, val off: String, val byHand: String, val onSchedule: String,
    val everyHours: String, val daily: String, val weekdays: String, val monthly: String, val days: List<String>,
    val nextAt: String, val nextHours: String, val startNow: String, val skip: String, val openChat: String,
    val ownFolder: String, val modeBranch: String, val modeCheck: String, val modeJob: String, val asksFirst: String, val writesReport: String,
    val justNow: String, val minutesAgo: String, val hoursAgo: String, val daysAgo: String, val runStates: Map<String, String>,
    val pipeline: String, val asInChats: String, val builtIn: String, val yours: String,
    val pipeTeam: String, val pipeTeamDetail: String, val pipeStandard: String, val pipeStandardDetail: String,
    val pipeMine: String, val pipeMineWhy: String,
    val steps: List<String>, val states: Map<String, String>, val runSentence: String, val runDone: String,
    val runOf: String, val agentTitle: String, val agentAsk: String, val agentAnswer: String,
) {
    companion object {
        fun of(language: String): DemoAutomationText = when (language) { "uk" -> uk; "ru" -> ru; else -> en }

        private val en = DemoAutomationText(
            "Morning crash check", "Look at the crashes of the last day. If one is new, find the cause and fix it on a branch.",
            "One new crash on opening an empty month. Fixed, with a test.", "Nothing new: every link works.", "Skipped by you.",
            "Done. Nothing needs you.", "%d quiet runs: nothing new", "Asks to start", "Switched off", "By hand", "On schedule",
            "Every %d hours", "Every day at", "Weekdays at", "Day %d of the month at", listOf("Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"),
            "Next: at %s", "Next: in %d hours", "Start now", "Skip", "Open conversation",
            "A folder of its own", "Changes code on a branch. You merge", "Only checks and reports", "Work outside the code", "Asks you before each run", "Writes a report when something was done",
            "Just now", "%d min ago", "%d h ago", "%d d ago",
            mapOf("asks" to "Asks to start", "preparing" to "Getting ready", "running" to "Running", "finished" to "Finished", "nothing" to "Nothing new", "merged" to "Merged", "skipped" to "Skipped"),
            "Pipeline", "As in chats", "Built in", "Yours", "Claude + a Codex team", "Claude writes, three Codex reviewers check the change side by side",
            "Claude + Codex", "Claude writes, Codex reviews", "Two Claudes", "One of its steps has no model chosen. Fix it on your Mac.",
            listOf("Claude works", "Checks run", "Codex reviews"), mapOf("queued" to "Ahead", "running" to "Now", "done" to "Done"),
            "Claude is on it", "Finished, and the review passed",
            "A run of “%s”", "Summary of this week's feedback", "Collect this week's feedback on the app and sum it up in five lines.",
            "Five things people wrote about this week:\n\n1. Sync misses the last expense of the day (4 people).\n2. Dark mode makes the charts hard to read (3).\n3. They want to export to a spreadsheet (2).\n4. The widget is slow to update (2).\n5. Thanks for the new categories (6).",
        )

        private val uk = DemoAutomationText(
            "Ранкова перевірка збоїв", "Подивись збої за останню добу. Якщо є новий, знайди причину й виправ у гілці.",
            "Один новий збій: відкриття порожнього місяця. Виправлено, є тест.", "Нічого нового: усі посилання працюють.", "Ти пропустив цей запуск.",
            "Готово. Від тебе нічого не треба.", "Тихих запусків: %d, нічого нового", "Просить дозволу почати", "Вимкнено", "Вручну", "За розкладом",
            "Що %d год", "Щодня о", "У будні о", "%d числа місяця о", listOf("Нд", "Пн", "Вт", "Ср", "Чт", "Пт", "Сб"),
            "Далі: о %s", "Далі: через %d год", "Почати зараз", "Пропустити", "Відкрити розмову",
            "Власна тека", "Змінює код у гілці. Зливаєш ти", "Лише перевіряє і звітує", "Робота не про код", "Питає тебе перед кожним запуском", "Пише звіт, коли щось зроблено",
            "Щойно", "%d хв тому", "%d год тому", "%d дн тому",
            mapOf("asks" to "Просить дозволу почати", "preparing" to "Готується", "running" to "Працює", "finished" to "Завершено", "nothing" to "Нічого нового", "merged" to "Злито", "skipped" to "Пропущено"),
            "Пайплайн", "Як у чатах", "Вбудовані", "Твої", "Claude + команда Codex", "Claude пише, троє рецензентів Codex перевіряють зміну одночасно",
            "Claude + Codex", "Claude пише, Codex перевіряє", "Два Claude", "В одному з кроків не вибрано модель. Виправ це на Mac.",
            listOf("Claude працює", "Перевірки", "Codex перевіряє"), mapOf("queued" to "Попереду", "running" to "Зараз", "done" to "Готово"),
            "Claude працює над цим", "Завершено, перевірку пройдено",
            "Запуск «%s»", "Підсумок відгуків за тиждень", "Збери відгуки на застосунок за цей тиждень і підсумуй у п'яти рядках.",
            "Про що писали цього тижня:\n\n1. Синхронізація губить останню витрату дня (4 людини).\n2. У темній темі погано видно графіки (3).\n3. Хочуть вивантажувати в таблицю (2).\n4. Віджет повільно оновлюється (2).\n5. Дякують за нові категорії (6).",
        )

        private val ru = DemoAutomationText(
            "Утренняя проверка сбоев", "Посмотри сбои за последние сутки. Если есть новый, найди причину и исправь в ветке.",
            "Один новый сбой: открытие пустого месяца. Исправлено, есть тест.", "Ничего нового: все ссылки работают.", "Ты пропустил этот запуск.",
            "Готово. От тебя ничего не нужно.", "Тихих запусков: %d, ничего нового", "Просит разрешения начать", "Выключена", "Вручную", "По расписанию",
            "Каждые %d ч", "Каждый день в", "По будням в", "%d числа месяца в", listOf("Вс", "Пн", "Вт", "Ср", "Чт", "Пт", "Сб"),
            "Дальше: в %s", "Дальше: через %d ч", "Начать сейчас", "Пропустить", "Открыть разговор",
            "Своя папка", "Меняет код в ветке. Сливаешь ты", "Только проверяет и отчитывается", "Работа не про код", "Спрашивает тебя перед каждым запуском", "Пишет отчёт, когда что-то сделано",
            "Только что", "%d мин назад", "%d ч назад", "%d дн назад",
            mapOf("asks" to "Просит разрешения начать", "preparing" to "Готовится", "running" to "Работает", "finished" to "Завершено", "nothing" to "Ничего нового", "merged" to "Слито", "skipped" to "Пропущено"),
            "Пайплайн", "Как в чатах", "Встроенные", "Твои", "Claude + команда Codex", "Claude пишет, трое рецензентов Codex проверяют изменение одновременно",
            "Claude + Codex", "Claude пишет, Codex проверяет", "Два Claude", "В одном из шагов не выбрана модель. Исправь это на Mac.",
            listOf("Claude работает", "Проверки", "Codex проверяет"), mapOf("queued" to "Впереди", "running" to "Сейчас", "done" to "Готово"),
            "Claude работает над этим", "Завершено, проверка пройдена",
            "Запуск «%s»", "Итог отзывов за неделю", "Собери отзывы о приложении за эту неделю и подведи итог в пяти строках.",
            "О чём писали на этой неделе:\n\n1. Синхронизация теряет последнюю трату дня (4 человека).\n2. В тёмной теме плохо видно графики (3).\n3. Хотят выгружать в таблицу (2).\n4. Виджет медленно обновляется (2).\n5. Благодарят за новые категории (6).",
        )
    }
}

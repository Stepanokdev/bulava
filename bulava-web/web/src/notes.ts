/**
 * The engine writes the notes of its journal in Ukrainian. Its own fixed sentences are said here in the language of the page, as
 * the Mac app does (RunNoteWording.swift). What was put into a sentence stays as written, and a note that is none of these is
 * somebody's own text and is shown as it is.
 */
const inner = (s: string | undefined) => noteText(s ?? "");
const quoted = (s: string | undefined) => (s ?? "").trim().replace(/«([^»]*)»/g, "“$1”");
const NOTES: [RegExp, string | ((...g: string[]) => string)][] = [
  [/^exit (\d+)$/, (n) => `Stopped with exit code ${n}`],
  // Preparation and hand-over
  [/^Пайплайн «(.+)» не знайдено$/, (n) => `Mode “${n}” was not found`],
  [/^Опис пайплайна «(.+)» не проходить перевірку$/, (n) => `The description of mode “${n}” is not valid`],
  [/^Повідомлення забрано$/, "Message taken back"],
  [/^Продовження відкритої задачі$/, "Continuing an open task"],
  [/^Обов'язковий крок (.+?) не вдався — повідомлення затримано, виконавець його не отримав$/, (n) => `Required step ${quoted(n)} failed. The message is held, and Claude did not get it`],
  [/^Обов'язковий крок\s*(.+?) не вдався$/, (n) => `Required step ${quoted(n)} failed`],
  [/^Підготовку завершено$/, "Preparation finished"],
  [/^Сесія підтвердила, що отримала бриф$/, "The session confirmed it received the brief"],
  [/^Бриф не дійшов — він у черзі повторної доставки$/, "The brief did not arrive. It is queued to be sent again"],
  [/^Одна позиція — звіряти нічого$/, "Only one position, so there is nothing to compare"],
  [/^(\S+) не отримав чого читати — підготовка не залишила тексту питання$/, (who) => `${who} had nothing to read`],
  [/^(\S+) не запускався — на підготовку вже не лишалось часу$/, (who) => `${who} did not start: no time was left for preparation`],
  [/^codex не авторизований — .+$/s, "Codex is signed out on the server"],
  [/^(\S+) зараз недоступний — вичерпано вікно, відновлення близько (сьогодні|завтра|\d\d\.\d\d) о (\d\d:\d\d)$/, (who, day, at) => `${who} has reached its limit and is back around ${day === "сьогодні" ? "today" : day === "завтра" ? "tomorrow" : day} at ${at}`],
  [/^(\S+) зараз недоступний — вичерпано вікно$/, (who) => `${who} has reached its limit`],
  [/^(\S+) зараз недоступний — не вдалося прочитати його ліміти$/, (who) => `${who} is unavailable: its limits could not be read`],
  [/^(\S+) замовк на (\d+)с і не подавав ознак роботи — виклик зупинено(.*)$/s, (who, s, more) => `${who} was silent for ${s} s and was stopped${tail(more)}`],
  [/^(\S+) завершився без помилки, але не сказав нічого(.*)$/s, (who, more) => `${who} finished but said nothing${tail(more)}`],
  [/^(\S+) зупинився з помилкою \(код (\S+)\) через (\d+)с(.*)$/s, (who, code, s, more) => `${who} stopped with an error (code ${code}) after ${s} s${tail(more)}`],
  [/^помилка рушія: (\S+) не запустився \(код (\S+)\) — система відмовилася виконати команду, модель тут ні до чого(.*)$/s, (who, code, more) => `The engine could not start ${who} (code ${code})${tail(more)}`],
  // Checks
  [/^Виконавець зупинився — ворота перевіряють$/, "Claude stopped, and the checks are running"],
  [/^Збірка й перевірки пройшли$/, "Build and checks passed"],
  [/^Збірка або перевірки не пройшли — рецензент це побачить$/, "Build or checks failed. The reviewer will see it"],
  [/^Перевірку збіркою вимкнено$/, "The build check is turned off"],
  [/^Нічого зібрати чи протестувати \((.*)\)$/, "Nothing to build or test"],
  [/^Рев'ю прийняло роботу — виконую фінальні перевірки$/, "The review accepted the work. Running the final checks"],
  [/^Фінальні перевірки ще йдуть \((.+) хв\)$/, (n) => `The final checks are still running, ${n} min so far`],
  [/^Фінальні перевірки пройшли$/, "The final checks passed"],
  [/^Фінальні перевірки не пройшли — роботу повернуто$/, "The final checks failed, and the work was sent back"],
  [/^Фінальні перевірки не дали результату.*$/, "The final checks gave no result. A person has to look"],
  [/^Фінальні перевірки не виконано або вони не пройшли — роботу не прийнято, потрібна людина$/, "The final checks did not run or did not pass, so the work was not accepted. A person has to look"],
  [/^Фінальні перевірки звіту не пройшли — звіт не прийнято навіть із зауваженнями$/, "The report’s final checks failed, so it was not accepted"],
  [/^Фінальні перевірки не вмістилися в час воріт \((.+) хв\) — .+$/, (n) => `The final checks ran out of time after ${n} min. Claude was asked to go on, and they run again when it stops`],
  [/^Перевірки раунду не вмістилися в час воріт \((.+) хв\) — .+$/, (n) => `The checks ran out of time after ${n} min. Claude was asked to go on, and they run again when it stops`],
  [/^Перевірки двічі поспіль не вмістилися в час воріт — потрібна людина$/, "The checks ran out of time twice in a row. A person has to look"],
  [/^Перевірки двічі поспіль не вмістилися в час воріт — роботу не прийнято й не відхилено: .+$/, "The checks ran out of time twice in a row, so the work was neither accepted nor rejected. Ask Claude to shorten them, or decide what to do"],
  // Review
  [/^Прийнято$/, "Accepted"],
  [/^Прийнято, візуально не перевірено$/, "Accepted, but nobody checked how it looks"],
  [/^Рецензентові нема на що подивитися — попросив показати кадри$/, "The reviewer had nothing to look at. Claude was asked for screenshots"],
  [/^Рецензент не бачив, як це виглядає — попросив показати кадри$/, "The reviewer did not see how it looks. Claude was asked for screenshots"],
  [/^Прийнято із зауваженнями$/, "Accepted with notes"],
  [/^Прийнято із зауваженнями рецензента: ліміт кіл рев'ю звіту \((.+?)\) вичерпано$/, (n) => `Accepted with the reviewer’s notes: the report reached its limit of ${n} rounds`],
  [/^Прийнято рецензентом, але не все закомічено: (.+)$/s, (what) => `The reviewer accepted the work, but not everything is committed: ${what}`],
  [/^Повернуто на виправлення$/, "Sent back for fixes"],
  [/^Повернуто на доопрацювання · зауважень: (.+)$/, (n) => `Sent back, findings: ${n}`],
  [/^Рецензент недоступний — (.+)$/s, (why) => `The reviewer is unavailable: ${inner(why)}`],
  [/^Чекає на Codex — без нього роботу не прийнято$/, "Waiting for Codex. Work is not accepted without it"],
  [/^Codex зупинив рев'ю: (.+)$/s, (why) => `Codex stopped the review: ${inner(why)}`],
  [/^Рев'ю зупинилось — потрібне твоє рішення$/, "The review stopped. You need to decide"],
  [/^потрібне твоє рішення$/, "you need to decide"],
  [/^Рев'ю зупинилось з відкритими пунктами: (.+)$/s, (what) => `The review stopped with items still open: ${what}`],
  [/^Рев'ю кілька раундів поспіль не закрило жодного зауваження — зупинено, потрібне твоє рішення$/, "Several rounds in a row closed none of the findings. You need to decide"],
  [/^Кожне виправлення відкриває новий блокер — рев'ю зупинено, потрібне твоє рішення$/, "Every fix opened a new problem, so the review stopped. You need to decide"],
  [/^Рев'ю заперечує рішення, записане в задачі — потрібна відповідь автора задачі$/, "The review disputes something your task decided. You need to answer"],
  [/^Стеля раундів рев'ю \((\S+)\) досягнута, а зауваження ще відкриті — потрібне твоє рішення$/, (n) => `The review reached its limit of ${n} rounds with findings still open. You need to decide`],
  [/^Після (\S+) перевірок виправлень відкритих зауважень лишилось (\S+) — потрібне твоє рішення: прийняти як є, дати ще раунди чи змінити задачу\. Відкриті: (.*)$/s, (n, left, what) => `After ${n} checks of the fixes, findings still open: ${left}. Accept the work as it is, give it more rounds or change the task. Open: ${what}`],
  [/^Код двічі змінювався, поки його читав рецензент — .+$/, "The code changed twice while the reviewer was reading it, so the verdict does not count"],
  [/^Codex прийняв роботу, але після рев'ю вона змінювалась знову, (\S+) рази поспіль\..*$/s, (n) => `Codex accepted the work, but it changed again after the review, ${n} times in a row. Check what changes the files, and continue the task`],
  [/^Робота прийнята із зауваженням: перевірку зупинив сам інструмент перевірки, а не робота — (.*)$/s, (why) => `Accepted with a note: the checking tool stopped the review, not the work. ${why}`],
  [/^Перевірка (\S+) рази поспіль упиралась у сам інструмент перевірки, а не в роботу: (.*)$/s, (n, why) => `The checking tool itself failed ${n} times in a row: ${why}`],
  [/^Без git і без коду — перевіряти нічого, лишається те, що прогін заявив$/, "No git and no code, so there was nothing to check"],
  [/^Звіту не знайдено$/, "No report was found"],
  [/^Звіту не знайдено — попросив назвати шлях$/, "No report was found. Claude was asked for its path"],
  [/^Рецензент звіту недоступний — чекаю(?: \((.+)\))?$/s, (why) => `The report’s reviewer is unavailable${why ? `: ${inner(why)}` : ""}`],
  [/^Звіт повернуто · зауважень: (.+)$/, (n) => `Report sent back, findings: ${n}`],
  // Claude at work
  [/^Нема ні змін, ні заявленого результату — попросив заявити$/, "No changes and no result. Claude was asked to say how it ended"],
  [/^Агент зупинився, але роботу не здав \((.+)\) — повернув без перевірок$/s, "Claude stopped without handing the work in and was sent back"],
  [/^Агент чекає на своїх фонових помічників — перевірки почнуться після них$/, "Claude is waiting for its background helpers. The checks start after them"],
  [/^Віддав хід — попросив працювати далі$/, "Claude stopped early and was asked to go on"],
  [/^Виконавець кілька разів поспіль віддав хід — потрібне твоє рішення$/, "Claude stopped early several times in a row. You need to decide"],
  [/^Вікно Claude вичерпано — продовжить, коли повернеться$/, "Claude has reached its limit. Work goes on when it is back"],
  [/^Передав агентові твоє уточнення — .+$/, "Your message was passed to Claude. The review comes after it"],
  [/^Передав агентові твоє повідомлення з Busy Chat — .+$/, "Your Busy Chat message was passed to Claude. The review comes after its answer"],
  [/^Ти відповів після питання агента — питаю в нього, чи воно ще стоїть$/, "You wrote after Claude asked for you. It was asked whether the question still stands"],
  [/^Codex недоступний понад (.+?) год \((.*)\) — задачу зупинено без його ревʼю; робота лишилась у гілці\.$/s, (h) => `Codex was unavailable for over ${h} h, so the task stopped without its review. The work stays on its branch`],
  // A plan of several parts
  [/^Шматок (\S+) «(.+?)» прийнято — далі «(.+)»$/s, (n, a, b) => `Part ${n} “${a}” accepted. Next: “${b}”`],
  [/^Шматок (\S+) «(.+?)» прийнято — це останній у плані$/s, (n, a) => `Part ${n} “${a}” accepted. It was the last one`],
  [/^Шматок (\S+) «(.+?)» прийнято\. Ти надіслав нову задачу — .+$/s, (n, a) => `Part ${n} “${a}” accepted. Claude takes your new task next`],
  [/^План виконано: усі шматки прийнято \((.+?)\)$/, (n) => `Every part of the plan is accepted (${n})`],
  [/^План виконано: шматків прийнято: (\S+), винесено директором: (\S+) \((.+?)\)$/, (n, out) => `Plan finished. Parts accepted: ${n}, taken out: ${out}`],
  // Why a step went without Codex
  [/^заявлено «(.+)» без змін у коді — рушій прийняв це без рев'ю$/, "Claude changed no code, so there was nothing to review"],
  [/^код перевіряв Claude — директор дозволив замінити Codex$/, "Claude checked the code, as you allowed"],
  [/^звіт перевіряв Claude — директор дозволив замінити Codex$/, "Claude checked the report, as you allowed"],
  [/^Codex не звірив дві позиції — Claude працює за своєю$/, "Codex did not compare the positions"],
  [/^позиції Codex немає$/, "there is no position from Codex"],
  [/^запит до Codex не повернув відповіді$/, "Codex did not answer"],
  [/^Claude вирішив сам: (.+)$/s, (why) => `Claude decided alone: ${inner(why)}`],
];
/** The engine adds what the program printed and where its log is; the rest is in the event log. */
function tail(more: string | undefined): string { const said = / — (.*?)(?:; повний лог: .*)?$/s.exec(more ?? "")?.[1]; return said ? `: ${said}` : ""; }

const WITHOUT = "(Фінальне ревʼю не проводилось|Фінальне ревʼю виконав Claude замість Codex|Codex брав участь не в усьому)\\. Без Codex: ";
const OPENINGS: Record<string, string> = { "Фінальне ревʼю не проводилось": "There was no final review.", "Фінальне ревʼю виконав Claude замість Codex": "Claude did the final review instead of Codex.", "Codex брав участь не в усьому": "Codex did not take part in everything." };
const PARTS: Record<string, string> = { "підготовка": "preparation", "звірка позицій": "comparing the positions", "консультація": "consultation", "частина Codex": "Codex’s part", "питання воркера": "Claude’s question", "фінальне ревʼю": "final review" };

export function noteText(note: string): string {
  const text = note.trim().normalize("NFC");
  // Comes last in a note, after the verdict: which steps went without Codex.
  const part = new RegExp(`^(?:(.+?) — )?${WITHOUT}(.+)$`, "s").exec(text);
  if (part) {
    const names = Object.keys(PARTS).join("|");
    const gaps = part[3]!.split(new RegExp(`; (?=(?:${names}|і ще)(?: |;|$))`)).map((g) => {
      const m = new RegExp(`^(${names})( ×\\d+)?(?: — (.+))?$`, "s").exec(g), more = /^і ще (\d+)$/.exec(g);
      return m ? `${PARTS[m[1]!]}${m[2] ?? ""}${m[3] ? `: ${inner(m[3])}` : ""}` : more ? `and ${more[1]} more` : g;
    });
    // One gap that is the review itself says why; repeating its name says nothing.
    const only = gaps.length === 1 && part[2]!.startsWith("Фінальне") ? gaps[0]!.replace(/^final review(: )?/, "") : `Without Codex: ${gaps.join("; ")}`;
    return [part[1] && `${inner(part[1])}.`, OPENINGS[part[2]!], only].filter(Boolean).join(" ");
  }
  for (const [pattern, say] of NOTES) {
    const m = pattern.exec(text);
    if (m) return typeof say === "string" ? say : say(...m.slice(1));
  }
  return note;
}

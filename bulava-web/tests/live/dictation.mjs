// Dictation through the deployed page's server and the real OpenAI. By itself it speaks with the voices of this Mac (needs ffmpeg);
// names are spelled the way people say them, since a voice reading "package.json" says something else. Or one recording of your own:
// AUDIO=<file the browser could have made>, LANGUAGE=auto|uk|ru|en, EXPECT=<regular expression>, empty when nobody speaks in it.
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import * as t from "./client.mjs";
const cookie = await t.login();
async function hear(name, audio, expected, language = "auto") {
  const r = await fetch(`${t.base}/api/dictation?language=${language}`, { method: "POST", headers: { origin: t.base, cookie }, body: audio });
  const last = JSON.parse((await r.text()).trim().split("\n").at(-1));
  t.check(`${name}: ${JSON.stringify(last)}`, expected ? new RegExp(expected, "i").test(last.text) : last.text === "", last);
}
if (process.env.AUDIO) await hear("the recording", readFileSync(process.env.AUDIO), process.env.EXPECT ?? ".", process.env.LANGUAGE);
else {
  const dir = mkdtempSync(join(tmpdir(), "bulava-say-"));
  // As a browser records a microphone: at the voices' own 22 kHz an MP4 loses words now and then.
  const made = (format, ...from) => { const f = join(dir, `a.${format}`); execFileSync("ffmpeg", ["-v", "error", "-y", ...from, "-ar", "48000", "-b:a", "48k", f]); return readFileSync(f); };
  const say = (voice, words, format = "webm") => { const f = join(dir, "say.aiff"); execFileSync("say", ["-v", voice, "-o", f, words]); return made(format, "-i", f); };
  try {
    await hear("Russian", say("Milena", "Обнови зависимости в пэкидж джейсон, потом запусти эн пи эм тест. Ничего не удаляй."), "^Обнови зависимости в package\\.json.*npm test.*ничего не удаляй");
    await hear("Ukrainian, a path", say("Lesya", "Відкрий файл сервер слеш ейч ті ті пі крапка ті ес і перевір логін."), "^Відкрий файл server/http\\.ts і перевір логін");
    await hear("Ukrainian as MP4", say("Lesya", "Онови залежності в пекедж джейсон до версії двадцять два, але не чіпай базу даних.", "mp4"), "^Онови залежності в package\\.json до версії (22|двадцять два), але не чіпай базу даних");
    await hear("English", say("Samantha", "Update package dot jason, then run n p m test, but do not merge it."), "^Update package\\.json.*npm test.*do not merge it");
    await hear("words that only sound like names", say("Samantha", "The server at the restaurant brought us a package, and Jason opened it."), "^The server at the restaurant brought us a package,? and Jason opened it\\.$");
    await hear("noise alone", made("webm", "-f", "lavfi", "-i", "anoisesrc=d=5:a=0.02:c=pink"), "");
  } finally { rmSync(dir, { recursive: true }); }
}
await t.finish();

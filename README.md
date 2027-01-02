<p align="center">
  <img src="docs/readme/mark.svg" width="64" height="64" alt="">
</p>

<h1 align="center">Bulava</h1>

<p align="center">
  <b>Stop babysitting AI.</b><br>
  Claude Code writes, Codex reviews, and neither of them asks you to press continue.
</p>

<p align="center">
  <a href="https://bulava.app"><b>Download for macOS</b></a> ·
  <a href="#run-it-from-the-terminal-instead">Install the CLI</a> ·
  <a href="#one-message-and-everything-that-happens-to-it">How it works</a> ·
  <a href="#how-much-better-is-this-than-claude-code-on-its-own">The benchmark</a>
</p>

---

Bulava runs Claude Code and the Codex CLI on your Mac, on the subscriptions you already pay for.
You describe the work; Claude does it, Codex reviews it independently and sends it back until it is
actually done. There is no account to create, no API key to paste, and no server of ours in the
path: everything happens on your machine, in your folders.

It started as a shell script whose whole purpose was to stop a model announcing "I have done 30% of
the work — shall we leave it here?" and then asking a human to say no. Ninety-odd days later it is
the application that writes itself.

<p align="center">
  <img src="docs/readme/app.png" width="900" alt="The Bulava window: products on the left, the agent's own transcript in the middle, and changes, evidence and reports on the right.">
</p>

<p align="center"><sub>One window. Products on the left, the agent's real transcript in the middle,
and what you can act on — changes, evidence, reports — on the right.</sub></p>

## One message, and everything that happens to it

This is the arrangement the release on [bulava.app](https://bulava.app) runs. Every stage below is
traceable to a file: the stage list to `engine/supervisor/pipelines/adaptive-peer.json`, the branch
at the top to `engine/bin/preflight.sh`, the numbers on the review loop to
`engine/supervisor/config.sh`.

```mermaid
flowchart TD
    MSG([Your message — typed, dictated or dropped in as a file]) --> Q1{A follow-up to the open<br>task, or a new one?}

    Q1 -->|a follow-up| CHEAP[The cheap context<br><i>the thread's brief and the task's own material:<br>no classification, no research, no design precedent</i>]
    Q1 -->|a new task| CLASSIFY[Classification<br><i>scale · does it need a plan ·<br>does it need research · does it touch an interface</i>]

    CLASSIFY --> ASK[Ask Codex<br><i>only when the classification is unclear</i>]
    ASK -->|only if it touches an interface| DESIGN[Design precedent<br><i>how comparable products solved this,<br>and where each pattern breaks</i>]
    ASK -->|only if the classification asked for it| RESEARCH[External research<br><i>checked facts with sources,<br>not recollection</i>]

    CHEAP --> CTX[One shared context file<br><i>both models read the same bytes</i>]
    DESIGN --> CTX
    RESEARCH --> CTX

    CTX -->|at the same time| PC[Claude: an independent position]
    CTX -->|neither sees the other| PX[Codex: an independent position]
    PC --> ALIGN[Codex reconciles the two positions<br><i>material disagreements, and what would settle each</i>]
    PX --> ALIGN

    ALIGN --> WORK[Claude decides and implements<br><i>the decision is Claude's; the reconciliation is advice, not authority</i>]

    WORK -->|it cannot go on| STOP([Blocked, or a decision only you can take —<br>it stops here and asks you])
    WORK -->|the work goes on| CONSULT[Consultation with Codex<br><i>as many times as the work needs</i>]

    CONSULT --> REVIEW[Stop hook: Codex reviews<br><i>this task only — the real diff, the evidence, the acceptance criteria</i>]
    REVIEW --> Q2{What the review returned}
    Q2 -->|accepted| DONE([Accepted, and the report is waiting for you])
    Q2 -->|findings| FIX[Claude fixes what was named]
    FIX --> REVIEW
```

The loop has limits, and they are the point: three rounds of patience, two rounds without progress
parks the run for a person, a ceiling of twelve rounds becomes review debt. There is no clock: long
work is bounded by progress and quota, not by hours. Nothing is accepted because an agent said it was done.

The three arrangements this one replaced — and what each of them got wrong — are drawn out at
[bulava.app/pipeline/](https://bulava.app/pipeline/).

## How much better is this than Claude Code on its own?

That is the question the benchmark measures, and the only honest way we found to answer it: give
the same task to Claude Code alone and to Bulava, and compare what comes out.

On 7–8 September the task was to rebuild a mobile game from a video of somebody playing it, and
nothing else — no hints afterwards, no corrections, no second prompt. It ran three ways:

| | Claude Code alone | Claude + a review | Two independent positions |
|---|---|---|---|
| **Time on the task** | 3.7 h | 4.2 h | **1.5 h** |
| **Tokens processed** | 389.0 M | 155.6 M | **34.3 M** |
| **Claude's reasoning effort** | xhigh | high | high |
| **What came out** | ≈13 bugs, by eye | ≈7 bugs, by eye | **0 broken mechanics** |
| **Its own tests** | 12 / 12 | `verify.sh` — PASS | 57 / 57 |
| **Play the result** | [Kitten Manor](https://claude-benchmark.stepanok.com) | [Muffin Manor](https://benchmark.stepanok.com) | [Cozy Cottage Match](https://adaptive-peer.stepanok.com) |

<p align="center">
  <img src="docs/readme/result-pure.jpg" width="270" alt="Kitten Manor — what Claude Code produced on its own.">
  <img src="docs/readme/result-review.jpg" width="270" alt="Muffin Manor — what the first arrangement produced.">
  <img src="docs/readme/result-peer.jpg" width="270" alt="Cozy Cottage Match — what the two-position arrangement produced.">
</p>

**What these figures do not say.** The bug counts are approximate and counted by eye, by the
author, playing each game — they are not a test suite's verdict. The first run was given a higher
reasoning effort than the other two, so it is not a like-for-like comparison of the same setting.
The token counts are everything the models read, cache included: 97% of them were cache reads. One
of the three addresses now serves a later build than the one that was measured, and the page says
which. Measured 2026-09-17, from runs made 2026-09-07 — 2026-09-08; the prompt, the per-file
digests and the procedure that produced them are published at
[bulava.app/benchmark.json](https://bulava.app/benchmark.json), and the run-by-run methodology at
[bulava.app/pipeline/#methodology](https://bulava.app/pipeline/#methodology).

## What is in this repository

| | |
|---|---|
| `Night Shift/` | the macOS app — SwiftUI, `NavigationSplitView`, a native `.inspector` |
| `engine/` | the work engine: sessions, the review gate, the verifier, the queue, the watchdog |
| `bulava-mobile/` | Bulava on the phone — Compose Multiplatform for Android and iPhone, a window onto the Mac |
| `bulava-web/` | Bulava in the browser — a page for the engine on a Linux server of your own, see [its README](bulava-web/README.md) |
| `link-protocol/` | the contract between the Mac and the phone, with the files both sides are tested against |
| `server/report-inbox/` | where Bulava's anonymous error reports and weekly usage summaries land: everything a Mac sends, so it can be read |
| `site/install.sh` | the one-liner below, in full — the thing you would be piping into `bash` |
| `Night ShiftTests/`, `Night ShiftUITests/` | what proves it |

The app does not fork the engine's brain. It reads the engine's state from `~/.claude/supervisor`
and drives the same `night-shift` / `night-queue` commands you can run by hand. One source of
truth, whichever way you come at it.

The website's own source and tooling are not here: they are the author's publishing pipeline for
one address, with his server's paths in them, and nothing about them helps you run Bulava. The
generated pages, the evidence file and the installer are served from
[bulava.app](https://bulava.app) — and the installer is in this repository so that the command you
are told to pipe into a shell can be read before you run it.

## What it refuses to do

Each of these was built first, and each is now checked by something that runs.

- **No invented progress.** No percentage, no progress bar. A model usually knows what it has done
  and almost never knows what the next step will open; an invented 60% would be the most dishonest
  pixel in the app. A stage is marked when something on disk says so.
- **No memory of you.** Bulava kept a long-term memory of the director's decisions and it was the
  most expensive thing ever removed from it. A situational request becomes a permanent law far too
  easily, and the rules go stale and duplicate what the models already read from your `CLAUDE.md`.
  Search over past sessions stayed; the system's opinion of you did not.
- **No silent reach.** Connecting a folder is not consent to change it. A resource is read-only
  unless you mark it writable, and that is enforced when work is dispatched, not merely displayed.
- **No servers of ours.** The only thing the app fetches from us is the update feed.

## What you need

- **macOS 15.6 or newer**, Apple Silicon or Intel. Building it needs Xcode 26.
- **Claude Code** and the **Codex CLI** on your `PATH`, signed in on your own subscriptions.
- `tmux`, `jq`, `git`, `python3`. The app checks for these on first launch and offers to install
  them through Homebrew, with a button.

## Run it from the terminal instead

The engine works on its own, with no app and no checkout. It runs on macOS and Linux, and on
Windows inside WSL2.

```bash
# macOS, Linux
curl -fsSL https://bulava.app/install.sh | bash
night-shift doctor
```

```powershell
# Windows (PowerShell), sets up the engine inside WSL2
irm https://bulava.app/install.ps1 | iex
```

Both scripts are in this repository ([`site/install.sh`](site/install.sh),
[`site/install.ps1`](site/install.ps1)), so you can read them first. On macOS and Linux the engine
goes into `~/.night-shift`, seven commands are linked into `~/.local/bin`, three slash commands are
written into `~/.claude/commands`, and Claude Code's status line and worker hooks are set. It backs up
`~/.claude/settings.json` before touching it. With `CLAUDE_CONFIG_DIR` set, the slash commands and
the status line go into that folder instead. On Windows the same thing happens inside the WSL2
distribution, and `night-shift`, `night-queue` and `deep-audit` become ordinary commands in cmd,
PowerShell and Windows Terminal. Windows paths such as `C:\code\app` are translated on the way in.
Claude Code and Codex have to be installed and signed in inside WSL, because that is where they run.

On a Mac that already has the app, the installer does not put a second engine on the machine. It
points the terminal commands at the engine Bulava installed for itself, so the two never compete
for Claude Code's hooks, and the terminal is updated whenever the app is.

### Choosing models and depth

Every start can say what it wants:

```bash
night-shift start ~/code/app --model opus --effort max --codex-effort xhigh
night-shift models                  # what this machine's Claude and Codex can actually run
```

Choices you want to keep go into `~/.config/night-shift/config.json`, either for every project or
for one:

```bash
night-shift config set claude.model opus
night-shift config set codex.effort xhigh
night-shift config set claude.effort max --project ~/code/app
night-shift config set codex.effort max --run .     # the run that is going right now
night-shift config keys                             # all of them: language, review rounds, web access…
```

A flag beats an exported `SUPERVISOR_*` variable, which beats the project's setting, which beats
the global one. `night-shift help <command>` explains each command, and
`eval "$(night-shift completion zsh)"` (or `bash`, `fish`, `powershell`) gives tab completion.

### Using the terminal and the app together

They share one state folder, so `night-shift status` lists the runs the app started next to your
own and says which is which. The app never reads the terminal's settings, and the terminal never
changes the app's: the app sends its own choices with every call, and a start that comes from it
skips the file entirely. `night-shift config import-app` copies the app's choices across once if you
want the same ones. It does not overwrite anything you already set unless you pass `--force`.

Two starts of the same project, one from each side, cannot race: the second is refused until the
first has finished starting. Stopping one of the app's runs from a terminal asks first.

To take it all back out:

```bash
night-shift uninstall
```

which leaves `~/.claude/supervisor` — your queue, your run state, your reports — alone. If the engine
belongs to the app, only the terminal commands go; the app's hooks stay where its runs need them.

**On a Mac the app is still the recommendation**, and not for marketing reasons. macOS grants screen
recording and accessibility to a signed application, not to a shell script, so runs that have to
photograph a user interface in order to prove they worked need Bulava running. Everything else
works either way, Linux and WSL included.

## Build it yourself

```bash
open "Night Shift.xcodeproj"     # scheme: Night Shift
# or
xcodebuild build -scheme "Night Shift" -destination 'platform=macOS'
./.night-verify.sh               # build and the whole test suite
```

The app is not sandboxed. It has to spawn `bash`, `git` and `tmux` and read `~/.claude`, which a
sandboxed app cannot do. This is a local tool that drives local CLIs, so that is the correct trade
rather than a corner cut.

The engine's own suite is pure bash and runs without the app:

```bash
bash engine/tests/run-all.sh     # 81 suites; codex and claude are mocked through PATH
```

The phone app builds from its own folder:

```bash
cd bulava-mobile
./gradlew :androidApp:assembleDebug        # Android
./gradlew :shared:testAndroidHostTest      # the phone's logic and its half of the wire contract
open iosApp/iosApp.xcodeproj               # iPhone
```

The web interface builds from its own folder too, with Node 22:

```bash
cd bulava-web
npm install
npm run typecheck && npm test              # against a stand-in engine; no server and no models
```

### Where it keeps things

The engine owns `~/.claude/supervisor`. The app keeps its own layer — your product registry,
captures, work items and conversations — in `~/Library/Application Support/NightShift`. Deleting
that folder resets the app without touching the engine. The phone link keeps the Mac's key and the
list of paired phones in `mobile-link/` there.

Each project folder maps to an engine instance by the slug the engine uses: the sanitized folder
name plus the first 12 hex characters of the SHA-1 of its canonical path. That is how a project you
added links to the worker running against it, its queue entries and its verifier evidence. It is
reproduced in `Night Shift/Engine/Slug.swift` and checked against live instances.

## Honestly

This is a beta. It runs every day and it built itself, but the number of people using it who are
not its author is small. Found a bug: [stepanokdev@gmail.com](mailto:stepanokdev@gmail.com).

## Licence

**FSL-1.1-ALv2** — the Functional Source License with an Apache 2.0 future grant. See
[LICENSE](LICENSE).

In plain words: read it, change it, run it, use it inside your company, teach and research with
it. The one thing you may not do is sell a competing product or service built on it — another
Bulava, under another name. Two years after each version is published, that version becomes
Apache 2.0 and even that restriction lapses, which is the point: nothing here is locked away
forever, and nobody gets to ship it as their own next week.

It is deliberately **source-available rather than OSI open source**, and it is worth being honest
about the difference: an OSI-approved licence cannot forbid a competing rebrand, only require it
to share its source. If that trade matters to you, the Apache-licensed versions are dated and
coming.

The name **Bulava**, the mace mark and bulava.app are not covered by the licence. Fork the code,
not the identity.

Third-party notices, including Sparkle's, are in [NOTICE.md](NOTICE.md).
Claude Code and the Codex CLI are not bundled, vendored or redistributed here; Bulava runs whatever
copies are already on your machine.

Further reading in this repository: [`engine/ENGINE-README.md`](engine/ENGINE-README.md) — what
the engine does between your message and the report, stage by stage.

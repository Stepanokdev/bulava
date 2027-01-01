# Bulava Web

A web interface to the [Bulava engine](../engine/ENGINE-README.md) on a Linux server: projects, chats with Claude,
Codex review, questions, file changes, history and model settings. It runs the same engine as the Mac app; the engine version is
pinned in `deploy/engine.version`. When a newer Bulava comes out, the page says so.

## How it is built

| Part | Where |
| --- | --- |
| Server (Node 22, Hono, SQLite) | `server/` |
| Page (React, Vite) | `web/` |
| Shared types | `shared/types.ts` |
| Installation and deployment | `deploy/` |
| Tests with a stand-in engine | `tests/*.test.ts`, `tests/fake-engine/` |
| Checks against a live server | `tests/live/` |

On the server:

- `/opt/bulava-projects`: project folders;
- `/opt/bulava-web/app` and `/opt/bulava-web/engine`: the app and the engine, owned by root;
- `/var/lib/bulava-web/private`: the history database, the password hash, the passkeys and the OpenAI key. The agents' service does not see this
  folder, but they run as the same user, so it is not a wall against an agent that sets out to get in;
- `/var/lib/bulava-web/shared`: chat attachments, what each chat is told, and the socket below;
- the agents' own Docker, described below;
- `bulava-web.service`: the page; `bulava-engine.service`: the tmux server the agents run in.

The Run tab shows the steps of the engine's journal, `run-events.jsonl`. The engine deletes that file with the session, so the app
copies its lines into the history database. Journal notes are in Ukrainian; `web/src/notes.ts` says them in English and has to be
checked when the engine is updated. A sentence it does not know is shown as written.

Restarting `bulava-web` does not interrupt the agents. Restarting `bulava-engine` does, so package upgrades are told to leave it
alone (`deploy/needrestart.conf`); after library updates restart it yourself when nothing is running.

## Several repositories in one project

A project can hold up to 50 repositories: give their addresses, one per line, when you create it, or have them cloned into an empty
project later. Nothing has to be set up. Each keeps its own branches, commits and remote; the project's own repository never takes them in.
The Changes tab shows every one by itself, from where it stood when the session began (one cloned later, from its first commit that is on
no remote). The engine reviews the same ones.

They are found up to two levels down (`repo` or `group/repo`), because the engine looks no deeper. Do not list them in the outer
`.gitignore`: ripgrep would then skip their code.

## Docker for the agents

`deploy/docker.sh` gives the user `bulava` a rootless Docker, and every deployment runs it; when nothing has changed it only checks.
The server's own Docker stays closed to the agents, because its socket is root over every other site here. In theirs, a container's
root is no more than the user `bulava`, and the folders hidden from the agents are hidden from their containers too.

- Published ports open on 127.0.0.1 unless a compose file names another address. Ports below 1024 do not open.
- All its containers together get at most 65% of the memory. The build cache keeps itself under 20 GB.
- All chats share it. Settings show what it holds: "Remove unused" keeps volumes and running containers, "Remove everything" empties
  it and waits until no agent is working.
- From a terminal: `su - bulava -c "docker ps"`. The daemon: `systemctl --user -M bulava@ status docker`.

## A browser for the agents

`deploy/browser.sh` installs Google Chrome, which runs without a window, and every deployment runs the script. Claude has it as the
tools `browser`: it opens pages, clicks, takes screenshots and looks at them. Codex's review opens a Chrome of its own when the
change is something a person sees. Every session starts with an empty profile, so nobody is signed in to any site there.

- Chrome gets Google's updates by itself, through `unattended-upgrades`.
- The tools are the version of `chrome-devtools-mcp` the engine names. Check it when the engine is updated.
- A session that was already open gets the browser the next time it starts.

## One chat managing the others

Ask in any chat, "start this in project X, tell that chat this, stop the third one", and Claude does it with the command `bulava-chat`, which lies in
the chat's own folder in `shared/chats`. It can list projects and chats, read a chat, open one, write to it and stop it. Settings, projects, files,
sign-in and answers to questions stay with the person.

- What it does goes through the same code as the page, so it appears there at once. A message or a Stop made this way is signed with the
  chat it came from, and a new reply you have not read stays unread.
- The command talks to `shared/agent.sock` (`server/agent.ts`), never to the network. All agents run as one user, so any of them could use it and
  name another chat as its own: the signature is for you to see, not a protection. They are told to use it only when you ask.
- One folder still has one worker. A chat opened in the managing chat's own project starts after that one's turn ends.
- A chat whose session is already open learns of the command the next time its session starts.
- It works on this server only: the Mac app's chats are not here.

## Development

```sh
npm install
npm run dev:server   # stand-in engine, the password is "development"; prints a link for adding a passkey
npm run dev:web
npm run typecheck
npm test
```

The page tests open a real browser: run `npx playwright install chromium` once before them. Dictation tests need `ffmpeg`.

## What the server needs

The scripts were written for one arrangement and expect it:

- Ubuntu on x86-64 with systemd, and SSH access as root;
- Node 22.16 or newer as `/usr/bin/node`. Ubuntu 26.04 has it, and `deploy/provision.sh` installs it. Ubuntu 24.04 has Node 18: there,
  install `nodejs` 22 from [NodeSource](https://github.com/nodesource/distributions) first. Both scripts stop before changing the
  app when Node is too old;
- Docker from Docker's own apt source: `deploy/docker.sh` installs `docker-ce-rootless-extras`;
- Traefik in Docker, on a network named `traefik-public`, with an entry point `websecure`, a certificate resolver `letsencrypt` and a
  file provider that watches `/opt/traefik/dynamic`. `deploy/traefik.yml` is the route that is put there;
- a domain that points at the server.

### Other sites on the same server

`/root`, `/opt/traefik` and the server's Docker are hidden from the agents. Folders of your other sites are not: nobody but you knows
them. If there are any, name them in a drop-in before the first installation. systemd adds these paths to the ones already hidden.

```sh
printf '[Service]\nInaccessiblePaths=-/opt/OTHER-SITE\n' > /tmp/hidden.conf
for unit in bulava-engine bulava-web "user@$(id -u bulava)"; do
  install -D -m 644 /tmp/hidden.conf "/etc/systemd/system/$unit.service.d/hidden.conf"
done
systemctl daemon-reload
```

The user `bulava` exists only after `deploy/provision.sh`; create it first with the `useradd` line from that script, or add the
drop-ins after it and restart the three services while nothing is running.

## Deployment

```sh
deploy/deploy.sh root@HOST DOMAIN
```

The script builds the app, replaces it on the server, restarts the page and updates the Traefik route.

For a first installation or an engine update, put this repository's `engine` folder, at the commit you want, in
`/root/bulava-release/engine` and `bulava-web/deploy` in `/root/bulava-release/deploy`, then run `deploy/provision.sh` there as
root. Claude Code and Codex must already be installed and signed in for root. Record the
engine's Bulava version and commit in `deploy/engine.version` and deploy.

The server reads the Mac app's update feed, `https://bulava.app/appcast.xml`, every six hours and compares it with that version. It
only tells you: a new engine is installed by the steps above.

`deploy/engine.patch` corrects the engine as it is installed: what it is for is written at its top. If it does not apply to a newer
engine, `provision.sh` stops before touching anything; see whether that engine still needs it, then renew or empty it. `tests/engine-patch.sh ENGINE_FOLDER`
shows whether an engine needs it. `deploy.sh` does not install a changed patch: run `provision.sh` on the server after it.

`deploy/standards.md` is appended to the engine's rules. It says which design skills the server has.

## Dictation

The microphone in the message field records up to five minutes in the browser and sends the recording to `POST /api/dictation`. The
server passes it to OpenAI's `gpt-transcribe` in one request. The text is added to the draft it was started from and is never sent by
itself. "Auto" tells the model to expect Ukrainian, Russian and English; choosing a language names only that one.

It needs a key of the OpenAI API, which is billed by the minute; a ChatGPT or Codex sign-in does not work here. Make one in a project
of its own with a spending limit, and give it to the server. The command asks for it and the next recording uses it:

```sh
ssh -t root@HOST bulava-web set-openai-key
```

The key is kept in `/var/lib/bulava-web/private/openai-key`, not in `web.env`: deployments leave it alone, and the agents do not get it
in their environment. On a
server that is already running, `deploy.sh` first sends OpenAI a second of sound and replaces nothing if that fails: without a
good key, without credit, or while OpenAI is down. Put that right and deploy again. On this machine: `node dist/server.mjs set-openai-key`.

The recording is not kept on the server; a failed one waits in the page to be tried again. Before it is sent, `ffmpeg` measures it: one
that is too long or has no sound at all does not go to OpenAI. The server's log has OpenAI's error codes, never the words.

## Signing in

Signing in takes the password and then a passkey: Touch ID, Face ID, a phone or a security key. A browser stays signed in for seven
days. Settings list the passkeys and the browsers that are signed in, and can sign all of them out.

The first password is in `/root/bulava-web-password`. The first passkey is added with a one-time link, made on the server and good
for 30 minutes; the password is still asked. The same link helps if every device with a passkey is lost.

```sh
ssh root@HOST bulava-web passkey-link
```

Passkeys belong to the domain. After moving to another one, add them again. A forgotten password is replaced on the server:

```sh
ssh -t root@HOST bulava-web set-password
```

## If Claude or Codex is signed out

The agents run as the user `bulava`, which has its own copies of the sign-ins:

```sh
ssh -t root@HOST 'su - bulava -c "claude auth login"'
ssh -t root@HOST 'su - bulava -c "codex login --device-auth"'
```

## Limits

- One user, signed in with a password.
- One chat works in a folder at a time. The others wait their turn.
- There are no automations, night queue, pipeline editor or phone app. The same page opens on a phone.
- The page and the agents run as the same Unix user. The systemd sandbox hides the private folder, but it is not a boundary
  between people who do not trust each other.

## Checks against a live server

```sh
BULAVA_URL=https://DOMAIN SERVER=root@HOST node tests/live/work.mjs
```

`work`: a task with a commit and a review. `ending`: the site serves the build in `dist`, and the end of the chat in `CHAT=<id>` says what the server knows; it only looks. `turns`: two chats in one folder. `ask`: a question and Stop. `answered`: an answer to what Claude asked for takes the work on to its review. `full`: the default
settings. `ui`: the way through a browser. `crash`, `restart`, `modes` and `models`: a lost session, a service
restart, who reviews in each mode, and the model a session really gets. `dictation`: tasks spoken by the voices of this Mac become the right text, file names included; or only the recording in `AUDIO=<file>`, which has to become `EXPECT=<regular expression>`. `rounds`: the Run tab against the engine's journal when Codex sends the work back. `browser`: Claude opens a page and looks at it, and Codex sees it too. `repos`: clones made in an empty project, a project from several addresses, and the agents' Docker. `manage`: one chat opens, stops and continues another. These also need `SERVER=root@HOST`. They create projects in which real models do real work.
`tests/deploy-key.sh` checks that a deployment stops before replacing anything when the trial recording does not get through.
`tests/server-node.sh` runs `deploy/provision.sh` in clean Ubuntu containers and starts the built server there, up to where Claude Code and
systemd are needed. It needs Docker and `npm run build`.
`tests/docker-clean.sh` checks both cleaning buttons against a real Docker. It needs Docker on this machine and works in a daemon of its
own that ends with it, never in the server's.

To run several at once and clean up afterwards:

```sh
tests/live/run.sh root@HOST DOMAIN ask turns crash restart
```

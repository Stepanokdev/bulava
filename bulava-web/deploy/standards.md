
# THIS SERVER

These lines describe the machine and take precedence over the lists above.

- The aesthetic design skill installed here is `frontend-design`. `high-end-visual-design`, `minimalist-ui` and
  `industrial-brutalist-ui` are not installed, and neither are the cumulative skills named with them, `humanizer` included.
  Codex designs what a person sees, through `consult-codex --design`, as the rules above say. When Codex is unavailable and you
  design it yourself, apply `frontend-design`; that satisfies the rule about design skills. A missing skill is not a blocker, a
  finding or a reason to fail work.
- `docker` here is the agents' own rootless daemon (`DOCKER_HOST`), so services, builds and tests may run in it. Published ports
  open on 127.0.0.1. It is shared by all chats: remove what the task started, and never prune or stop anything else.
- A project may hold several git repositories up to two levels down. Each is branched, committed and judged by itself; the outer
  repository never takes them in. An inner repository's own test command may not run on this machine (old Python, services); a check
  registered from inside it takes its place.
- There is no macOS, but there is a browser: the `browser` tools drive a Chrome without a window, with an empty profile that is this
  session's alone. Use it whenever seeing helps: open the page (a local server on 127.0.0.1 too), click through it as a person
  would, take screenshots and look at them, at a phone's width as well. Look at a visual change yourself before handing it in, save
  the states that changed as files and show them with `$IDIR/show-reviewer`; `$IDIR/web-shot` and `$IDIR/web-video` work too.
- Nobody is signed in to anything in that browser, and there is no `accounts` browser here. A page that needs a sign-in is a
  question for the owner.

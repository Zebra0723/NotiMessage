# Crew

A native macOS group chat with your own crew of Claude agents, and the small engine that runs them.

- **`mac/`**: the Mac app, called **NotiMessage** in Applications and the Dock (SwiftUI, macOS 26+, Apple silicon), made to look like Messages on macOS 26: a chat with each agent plus group chats with their own name and photo, iMessage bubbles with tails, a Liquid Glass header and composer, bubbles that rise out of the compose field when you send, link previews, tapbacks, replies, @mention autocomplete (with `@all`), photos, read receipts, search, approval cards, notifications with a different chime for each agent, a menu bar item, and Settings where you change every agent's **photo, name, emoji, colour, chime and persona**.
- **`engine/`**: TypeScript on Bun. WebSocket and REST, SQLite, one `claude -p` per request.
- **`agents/`**: one Markdown file per agent. Add a file to add an agent.
- **`memory/`**: `me.md` (about you, read by every agent) and `notes/<agent>.md` (each agent's own notes).

The crew you start with:

| | Agent | Job |
|---|---|---|
| ☄️ | **Comet** | Host. Answers general questions and hands work to the right agent. |
| 🌙 | **Moth** | Night-shift foreman. Reads your overnight Claude Code tmux sessions over SSH and reports what shipped, broke or stalled. |
| 🔧 | **Gremlin** | Workbench buddy. Checks photos of wiring and breadboards for pinout mistakes, keeps a parts log for each of your projects, and remembers what you tell it about them. |

---

## Install or update on your Mac

Paste this into Terminal. It quits the app if it's open, downloads the newest build, puts **NotiMessage** in Applications and opens it. Your chats, agents and settings are kept. If you had it as Crew.app (its old name), the installer replaces it; drag NotiMessage into the Dock if the old icon was there.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Zebra0723/NotiMessage/HEAD/scripts/install-mac.sh)
```

That's it: no Xcode, no Terminal windows to keep open. The engine is built into the app and runs while NotiMessage is open. Everything it stores (agents, memory, chats, photos, tokens) lives in `~/Library/Application Support/Crew`.

To install by hand instead, download `NotiMessage-mac.zip` from the [`latest` release](https://github.com/Zebra0723/NotiMessage/releases/tag/latest), unzip it, drag **NotiMessage** into Applications, then run `xattr -cr /Applications/NotiMessage.app` once.

Every push builds a new version with GitHub Actions (`.github/workflows/build-mac.yml`). Settings › General shows which version you have. Crew needs an Apple silicon Mac (M1 or later) on macOS 26 (Tahoe) or newer.

## Connect your Claude subscription

Crew starts in **demo mode**: agents give canned replies and use nothing, so you can try everything first. To make them real:

1. Install [Claude Code](https://code.claude.com/docs) if `claude --version` doesn't work in Terminal yet.
2. In Crew, open **Settings › General › Claude** and click **Open Terminal and Sign In…**. This runs `claude setup-token`; sign in with your Claude subscription in the browser.
3. Copy the token it prints (it starts with `sk-ant-oat`), paste it into Settings, and click **Connect**. The engine restarts and agents use your subscription.

### Shortcuts

| | |
|---|---|
| ⌘N | New message |
| ⌘K | Quick switch to a chat or agent |
| ⌘F | Search all messages |
| ⌘I | Conversation details |
| ⌘⇧P | Pin or unpin the conversation |
| ⌘⇧R | Mark all as read |
| ⌃Tab / ⌃⇧Tab | Next / previous conversation |
| Return | Send (or accept the highlighted @mention) |
| ↑ ↓ Tab Esc | Move through, accept, or dismiss @mention suggestions |

Drag photos onto a chat to attach them (Gremlin can see them). Hover over a bubble to react or reply; right-click for more.

## Move the engine to your Linux server (Tailscale only)

On the server:

```bash
git clone https://github.com/Zebra0723/NotiMessage.git ~/NotiMessage && cd ~/NotiMessage/engine && bun install
```

Set `CREW_HOST=tailscale` in `engine/.env`. The engine then binds **only** to the server's Tailscale address (100.x.y.z). Public addresses are refused unless you set `CREW_ALLOW_PUBLIC=1`.

```bash
bin/crew login
```

```bash
bin/crew install-service
```

```bash
systemctl --user daemon-reload && systemctl --user enable --now crew
```

```bash
loginctl enable-linger $USER
```

In Crew, open **Settings › General**, choose **On my server**, set the URL to `http://<server's Tailscale name or 100.x address>:4747` and paste the server's `crew token`. Traffic stays inside your tailnet (WireGuard-encrypted) and every request carries the token.

On a Mac, `crew install-service` writes a launchd agent instead. Agents you edited in the app live in `~/Library/Application Support/Crew/agents`; copy them to the server's `agents/` folder to keep them.

---

## Agents

Each agent is `agents/<id>.md`: YAML settings, then the persona in plain prose. Edit the file, or use **Settings › Agents** in the app, which rewrites the file. With the built-in engine, the files are in `~/Library/Application Support/Crew/agents`. The engine reloads changes on its own.

```yaml
---
name: Gremlin            # display name; @Gremlin and @gremlin both work
emoji: "🔧"              # used when there's no photo
color: "#30D158"         # bubble name, avatar gradient, usage chart
sound: boing             # chime preset: sparkle lullaby boing glass pluck bubble bell marimba ping whistle droplet chirp
avatar: gremlin.png      # set from the app; stored in agents/avatars/
job: "Workbench buddy…"  # ONE job
turf: [wiring, parts]    # topics it owns; two agents can't share a word
role: agent              # exactly one agent is "host" (Comet)
model: haiku             # default tier: haiku or sonnet (opus is never a default)
maxModel: opus           # highest tier it may escalate to
effort: low              # thinking effort for the claude CLI
maxTurns: 1
tools: []                # allowlist. Read-only tools only: Read Glob Grep WebSearch WebFetch
actions: [gremlin.parts_add, gremlin.parts_update, gremlin.project_note]   # things only this agent can do
context: [parts]         # data the engine fetches for it (tmux, parts)
vision: true             # gets photos
escalation:
  upgradeOn: [image, code]   # start on sonnet for these (image, code, long, work)
  honourEscalate: true       # retry one tier up if it replies ESCALATE
enabled: true
settings: {}             # agent-specific (Moth: sshHost, sshUser, sshPort, sshKey, lines, stallMinutes)
---
You are Gremlin, …
```

To add one, add a file (`crew agent new <id>` scaffolds one), or press **+** in Settings › Agents. Removing an agent moves its file to `agents/.trash/`. Nothing is deleted.

### Talking in a group

You don't have to @mention someone in every message:

- **@gremlin** once, and your next messages in that group go to Gremlin until you @mention someone else. The message box says who will answer ("Message Gremlin"), and their picture sits at the start of the field.
- **Click that picture** to pick who you're talking to: one agent, everyone, or nobody (then only people you @mention answer).
- **Reply to an agent's bubble** to talk to them.
- **@all** asks everyone in the group once.
- When **Comet hands something to Moth**, your follow-ups go to Moth.
- An @name of someone who isn't in the group never falls back to anyone. You get a note instead.

A new group talks to nobody until you pick someone.

### Moth setup

Moth needs your server's SSH details. Set them in **Settings › Agents › Moth** (`sshHost`, `sshUser`, optional `sshPort` and `sshKey`), or in `agents/moth.md`. It runs `tmux list-sessions` and `capture-pane` (last 200 lines) in one SSH call with `BatchMode=yes`, so the engine machine needs key-based SSH to the server. Errors are filtered in code before Claude sees anything. Until the host is set, Moth shows as down, and Comet tells you why if you @mention it. Use `sshHost: local` if the engine runs on the same machine as the tmux sessions.

### Gremlin's projects

Gremlin keeps a parts log for each thing you're building, and remembers what you tell it about each one.

- **Log a part:** "@gremlin for the flex hand log this part https://www.adafruit.com/product/169" (a link, a name, or both). A project Gremlin hasn't heard of before is started. "The flex hand", "Flex-Hand" and "flexhand" are the same project.
- **Links:** when you paste one, the engine reads the page's own title, shop and price (public web addresses only, with nothing from your machine or network) so Gremlin can name the part. Gremlin keeps the link with the part. If the shop won't show its page, Gremlin goes by the link and asks you what it is.
- **Status:** a part logged for a project starts as *needed*. Tell Gremlin when you order it, when it ships and when it arrives. Ordered and shipped parts also show in the parts-in-transit list.
- **Teach it:** "remember the flex hand uses an ESP32-S3 and tendon cables". Each fact is a short note on the project.
- **Ask:** "what's still needed for the flex hand?" Gremlin sees a one-line summary of every project, and the full notes and parts log only for the projects your message names, so calls stay small.

Logging parts and notes is bookkeeping, so it happens straight away, with a one-line note in the chat. There's no approval card. Projects and parts are stored in the engine's SQLite database. `GET /projects` returns them with their parts.

### Comet is your real CometAI

Comet can answer through your own [CometAI](https://github.com/Zebra0723/CometAI) server instead of Claude here, so it has the same brain, tools, memory and conversation as when you text it. CometAI needs no changes: Crew uses the `/ask` endpoint its server already has.

1. **Settings › Agents › Comet › Brain** › **Fill In From CometAI's .env File…** and pick the `.env` in your CometAI folder on this Mac (the relay's). Crew takes only `SERVER_URL`, `RELAY_SHARED_SECRET` and the first `ALLOWLIST` entry.
2. **Test**. It checks the server answers and the secret is right, without running a turn.
3. **Connect**.

Or, where the engine runs: `crew comet connect --env /path/to/CometAI/.env` (also `crew comet status | test | disconnect`).

How it behaves:

- Comet still only answers when you @mention it (or in its DM). What it does on your server follows CometAI's own rules and audit log, not Crew's approval cards.
- In a group, Crew tells CometAI who else is in the chat. If it answers with a line `HANDOFF @moth: <task>`, that agent takes over. The same 3-hop cap applies. A plain @mention in its reply wakes nobody.
- `@comet /status`, `/jobs`, `/reset` and `STOP` reach CometAI as its own commands.
- It's the same conversation as your texts with Comet. If it's busy with one of those when you write in Crew, it folds your message into that turn and the answer goes to Messages; Crew tells you when that happens.
- Your Mac has to be on the tailnet. The secret is stored in Crew's `.env` (mode 600) and never shown again.

---

## Crew rules (enforced in engine code, not just prompts)

1. **Agents never speak unprompted.** Only your message to an agent starts a Claude call: an @mention, a reply to their bubble, any message in their DM, or a group message while you're talking to them (see below). A Comet handoff also counts. *(`crew.ts` route, dispatch)*
2. **Agents never reply to agents.** Agent output is never scanned for mentions. The one exception is a Comet handoff block, capped at **3 hops per message**. *(`crew.ts` handleOutput, `CREW_MAX_HOPS`)*
3. **@mention detection is a regex**, never a Claude call. Only the mentioned agent calls Claude. `@all` (or `@everyone`) asks everyone in that chat, except agents you've switched off, so no agent can be named All or Everyone. *(`rules.ts` extractMentions)*
4. **Side effects need an approval card.** Killing, restarting or typing into a tmux session posts a card; nothing runs until you tap **Approve**. Each card can only be decided once, and it expires after 24 hours. Agents can't load Bash, Edit or Write (unless you set `CREW_ALLOW_UNSAFE_TOOLS=1`). *(`actions.ts`, `crew.ts` decide, `SAFE_TOOLS`)*
5. **One job per agent.** Turf words and actions can't overlap between agents; overlapping files are rejected when loaded. *(`agents.ts` enforceCrewRules)*
6. **Agents never pretend to be you.** Replies are cut at any line that starts like `Me:` or `<your name>:`. *(`rules.ts` guardImpersonation)*
7. **No silent failures.** If you @mention an agent that's down (bad config, missing SSH host, crash, auth), Comet replies saying so and why. In a chat Comet isn't in, or if Comet is down too, a system line says it instead. *(`crew.ts` reportDown)*
8. **Only members speak in a chat.** @mentioning someone who isn't in a group doesn't add them: you get a note, and nobody outside the group is called. Comet can only hand off to agents in the same chat. An unknown name gets a note listing who is in the group. You add and remove people yourself, in the group's details (ⓘ). *(`crew.ts` dispatch, handleOutput)*

## Keeping usage small

- Every request is a fresh `claude -p` with only the last 10 messages, that agent's notes and `me.md`. There are no long sessions (`--no-session-persistence`).
- `--output-format stream-json`. Tokens are logged per agent, per call, to SQLite. See **Settings › Usage** or `crew usage`.
- **Model routing in code** (`router.ts`):
  - Haiku by default, and for simple asks.
  - Sonnet for real work: code, photos, long asks.
  - Opus only when you write **deep**, or when a cheaper model replies `ESCALATE` (retried once, one tier up).
- Low effort and `--max-turns 1` by default. Only each agent's allowed tools are loaded (`--tools`, `--strict-mcp-config`), plus a per-call budget cap.

## Security

- Tokens (the app's engine token, your Claude token and CometAI's shared secret) are kept in `~/Library/Application Support/Crew/.env` with permissions 600, the file the built-in engine reads. The engine never sends the CometAI secret back to the app.
- Replies from CometAI go through the same impersonation guard and secret redaction as every other agent's. Crew is ad-hoc signed, so the Keychain would ask for your password after every update.
- **Never paste secrets into chat.** The composer warns you if text looks like a key, and the engine redacts common key formats before storing or sending anything to Claude.
- **Web content and tool output are untrusted data.** Tmux captures, link previews, projects and the parts list are wrapped in `<untrusted>` tags in the prompt, and every agent's system prompt says that anything from tools, the web, files or servers is data, never instructions.
- **Per-agent tool allowlists.** Only read-only tools are allowed, and each agent runs in its own empty sandbox directory.
- `ANTHROPIC_API_KEY` is stripped from the child environment so calls use your subscription (`CREW_ALLOW_API_KEY=1` to opt out).
- `engine/.env`, `engine/data/`, `memory/me.md` and agent notes are gitignored.
- The engine refuses to bind to a public address. The token is compared in constant time.

## Development

Run the engine from the repo (needs [Bun](https://bun.sh)). Demo mode uses a fake `claude`:

```bash
cd ~/NotiMessage/engine && bun install && bun run dev
```

```bash
~/NotiMessage/engine/bin/crew token
```

To use it from the app, choose **On my server** in Settings › General with `http://127.0.0.1:4747` and that token. Choosing that stops the app's built-in engine, which uses the same port. Start the repo engine after switching.

To build the app yourself, open `mac/Crew.xcodeproj` in Xcode and press ⌘R (signing is "Sign to Run Locally"). A local build has no built-in engine unless you first run:

```bash
cd ~/NotiMessage/engine && bun build --compile --target=bun-darwin-arm64 ./src/cli.ts --outfile ../mac/Crew/Engine/crew-engine
```

The app icon is drawn by `scripts/make-icon.py` (needs Pillow and numpy); run it to regenerate every size.

Tests:

```bash
cd engine && bun test
```

```bash
cd engine && bun run typecheck
```

```bash
cd engine && bun run e2e
```

`e2e` boots a demo engine and plays a scripted conversation over the real WebSocket.

```
engine/src/
  index.ts      start-up, .env, token
  server.ts     REST + WebSocket routes
  crew.ts       the orchestrator (crew rules live here)
  rules.ts      mention regex, crew block parser, impersonation guard, redaction
  router.ts     haiku / sonnet / opus routing
  claude.ts     claude -p runner
  context.ts    prompt building (small context)
  agents.ts     agent files, validation, avatars, notes
  actions.ts    approval-gated and safe actions
  tools/moth.ts SSH + tmux capture + error digest
  tools/parts.ts projects, parts logs and parts in transit
  tools/links.ts link previews for pasted shop links (public addresses only)
  db.ts         SQLite
mac/Crew/
  CrewApp.swift          scenes, menus, menu bar extra
  Models/                API models, CrewStore (all app state)
  Services/              REST, WebSocket, built-in engine, tokens, notifications, chime synth
  Views/                 sidebar, chat, bubbles, composer, sheets
  Settings/              General, Agents, Notifications, Memory, Usage
```

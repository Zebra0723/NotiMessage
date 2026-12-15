// Moth's tooling: read overnight Claude Code tmux sessions over SSH (Tailscale),
// filter errors / shipped / stalled IN CODE, and hand Claude a small digest.
// Killing, restarting or typing into sessions only happens from an approved card.
import demoCapture from "../../scripts/fixtures/tmux-capture.txt" with { type: "text" };
import { redactSecrets } from "../rules";
import type { AgentConfig } from "../types";

export interface MothSettings {
  sshHost: string; // tailscale name or 100.x IP; "local" = this machine; "demo" = fixture
  sshUser: string;
  sshPort: number;
  sshKey: string; // optional path to an identity file
  lines: number; // lines captured per session
  stallMinutes: number;
}

let demoFallback = false;
/** In demo mode, a Moth with no server set reads the built-in sample capture instead of being down. */
export function setMothDemoFallback(on: boolean): void {
  demoFallback = on;
}

export function mothSettings(agent: AgentConfig): MothSettings {
  const s = agent.settings;
  return {
    sshHost: String(s.sshHost ?? "").trim() || (demoFallback ? "demo" : ""),
    sshUser: String(s.sshUser ?? "").trim(),
    sshPort: Number(s.sshPort || 22),
    sshKey: String(s.sshKey ?? "").trim(),
    lines: Math.min(Math.max(Number(s.lines || 200), 20), 1000),
    stallMinutes: Number(s.stallMinutes || 90),
  };
}

const HOST_RE = /^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$|^[0-9a-fA-F:]+$/;
const USER_RE = /^[A-Za-z_][A-Za-z0-9_.-]{0,31}$/;

export function mothReadiness(agent: AgentConfig): string | null {
  const s = mothSettings(agent);
  if (!s.sshHost) return "no server set yet. Add the SSH host and user in Settings > Agents > Moth";
  if (s.sshHost === "local" || s.sshHost === "demo") return null;
  if (!HOST_RE.test(s.sshHost)) return `SSH host "${s.sshHost}" doesn't look like a hostname`;
  if (s.sshUser && !USER_RE.test(s.sshUser)) return `SSH user "${s.sshUser}" doesn't look like a username`;
  return null;
}

/** Quote for POSIX sh. */
export function shq(s: string): string {
  return `'${s.replace(/'/g, `'\\''`)}'`;
}

export async function runRemote(s: MothSettings, script: string, timeoutMs = 20_000): Promise<{ code: number; stdout: string; stderr: string }> {
  let cmd: string[];
  if (s.sshHost === "local") cmd = ["sh", "-s"];
  else {
    cmd = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "StrictHostKeyChecking=accept-new", "-p", String(s.sshPort)];
    if (s.sshKey) cmd.push("-i", s.sshKey);
    cmd.push("--", s.sshUser ? `${s.sshUser}@${s.sshHost}` : s.sshHost, "sh -s");
  }
  const proc = Bun.spawn(cmd, { stdin: "pipe", stdout: "pipe", stderr: "pipe" });
  proc.stdin.write(script);
  proc.stdin.end();
  const timer = setTimeout(() => proc.kill(), timeoutMs);
  const [stdout, stderr, code] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited]);
  clearTimeout(timer);
  return { code, stdout, stderr };
}

/** One SSH round-trip: list sessions, then capture the active pane of each. */
export function captureScript(lines: number): string {
  return `
command -v tmux >/dev/null 2>&1 || { echo '@@CREW_NOTMUX@@'; exit 0; }
now=$(date +%s)
tmux list-sessions -F '#{session_name}' 2>/dev/null | while IFS= read -r s; do
  act=$(tmux display-message -p -t "=$s" '#{session_activity}' 2>/dev/null)
  wins=$(tmux display-message -p -t "=$s" '#{session_windows}' 2>/dev/null)
  pane=$(tmux list-panes -s -t "=$s" -F '#{window_active}#{pane_active} #{pane_id}' 2>/dev/null | awk '$1=="11"{print $2; exit}')
  printf '\\n@@CREW_SESSION@@\\t%s\\t%s\\t%s\\t%s\\n' "$s" "$act" "$wins" "$now"
  [ -n "$pane" ] && tmux capture-pane -p -J -S -${Math.floor(lines)} -t "$pane" 2>/dev/null
done
echo '@@CREW_END@@'
`;
}

// ---------------- pure digest logic (unit tested) ----------------

export type SessionStatus = "broke" | "stalled" | "shipped" | "running";

export interface SessionDigest {
  name: string;
  status: SessionStatus;
  idleMinutes: number;
  windows: number;
  errors: string[];
  shipped: string[];
  stallHints: string[];
  tail: string[];
  totalErrors: number;
}

// eslint-disable-next-line no-control-regex
const ANSI_RE = /\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[()][A-Za-z0-9]|[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/g;
export const stripAnsi = (s: string) => s.replace(ANSI_RE, "");

const ERROR_RE =
  /\b(error|errors|exception|traceback|fatal|panic|failed|failure|segfault|segmentation fault|ENOENT|EADDRINUSE|ECONNREFUSED|EACCES|permission denied|timed? ?out|out of memory|OOM|killed)\b|✗|❌|✖/i;
const NOT_ERROR_RE = /\b(0|no|zero) (errors?|failures?|failed)\b|\berror[- ]?handling\b|\bif err\b|\bcatch\b/i;
const SHIP_RE =
  /\b(committed|pushed|merged|deployed|released|published|shipped|tests? passed|all tests pass(?:ed)?|build succeeded|created pull request|opened (?:a )?(?:pr|pull request))\b|✅|^\[[\w./-]+ [0-9a-f]{7,}\]|->\s*\w+\s*\(forced update\)|^To (?:github\.com|git@)/i;
const STALL_RE =
  /(do you want to|proceed\?|\(y\/n\)|\[y\/n\]|press enter|waiting for (?:input|approval|you)|usage limit|rate limit|limit reached|resets at|context (?:low|limit)|approve\?|allow this|❯\s*$)/i;
const BUSY_RE = /esc to interrupt|thinking…|thinking\.\.\./i;

export function digestSession(name: string, body: string, idleMinutes: number, windows: number, stallMinutes: number): SessionDigest {
  const lines = stripAnsi(body)
    .split("\n")
    .map((l) => l.replace(/\s+$/, ""));
  while (lines.length && !lines[lines.length - 1]!.trim()) lines.pop();
  const nonEmpty = lines.filter((l) => l.trim());
  const dedupe = (xs: string[]) => [...new Set(xs.map((x) => x.trim()))];
  const errorLines = nonEmpty.filter((l) => ERROR_RE.test(l) && !NOT_ERROR_RE.test(l));
  const shipped = dedupe(nonEmpty.filter((l) => SHIP_RE.test(l.trim())));
  const tail = nonEmpty.slice(-8);
  const recent = nonEmpty.slice(-15);
  const stallHints = dedupe(recent.filter((l) => STALL_RE.test(l)));
  const busy = recent.some((l) => BUSY_RE.test(l));
  const recentErrors = nonEmpty.slice(-30).filter((l) => ERROR_RE.test(l) && !NOT_ERROR_RE.test(l));
  let status: SessionStatus = "running";
  if (recentErrors.length) status = "broke";
  else if (!busy && (stallHints.length > 0 || idleMinutes >= stallMinutes)) status = "stalled";
  else if (shipped.length) status = "shipped";
  const errors = dedupe(errorLines);
  return {
    name,
    status,
    idleMinutes,
    windows,
    errors: errors.slice(-8),
    totalErrors: errors.length,
    shipped: shipped.slice(-6),
    stallHints: stallHints.slice(-3),
    tail,
  };
}

export function parseCapture(raw: string, stallMinutes: number): { sessions: SessionDigest[]; noTmux: boolean } {
  if (raw.includes("@@CREW_NOTMUX@@")) return { sessions: [], noTmux: true };
  const sessions: SessionDigest[] = [];
  const parts = raw.split("\n@@CREW_SESSION@@\t").slice(1);
  for (const part of parts) {
    const nl = part.indexOf("\n");
    const header = (nl === -1 ? part : part.slice(0, nl)).split("\t");
    const body = (nl === -1 ? "" : part.slice(nl + 1)).replace(/\n?@@CREW_END@@[\s\S]*$/, "");
    const [name = "?", act = "0", wins = "1", now = "0"] = header;
    const idle = Math.max(0, Math.round((Number(now) - Number(act)) / 60));
    sessions.push(digestSession(name, body, Number.isFinite(idle) ? idle : 0, Number(wins) || 1, stallMinutes));
  }
  return { sessions, noTmux: false };
}

function ago(min: number): string {
  if (min < 60) return `${min}m`;
  const h = Math.floor(min / 60);
  return h < 48 ? `${h}h${String(min % 60).padStart(2, "0")}m` : `${Math.floor(h / 24)}d`;
}

const clip = (s: string, n = 220) => (s.length > n ? s.slice(0, n - 1) + "…" : s);

/** Compact text for the prompt (small context = cheap). */
export function renderDigest(host: string, sessions: SessionDigest[], maxChars = 7000): string {
  if (!sessions.length) return `No tmux sessions are running on ${host}.`;
  const order: Record<SessionStatus, number> = { broke: 0, stalled: 1, shipped: 2, running: 3 };
  const sorted = [...sessions].sort((a, b) => order[a.status] - order[b.status]);
  const counts = sorted.reduce<Record<string, number>>((acc, s) => ((acc[s.status] = (acc[s.status] ?? 0) + 1), acc), {});
  const head = `${sessions.length} tmux session(s) on ${host}: ${Object.entries(counts)
    .map(([k, v]) => `${v} ${k}`)
    .join(", ")}.`;
  const blocks = sorted.map((s) => {
    const out = [`## ${s.name} [${s.status.toUpperCase()}] idle ${ago(s.idleMinutes)}, ${s.windows} window(s)`];
    if (s.errors.length) out.push(`errors (${s.errors.length} of ${s.totalErrors} unique):`, ...s.errors.map((e) => `  ${clip(e)}`));
    if (s.shipped.length) out.push("shipped:", ...s.shipped.map((e) => `  ${clip(e)}`));
    if (s.stallHints.length) out.push("waiting on:", ...s.stallHints.map((e) => `  ${clip(e)}`));
    out.push("last lines:", ...s.tail.map((e) => `  ${clip(e, 160)}`));
    return out.join("\n");
  });
  let text = [head, ...blocks].join("\n\n");
  if (text.length > maxChars) text = text.slice(0, maxChars) + "\n…(digest truncated)";
  return redactSecrets(text).text;
}

// ---------------- I/O ----------------

export interface DigestResult {
  ok: boolean;
  text: string;
  sessions: SessionDigest[];
  error?: string;
}

export async function fetchDigest(agent: AgentConfig): Promise<DigestResult> {
  const s = mothSettings(agent);
  let raw: string;
  if (s.sshHost === "demo") {
    const now = Math.floor(Date.now() / 1000);
    raw = demoCapture.replace(
      /@@NOW(?:-(\d+))?@@/g,
      (_m, mins?: string) => String(now - Number(mins ?? 0) * 60),
    );
  } else {
    const r = await runRemote(s, captureScript(s.lines));
    if (r.code !== 0 && !r.stdout.includes("@@CREW_END@@")) {
      const why = stripAnsi(r.stderr || r.stdout).trim().split("\n").pop() || `ssh exited with ${r.code}`;
      return { ok: false, text: "", sessions: [], error: `can't reach ${s.sshHost}: ${clip(why, 160)}` };
    }
    raw = r.stdout;
  }
  const { sessions, noTmux } = parseCapture(raw, s.stallMinutes);
  if (noTmux) return { ok: false, text: "", sessions: [], error: `tmux isn't installed on ${s.sshHost}` };
  return { ok: true, text: renderDigest(s.sshHost === "local" ? "this machine" : s.sshHost, sessions), sessions };
}

export async function listSessionNames(agent: AgentConfig): Promise<string[]> {
  const s = mothSettings(agent);
  if (s.sshHost === "demo") {
    return parseCapture(demoCapture, 90).sessions.map((x) => x.name);
  }
  const r = await runRemote(s, `tmux list-sessions -F '#{session_name}' 2>/dev/null; true`);
  return r.stdout.split("\n").map((x) => x.trim()).filter(Boolean);
}

/** Commands behind approval cards. `session` must exist right now (re-checked at execution). */
export function sessionCommand(kind: "kill" | "restart" | "send", session: string, text = "", enter = true): string {
  const pane = `p=$(tmux list-panes -s -t ${shq("=" + session)} -F '#{window_active}#{pane_active} #{pane_id}' | awk '$1=="11"{print $2; exit}'); [ -n "$p" ] || { echo "no pane"; exit 4; }`;
  switch (kind) {
    case "kill":
      return `tmux kill-session -t ${shq("=" + session)}`;
    case "restart":
      return `${pane}\ntmux respawn-pane -k -t "$p"`;
    case "send":
      return `${pane}\ntmux send-keys -t "$p" -l ${shq(text)}${enter ? `\ntmux send-keys -t "$p" Enter` : ""}`;
  }
}

export async function runSessionCommand(agent: AgentConfig, kind: "kill" | "restart" | "send", session: string, text = "", enter = true): Promise<string> {
  const s = mothSettings(agent);
  if (s.sshHost === "demo") return `(demo) would ${kind} ${session}${kind === "send" ? ` with "${text}"` : ""}`;
  const names = await listSessionNames(agent);
  if (!names.includes(session)) throw new Error(`there's no tmux session called "${session}" any more`);
  const r = await runRemote(s, sessionCommand(kind, session, text, enter) + "\n");
  if (r.code !== 0) throw new Error(stripAnsi(r.stderr || r.stdout).trim() || `exit ${r.code}`);
  return { kill: `Killed tmux session ${session}.`, restart: `Restarted the active pane in ${session}.`, send: `Typed into ${session}.` }[kind];
}

/** Moth's tmux digest only runs when I actually ask for a status update. */
export const STATUS_ASK_RE =
  /\b(update|status|overnight|tonight|last night|night|shipped|ship|broke|broken|stalled|stuck|sessions?|tmux|what happened|report|progress|how(?:'s| is| are).*going|anything new)\b/i;

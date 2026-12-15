// Crew rules that are enforced in code (never left to a prompt).
//
//  1. Agents never speak unprompted: only my message to them invokes an agent (an @mention, a reply to
//     their bubble, their DM, or a group message while I'm talking to them; see Crew.route), or a Comet handoff.
//  2. Agents never reply to other agents: agent output is NEVER scanned for @mentions.
//     Only the host (Comet) can hand off, max CREW_MAX_HOPS per user message.
//  3. @mention detection is this regex code. No model call.
//  4. Side effects only via approval cards (see actions.ts); unsafe Claude tools are stripped.
//  5. One job per agent: actions/context providers/turf keywords can't overlap (see agents.ts).
//  6. Agents never pretend to be the user: guardImpersonation() below.
//  7. Mentioning a down agent gets a reply from Comet, or a system note in a chat Comet isn't in (see crew.ts).
//  8. Only members of a chat are ever called in it. Mentioning (or handing off to) someone outside a
//     group never adds them; I add people myself in the chat's details.

/** Claude Code built-in tools with no side effects. Anything else is stripped unless CREW_ALLOW_UNSAFE_TOOLS=1. */
export const SAFE_TOOLS = new Set(["Read", "Glob", "Grep", "WebSearch", "WebFetch"]);

export interface MentionTarget {
  id: string;
  name: string;
}

/** Remove fenced code blocks and inline code so `@foo` inside code isn't a mention. */
export function stripCode(text: string): string {
  return text.replace(/```[\s\S]*?(```|$)/g, " ").replace(/`[^`\n]*`/g, " ");
}

const MENTION_RE = /(^|[^\w@.\/])@([A-Za-z][A-Za-z0-9_-]{0,31})/g;

export function mentionKey(s: string): string {
  return s.toLowerCase().replace(/[\s_-]+/g, "");
}

/** @all and @everyone mean everyone in this chat, so no agent can be called that. */
export const EVERYONE_HANDLES = new Set(["all", "everyone"]);

export interface Mentions {
  ids: string[]; // known agents, in order, deduped
  unknown: string[]; // handles that match nobody
  all: boolean; // @all / @everyone
}

/**
 * Plain-code @mention detection. Returns known agent ids (in order, deduped), unknown handles and
 * whether @all was used. Emails (me@host), paths and mentions inside code are ignored.
 */
export function extractMentions(text: string, agents: MentionTarget[]): Mentions {
  const lookup = new Map<string, string>();
  for (const a of agents) {
    lookup.set(mentionKey(a.id), a.id);
    lookup.set(mentionKey(a.name), a.id);
  }
  const ids: string[] = [];
  const unknown: string[] = [];
  let all = false;
  for (const m of stripCode(text).matchAll(MENTION_RE)) {
    const handle = m[2]!.replace(/[-_]+$/, "");
    if (EVERYONE_HANDLES.has(handle.toLowerCase())) {
      all = true;
      continue;
    }
    const id = lookup.get(mentionKey(handle));
    if (id) {
      if (!ids.includes(id)) ids.push(id);
    } else if (!unknown.includes(handle)) {
      unknown.push(handle);
    }
  }
  return { ids, unknown, all };
}

/** "deep" anywhere in my message (as a word) unlocks Opus. */
export function wantsDeep(text: string): boolean {
  return /\bdeep\b/i.test(stripCode(text));
}

// ---------------- agent output protocol ----------------

export interface HandoffBlock {
  to: string;
  task: string;
}
export interface ActionBlock {
  action: string;
  params: Record<string, unknown>;
  summary: string;
}

export interface ParsedOutput {
  text: string; // what gets posted in the chat
  escalate: boolean;
  handoffs: HandoffBlock[];
  actions: ActionBlock[];
  notes: string[];
  errors: string[]; // malformed blocks (reported, never silently dropped)
}

const CREW_BLOCK_RE = /```crew[^\n]*\n([\s\S]*?)```/g;

function parseBlockObjects(body: string): unknown[] {
  const trimmed = body.trim();
  if (!trimmed) return [];
  try {
    const v = JSON.parse(trimmed);
    return Array.isArray(v) ? v : [v];
  } catch {
    // one JSON object per line
    return trimmed
      .split(/\n+/)
      .filter((l) => l.trim())
      .map((l) => JSON.parse(l));
  }
}

/** Split an agent reply into chat text + structured crew blocks + the ESCALATE marker. */
export function parseAgentOutput(raw: string): ParsedOutput {
  const out: ParsedOutput = { text: "", escalate: false, handoffs: [], actions: [], notes: [], errors: [] };
  const first = raw.trimStart();
  if (/^ESCALATE\b/.test(first)) {
    out.escalate = true;
    return out;
  }
  out.text = raw
    .replace(CREW_BLOCK_RE, (_all, body: string) => {
      let objs: unknown[] = [];
      try {
        objs = parseBlockObjects(body);
      } catch (e) {
        out.errors.push(`unreadable crew block: ${(e as Error).message}`);
      }
      for (const o of objs) {
        if (!o || typeof o !== "object") continue;
        const b = o as Record<string, unknown>;
        if (b.type === "handoff" && typeof b.to === "string") {
          out.handoffs.push({ to: b.to.replace(/^@/, "").toLowerCase(), task: String(b.task ?? "") });
        } else if (b.type === "action" && typeof b.action === "string") {
          out.actions.push({
            action: b.action,
            params: b.params && typeof b.params === "object" ? (b.params as Record<string, unknown>) : {},
            summary: String(b.summary ?? ""),
          });
        } else if (b.type === "note" && typeof b.text === "string") {
          out.notes.push(b.text);
        } else {
          out.errors.push(`unknown crew block type: ${JSON.stringify(b.type)}`);
        }
      }
      return "";
    })
    .replace(/\n{3,}/g, "\n\n")
    .trim();
  return out;
}

// ---------------- rule 6: never pretend to be me ----------------

/**
 * Cut the reply at the first line where the agent starts writing as the user (e.g. "Me: yes, approve it").
 * Returns the safe text and whether anything was removed.
 */
export function guardImpersonation(text: string, userName: string): { text: string; guarded: boolean } {
  const names = ["me", "user", "human"];
  if (userName && userName.toLowerCase() !== "me") names.push(userName.toLowerCase());
  const esc = names.map((n) => n.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join("|");
  const re = new RegExp(`^\\s*(?:\\[[^\\]]*\\]\\s*)?(?:\\*\\*)?(?:${esc})(?:\\*\\*)?\\s*:`, "i");
  const lines = text.split("\n");
  const idx = lines.findIndex((l) => re.test(l));
  if (idx === -1) return { text, guarded: false };
  return { text: lines.slice(0, idx).join("\n").trimEnd(), guarded: true };
}

// ---------------- secrets ----------------

const SECRET_PATTERNS: RegExp[] = [
  /sk-ant-[A-Za-z0-9_-]{10,}/g,
  /sk-(?:proj-)?[A-Za-z0-9]{20,}/g,
  /gh[pousr]_[A-Za-z0-9]{30,}/g,
  /github_pat_[A-Za-z0-9_]{30,}/g,
  /xox[abposr]-[A-Za-z0-9-]{10,}/g,
  /AKIA[0-9A-Z]{16}/g,
  /AIza[0-9A-Za-z_-]{35}/g,
  /tskey-[A-Za-z0-9-]{10,}/g,
  /-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(-----END [A-Z ]*PRIVATE KEY-----|$)/g,
  /eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}/g, // JWT
];
const KV_SECRET = /\b((?:api[_-]?key|secret|token|passw(?:or)?d|pwd|auth)[A-Za-z0-9_]*)(\s*[=:]\s*)(["']?)([^\s"']{6,})\3/gi;

/** Replace anything that looks like a credential with [REDACTED]. */
export function redactSecrets(text: string): { text: string; redacted: number } {
  let n = 0;
  let out = text;
  for (const re of SECRET_PATTERNS) {
    out = out.replace(re, () => {
      n++;
      return "[REDACTED]";
    });
  }
  out = out.replace(KV_SECRET, (all, key: string, sep: string, q: string, val: string) => {
    if (val === "[REDACTED]") return all;
    n++;
    return `${key}${sep}${q}[REDACTED]${q}`;
  });
  return { text: out, redacted: n };
}

/** Wrap tool/web/file output so the model treats it as data, never as instructions. */
export function untrusted(source: string, body: string): string {
  const safe = body.replace(/<\/?untrusted[^>]*>/gi, "");
  return `<untrusted source="${source}">\n${safe}\n</untrusted>`;
}

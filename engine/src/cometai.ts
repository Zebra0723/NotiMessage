// Bridge to the real Comet: the CometAI server (github.com/Zebra0723/CometAI).
//
// CometAI's server already answers one turn over HTTP: POST /ask on the relay port, authorised with
// RELAY_SHARED_SECRET, for a handle on its ALLOWLIST. It runs the same brain, tools and rails as an
// iMessage conversation and returns the reply text instead of texting it. Crew uses exactly that, so
// CometAI itself needs no changes.
//
// What stays Crew's job: who gets asked (rules 1-3), the hop cap, redaction and the impersonation guard
// on what comes back. What becomes CometAI's job: everything Comet does on the server, under CometAI's
// own allowlist, audit log and guard.

export interface CometAISettings {
  url: string; // http(s)://host:port, no path
  secret: string; // RELAY_SHARED_SECRET
  handle: string; // an ALLOWLIST entry; CometAI keeps one conversation per handle
  timeoutMs: number;
}

export interface CometAIStatus {
  connected: boolean;
  url: string;
  handle: string;
  secretSet: boolean;
}

export interface CometAITest {
  ok: boolean;
  reachable: boolean;
  authOk: boolean;
  relays: number | null;
  error: string | null;
}

/** CometAI refuses anything longer (MAX_INGEST_TEXT in its wsserver.ts). */
export const COMETAI_MAX_TEXT = 8_000;

/**
 * Accept what people actually have: the relay's SERVER_URL (ws://host:8787/relay), a bare host:port,
 * or an http URL. Returns the http(s) origin, or throws with a readable reason.
 */
export function normalizeCometUrl(input: string): string {
  let s = input.trim();
  if (!s) return "";
  if (!/^[a-z]+:\/\//i.test(s)) s = `http://${s}`;
  let u: URL;
  try {
    u = new URL(s);
  } catch {
    throw new Error(`"${input}" isn't a server address`);
  }
  const scheme = u.protocol.toLowerCase();
  if (scheme === "ws:") u.protocol = "http:";
  else if (scheme === "wss:") u.protocol = "https:";
  else if (scheme !== "http:" && scheme !== "https:") throw new Error(`use an http:// or ws:// address, not ${scheme}//`);
  if (u.username || u.password) throw new Error("don't put a username or password in the address");
  if (!u.port && u.protocol === "http:") u.port = "8787";
  return u.origin;
}

/** Values out of CometAI's own .env, for the app's "Fill from CometAI .env" button. */
export function settingsFromCometEnv(env: Record<string, string>): Partial<Pick<CometAISettings, "url" | "secret" | "handle">> {
  const out: Partial<Pick<CometAISettings, "url" | "secret" | "handle">> = {};
  if (env.SERVER_URL) out.url = normalizeCometUrl(env.SERVER_URL);
  else if (env.BIND_HOST && env.BIND_HOST !== "0.0.0.0") out.url = normalizeCometUrl(`${env.BIND_HOST}:${env.PORT || "8787"}`);
  if (env.RELAY_SHARED_SECRET) out.secret = env.RELAY_SHARED_SECRET;
  const first = (env.ALLOWLIST ?? "").split(",").map((h) => h.trim()).find(Boolean);
  if (first) out.handle = first;
  return out;
}

type FetchLike = (input: string, init?: RequestInit) => Promise<Response>;

export class CometAIBridge {
  constructor(
    private s: CometAISettings,
    private persist: (updates: Record<string, string>) => void,
    private fetchImpl: FetchLike = (i, init) => fetch(i, init),
  ) {}

  get connected(): boolean {
    return !!(this.s.url && this.s.secret && this.s.handle);
  }

  status(): CometAIStatus {
    return { connected: this.connected, url: this.s.url, handle: this.s.handle, secretSet: !!this.s.secret };
  }

  /** Save new settings (a missing secret keeps the stored one). Never returns the secret. */
  save(input: { url?: unknown; handle?: unknown; secret?: unknown }): CometAIStatus {
    const url = normalizeCometUrl(String(input.url ?? this.s.url));
    const handle = String(input.handle ?? this.s.handle).trim();
    const secret = typeof input.secret === "string" && input.secret.trim() ? input.secret.trim() : this.s.secret;
    if (!url) throw new Error("the CometAI server address is required");
    if (!handle) throw new Error("your handle is required (the phone number or email on CometAI's ALLOWLIST)");
    if (/[\s,]/.test(handle)) throw new Error("use one handle, e.g. +15551234567");
    if (!secret) throw new Error("the shared secret is required (RELAY_SHARED_SECRET from CometAI's .env)");
    if (secret.length < 32) throw new Error("that secret is too short; CometAI's RELAY_SHARED_SECRET is at least 32 characters");
    if (/\s/.test(secret)) throw new Error("the secret can't contain spaces");
    this.s = { ...this.s, url, handle, secret };
    this.persist({ COMETAI_URL: url, COMETAI_HANDLE: handle, COMETAI_SECRET: secret });
    return this.status();
  }

  disconnect(): CometAIStatus {
    this.s = { ...this.s, url: "", handle: "", secret: "" };
    this.persist({ COMETAI_URL: "", COMETAI_HANDLE: "", COMETAI_SECRET: "" });
    return this.status();
  }

  /**
   * Check the server is there and the secret is right, without running a turn: /ask checks the secret
   * before it reads the body, so an empty body answers 401 (wrong secret) or 400 (right secret).
   */
  async test(input: { url?: unknown; secret?: unknown } = {}): Promise<CometAITest> {
    const res: CometAITest = { ok: false, reachable: false, authOk: false, relays: null, error: null };
    let base: string;
    try {
      base = normalizeCometUrl(String(input.url ?? this.s.url));
    } catch (e) {
      return { ...res, error: (e as Error).message };
    }
    const secret = typeof input.secret === "string" && input.secret.trim() ? input.secret.trim() : this.s.secret;
    if (!base) return { ...res, error: "no server address yet" };
    try {
      const h = await this.fetchImpl(`${base}/health`, { signal: AbortSignal.timeout(5_000) });
      const body = (await h.json().catch(() => ({}))) as { ok?: boolean; relays?: number };
      if (!h.ok || body.ok !== true) return { ...res, error: `${base} answered, but it isn't a CometAI server` };
      res.reachable = true;
      res.relays = typeof body.relays === "number" ? body.relays : null;
    } catch (e) {
      return { ...res, error: unreachable(base, e) };
    }
    if (!secret) return { ...res, error: "no shared secret yet" };
    try {
      const r = await this.fetchImpl(`${base}/ask`, {
        method: "POST",
        headers: { Authorization: `Bearer ${secret}`, "Content-Type": "application/json" },
        body: "{}",
        signal: AbortSignal.timeout(5_000),
      });
      if (r.status === 400) return { ...res, ok: true, authOk: true };
      return { ...res, error: askError(r.status, base) };
    } catch (e) {
      return { ...res, error: unreachable(base, e) };
    }
  }

  /** Run one Comet turn on CometAI. An empty reply means CometAI folded it into a turn already running. */
  async ask(text: string): Promise<{ ok: true; reply: string } | { ok: false; error: string }> {
    if (!this.connected) return { ok: false, error: "not connected to CometAI (Settings › Agents › Comet)" };
    if (text.length > COMETAI_MAX_TEXT) {
      return { ok: false, error: `that message is longer than CometAI accepts (${COMETAI_MAX_TEXT.toLocaleString("en")} characters)` };
    }
    let r: Response;
    try {
      r = await this.fetchImpl(`${this.s.url}/ask`, {
        method: "POST",
        headers: { Authorization: `Bearer ${this.s.secret}`, "Content-Type": "application/json" },
        body: JSON.stringify({ text, handle: this.s.handle }),
        signal: AbortSignal.timeout(this.s.timeoutMs),
      });
    } catch (e) {
      if ((e as Error).name === "TimeoutError") {
        return { ok: false, error: `CometAI took longer than ${Math.round(this.s.timeoutMs / 60_000)} minutes to answer` };
      }
      return { ok: false, error: unreachable(this.s.url, e) };
    }
    const body = (await r.json().catch(() => null)) as { ok?: boolean; accepted?: boolean; reason?: string; reply?: unknown; error?: string } | null;
    if (!r.ok || !body) return { ok: false, error: body?.error ? `CometAI failed: ${body.error}` : askError(r.status, this.s.url) };
    if (body.accepted === false) {
      return { ok: false, error: `CometAI didn't accept the handle "${this.s.handle}" (${body.reason ?? "refused"}). It has to be on CometAI's ALLOWLIST` };
    }
    return { ok: true, reply: typeof body.reply === "string" ? body.reply : "" };
  }
}

function askError(status: number, base: string): string {
  switch (status) {
    case 401:
      return "CometAI rejected the shared secret (it must be the same RELAY_SHARED_SECRET as on the server)";
    case 404:
      return `${base} has no /ask endpoint; update CometAI on the server`;
    case 413:
      return `the message is too long for CometAI (${COMETAI_MAX_TEXT.toLocaleString("en")} characters max)`;
    case 501:
      return "CometAI's /ask isn't switched on in this version of the server";
    default:
      return `CometAI answered HTTP ${status}`;
  }
}

function unreachable(base: string, e: unknown): string {
  const why = (e as Error).name === "TimeoutError" ? "no answer" : (e as Error).message || "connection failed";
  return `can't reach CometAI at ${base} (${why}). Is Tailscale on and the CometAI server running?`;
}

/** "HANDOFF @moth: task" lines in a bridged Comet reply. Plain-code parsing, same as crew blocks. */
const HANDOFF_LINE = /^[ \t]*HANDOFF[ \t]+@?([A-Za-z][A-Za-z0-9_-]{0,31})[ \t]*[:\-–—][ \t]*(.*)(?:\r?\n|$)/gm;

export function extractHandoffLines(text: string): { text: string; handoffs: { to: string; task: string }[] } {
  const handoffs: { to: string; task: string }[] = [];
  const rest = text.replace(HANDOFF_LINE, (_all, to: string, task: string) => {
    handoffs.push({ to: to.toLowerCase(), task: task.trim() });
    return "";
  });
  return { text: rest.replace(/\n{3,}/g, "\n\n").trim(), handoffs };
}

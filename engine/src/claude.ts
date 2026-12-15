// One fresh, one-shot `claude -p` per request. Small context in, JSON usage out.
import { mkdirSync } from "node:fs";
import { join } from "node:path";
import type { Config } from "./config";
import type { Effort, Tier } from "./types";

export type ContentBlock =
  | { type: "text"; text: string }
  | { type: "image"; source: { type: "base64"; media_type: string; data: string } };

export interface ClaudeRequest {
  agentId: string;
  tier: Tier;
  effort: Effort;
  systemPrompt: string;
  content: ContentBlock[];
  tools: string[];
  maxTurns: number;
}

export interface ClaudeUsage {
  inputTokens: number;
  outputTokens: number;
  cacheReadTokens: number;
  cacheWriteTokens: number;
}

export interface ClaudeResult {
  ok: boolean;
  text: string;
  error?: string;
  model: string; // full model id actually used, when reported
  usage: ClaudeUsage;
  costUsd: number;
  durationMs: number;
}

export type ClaudeRunner = (req: ClaudeRequest) => Promise<ClaudeResult>;

const EMPTY_USAGE: ClaudeUsage = { inputTokens: 0, outputTokens: 0, cacheReadTokens: 0, cacheWriteTokens: 0 };

/**
 * What the installed `claude` understands. Older Claude Code versions lack some newer flags, and
 * reject the whole call over one unknown option, so the flags come from its own `--help`.
 */
export interface ClaudeCaps {
  /** Long options its --help lists; null when that couldn't be read (then: assume a current CLI). */
  flags: Set<string> | null;
  /** The --permission-mode choices it lists. */
  permissionModes: Set<string>;
}

export const CURRENT_CLI: ClaudeCaps = { flags: null, permissionModes: new Set() };

export function parseHelp(help: string): ClaudeCaps {
  const flags = new Set<string>();
  for (const m of help.matchAll(/(?:^|[\s,(])--([a-z][a-z0-9-]+)/gm)) flags.add(m[1]!);
  const permissionModes = new Set<string>();
  const modes = help.match(/^\s*--permission-mode <[^>]+>[\s\S]*?\)/m)?.[0] ?? "";
  for (const m of modes.matchAll(/"([A-Za-z]+)"/g)) permissionModes.add(m[1]!);
  // Not a real help page (a wrapper, a stub): don't drop anything.
  return { flags: flags.size >= 8 ? flags : null, permissionModes };
}

/** The exact argv for a request (exported for tests). */
export function buildArgs(req: ClaudeRequest, cfg: Pick<Config, "maxBudgetUsd">, caps: ClaudeCaps = CURRENT_CLI): string[] {
  const has = (flag: string) => caps.flags === null || caps.flags.has(flag);
  const args = [
    "-p",
    "--input-format",
    "stream-json",
    "--output-format",
    "stream-json",
    "--verbose",
    "--model",
    req.tier,
    "--max-turns",
    String(req.maxTurns),
    "--system-prompt",
    req.systemPrompt,
  ];
  if (has("effort")) args.push("--effort", req.effort);
  if (has("tools")) args.push("--tools", req.tools.join(","));
  if (has("strict-mcp-config")) args.push("--strict-mcp-config");
  if (has("no-session-persistence")) args.push("--no-session-persistence");
  if (has("disable-slash-commands")) args.push("--disable-slash-commands");
  // Nobody answers permission prompts: anything an agent's allowlist doesn't cover is denied.
  if (has("permission-prompts")) args.push("--permission-prompts", "none");
  else if (caps.permissionModes.has("dontAsk")) args.push("--permission-mode", "dontAsk");
  else if (caps.permissionModes.has("default")) args.push("--permission-mode", "default");
  if (has("max-budget-usd")) args.push("--max-budget-usd", String(cfg.maxBudgetUsd));
  if (req.tools.length) args.push("--allowedTools", req.tools.join(","));
  return args;
}

/** Reads `claude --help` once. Any trouble: assume a current CLI. */
async function readCaps(cmd: string[], env: Record<string, string>): Promise<ClaudeCaps> {
  try {
    const proc = Bun.spawn([...cmd, "--help"], { env, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
    const timer = setTimeout(() => proc.kill(), 10_000);
    const help = await new Response(proc.stdout as ReadableStream).text();
    await proc.exited;
    clearTimeout(timer);
    return parseHelp(help);
  } catch {
    return CURRENT_CLI;
  }
}

/** Environment for the child: subscription token only, never an API key (unless explicitly allowed). */
export function childEnv(cfg: Pick<Config, "oauthToken" | "allowApiKey">): Record<string, string> {
  const env: Record<string, string> = {};
  for (const [k, v] of Object.entries(process.env)) if (v !== undefined) env[k] = v;
  if (!cfg.allowApiKey) {
    delete env.ANTHROPIC_API_KEY;
    delete env.ANTHROPIC_AUTH_TOKEN;
  }
  for (const k of Object.keys(env)) if (k.startsWith("CREW_")) delete env[k];
  if (cfg.oauthToken) env.CLAUDE_CODE_OAUTH_TOKEN = cfg.oauthToken;
  env.CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = "1";
  env.DISABLE_AUTOUPDATER = "1";
  return env;
}

/** Parse claude's stream-json stdout: the last {"type":"result"} line carries text + usage. */
export function parseStreamOutput(stdout: string): Omit<ClaudeResult, "durationMs"> & { durationMs?: number } {
  let result: Record<string, unknown> | null = null;
  let initModel = "";
  for (const line of stdout.split("\n")) {
    const t = line.trim();
    if (!t.startsWith("{")) continue;
    try {
      const obj = JSON.parse(t) as Record<string, unknown>;
      if (obj.type === "result") result = obj;
      else if (obj.type === "system" && obj.subtype === "init" && typeof obj.model === "string") initModel = obj.model;
    } catch {
      /* ignore non-JSON noise */
    }
  }
  if (!result) return { ok: false, text: "", error: "claude printed no result", model: initModel, usage: EMPTY_USAGE, costUsd: 0 };
  const u = (result.usage ?? {}) as Record<string, number>;
  const usage: ClaudeUsage = {
    inputTokens: u.input_tokens ?? 0,
    outputTokens: u.output_tokens ?? 0,
    cacheReadTokens: u.cache_read_input_tokens ?? 0,
    cacheWriteTokens: u.cache_creation_input_tokens ?? 0,
  };
  const modelUsage = result.modelUsage as Record<string, unknown> | undefined;
  const model = (modelUsage && Object.keys(modelUsage)[0]) || initModel;
  const text = typeof result.result === "string" ? result.result : "";
  const isError = result.is_error === true || (typeof result.subtype === "string" && result.subtype !== "success");
  let error: string | undefined;
  if (isError) {
    const status = result.api_error_status;
    if (status === 401 || /not logged in|\/login|invalid api key|oauth/i.test(text)) error = "not logged in to Claude (run `crew login`)";
    else if (status === 429 || /usage limit|rate limit/i.test(text)) error = "Claude usage limit reached";
    else if (result.subtype === "error_max_turns") error = "ran out of turns";
    else if (typeof result.subtype === "string" && result.subtype.includes("budget")) error = "hit the per-request budget cap";
    else error = text || String(result.subtype ?? "claude error");
  }
  return {
    ok: !isError,
    text,
    error,
    model,
    usage,
    costUsd: Number(result.total_cost_usd ?? 0),
    durationMs: Number(result.duration_ms ?? 0) || undefined,
  };
}

class Semaphore {
  private queue: Array<() => void> = [];
  constructor(private free: number) {}
  async acquire(): Promise<() => void> {
    if (this.free > 0) this.free--;
    else await new Promise<void>((r) => this.queue.push(r));
    return () => {
      const next = this.queue.shift();
      if (next) next();
      else this.free++;
    };
  }
}

export function makeClaudeRunner(cfg: Config): ClaudeRunner {
  const sem = new Semaphore(cfg.maxConcurrentCalls);
  let caps: Promise<ClaudeCaps> | null = null;
  const capsNow = () => (caps ??= readCaps(cfg.claudeBin, childEnv(cfg)));
  return async (req) => {
    const release = await sem.acquire();
    try {
      let res = await runOnce(cfg, req, await capsNow());
      if (!res.ok && /unknown option/i.test(res.error ?? "")) {
        // Claude Code was updated or downgraded under us: read its flags again and retry once.
        caps = null;
        res = await runOnce(cfg, req, await capsNow());
      }
      return res;
    } finally {
      release();
    }
  };
}

async function runOnce(cfg: Config, req: ClaudeRequest, caps: ClaudeCaps): Promise<ClaudeResult> {
  const started = Date.now();
  // Empty per-agent working dir: no project CLAUDE.md gets pulled into the context.
  const cwd = join(cfg.dataDir, "sandbox", req.agentId);
  mkdirSync(cwd, { recursive: true });
  const [bin, ...pre] = cfg.claudeBin;
  let proc: ReturnType<typeof Bun.spawn>;
  try {
    proc = Bun.spawn([bin!, ...pre, ...buildArgs(req, cfg, caps)], {
      cwd,
      env: childEnv(cfg),
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
    });
  } catch (e) {
    return { ok: false, text: "", error: `can't start ${bin}: ${(e as Error).message}`, model: "", usage: EMPTY_USAGE, costUsd: 0, durationMs: 0 };
  }
  const line = JSON.stringify({ type: "user", message: { role: "user", content: req.content } });
  const stdin = proc.stdin as import("bun").FileSink;
  stdin.write(line + "\n");
  stdin.end();
  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    proc.kill();
  }, cfg.claudeTimeoutMs);
  const [stdout, stderr] = await Promise.all([
    new Response(proc.stdout as ReadableStream).text(),
    new Response(proc.stderr as ReadableStream).text(),
  ]);
  await proc.exited;
  clearTimeout(timer);
  const durationMs = Date.now() - started;
  if (timedOut) return { ok: false, text: "", error: `timed out after ${Math.round(cfg.claudeTimeoutMs / 1000)}s`, model: "", usage: EMPTY_USAGE, costUsd: 0, durationMs };
  const parsed = parseStreamOutput(stdout);
  if (!parsed.ok && parsed.error === "claude printed no result") {
    parsed.error = (stderr.trim().split("\n").pop() || `claude exited with ${proc.exitCode}`).slice(0, 300);
  }
  return { ...parsed, durationMs: parsed.durationMs ?? durationMs };
}

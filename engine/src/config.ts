// Engine configuration: read from engine/.env (and the process environment).
import { existsSync, readFileSync, writeFileSync, chmodSync, mkdirSync } from "node:fs";
import { join, resolve } from "node:path";
import { seedHome } from "./defaults";
import { homedir, networkInterfaces, platform } from "node:os";

/** True inside a `bun build --compile` binary (the engine bundled in Crew.app). */
export const COMPILED = import.meta.dir.startsWith("/$bunfs") || /[\\/]~BUN[\\/]/.test(import.meta.dir);
export const ENGINE_DIR = resolve(import.meta.dir, "..");
export const ROOT_DIR = resolve(ENGINE_DIR, "..");
/**
 * One folder for agents, memory, data and .env. Set by Crew.app (CREW_HOME); the bundled binary
 * defaults to ~/Library/Application Support/Crew. Empty when running from the repo.
 */
export const CREW_HOME =
  process.env.CREW_HOME || (COMPILED ? join(homedir(), platform() === "darwin" ? "Library/Application Support/Crew" : ".crew") : "");
export const ENV_PATH = CREW_HOME ? join(CREW_HOME, ".env") : join(ENGINE_DIR, ".env");
export const VERSION = "1.0.0";

export interface Config {
  hostSpec: string; // "127.0.0.1" | "tailscale" | explicit IP
  port: number;
  token: string; // app <-> engine auth token
  oauthToken: string; // CLAUDE_CODE_OAUTH_TOKEN for claude -p
  agentsDir: string;
  memoryDir: string;
  dataDir: string;
  claudeBin: string[]; // command (+ args) used to run claude
  claudeTimeoutMs: number;
  maxConcurrentCalls: number;
  contextMessages: number;
  maxHops: number;
  maxEscalations: number;
  maxBudgetUsd: number;
  userName: string;
  demo: boolean;
  allowPublic: boolean;
  allowUnsafeTools: boolean;
  allowApiKey: boolean;
  /** The real Comet (CometAI's /ask). Empty url/secret/handle = Comet runs on Claude here. */
  cometai: { url: string; secret: string; handle: string; timeoutMs: number };
}

/** Minimal .env parser: KEY=VALUE, optional quotes, # comments. */
export function parseEnv(text: string): Record<string, string> {
  const out: Record<string, string> = {};
  for (const raw of text.split(/\r?\n/)) {
    const line = raw.trim();
    if (!line || line.startsWith("#")) continue;
    const m = line.match(/^(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$/);
    if (!m) continue;
    let v = m[2]!;
    if ((v.startsWith('"') && v.endsWith('"')) || (v.startsWith("'") && v.endsWith("'"))) {
      v = v.slice(1, -1);
    } else {
      const hash = v.indexOf(" #");
      if (hash >= 0) v = v.slice(0, hash).trim();
    }
    out[m[1]!] = v;
  }
  return out;
}

export function readEnvFile(path = ENV_PATH): Record<string, string> {
  return existsSync(path) ? parseEnv(readFileSync(path, "utf8")) : {};
}

/** Set (or replace) keys in the .env file, keeping everything else. File mode 600. */
export function writeEnvKeys(updates: Record<string, string>, path = ENV_PATH): void {
  const lines = existsSync(path) ? readFileSync(path, "utf8").split(/\r?\n/) : [];
  const seen = new Set<string>();
  const next = lines.map((line) => {
    const m = line.match(/^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=/);
    if (m && m[1]! in updates) {
      seen.add(m[1]!);
      return `${m[1]}=${updates[m[1]!]}`;
    }
    return line;
  });
  for (const [k, v] of Object.entries(updates)) if (!seen.has(k)) next.push(`${k}=${v}`);
  while (next.length && next[next.length - 1] === "") next.pop();
  writeFileSync(path, next.join("\n") + "\n", { mode: 0o600 });
  chmodSync(path, 0o600);
}

function bool(v: string | undefined, dflt = false): boolean {
  if (v === undefined || v === "") return dflt;
  return ["1", "true", "yes", "on"].includes(v.toLowerCase());
}

export function loadConfig(overrides: Partial<Config> = {}): Config {
  const file = readEnvFile();
  const env = (k: string): string | undefined => process.env[k] ?? file[k];
  const demo = bool(env("CREW_DEMO"));
  const claudeBin = demo
    ? COMPILED
      ? [process.execPath, "mock-claude"]
      : ["bun", join(ENGINE_DIR, "scripts", "mock-claude.ts")]
    : (env("CREW_CLAUDE_BIN") || "claude").split(/\s+/).filter(Boolean);
  const cfg: Config = {
    hostSpec: env("CREW_HOST") || "127.0.0.1",
    port: Number(env("CREW_PORT") || 4747),
    token: env("CREW_TOKEN") || "",
    oauthToken: env("CLAUDE_CODE_OAUTH_TOKEN") || "",
    agentsDir: resolve(env("CREW_AGENTS_DIR") || join(CREW_HOME || ROOT_DIR, "agents")),
    memoryDir: resolve(env("CREW_MEMORY_DIR") || join(CREW_HOME || ROOT_DIR, "memory")),
    dataDir: resolve(env("CREW_DATA_DIR") || join(CREW_HOME || ENGINE_DIR, "data")),
    claudeBin,
    claudeTimeoutMs: Number(env("CREW_CLAUDE_TIMEOUT_MS") || 180_000),
    maxConcurrentCalls: Number(env("CREW_MAX_CONCURRENT") || 3),
    contextMessages: Number(env("CREW_CONTEXT_MESSAGES") || 10),
    maxHops: Number(env("CREW_MAX_HOPS") || 3),
    maxEscalations: Number(env("CREW_MAX_ESCALATIONS") || 1),
    maxBudgetUsd: Number(env("CREW_MAX_BUDGET_USD") || 1.0),
    userName: env("CREW_USER_NAME") || "me",
    demo,
    allowPublic: bool(env("CREW_ALLOW_PUBLIC")),
    allowUnsafeTools: bool(env("CREW_ALLOW_UNSAFE_TOOLS")),
    allowApiKey: bool(env("CREW_ALLOW_API_KEY")),
    cometai: {
      url: env("COMETAI_URL") || "",
      secret: env("COMETAI_SECRET") || "",
      handle: env("COMETAI_HANDLE") || "",
      timeoutMs: Number(env("COMETAI_TIMEOUT_MS") || 600_000),
    },
    ...overrides,
  };
  for (const dir of [cfg.dataDir, join(cfg.dataDir, "attachments"), join(cfg.dataDir, "sandbox"), cfg.memoryDir, join(cfg.memoryDir, "notes")]) {
    mkdirSync(dir, { recursive: true });
  }
  if (CREW_HOME && !("agentsDir" in overrides)) seedHome(cfg.agentsDir, cfg.memoryDir);
  return cfg;
}

// ---------- network binding (Tailscale-only unless told otherwise) ----------

const LOOPBACK = new Set(["127.0.0.1", "localhost", "::1"]);

/** True for Tailscale's CGNAT range 100.64.0.0/10 or its IPv6 ULA prefix fd7a:115c:a1e0::/48. */
export function isTailscaleIp(ip: string): boolean {
  const m = ip.match(/^(\d+)\.(\d+)\.(\d+)\.(\d+)$/);
  if (m) return Number(m[1]) === 100 && Number(m[2]) >= 64 && Number(m[2]) <= 127;
  return ip.toLowerCase().startsWith("fd7a:115c:a1e0:");
}

export function findTailscaleIp(): string | null {
  try {
    const r = Bun.spawnSync(["tailscale", "ip", "-4"], { stdout: "pipe", stderr: "ignore" });
    const ip = r.stdout.toString().trim().split(/\s+/)[0];
    if (r.exitCode === 0 && ip && isTailscaleIp(ip)) return ip;
  } catch {
    /* tailscale CLI not installed; fall back to scanning interfaces */
  }
  for (const addrs of Object.values(networkInterfaces())) {
    for (const a of addrs ?? []) {
      if (a.family === "IPv4" && isTailscaleIp(a.address)) return a.address;
    }
  }
  return null;
}

/** Resolve CREW_HOST into a concrete bind address, refusing public interfaces. */
export function resolveBindHost(cfg: Pick<Config, "hostSpec" | "allowPublic">): string {
  const spec = cfg.hostSpec.trim();
  if (LOOPBACK.has(spec)) return spec === "localhost" ? "127.0.0.1" : spec;
  if (spec === "tailscale") {
    const ip = findTailscaleIp();
    if (!ip) throw new Error("CREW_HOST=tailscale but no Tailscale interface (100.64.0.0/10) was found. Is tailscaled up?");
    return ip;
  }
  if (isTailscaleIp(spec)) return spec;
  if (cfg.allowPublic) return spec;
  throw new Error(
    `Refusing to bind to ${spec}: Crew only listens on localhost or the Tailscale interface. ` +
      `Use CREW_HOST=tailscale (or set CREW_ALLOW_PUBLIC=1 if you really mean it).`,
  );
}

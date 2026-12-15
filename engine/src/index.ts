// Crew engine entry point: `bun run src/index.ts` (or `crew start`).
import { existsSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { ACTIONS, PROVIDERS, agentReadiness } from "./actions";
import { AgentRegistry } from "./agents";
import { makeClaudeRunner, type ClaudeRunner } from "./claude";
import { CREW_HOME, ENV_PATH, loadConfig, resolveBindHost, writeEnvKeys, type Config } from "./config";
import { CometAIBridge, normalizeCometUrl } from "./cometai";
import { Crew } from "./crew";
import { Store } from "./db";
import { startServer, type CrewServer } from "./server";
import { setMothDemoFallback } from "./tools/moth";
import type { ServerEvent } from "./types";

export function makeRegistry(cfg: Config): AgentRegistry {
  return new AgentRegistry(
    cfg.agentsDir,
    cfg.memoryDir,
    {
      actionIds: () => new Set(ACTIONS.map((a) => a.id)),
      providerIds: () => new Set(PROVIDERS.map((p) => p.id)),
      readiness: agentReadiness,
    },
    cfg.allowUnsafeTools,
  );
}

export interface Engine {
  cfg: Config;
  crew: Crew;
  http: CrewServer;
  stop(): void;
}

export function makeCometBridge(cfg: Config, persist: (u: Record<string, string>) => void = writeEnvKeys, fetchImpl?: ConstructorParameters<typeof CometAIBridge>[2]): CometAIBridge {
  let url = "";
  try {
    url = normalizeCometUrl(cfg.cometai.url);
  } catch (e) {
    console.log(`! COMETAI_URL ignored: ${(e as Error).message}`);
  }
  return new CometAIBridge({ ...cfg.cometai, url }, persist, fetchImpl);
}

export function startEngine(
  cfg: Config,
  opts: { runner?: ClaudeRunner; host?: string; port?: number; quiet?: boolean; persistEnv?: (u: Record<string, string>) => void } = {},
): Engine {
  const store = Store.open(cfg.dataDir);
  const registry = makeRegistry(cfg);
  registry.load();
  let broadcast: (ev: ServerEvent) => void = () => {};
  const comet = makeCometBridge(cfg, opts.persistEnv);
  registry.brainOf = (c) => (c.role === "host" && comet.connected ? "cometai" : "claude");
  const crew = new Crew(store, registry, cfg, opts.runner ?? makeClaudeRunner(cfg), (ev) => broadcast(ev), comet);
  const host = opts.host ?? resolveBindHost(cfg);
  const http = startServer(crew, cfg, host, opts.port ?? cfg.port);
  broadcast = http.broadcast;
  registry.watch(() => {
    crew.emitAgents();
    crew.ensureDms();
  });
  if (!opts.quiet) {
    for (const s of registry.list()) {
      const d = registry.dto(s);
      const via = d.brain === "cometai" ? ` (via CometAI at ${comet.status().url})` : "";
      console.log(`  ${d.emoji} ${d.name.padEnd(10)} ${d.status === "up" ? "up" : `DOWN: ${d.statusReason}`}${via}`);
      for (const w of s.warnings) console.log(`     ! ${w}`);
    }
  }
  return {
    cfg,
    crew,
    http,
    stop() {
      registry.stopWatching();
      http.stop();
      store.close();
    },
  };
}

export function main(): void {
  const cfg = loadConfig();
  if (!cfg.token) {
    const token = Buffer.from(crypto.getRandomValues(new Uint8Array(24))).toString("base64url");
    writeEnvKeys({ CREW_TOKEN: token });
    cfg.token = token;
    console.log(`Generated an app token and saved it to ${ENV_PATH} (see it any time with: crew token)`);
  }
  setMothDemoFallback(cfg.demo);
  if (!cfg.oauthToken && !cfg.demo) {
    console.log("! No CLAUDE_CODE_OAUTH_TOKEN yet. Run `crew login` (agents will report they're down until then).");
  }
  let engine: Engine;
  try {
    engine = startEngine(cfg);
  } catch (e) {
    console.error(`crew: ${(e as Error).message}`);
    process.exit(1);
  }
  if (CREW_HOME) engine.crew.welcomeIfNew();
  engine.crew.ensureDms();
  const pidFile = join(cfg.dataDir, "engine.pid");
  writeFileSync(pidFile, String(process.pid));
  console.log(`Crew engine ${cfg.demo ? "(DEMO mode: fake Claude, fake tmux) " : ""}listening on ${engine.http.url}`);
  const shutdown = () => {
    engine.stop();
    if (existsSync(pidFile)) unlinkSync(pidFile);
    process.exit(0);
  };
  process.on("SIGINT", shutdown);
  process.on("SIGTERM", shutdown);
  // Started by Crew.app: stop when the app goes away, even if it crashed.
  const parent = Number(process.env.CREW_PARENT_PID || 0);
  if (parent > 1) {
    setInterval(() => {
      try {
        process.kill(parent, 0);
      } catch {
        shutdown();
      }
    }, 3000);
  }
}

if (import.meta.main) main();

import { cpSync, mkdtempSync, mkdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { ENGINE_DIR, ROOT_DIR, loadConfig, type Config } from "../src/config";
import { startEngine, type Engine } from "../src/index";
import type { ServerEvent } from "../src/types";

export interface TestEngine extends Engine {
  dir: string;
  events: ServerEvent[];
  base: string;
  token: string;
  cleanup(): void;
}

/** A full engine on a random port with a temp copy of the real agents and the fake claude CLI. */
export function testEngine(overrides: Partial<Config> = {}): TestEngine {
  const dir = mkdtempSync(join(tmpdir(), "crew-test-"));
  cpSync(join(ROOT_DIR, "agents"), join(dir, "agents"), { recursive: true });
  mkdirSync(join(dir, "memory", "notes"), { recursive: true });
  const cfg = loadConfig({
    agentsDir: join(dir, "agents"),
    memoryDir: join(dir, "memory"),
    dataDir: join(dir, "data"),
    token: "test-token",
    oauthToken: "",
    demo: true,
    claudeBin: ["bun", join(ENGINE_DIR, "scripts", "mock-claude.ts")],
    hostSpec: "127.0.0.1",
    ...overrides,
  });
  const engine = startEngine(cfg, { host: "127.0.0.1", port: 0, quiet: true, persistEnv: () => {} });
  const events: ServerEvent[] = [];
  return {
    ...engine,
    dir,
    events,
    base: engine.http.url,
    token: "test-token",
    cleanup() {
      engine.stop();
      rmSync(dir, { recursive: true, force: true });
    },
  };
}

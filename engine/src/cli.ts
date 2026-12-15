#!/usr/bin/env bun
// `crew` command line: login, start/stop/restart, token, doctor, usage, new agent, install-service.
import { existsSync, mkdirSync, readFileSync, unlinkSync, writeFileSync, chmodSync, openSync } from "node:fs";
import { homedir, platform } from "node:os";
import { join } from "node:path";
import { COMPILED, CREW_HOME, ENGINE_DIR, ENV_PATH, VERSION, loadConfig, parseEnv, resolveBindHost, writeEnvKeys } from "./config";
import { settingsFromCometEnv } from "./cometai";
import { Store } from "./db";
import { makeCometBridge, makeRegistry } from "./index";
import { AGENT_ID_RE, defaultAgent, serializeAgent } from "./agents";
import { mothSettings, runRemote } from "./tools/moth";

const SERVICE = "crew";
const LAUNCHD_LABEL = "com.crew.engine";
const isMac = platform() === "darwin";

function sh(cmd: string[], opts: { inherit?: boolean } = {}): { code: number; out: string } {
  try {
    const r = Bun.spawnSync(cmd, { stdout: opts.inherit ? "inherit" : "pipe", stderr: opts.inherit ? "inherit" : "pipe", stdin: "inherit" });
    return { code: r.exitCode ?? 1, out: (r.stdout?.toString() ?? "") + (r.stderr?.toString() ?? "") };
  } catch (e) {
    return { code: 127, out: (e as Error).message };
  }
}

const has = (bin: string) => sh(["sh", "-c", `command -v ${bin}`]).code === 0;

function pidFile(): string {
  return join(loadConfig().dataDir, "engine.pid");
}

function runningPid(): number | null {
  const f = pidFile();
  if (!existsSync(f)) return null;
  const pid = Number(readFileSync(f, "utf8").trim());
  if (!pid) return null;
  try {
    process.kill(pid, 0);
    return pid;
  } catch {
    return null;
  }
}

function serviceManager(): "systemd" | "launchd" | null {
  if (!isMac && has("systemctl") && sh(["systemctl", "--user", "is-active", SERVICE]).out.trim() === "active") return "systemd";
  if (isMac && sh(["launchctl", "print", `gui/${process.getuid?.()}/${LAUNCHD_LABEL}`]).code === 0) return "launchd";
  return null;
}

function startDetached(): void {
  const cfg = loadConfig();
  const log = join(cfg.dataDir, "engine.log");
  const fd = openSync(log, "a");
  const cmd = COMPILED ? [process.execPath, "start"] : ["bun", "run", join(ENGINE_DIR, "src", "index.ts")];
  const p = Bun.spawn(cmd, { cwd: CREW_HOME || ENGINE_DIR, stdout: fd, stderr: fd, stdin: "ignore" });
  p.unref();
  console.log(`Started the engine in the background (pid ${p.pid}). Logs: ${log}`);
}

async function stopEngine(): Promise<boolean> {
  const pid = runningPid();
  if (!pid) return false;
  process.kill(pid, "SIGTERM");
  for (let i = 0; i < 50 && runningPid(); i++) await Bun.sleep(100);
  return true;
}

async function restart(): Promise<void> {
  const mgr = serviceManager();
  if (mgr === "systemd") {
    sh(["systemctl", "--user", "restart", SERVICE], { inherit: true });
    console.log("Restarted the crew systemd service.");
  } else if (mgr === "launchd") {
    sh(["launchctl", "kickstart", "-k", `gui/${process.getuid?.()}/${LAUNCHD_LABEL}`], { inherit: true });
    console.log("Restarted the crew launchd agent.");
  } else if (await stopEngine()) {
    startDetached();
  } else {
    console.log("The engine isn't running. Start it with: crew start");
  }
}

function newToken(): string {
  return Buffer.from(crypto.getRandomValues(new Uint8Array(24))).toString("base64url");
}

// eslint-disable-next-line no-control-regex
const stripAnsi = (s: string) => s.replace(/\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07]*\x07|\r/g, "");

function readHidden(question: string): string {
  process.stdout.write(question);
  sh(["stty", "-echo"]);
  try {
    return (prompt("") ?? "").trim();
  } finally {
    sh(["stty", "echo"]);
    process.stdout.write("\n");
  }
}

async function login(): Promise<void> {
  if (!has("claude")) {
    console.error("The claude CLI isn't installed. Install Claude Code first: https://claude.com/claude-code");
    process.exit(1);
  }
  const cfg = loadConfig();
  console.log("Running `claude setup-token`. Sign in with your Claude subscription in the browser that opens.\n");
  let token: string | null = null;
  if (has("script")) {
    // Record the terminal so we can pick the token out, then shred the recording.
    const log = join(cfg.dataDir, `.login-${process.pid}.log`);
    writeFileSync(log, "", { mode: 0o600 });
    const cmd = isMac ? ["script", "-q", log, "claude", "setup-token"] : ["script", "-q", "-c", "claude setup-token", log];
    sh(cmd, { inherit: true });
    try {
      const text = stripAnsi(readFileSync(log, "utf8"));
      const found = [...new Set(text.match(/sk-ant-oat\d*-[A-Za-z0-9_-]{20,}/g) ?? [])];
      if (found.length === 1) token = found[0]!;
    } finally {
      writeFileSync(log, "x".repeat(4096));
      unlinkSync(log);
    }
  } else {
    sh(["claude", "setup-token"], { inherit: true });
  }
  if (!token) {
    token = readHidden("\nPaste the token it printed (starts with sk-ant-oat, input hidden): ");
  }
  if (!/^sk-ant-oat\d*-[A-Za-z0-9_-]{20,}$/.test(token)) {
    console.error("That doesn't look like a Claude OAuth token (sk-ant-oat…). Nothing was saved.");
    process.exit(1);
  }
  writeEnvKeys({ CLAUDE_CODE_OAUTH_TOKEN: token });
  console.log(`Saved CLAUDE_CODE_OAUTH_TOKEN to ${ENV_PATH} (mode 600).`);
  await restart();
}

function printUsage(days: number): void {
  const cfg = loadConfig();
  const store = Store.open(cfg.dataDir);
  const rows = store.usageSummary(Date.now() - days * 86_400_000);
  store.close();
  if (!rows.length) return console.log(`No Claude calls in the last ${days} days.`);
  console.log(`Last ${days} days\n`);
  console.log("agent".padEnd(12) + "calls".padStart(7) + "in".padStart(10) + "out".padStart(9) + "cache".padStart(10) + "  tiers");
  for (const r of rows) {
    const tiers = Object.entries(r.byTier).map(([t, n]) => `${t}:${n}`).join(" ");
    console.log(
      r.agentId.padEnd(12) + String(r.requests).padStart(7) + String(r.inputTokens).padStart(10) + String(r.outputTokens).padStart(9) + String(r.cacheReadTokens + r.cacheWriteTokens).padStart(10) + "  " + tiers,
    );
  }
}

async function doctor(): Promise<void> {
  const cfg = loadConfig();
  const ok = (b: boolean, msg: string) => console.log(`${b ? "✓" : "✗"} ${msg}`);
  ok(has("bun"), "bun is installed");
  const cv = sh(["claude", "--version"]);
  ok(cv.code === 0, `claude CLI: ${cv.code === 0 ? cv.out.trim() : "not found"}`);
  ok(!!cfg.oauthToken || cfg.demo, cfg.oauthToken ? "CLAUDE_CODE_OAUTH_TOKEN is set" : "no CLAUDE_CODE_OAUTH_TOKEN. Run: crew login");
  if (process.env.ANTHROPIC_API_KEY && !cfg.allowApiKey) console.log("  (ANTHROPIC_API_KEY is set in your shell; Crew strips it so calls use your subscription)");
  ok(!!cfg.token, cfg.token ? "app token is set (crew token)" : "no CREW_TOKEN yet (one is generated on first start)");
  try {
    ok(true, `binds to ${resolveBindHost(cfg)}:${cfg.port}`);
  } catch (e) {
    ok(false, (e as Error).message);
  }
  const reg = makeRegistry(cfg);
  reg.load();
  for (const s of reg.list()) {
    const d = reg.dto(s);
    ok(d.status === "up", `${d.emoji} ${d.name} (${d.id}) ${d.status === "up" ? "is up" : "is down: " + d.statusReason}`);
    for (const w of d.warnings) console.log(`    ! ${w}`);
    if (d.context.includes("tmux") && d.status === "up") {
      const ms = mothSettings(s.config);
      if (ms.sshHost !== "demo") {
        const r = await runRemote(ms, "tmux -V 2>&1 || echo no-tmux\n", 15_000);
        ok(r.code === 0 && !r.stdout.includes("no-tmux"), `  ${d.name} can reach ${ms.sshHost}: ${(r.stdout || r.stderr).trim().split("\n").pop()}`);
      }
    }
  }
  const pid = runningPid();
  ok(!!pid || !!serviceManager(), pid ? `engine running (pid ${pid})` : serviceManager() ? `engine managed by ${serviceManager()}` : "engine not running (crew start)");
}

function newAgent(id: string, name?: string): void {
  const cfg = loadConfig();
  if (!AGENT_ID_RE.test(id)) {
    console.error("Agent ids are lowercase letters, digits, - or _ (e.g. scout).");
    process.exit(1);
  }
  const file = join(cfg.agentsDir, `${id}.md`);
  if (existsSync(file)) {
    console.error(`${file} already exists.`);
    process.exit(1);
  }
  const a = defaultAgent(id);
  if (name) a.name = name;
  a.job = "Describe this agent's one job here.";
  a.persona = `You are ${a.name}. Describe the personality and how to answer here.`;
  writeFileSync(file, serializeAgent(a));
  console.log(`Created ${file}. The engine picks it up automatically.`);
}

function installService(): void {
  const bun = sh(["sh", "-c", "command -v bun"]).out.trim() || "bun";
  const entry = join(ENGINE_DIR, "src", "index.ts");
  if (isMac) {
    const dir = join(homedir(), "Library", "LaunchAgents");
    mkdirSync(dir, { recursive: true });
    const plist = join(dir, `${LAUNCHD_LABEL}.plist`);
    writeFileSync(
      plist,
      `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>${LAUNCHD_LABEL}</string>
  <key>ProgramArguments</key><array><string>${bun}</string><string>run</string><string>${entry}</string></array>
  <key>WorkingDirectory</key><string>${ENGINE_DIR}</string>
  <key>EnvironmentVariables</key><dict><key>PATH</key><string>${process.env.PATH}</string></dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>${join(ENGINE_DIR, "data", "engine.log")}</string>
  <key>StandardErrorPath</key><string>${join(ENGINE_DIR, "data", "engine.log")}</string>
</dict></plist>
`,
    );
    console.log(`Wrote ${plist}\nLoad it with:\n  launchctl bootstrap gui/$(id -u) ${plist}`);
  } else {
    const dir = join(homedir(), ".config", "systemd", "user");
    mkdirSync(dir, { recursive: true });
    const unit = join(dir, `${SERVICE}.service`);
    writeFileSync(
      unit,
      `[Unit]
Description=Crew engine
After=network-online.target tailscaled.service
Wants=network-online.target

[Service]
WorkingDirectory=${ENGINE_DIR}
ExecStart=${bun} run ${entry}
Restart=on-failure
RestartSec=3
Environment=PATH=${process.env.PATH}

[Install]
WantedBy=default.target
`,
    );
    chmodSync(unit, 0o644);
    console.log(`Wrote ${unit}\nEnable it with:\n  systemctl --user daemon-reload && systemctl --user enable --now ${SERVICE}\n  loginctl enable-linger $USER   # keep it running after you log out`);
  }
}

/** `crew comet …`: connect Comet to CometAI from a terminal (handy when the engine runs on a server). */
async function comet(args: string[]): Promise<void> {
  const cfg = loadConfig();
  const bridge = makeCometBridge(cfg);
  const sub = args[0] ?? "status";
  const show = () => {
    const st = bridge.status();
    console.log(st.connected ? `Comet answers through CometAI at ${st.url} as ${st.handle}.` : "Comet runs on Claude here (not connected to CometAI).");
  };
  if (sub === "status") return show();
  if (sub === "disconnect") {
    bridge.disconnect();
    show();
    return restart();
  }
  if (sub === "test") {
    const t = await bridge.test();
    console.log(t.ok ? `✓ CometAI is up (${t.relays ?? 0} relay(s) connected) and the secret is right.` : `✗ ${t.error}`);
    return;
  }
  if (sub === "connect") {
    const envIdx = args.indexOf("--env");
    let fromEnv: ReturnType<typeof settingsFromCometEnv> = {};
    if (envIdx >= 0) {
      const path = args[envIdx + 1];
      if (!path || !existsSync(path)) {
        console.error("usage: crew comet connect --env /path/to/CometAI/.env");
        process.exit(1);
      }
      fromEnv = settingsFromCometEnv(parseEnv(readFileSync(path, "utf8")));
    }
    const pick = (flag: string) => {
      const i = args.indexOf(flag);
      return i >= 0 ? args[i + 1] : undefined;
    };
    const url = pick("--url") ?? fromEnv.url;
    const handle = pick("--handle") ?? fromEnv.handle;
    const secret = fromEnv.secret ?? readHidden("CometAI's RELAY_SHARED_SECRET (input hidden): ");
    try {
      bridge.save({ url, handle, secret });
    } catch (e) {
      console.error(`Nothing saved: ${(e as Error).message}`);
      process.exit(1);
    }
    const t = await bridge.test();
    console.log(t.ok ? "✓ Connected." : `! Saved, but the test failed: ${t.error}`);
    show();
    return restart();
  }
  console.log("usage: crew comet [status | test | connect [--env PATH] [--url URL] [--handle HANDLE] | disconnect]");
}

const HELP = `crew: run a crew of Claude agents

  crew start                 run the engine in this terminal
  crew login                 claude setup-token -> save CLAUDE_CODE_OAUTH_TOKEN -> restart engine
  crew restart | stop        restart / stop a running engine
  crew token [--rotate]      show (or rotate) the token the Mac app uses
  crew doctor                check claude, tokens, agents, SSH, binding
  crew usage [days]          tokens per agent (default 30 days)
  crew agent new <id> [name] scaffold agents/<id>.md
  crew install-service       write a systemd (Linux) / launchd (Mac) service file
  crew comet connect --env /path/to/CometAI/.env
                             answer as Comet through your CometAI server (status | test | disconnect)
`;

async function main(argv: string[]): Promise<void> {
  const [cmd, ...rest] = argv;
  switch (cmd) {
    case "start":
      (await import("./index")).main();
      return;
    case "login":
      await login();
      break;
    case "restart":
      await restart();
      break;
    case "stop":
      console.log((await stopEngine()) ? "Stopped." : serviceManager() ? `Managed by ${serviceManager()}; stop it there.` : "Not running.");
      break;
    case "token": {
      const cfg = loadConfig();
      if (rest.includes("--rotate") || !cfg.token) {
        const t = newToken();
        writeEnvKeys({ CREW_TOKEN: t });
        console.log(t);
        console.error("Saved. Paste it into Crew > Settings > Server, then run: crew restart");
      } else console.log(cfg.token);
      break;
    }
    case "doctor":
      await doctor();
      break;
    case "usage":
      printUsage(Number(rest[0] ?? 30) || 30);
      break;
    case "agent":
      if (rest[0] === "new" && rest[1]) newAgent(rest[1], rest.slice(2).join(" ") || undefined);
      else console.log("usage: crew agent new <id> [display name]");
      break;
    case "install-service":
      installService();
      break;
    case "comet":
      await comet(rest);
      break;
    case "mock-claude":
      // Demo mode inside the bundled binary: this same file plays a fake `claude`.
      await import("../scripts/mock-claude");
      break;
    case "version":
    case "--version":
      console.log(`crew engine ${VERSION}`);
      break;
    default:
      console.log(HELP);
  }
}

await main(process.argv.slice(2));
if (!["start"].includes(process.argv[2] ?? "")) process.exit(0);

import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { buildArgs, childEnv, parseHelp, parseStreamOutput } from "../src/claude";
import { ENGINE_DIR, isTailscaleIp, parseEnv, resolveBindHost } from "../src/config";
import { nextTier, pickRoute } from "../src/router";
import { extractMentions, guardImpersonation, parseAgentOutput, redactSecrets } from "../src/rules";
import { defaultAgent } from "../src/agents";
import { parseCapture, renderDigest, sessionCommand } from "../src/tools/moth";

const crew = [
  { id: "comet", name: "Comet" },
  { id: "moth", name: "Moth" },
  { id: "gremlin", name: "Gremlin" },
  { id: "nightowl", name: "Night Owl" },
];

describe("rule 3: @mention detection is plain regex", () => {
  test("finds mentions by id or name, case-insensitive, in order, deduped", () => {
    expect(extractMentions("@Moth update? also @gremlin and @MOTH again", crew)).toEqual({ ids: ["moth", "gremlin"], unknown: [], all: false });
    expect(extractMentions("hey @NightOwl", crew).ids).toEqual(["nightowl"]);
  });
  test("ignores emails, code, and punctuation around handles", () => {
    expect(extractMentions("mail me@moth.dev", crew).ids).toEqual([]);
    expect(extractMentions("run `@moth` and ```\n@gremlin\n```", crew).ids).toEqual([]);
    expect(extractMentions("(@comet), @moth's report!", crew).ids).toEqual(["comet", "moth"]);
  });
  test("reports unknown handles", () => {
    expect(extractMentions("@bob @comet", crew)).toEqual({ ids: ["comet"], unknown: ["bob"], all: false });
  });
  test("@all and @everyone mean everyone in the chat, not an unknown handle", () => {
    expect(extractMentions("@all quick check-in", crew)).toEqual({ ids: [], unknown: [], all: true });
    expect(extractMentions("@Everyone and @moth", crew)).toEqual({ ids: ["moth"], unknown: [], all: true });
    expect(extractMentions("@all-hands meeting", crew)).toEqual({ ids: [], unknown: ["all-hands"], all: false });
    expect(extractMentions("mail all@crew.dev, or `@all`", crew).all).toBe(false);
  });
});

describe("agent output protocol", () => {
  test("extracts handoffs, actions and notes; strips the blocks", () => {
    const out = parseAgentOutput(
      'On it\n```crew\n{"type":"handoff","to":"@Moth","task":"status"}\n{"type":"action","action":"moth.kill_session","params":{"session":"x"},"summary":"Kill x"}\n{"type":"note","text":"likes bullets"}\n```',
    );
    expect(out.text).toBe("On it");
    expect(out.handoffs).toEqual([{ to: "moth", task: "status" }]);
    expect(out.actions[0]!.action).toBe("moth.kill_session");
    expect(out.notes).toEqual(["likes bullets"]);
  });
  test("ESCALATE marker", () => {
    expect(parseAgentOutput("  ESCALATE").escalate).toBe(true);
    expect(parseAgentOutput("I won't ESCALATE this").escalate).toBe(false);
  });
  test("malformed blocks are reported, not silently dropped", () => {
    expect(parseAgentOutput("hi\n```crew\n{nope\n```").errors.length).toBe(1);
  });
});

describe("rule 6: agents never pretend to be me", () => {
  test("cuts the reply where it starts speaking as me", () => {
    const g = guardImpersonation("Checking now.\nMe: yes approve it\nok", "Sam");
    expect(g).toEqual({ text: "Checking now.", guarded: true });
    expect(guardImpersonation("**Sam:** do it", "Sam").guarded).toBe(true);
    expect(guardImpersonation("[09:12] Me: hi", "me").guarded).toBe(true);
    expect(guardImpersonation("Memo: fine\nMeanwhile ok", "me").guarded).toBe(false);
  });
});

describe("secrets", () => {
  test("redacts tokens and key=value secrets", () => {
    const r = redactSecrets("token sk-ant-oat01-abcdefghijklmnopqrstuv and GITHUB ghp_abcdefghijklmnopqrstuvwxyz0123456789 password=hunter22");
    expect(r.text).not.toContain("sk-ant-oat01");
    expect(r.text).not.toContain("ghp_");
    expect(r.text).toContain("password=[REDACTED]");
    expect(r.redacted).toBe(3);
  });
});

describe("model routing in code", () => {
  const light = { ...defaultAgent("comet"), model: "haiku" as const, maxModel: "opus" as const, escalation: { upgradeOn: ["work", "image"], honourEscalate: true } };
  const worker = { ...light, model: "sonnet" as const };
  test("haiku by default, sonnet for real work, simple asks drop to haiku", () => {
    expect(pickRoute(light, { text: "hi!", hasImages: false }).tier).toBe("haiku");
    expect(pickRoute(light, { text: "can you refactor this module so the API is cleaner", hasImages: false }).tier).toBe("sonnet");
    expect(pickRoute(light, { text: "what is on this board", hasImages: true }).tier).toBe("sonnet");
    expect(pickRoute(worker, { text: "thanks!", hasImages: false }).tier).toBe("haiku");
  });
  test("opus only for deep", () => {
    expect(pickRoute(light, { text: "go deep on this", hasImages: false })).toMatchObject({ tier: "opus", effort: "high" });
    expect(pickRoute({ ...light, maxModel: "sonnet" }, { text: "deep", hasImages: false }).tier).toBe("sonnet");
    expect(pickRoute(light, { text: "deeply nested", hasImages: false }).tier).toBe("haiku");
  });
  test("ESCALATE goes one tier up, capped", () => {
    expect(nextTier("haiku", "opus")).toBe("sonnet");
    expect(nextTier("sonnet", "opus")).toBe("opus");
    expect(nextTier("sonnet", "sonnet")).toBeNull();
    expect(nextTier("opus", "opus")).toBeNull();
  });
});

describe("claude -p invocation", () => {
  test("loads only the agent's tools, caps turns and budget", () => {
    const args = buildArgs({ agentId: "a", tier: "haiku", effort: "low", systemPrompt: "S", content: [], tools: [], maxTurns: 1 }, { maxBudgetUsd: 0.5 });
    expect(args).toContain("--no-session-persistence");
    expect(args[args.indexOf("--tools") + 1]).toBe("");
    expect(args[args.indexOf("--max-turns") + 1]).toBe("1");
    expect(args[args.indexOf("--model") + 1]).toBe("haiku");
    expect(args[args.indexOf("--effort") + 1]).toBe("low");
    expect(args).not.toContain("--allowedTools");
    const withTools = buildArgs({ agentId: "a", tier: "sonnet", effort: "low", systemPrompt: "S", content: [], tools: ["WebSearch"], maxTurns: 3 }, { maxBudgetUsd: 1 });
    expect(withTools[withTools.indexOf("--allowedTools") + 1]).toBe("WebSearch");
  });
  test("works with older Claude Code versions that lack the newest flags", () => {
    const req = { agentId: "g", tier: "haiku" as const, effort: "low" as const, systemPrompt: "S", content: [], tools: ["Read"], maxTurns: 2 };
    // A recent CLI without --permission-prompts: nobody-answers becomes the dontAsk mode.
    const recent = parseHelp(`Usage: claude [options] [command] [prompt]
Options:
  -p, --print                           Print response and exit
  --output-format <format>              Output format (only works with --print)
  --input-format <format>               Input format (only works with --print)
  --verbose                             Override verbose mode setting from config
  --model <model>                       Model for the current session
  --effort <level>                      Effort level for the current session
  --system-prompt <prompt>              System prompt to use for the session
  --tools <tools...>                    Built-in tools to make available
  --allowedTools, --allowed-tools <tools...>  Comma or space-separated list of tool names to allow
  --strict-mcp-config                   Only use MCP servers from --mcp-config
  --no-session-persistence              Don't save sessions to disk
  --disable-slash-commands              Disable all skills and commands
  --max-budget-usd <amount>             Maximum dollar amount to spend on API calls
  --permission-mode <mode>              Permission mode to use for the session
                                        (choices: "acceptEdits", "bypassPermissions",
                                        "default", "dontAsk", "plan")
  --dangerously-skip-permissions        Bypass all permission checks`);
    const a = buildArgs(req, { maxBudgetUsd: 0.5 }, recent);
    expect(a).not.toContain("--permission-prompts");
    expect(a[a.indexOf("--permission-mode") + 1]).toBe("dontAsk");
    expect(a[a.indexOf("--tools") + 1]).toBe("Read");
    // An old one: no --effort, --tools, budget or slash-command switches, and no dontAsk.
    const old = parseHelp(`Usage: claude [options] [command] [prompt]
Options:
  -d, --debug                     Enable debug mode
  --verbose                       Override verbose mode setting from config
  -p, --print                     Print response and exit (useful for pipes)
  --output-format <format>        Output format (only works with --print)
  --input-format <format>         Input format (only works with --print)
  --mcp-debug                     [DEPRECATED] Enable MCP debug mode
  --allowedTools <tools...>       Comma or space-separated list of tool names to allow
  --disallowedTools <tools...>    Comma or space-separated list of tool names to deny
  --mcp-config <file or string>   Load MCP servers from a JSON file or string
  --strict-mcp-config             Only use MCP servers from --mcp-config
  --permission-mode <mode>        Permission mode to use for the session (choices: "acceptEdits", "bypassPermissions", "default", "plan")
  --model <model>                 Model for the current session
  --system-prompt <prompt>        System prompt to use for the session`);
    const b = buildArgs(req, { maxBudgetUsd: 0.5 }, old);
    for (const f of ["--effort", "--tools", "--max-budget-usd", "--disable-slash-commands", "--no-session-persistence", "--permission-prompts"]) {
      expect(b).not.toContain(f);
    }
    expect(b[b.indexOf("--permission-mode") + 1]).toBe("default");
    expect(b[b.indexOf("--allowedTools") + 1]).toBe("Read");
    expect(b[b.indexOf("--max-turns") + 1]).toBe("2");
    // Not a help page at all: assume a current CLI rather than drop the safety flags.
    expect(buildArgs(req, { maxBudgetUsd: 0.5 }, parseHelp("command not found"))).toContain("--permission-prompts");
  });
  test("uses the subscription token, never an API key", () => {
    process.env.ANTHROPIC_API_KEY = "sk-should-not-leak";
    const env = childEnv({ oauthToken: "sk-ant-oat01-x", allowApiKey: false });
    delete process.env.ANTHROPIC_API_KEY;
    expect(env.ANTHROPIC_API_KEY).toBeUndefined();
    expect(env.CLAUDE_CODE_OAUTH_TOKEN).toBe("sk-ant-oat01-x");
  });
  test("parses the result line, including auth errors", () => {
    const ok = parseStreamOutput(
      '{"type":"system","subtype":"init","model":"claude-haiku-5-5"}\n{"type":"result","subtype":"success","is_error":false,"result":"hi","usage":{"input_tokens":10,"output_tokens":2,"cache_read_input_tokens":5,"cache_creation_input_tokens":1},"total_cost_usd":0.001,"modelUsage":{"claude-haiku-5-5":{}}}',
    );
    expect(ok).toMatchObject({ ok: true, text: "hi", model: "claude-haiku-5-5", usage: { inputTokens: 10, outputTokens: 2, cacheReadTokens: 5, cacheWriteTokens: 1 } });
    const bad = parseStreamOutput('{"type":"result","subtype":"success","is_error":true,"api_error_status":401,"result":"Not logged in · Please run /login"}');
    expect(bad.ok).toBe(false);
    expect(bad.error).toContain("crew login");
  });
});

describe("Moth: errors filtered in code", () => {
  const raw = readFileSync(join(ENGINE_DIR, "scripts", "fixtures", "tmux-capture.txt"), "utf8").replace(/@@NOW(?:-(\d+))?@@/g, (_m, mins) => String(1_800_000_000 - Number(mins ?? 0) * 60));
  const { sessions } = parseCapture(raw, 90);
  const status = Object.fromEntries(sessions.map((s) => [s.name, s.status]));
  test("classifies sessions", () => {
    expect(status).toEqual({ "api-refactor": "broke", "docs-site": "shipped", "invoice-bot": "stalled", "sensor-fw": "running" });
  });
  test("keeps the useful lines only", () => {
    const api = sessions.find((s) => s.name === "api-refactor")!;
    expect(api.errors.some((e) => e.includes("EADDRINUSE"))).toBe(true);
    expect(api.idleMinutes).toBe(95);
    const docs = sessions.find((s) => s.name === "docs-site")!;
    expect(docs.shipped.some((l) => l.includes("[main 4f2a1bc]"))).toBe(true);
    const text = renderDigest("box", sessions);
    expect(text).toContain("4 tmux session(s) on box");
    expect(text).not.toContain("\x1b[");
  });
  test("session commands are shell-quoted", () => {
    expect(sessionCommand("kill", "a'b")).toBe(`tmux kill-session -t '=a'\\''b'`);
  });
});

describe("binding", () => {
  test("only localhost or tailscale", () => {
    expect(resolveBindHost({ hostSpec: "127.0.0.1", allowPublic: false })).toBe("127.0.0.1");
    expect(resolveBindHost({ hostSpec: "100.101.102.103", allowPublic: false })).toBe("100.101.102.103");
    expect(() => resolveBindHost({ hostSpec: "0.0.0.0", allowPublic: false })).toThrow(/Refusing/);
    expect(() => resolveBindHost({ hostSpec: "192.168.1.5", allowPublic: false })).toThrow(/Refusing/);
    expect(isTailscaleIp("100.63.0.1")).toBe(false);
  });
  test(".env parsing", () => {
    expect(parseEnv(`A=1\n# c\nexport B="two words"\nC=x # comment\n`)).toEqual({ A: "1", B: "two words", C: "x" });
  });
});

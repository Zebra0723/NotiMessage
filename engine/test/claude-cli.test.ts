import { describe, expect, test } from "bun:test";
import { chmodSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { makeClaudeRunner } from "../src/claude";
import { loadConfig } from "../src/config";

const RESULT =
  '{"type":"result","subtype":"success","is_error":false,"result":"ok","usage":{"input_tokens":1,"output_tokens":1},"total_cost_usd":0,"modelUsage":{"claude-haiku-5-5":{}}}';

/**
 * A stand-in for an older Claude Code: its --help has no --permission-prompts, and like the real
 * one it refuses the whole call over that one unknown option.
 */
function oldClaude(dir: string): string {
  const path = join(dir, "claude");
  writeFileSync(
    path,
    `#!/bin/bash
if [ "$1" = "--help" ]; then
  cat <<'HELP'
Usage: claude [options] [command] [prompt]
Options:
  -p, --print                     Print response and exit
  --verbose                       Override verbose mode setting from config
  --output-format <format>        Output format (only works with --print)
  --input-format <format>         Input format (only works with --print)
  --allowedTools <tools...>       Tool names to allow
  --strict-mcp-config             Only use MCP servers from --mcp-config
  --permission-mode <mode>        Permission mode (choices: "acceptEdits", "bypassPermissions", "default", "dontAsk", "plan")
  --model <model>                 Model for the current session
  --system-prompt <prompt>        System prompt to use for the session
  --effort <level>                Effort level
  --tools <tools...>              Built-in tools to make available
HELP
  exit 0
fi
for a in "$@"; do
  case "$a" in
    --permission-prompts|--max-budget-usd|--no-session-persistence|--disable-slash-commands)
      echo "error: unknown option '$a'" >&2; exit 1 ;;
  esac
done
echo "$*" > "$(dirname "$0")/args.txt"
cat > /dev/null
echo '${RESULT}'
`,
  );
  chmodSync(path, 0o755);
  return path;
}

describe("claude CLI versions", () => {
  test("an older Claude Code gets only the flags it knows, and still denies unlisted tools", async () => {
    const dir = mkdtempSync(join(tmpdir(), "crew-cli-"));
    try {
      const bin = oldClaude(dir);
      const cfg = loadConfig({ dataDir: join(dir, "data"), claudeBin: [bin], demo: false, oauthToken: "sk-ant-oat01-test" });
      const run = makeClaudeRunner(cfg);
      const res = await run({ agentId: "gremlin", tier: "haiku", effort: "low", systemPrompt: "S", content: [{ type: "text", text: "hi" }], tools: ["Read"], maxTurns: 2 });
      expect(res.error).toBeUndefined();
      expect(res.ok).toBe(true);
      const args = await Bun.file(join(dir, "args.txt")).text();
      expect(args).toContain("--permission-mode dontAsk");
      expect(args).not.toContain("--permission-prompts");
      expect(args).toContain("--allowedTools Read");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

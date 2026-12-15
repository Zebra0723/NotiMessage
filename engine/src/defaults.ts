// The starting crew and memory template, built into the engine so Crew.app works with no repo.
import { existsSync, mkdirSync, readdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import comet from "../../agents/comet.md" with { type: "text" };
import gremlin from "../../agents/gremlin.md" with { type: "text" };
import moth from "../../agents/moth.md" with { type: "text" };
import meTemplate from "../../memory/me.example.md" with { type: "text" };

export const DEFAULT_AGENTS: Record<string, string> = { "comet.md": comet, "moth.md": moth, "gremlin.md": gremlin };

/** First run in a fresh home: write the starting agents and an empty "about me". Never overwrites. */
export function seedHome(agentsDir: string, memoryDir: string): void {
  mkdirSync(join(agentsDir, "avatars"), { recursive: true });
  if (!readdirSync(agentsDir).some((f) => f.endsWith(".md"))) {
    for (const [name, text] of Object.entries(DEFAULT_AGENTS)) writeFileSync(join(agentsDir, name), text);
  }
  const me = join(memoryDir, "me.md");
  if (!existsSync(me)) writeFileSync(me, meTemplate);
}

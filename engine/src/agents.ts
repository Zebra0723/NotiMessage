// Agents = one Markdown file each in /agents (YAML frontmatter + persona body).
// Adding an agent = adding a file. The Mac app edits the same files through the API.
import {
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  renameSync,
  statSync,
  watch,
  writeFileSync,
  appendFileSync,
  type FSWatcher,
} from "node:fs";
import { basename, extname, join } from "node:path";
import { EVERYONE_HANDLES, SAFE_TOOLS, mentionKey } from "./rules";
import { TIERS, type AgentConfig, type AgentDTO, type AgentState, type Effort, type Tier } from "./types";

export const AGENT_ID_RE = /^[a-z][a-z0-9_-]{0,31}$/;

/** @all and @everyone mean everyone in a chat, so no agent can be called that. */
function reserveCheck(name: string): void {
  const key = mentionKey(name);
  if (EVERYONE_HANDLES.has(key)) throw new Error(`"${name}" is taken: @${key} means everyone in the chat`);
}
export const SOUND_PRESETS = [
  "sparkle",
  "lullaby",
  "boing",
  "glass",
  "pluck",
  "bubble",
  "bell",
  "marimba",
  "ping",
  "whistle",
  "droplet",
  "chirp",
] as const;
const EFFORTS: Effort[] = ["low", "medium", "high"];
const IMAGE_EXTS = new Set([".png", ".jpg", ".jpeg", ".heic", ".webp", ".gif"]);
const MAX_NOTES_BYTES = 64 * 1024;

export interface RegistryHooks {
  actionIds: () => Set<string>;
  providerIds: () => Set<string>;
  /** Extra readiness checks per context provider, e.g. tmux needs an SSH host. */
  readiness: (agent: AgentConfig) => string | null;
}

export function defaultAgent(id: string): AgentConfig {
  return {
    id,
    name: id.charAt(0).toUpperCase() + id.slice(1),
    emoji: "🤖",
    color: "#8E8E93",
    sound: "ping",
    avatar: null,
    job: "",
    turf: [],
    role: "agent",
    model: "haiku",
    maxModel: "sonnet",
    effort: "low",
    maxTurns: 1,
    tools: [],
    actions: [],
    context: [],
    vision: false,
    escalation: { upgradeOn: [], honourEscalate: true },
    enabled: true,
    settings: {},
    persona: "",
  };
}

// ---------------- file format ----------------

export function splitFrontmatter(src: string): { front: string; body: string } {
  const m = src.match(/^﻿?---\r?\n([\s\S]*?)\r?\n---\r?\n?([\s\S]*)$/);
  if (!m) throw new Error("missing YAML frontmatter (file must start with ---)");
  return { front: m[1]!, body: m[2]! };
}

function asTier(v: unknown, dflt: Tier): Tier {
  return TIERS.includes(v as Tier) ? (v as Tier) : dflt;
}
function asStrings(v: unknown): string[] {
  if (Array.isArray(v)) return v.map((x) => String(x).trim()).filter(Boolean);
  if (typeof v === "string") return v.split(",").map((x) => x.trim()).filter(Boolean);
  return [];
}

/**
 * Agent files from an earlier version of the starting crew: what they said, and what the current
 * ones say. Only text that still matches the old default exactly is changed, so anything I edited
 * myself stays as it is. Applied on load; the file itself changes the next time the agent is saved.
 */
const UPGRADES: Array<{ from: string; to: string; field: "job" | "persona" }> = [
  {
    field: "job",
    from: "Workbench buddy: checks photos of wiring, breadboards and parts, and keeps my parts-in-transit list.",
    to: "Workbench buddy: checks photos of wiring, breadboards and parts, and keeps a parts log for each of my projects.",
  },
  {
    field: "persona",
    from: `You also keep my parts-in-transit list (shown to you as "Parts in transit"). When I mention ordering, shipping or receiving parts, update it with the parts actions, then confirm in one line.`,
    to: `You also keep my parts, project by project (shown to you as "Projects" and "Parts in transit"):
- When I say something like "for the flex hand log this part <link or name>", log it in that project with gremlin.parts_add and "project". Use the link preview, if there is one, for a short part name, the shop and the price, and keep the link in "url". If you can't tell what the part is, log your best short name and ask me.
- When I mention ordering, shipping or receiving parts, add or update them, with the project if I said which.
- When I tell you about a project (what it is, what it's built around, a decision, a measurement, what's left), remember it with gremlin.project_note, one short fact per note. Use what you know about my projects when I ask about them.
- Confirm in one short line. Never invent prices, part numbers or specs: leave out what you don't know.`,
  },
];

export function upgradeAgent(cfg: AgentConfig): AgentConfig {
  for (const u of UPGRADES) {
    if (u.field === "job" && cfg.job === u.from) cfg.job = u.to;
    if (u.field === "persona" && cfg.persona.includes(u.from)) cfg.persona = cfg.persona.replace(u.from, u.to);
  }
  // Whoever keeps parts can keep project notes too (added with projects).
  if (cfg.actions.includes("gremlin.parts_add") && !cfg.actions.includes("gremlin.project_note")) {
    cfg.actions = [...cfg.actions, "gremlin.project_note"];
    if (!cfg.turf.includes("projects")) cfg.turf = [...cfg.turf, "projects"];
  }
  return cfg;
}

/** Turn whatever is in the file into a well-typed config (lenient; problems become warnings). */
export function normalizeAgent(id: string, raw: Record<string, unknown>, persona: string, warnings: string[]): AgentConfig {
  const d = defaultAgent(id);
  const esc = (raw.escalation ?? {}) as Record<string, unknown>;
  const settingsRaw = (raw.settings ?? {}) as Record<string, unknown>;
  const settings: AgentConfig["settings"] = {};
  for (const [k, v] of Object.entries(settingsRaw)) {
    if (typeof v === "string" || typeof v === "number" || typeof v === "boolean") settings[k] = v;
    else if (v === null || v === undefined) settings[k] = "";
  }
  const color = typeof raw.color === "string" && /^#[0-9a-fA-F]{6}$/.test(raw.color) ? raw.color.toUpperCase() : d.color;
  if (raw.color !== undefined && color !== String(raw.color).toUpperCase()) warnings.push(`color must look like #RRGGBB`);
  const cfg: AgentConfig = {
    id,
    name: typeof raw.name === "string" && raw.name.trim() ? raw.name.trim().slice(0, 40) : d.name,
    emoji: typeof raw.emoji === "string" && raw.emoji.trim() ? raw.emoji.trim() : d.emoji,
    color,
    sound: typeof raw.sound === "string" && raw.sound ? raw.sound : d.sound,
    avatar: typeof raw.avatar === "string" && raw.avatar ? basename(raw.avatar) : null,
    job: typeof raw.job === "string" ? raw.job.trim() : "",
    turf: asStrings(raw.turf).map((t) => t.toLowerCase()),
    role: raw.role === "host" ? "host" : "agent",
    model: asTier(raw.model, d.model),
    maxModel: asTier(raw.maxModel, d.maxModel),
    effort: EFFORTS.includes(raw.effort as Effort) ? (raw.effort as Effort) : d.effort,
    maxTurns: Math.max(1, Math.min(Number(raw.maxTurns) || d.maxTurns, 10)),
    tools: asStrings(raw.tools),
    actions: asStrings(raw.actions),
    context: asStrings(raw.context),
    vision: raw.vision === true,
    escalation: {
      upgradeOn: asStrings(esc.upgradeOn),
      honourEscalate: esc.honourEscalate !== false,
    },
    enabled: raw.enabled !== false,
    settings,
    persona: persona.trim(),
  };
  if (cfg.model === "opus") {
    warnings.push(`model: opus is not allowed as a default (Opus is only used for "deep" or ESCALATE); using sonnet`);
    cfg.model = "sonnet";
  }
  if (TIERS.indexOf(cfg.maxModel) < TIERS.indexOf(cfg.model)) cfg.maxModel = cfg.model;
  if (!(SOUND_PRESETS as readonly string[]).includes(cfg.sound)) warnings.push(`unknown sound "${cfg.sound}"; the app will use "ping"`);
  return cfg;
}

function yamlScalar(v: unknown): string {
  if (typeof v === "boolean" || typeof v === "number") return String(v);
  if (v === null || v === undefined) return "null";
  const s = String(v);
  const plain =
    /^[A-Za-z0-9_./-]+$/.test(s) &&
    !/^(true|false|yes|no|on|off|null|y|n|~)$/i.test(s) &&
    !/^[-+.]?\d/.test(s) &&
    !s.startsWith("-");
  return plain ? s : JSON.stringify(s); // JSON strings are valid YAML double-quoted scalars
}

/** Serialise an agent back to its Markdown file (stable key order). */
export function serializeAgent(a: AgentConfig): string {
  const arr = (xs: string[]) => `[${xs.map(yamlScalar).join(", ")}]`;
  const lines = [
    "---",
    "# Crew agent. Edit here or in the Crew app (Settings > Agents). See README.md#agents for every field.",
    `name: ${yamlScalar(a.name)}`,
    `emoji: ${yamlScalar(a.emoji)}`,
    `color: ${yamlScalar(a.color)}`,
    `sound: ${yamlScalar(a.sound)}`,
    `avatar: ${a.avatar ? yamlScalar(a.avatar) : "null"}`,
    `job: ${yamlScalar(a.job)}`,
    `turf: ${arr(a.turf)}`,
    `role: ${a.role}`,
    `model: ${a.model}`,
    `maxModel: ${a.maxModel}`,
    `effort: ${a.effort}`,
    `maxTurns: ${a.maxTurns}`,
    `tools: ${arr(a.tools)}`,
    `actions: ${arr(a.actions)}`,
    `context: ${arr(a.context)}`,
    `vision: ${a.vision}`,
    `escalation:`,
    `  upgradeOn: ${arr(a.escalation.upgradeOn)}`,
    `  honourEscalate: ${a.escalation.honourEscalate}`,
    `enabled: ${a.enabled}`,
  ];
  const keys = Object.keys(a.settings);
  if (keys.length === 0) lines.push("settings: {}");
  else {
    lines.push("settings:");
    for (const k of keys) lines.push(`  ${/^[A-Za-z_][A-Za-z0-9_]*$/.test(k) ? k : JSON.stringify(k)}: ${yamlScalar(a.settings[k])}`);
  }
  lines.push("---", "", a.persona.trim(), "");
  return lines.join("\n");
}

// ---------------- registry ----------------

export class AgentRegistry {
  private agents = new Map<string, AgentState>();
  private watcher: FSWatcher | null = null;
  private reloadTimer: ReturnType<typeof setTimeout> | null = null;
  readonly avatarsDir: string;
  readonly trashDir: string;

  constructor(
    readonly agentsDir: string,
    readonly memoryDir: string,
    private hooks: RegistryHooks,
    private allowUnsafeTools = false,
  ) {
    this.avatarsDir = join(agentsDir, "avatars");
    this.trashDir = join(agentsDir, ".trash");
    mkdirSync(this.avatarsDir, { recursive: true });
    mkdirSync(join(memoryDir, "notes"), { recursive: true });
  }

  load(): void {
    const files = existsSync(this.agentsDir)
      ? readdirSync(this.agentsDir).filter((f) => f.endsWith(".md") && !f.startsWith(".") && f.toLowerCase() !== "readme.md")
      : [];
    const next = new Map<string, AgentState>();
    for (const f of files.sort()) {
      const id = f.slice(0, -3).toLowerCase();
      const file = join(this.agentsDir, f);
      const warnings: string[] = [];
      if (!AGENT_ID_RE.test(id)) {
        next.set(id, { config: defaultAgent(id), file, warnings, loadError: `file name must be a lowercase id like "moth.md"` });
        continue;
      }
      try {
        const { front, body } = splitFrontmatter(readFileSync(file, "utf8"));
        const raw = (Bun.YAML.parse(front) ?? {}) as Record<string, unknown>;
        if (typeof raw !== "object" || Array.isArray(raw)) throw new Error("frontmatter must be a YAML map");
        const prev = this.agents.get(id);
        next.set(id, { config: upgradeAgent(normalizeAgent(id, raw, body, warnings)), file, warnings, runtimeError: prev?.runtimeError });
      } catch (e) {
        next.set(id, { config: defaultAgent(id), file, warnings, loadError: `can't read ${f}: ${(e as Error).message}` });
      }
    }
    this.enforceCrewRules(next);
    this.agents = next;
  }

  /** Rules 4 & 5 in code: safe tools only, one owner per action/provider/turf keyword, one host. */
  private enforceCrewRules(all: Map<string, AgentState>): void {
    const ordered = [...all.values()].filter((s) => !s.loadError);
    ordered.sort((a, b) => (a.config.role === "host" ? -1 : 0) - (b.config.role === "host" ? -1 : 0) || a.config.id.localeCompare(b.config.id));
    const actionIds = this.hooks.actionIds();
    const providerIds = this.hooks.providerIds();
    const actionOwner = new Map<string, string>();
    const providerOwner = new Map<string, string>();
    const turfOwner = new Map<string, string>();
    const handles = new Map<string, string>();
    let host: string | null = null;
    for (const s of ordered) {
      const c = s.config;
      if (c.role === "host") {
        if (host) {
          s.warnings.push(`only one host allowed (${host} already is); ${c.id} is a normal agent`);
          c.role = "agent";
        } else host = c.id;
      }
      if (!this.allowUnsafeTools) {
        const unsafe = c.tools.filter((t) => !SAFE_TOOLS.has(t.replace(/\(.*$/, "")));
        if (unsafe.length) {
          s.warnings.push(`removed tools with side effects: ${unsafe.join(", ")} (side effects go through approval cards)`);
          c.tools = c.tools.filter((t) => !unsafe.includes(t));
        }
      }
      c.actions = c.actions.filter((a) => {
        if (!actionIds.has(a)) {
          s.warnings.push(`unknown action "${a}" ignored`);
          return false;
        }
        const owner = actionOwner.get(a);
        if (owner) {
          s.warnings.push(`action "${a}" already belongs to ${owner} (one job per agent)`);
          return false;
        }
        actionOwner.set(a, c.id);
        return true;
      });
      c.context = c.context.filter((p) => {
        if (!providerIds.has(p)) {
          s.warnings.push(`unknown context provider "${p}" ignored`);
          return false;
        }
        const owner = providerOwner.get(p);
        if (owner) {
          s.warnings.push(`context "${p}" already belongs to ${owner} (one job per agent)`);
          return false;
        }
        providerOwner.set(p, c.id);
        return true;
      });
      c.turf = c.turf.filter((t) => {
        const owner = turfOwner.get(t);
        if (owner) {
          s.warnings.push(`turf "${t}" overlaps with ${owner} (one job per agent)`);
          return false;
        }
        turfOwner.set(t, c.id);
        return true;
      });
      for (const h of new Set([mentionKey(c.id), mentionKey(c.name)])) {
        const other = handles.get(h);
        if (other && other !== c.id) s.warnings.push(`name clashes with ${other}; mention it as @${c.id}`);
        else handles.set(h, c.id);
      }
    }
  }

  watch(onChange: () => void): void {
    if (this.watcher) return;
    try {
      this.watcher = watch(this.agentsDir, { persistent: false }, () => {
        if (this.reloadTimer) clearTimeout(this.reloadTimer);
        this.reloadTimer = setTimeout(() => {
          this.load();
          onChange();
        }, 250);
      });
    } catch {
      /* watching is best-effort */
    }
  }

  stopWatching(): void {
    this.watcher?.close();
    this.watcher = null;
  }

  list(): AgentState[] {
    return [...this.agents.values()].sort(
      (a, b) => (b.config.role === "host" ? 1 : 0) - (a.config.role === "host" ? 1 : 0) || a.config.name.localeCompare(b.config.name),
    );
  }

  get(id: string): AgentState | undefined {
    return this.agents.get(id);
  }

  /** Set by the engine: the host answers through CometAI when that bridge is connected. */
  brainOf: (c: AgentConfig) => AgentDTO["brain"] = () => "claude";

  host(): AgentState | undefined {
    return [...this.agents.values()].find((s) => s.config.role === "host" && !s.loadError);
  }

  mentionTargets(): { id: string; name: string }[] {
    return [...this.agents.values()].map((s) => ({ id: s.config.id, name: s.config.name }));
  }

  /** Why this agent can't be called at all right now (config problems), or null if callable. */
  hardDownReason(id: string): string | null {
    const s = this.agents.get(id);
    if (!s) return "doesn't exist";
    if (s.loadError) return s.loadError;
    if (!s.config.enabled) return "switched off in its settings";
    return this.hooks.readiness(s.config);
  }

  setRuntimeError(id: string, err: string | undefined): boolean {
    const s = this.agents.get(id);
    if (!s || s.runtimeError === err) return false;
    s.runtimeError = err;
    return true;
  }

  avatarFile(id: string): string | null {
    const s = this.agents.get(id);
    if (!s?.config.avatar) return null;
    const p = join(this.avatarsDir, s.config.avatar);
    return existsSync(p) ? p : null;
  }

  dto(s: AgentState): AgentDTO {
    const c = s.config;
    const avatar = this.avatarFile(c.id);
    const hard = this.hardDownReason(c.id);
    const reason = hard ?? s.runtimeError ?? null;
    return {
      id: c.id,
      name: c.name,
      emoji: c.emoji,
      color: c.color,
      sound: c.sound,
      hasAvatar: !!avatar,
      avatarVersion: avatar ? Math.floor(statSync(avatar).mtimeMs) : 0,
      job: c.job,
      turf: c.turf,
      role: c.role,
      model: c.model,
      maxModel: c.maxModel,
      effort: c.effort,
      maxTurns: c.maxTurns,
      tools: c.tools,
      actions: c.actions,
      context: c.context,
      vision: c.vision,
      escalation: c.escalation,
      enabled: c.enabled,
      settings: c.settings,
      persona: c.persona,
      brain: this.brainOf(c),
      status: reason ? "down" : "up",
      statusReason: reason,
      warnings: s.warnings,
    };
  }

  dtos(): AgentDTO[] {
    return this.list().map((s) => this.dto(s));
  }

  // ---------------- editing (used by the API / app) ----------------

  private write(cfg: AgentConfig): void {
    writeFileSync(join(this.agentsDir, `${cfg.id}.md`), serializeAgent(cfg));
  }

  create(input: Partial<AgentConfig> & { id?: string; name: string }): AgentState {
    const id = (input.id ?? input.name).toLowerCase().replace(/[^a-z0-9_-]+/g, "-").replace(/^[^a-z]+/, "").slice(0, 32);
    if (!AGENT_ID_RE.test(id)) throw new Error(`can't make an agent id from "${input.name}"`);
    reserveCheck(id);
    reserveCheck(input.name);
    if (existsSync(join(this.agentsDir, `${id}.md`))) throw new Error(`an agent called ${id} already exists`);
    const warnings: string[] = [];
    const cfg = normalizeAgent(id, { ...defaultAgent(id), ...input, id } as Record<string, unknown>, input.persona ?? "", warnings);
    this.write(cfg);
    this.load();
    return this.agents.get(id)!;
  }

  update(id: string, patch: Record<string, unknown>): AgentState {
    const s = this.agents.get(id);
    if (!s || s.loadError) throw new Error(s?.loadError ?? `no agent ${id}`);
    const { id: _ignored, avatar: _avatar, ...rest } = patch;
    if (typeof rest.name === "string") reserveCheck(rest.name);
    const merged: Record<string, unknown> = { ...s.config, ...rest };
    if (rest.escalation && typeof rest.escalation === "object") merged.escalation = { ...s.config.escalation, ...(rest.escalation as object) };
    if (rest.settings && typeof rest.settings === "object") merged.settings = { ...s.config.settings, ...(rest.settings as object) };
    const persona = typeof rest.persona === "string" ? rest.persona : s.config.persona;
    const cfg = normalizeAgent(id, merged, persona, []);
    cfg.avatar = s.config.avatar;
    this.write(cfg);
    this.load();
    return this.agents.get(id)!;
  }

  /** Never deletes: moves the file to agents/.trash so it can be restored. */
  remove(id: string): string {
    const s = this.agents.get(id);
    if (!s) throw new Error(`no agent ${id}`);
    if (s.config.role === "host") throw new Error(`${s.config.name} is the host; make another agent the host first`);
    mkdirSync(this.trashDir, { recursive: true });
    const dest = join(this.trashDir, `${id}-${new Date().toISOString().replace(/[:.]/g, "-")}.md`);
    renameSync(s.file, dest);
    this.load();
    return dest;
  }

  setAvatar(id: string, bytes: Uint8Array, mime: string): AgentState {
    const s = this.agents.get(id);
    if (!s || s.loadError) throw new Error(`no agent ${id}`);
    const ext = { "image/png": ".png", "image/jpeg": ".jpg", "image/heic": ".heic", "image/webp": ".webp", "image/gif": ".gif" }[mime];
    if (!ext) throw new Error(`avatar must be PNG, JPEG, HEIC, WebP or GIF (got ${mime})`);
    if (bytes.byteLength > 8 * 1024 * 1024) throw new Error("avatar is larger than 8 MB");
    const name = `${id}${ext}`;
    for (const f of readdirSync(this.avatarsDir)) {
      if (f !== name && f.startsWith(`${id}.`) && IMAGE_EXTS.has(extname(f))) {
        // old avatar of a different format: keep a copy in trash instead of deleting
        mkdirSync(this.trashDir, { recursive: true });
        renameSync(join(this.avatarsDir, f), join(this.trashDir, `avatar-${Date.now()}-${f}`));
      }
    }
    writeFileSync(join(this.avatarsDir, name), bytes);
    const cfg = { ...s.config, avatar: name };
    this.write(cfg);
    this.load();
    return this.agents.get(id)!;
  }

  clearAvatar(id: string): AgentState {
    const s = this.agents.get(id);
    if (!s || s.loadError) throw new Error(`no agent ${id}`);
    const file = this.avatarFile(id);
    if (file) {
      mkdirSync(this.trashDir, { recursive: true });
      renameSync(file, join(this.trashDir, `avatar-${Date.now()}-${basename(file)}`));
    }
    this.write({ ...s.config, avatar: null });
    this.load();
    return this.agents.get(id)!;
  }

  // ---------------- memory ----------------

  notesPath(id: string): string {
    return join(this.memoryDir, "notes", `${id}.md`);
  }

  readNotes(id: string): string {
    const p = this.notesPath(id);
    return existsSync(p) ? readFileSync(p, "utf8") : "";
  }

  writeNotes(id: string, text: string): void {
    writeFileSync(this.notesPath(id), text.slice(-MAX_NOTES_BYTES));
  }

  appendNote(id: string, line: string): void {
    const clean = line.replace(/\s+/g, " ").trim().slice(0, 500);
    if (!clean) return;
    const stamp = new Date().toISOString().slice(0, 10);
    appendFileSync(this.notesPath(id), `- ${stamp}: ${clean}\n`);
    const cur = this.readNotes(id);
    if (cur.length > MAX_NOTES_BYTES) this.writeNotes(id, cur);
  }

  get sharedMemoryPath(): string {
    return join(this.memoryDir, "me.md");
  }

  readSharedMemory(): string {
    return existsSync(this.sharedMemoryPath) ? readFileSync(this.sharedMemoryPath, "utf8") : "";
  }

  writeSharedMemory(text: string): void {
    writeFileSync(this.sharedMemoryPath, text);
  }
}

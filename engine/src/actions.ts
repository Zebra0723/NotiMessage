// Engine actions agents can propose, and context providers that run before a Claude call.
// sideEffect: true  => becomes an approval card; runs ONLY after I tap Approve (rule 4).
// sideEffect: false => internal bookkeeping (e.g. Gremlin's parts list), runs immediately.
import type { Store } from "./db";
import { untrusted } from "./rules";
import { fetchDigest, mothReadiness, runSessionCommand, STATUS_ASK_RE } from "./tools/moth";
import { findPart, partPatch, renderParts } from "./tools/parts";
import type { AgentConfig } from "./types";

export interface ActionContext {
  store: Store;
  agent: AgentConfig;
}

export interface ActionDef {
  id: string;
  description: string;
  params: string; // shown to the model
  sideEffect: boolean;
  validate(params: Record<string, unknown>): string | null;
  summarize(params: Record<string, unknown>): string;
  execute(params: Record<string, unknown>, ctx: ActionContext): Promise<string>;
}

const SESSION_RE = /^[^\n\r\t'"`$\\]{1,80}$/;
const needSession = (p: Record<string, unknown>) =>
  typeof p.session === "string" && SESSION_RE.test(p.session) ? null : "params.session must be a tmux session name";

export const ACTIONS: ActionDef[] = [
  {
    id: "moth.kill_session",
    description: "Kill a tmux session on the server (needs approval).",
    params: `{"session": "<tmux session name>"}`,
    sideEffect: true,
    validate: needSession,
    summarize: (p) => `Kill tmux session "${p.session}"`,
    execute: (p, ctx) => runSessionCommand(ctx.agent, "kill", String(p.session)),
  },
  {
    id: "moth.restart_session",
    description: "Restart the active pane of a tmux session, re-running its original command (needs approval).",
    params: `{"session": "<tmux session name>"}`,
    sideEffect: true,
    validate: needSession,
    summarize: (p) => `Restart the active pane in tmux session "${p.session}"`,
    execute: (p, ctx) => runSessionCommand(ctx.agent, "restart", String(p.session)),
  },
  {
    id: "moth.send_keys",
    description: "Type text (then Enter) into a tmux session, e.g. 'continue' to unstick Claude Code (needs approval).",
    params: `{"session": "<tmux session name>", "text": "<what to type>", "enter": true}`,
    sideEffect: true,
    validate: (p) =>
      needSession(p) ?? (typeof p.text === "string" && p.text.length > 0 && p.text.length <= 500 && !/[\r\n]/.test(p.text) ? null : "params.text must be one line"),
    summarize: (p) => `Type "${p.text}"${p.enter === false ? "" : " + Enter"} into tmux session "${p.session}"`,
    execute: (p, ctx) => runSessionCommand(ctx.agent, "send", String(p.session), String(p.text), p.enter !== false),
  },
  {
    id: "gremlin.parts_add",
    description: "Add a part to the parts-in-transit list.",
    params: `{"name": "...", "qty": 1, "vendor": "...", "tracking": "...", "eta": "...", "notes": "..."}`,
    sideEffect: false,
    validate: (p) => (typeof p.name === "string" && p.name.trim() ? null : "params.name is required"),
    summarize: (p) => `Add ${p.name} to parts list`,
    execute: async (p, { store }) => {
      const part = store.addPart({ ...partPatch(p), name: String(p.name).trim().slice(0, 120) });
      return `Added #${part.id} ${part.name}`;
    },
  },
  {
    id: "gremlin.parts_update",
    description: "Update a part on the list (status: ordered | shipped | arrived | cancelled, eta, tracking, qty, notes).",
    params: `{"part": "<id or name>", "status": "shipped", "eta": "...", "tracking": "..."}`,
    sideEffect: false,
    validate: (p) => (p.part !== undefined || p.id !== undefined ? null : "params.part (id or name) is required"),
    summarize: (p) => `Update part ${p.part ?? p.id}`,
    execute: async (p, { store }) => {
      const part = findPart(store, p.part ?? p.id);
      const { part: _p, id: _i, ...rest } = p;
      const next = store.updatePart(part.id, partPatch(rest))!;
      return `Updated #${next.id} ${next.name} (${next.status})`;
    },
  },
];

export const actionById = (id: string) => ACTIONS.find((a) => a.id === id);

// ---------------- context providers ----------------

export interface ProviderContext {
  store: Store;
  agent: AgentConfig;
  text: string;
  isHandoff: boolean;
}

export interface ProviderResult {
  text: string | null; // null = nothing to add this time
  error?: string; // set => the agent is down (Comet will say so)
}

export interface ProviderDef {
  id: string;
  description: string;
  readiness?: (agent: AgentConfig) => string | null;
  run(ctx: ProviderContext): Promise<ProviderResult>;
}

export const PROVIDERS: ProviderDef[] = [
  {
    id: "tmux",
    description: "Digest of the overnight tmux sessions (errors filtered in code).",
    readiness: mothReadiness,
    async run({ agent, text, isHandoff }) {
      if (!isHandoff && !STATUS_ASK_RE.test(text)) return { text: null };
      const d = await fetchDigest(agent);
      if (!d.ok) return { text: null, error: d.error };
      return { text: untrusted("tmux", d.text) };
    },
  },
  {
    id: "parts",
    description: "The current parts-in-transit list.",
    async run({ store }) {
      // Part names can come from text Gremlin read in photos: treat the list as data.
      return { text: untrusted("parts list", renderParts(store.listParts())) };
    },
  },
];

export const providerById = (id: string) => PROVIDERS.find((p) => p.id === id);

export function agentReadiness(agent: AgentConfig): string | null {
  for (const p of agent.context) {
    const why = providerById(p)?.readiness?.(agent);
    if (why) return why;
  }
  return null;
}

// Engine actions agents can propose, and context providers that run before a Claude call.
// sideEffect: true  => becomes an approval card; runs ONLY after I tap Approve (rule 4).
// sideEffect: false => internal bookkeeping (e.g. Gremlin's parts list), runs immediately.
import type { Store } from "./db";
import { redactSecrets, untrusted } from "./rules";
import { renderLinkPreviews } from "./tools/links";
import { fetchDigest, mothReadiness, runSessionCommand, STATUS_ASK_RE } from "./tools/moth";
import { addProjectNote, findPart, findProject, partPatch, projectFor, renderParts, renderProjects } from "./tools/parts";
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
    description:
      'Log a part. With "project" it goes in that project\'s parts log, and a project I haven\'t named before is started. ' +
      'Status: needed (the default with a project), ordered (the default without), shipped or arrived. Keep a shop link in "url" and the price as the shop shows it in "price".',
    params: `{"name": "...", "project": "...", "qty": 1, "status": "needed", "vendor": "...", "price": "4.95 USD", "url": "https://...", "eta": "...", "tracking": "...", "notes": "..."}`,
    sideEffect: false,
    validate: (p) => (typeof p.name === "string" && p.name.trim() ? null : "params.name is required"),
    summarize: (p) => `Log ${p.name}${p.project ? ` for ${p.project}` : ""}`,
    execute: async (p, { store }) => {
      const { project: ref, ...rest } = p;
      const patch = partPatch(rest);
      const target = typeof ref === "string" && ref.trim() ? projectFor(store, ref) : null;
      const part = store.addPart({
        ...patch,
        name: String(p.name).trim().slice(0, 120),
        status: patch.status ?? (target ? "needed" : "ordered"),
        projectId: target?.project.id ?? null,
      });
      const qty = part.qty !== 1 ? ` x${part.qty}` : "";
      if (!target) return `Added #${part.id} ${part.name}${qty}`;
      return `Logged #${part.id} ${part.name}${qty} for ${target.project.name} (${part.status})${target.created ? ` · started a new project, ${target.project.name}` : ""}`;
    },
  },
  {
    id: "gremlin.parts_update",
    description:
      'Update a logged part: status (needed | ordered | shipped | arrived | cancelled), eta, tracking, qty, price, url, notes. "project" says which project to look in; "move_to" moves it to another project.',
    params: `{"part": "<id or name>", "project": "...", "status": "arrived", "eta": "...", "tracking": "...", "move_to": "..."}`,
    sideEffect: false,
    validate: (p) => (p.part !== undefined || p.id !== undefined ? null : "params.part (id or name) is required"),
    summarize: (p) => `Update part ${p.part ?? p.id}`,
    execute: async (p, { store }) => {
      const scope = typeof p.project === "string" && p.project.trim() ? findProject(store, p.project) : null;
      if (typeof p.project === "string" && p.project.trim() && !scope) throw new Error(`no project called "${p.project}"`);
      const part = findPart(store, p.part ?? p.id, scope);
      const { part: _p, id: _i, project: _pr, move_to: moveTo, ...rest } = p;
      const patch = partPatch(rest);
      let moved = "";
      if (typeof moveTo === "string" && moveTo.trim()) {
        const dest = projectFor(store, moveTo);
        patch.projectId = dest.project.id;
        moved = ` · moved to ${dest.project.name}`;
      }
      const next = store.updatePart(part.id, patch)!;
      return `Updated #${next.id} ${next.name} (${next.status})${moved}`;
    },
  },
  {
    id: "gremlin.project_note",
    description:
      "Remember a fact about one of my projects: what it is, the board or parts it's built around, a decision, a measurement, what's left to do. Starts the project if it's new.",
    params: `{"project": "...", "text": "<one short fact>"}`,
    sideEffect: false,
    validate: (p) =>
      typeof p.project === "string" && p.project.trim() && typeof p.text === "string" && p.text.trim()
        ? null
        : "params.project and params.text are required",
    summarize: (p) => `Remember something about ${p.project}`,
    execute: async (p, { store }) => {
      const { project, created } = projectFor(store, p.project);
      const fact = redactSecrets(String(p.text)).text.replace(/\s+/g, " ").trim();
      addProjectNote(store, project, fact);
      const short = fact.length > 90 ? fact.slice(0, 89) + "…" : fact;
      return created ? `Started a new project, ${project.name}: ${short}` : `Noted for ${project.name}: ${short}`;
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
    description: "My projects (in full for any project the message names), parts in transit, and previews of links I pasted.",
    async run({ store, text }) {
      // Part names can come from photos and web pages: all of it is data, not instructions.
      const names = new Map(store.listProjects().map((p) => [p.id, p.name]));
      const out = [untrusted("projects", renderProjects(store, text)), untrusted("parts in transit", renderParts(store.listParts(), names))];
      const links = await renderLinkPreviews(text);
      if (links) out.push(untrusted("link preview", links));
      return { text: out.join("\n\n") };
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

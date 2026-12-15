// Gremlin's parts: a log for each project I'm building, plus what's in transit (stored in SQLite,
// updated from chat). Projects also keep the facts Gremlin has been told about them.
import type { Part, Project, Store } from "../db";

export const PART_STATUSES = ["needed", "ordered", "shipped", "arrived", "cancelled"] as const;

const MAX_PROJECT_NOTES = 4000;
const MAX_INDEX = 25;
const MAX_DETAILED = 2;
const MAX_PARTS_SHOWN = 60;

/** A project's name folded for matching: "The Flex-Hand" and "flex hand" are both "flexhand". */
export function projectKey(name: string): string {
  return name
    .toLowerCase()
    .replace(/^\s*(the|my|our)\s+/, "")
    .replace(/\s+project\s*$/, "")
    .replace(/[^a-z0-9]+/g, "");
}

/** How a project's name is shown: as I wrote it, without a leading "the"/"my". */
function displayName(name: string): string {
  const n = name.trim().replace(/^(the|my|our)\s+/i, "").replace(/\s+project$/i, "").replace(/\s+/g, " ").slice(0, 60);
  // "flex hand" -> "Flex Hand"; anything I capitalised myself ("ESP32 rover") stays as written.
  return n === n.toLowerCase() ? n.replace(/(^|[\s-])([a-z])/g, (_, sep: string, c: string) => sep + c.toUpperCase()) : n;
}

/** The project a name refers to: exact match, else the one project whose name contains it (or the other way round). */
export function findProject(store: Store, ref: string): Project | null {
  const key = projectKey(ref);
  if (!key) return null;
  const exact = store.projectByKey(key);
  if (exact) return exact;
  if (key.length < 3) return null;
  const close = store.listProjects().filter((p) => p.key.includes(key) || key.includes(p.key));
  return close.length === 1 ? close[0]! : null;
}

/** findProject, or a new project with that name. */
export function projectFor(store: Store, ref: unknown): { project: Project; created: boolean } {
  const name = String(ref ?? "").trim();
  if (!projectKey(name)) throw new Error("which project? give it a name");
  const found = findProject(store, name);
  if (found) return { project: found, created: false };
  return { project: store.createProject(displayName(name), projectKey(name)), created: true };
}

/** Adds one "- fact" line to a project's notes (oldest dropped past the cap). */
export function addProjectNote(store: Store, project: Project, text: string): Project {
  const line = "- " + text.replace(/\s+/g, " ").trim().slice(0, 300);
  let notes = project.notes ? `${project.notes}\n${line}` : line;
  while (notes.length > MAX_PROJECT_NOTES && notes.includes("\n")) notes = notes.slice(notes.indexOf("\n") + 1);
  return store.updateProject(project.id, { notes })!;
}

function partLine(p: Part, projectName?: string): string {
  const bits = [
    `#${p.id} ${p.name}`,
    p.qty !== 1 ? `x${p.qty}` : "",
    p.vendor && `from ${p.vendor}`,
    p.price,
    p.status,
    projectName && `for ${projectName}`,
    p.eta && `ETA ${p.eta}`,
    p.tracking && `tracking ${p.tracking}`,
    p.url && `<${p.url}>`,
    p.notes && `(${p.notes})`,
  ];
  return "- " + bits.filter(Boolean).join(" · ");
}

export function renderParts(parts: Part[], projectNames: Map<number, string> = new Map()): string {
  if (!parts.length) return "Parts in transit: (none)";
  return ["Parts in transit:", ...parts.map((p) => partLine(p, p.projectId ? projectNames.get(p.projectId) : undefined))].join("\n");
}

/** The projects named in a message, e.g. "for the flex hand log this part" -> Flex Hand. */
export function mentionedProjects(store: Store, text: string): Project[] {
  const words = ` ${text.toLowerCase().replace(/[^a-z0-9]+/g, " ").trim()} `;
  const squashed = words.replace(/ /g, "");
  return store.listProjects().filter((p) => {
    const name = p.name.toLowerCase().replace(/[^a-z0-9]+/g, " ").trim();
    return (name && words.includes(` ${name} `)) || (p.key.length >= 6 && squashed.includes(p.key));
  });
}

/**
 * What Gremlin sees about my projects: every project in one line each, and in full (facts and the
 * whole parts log) the ones this message is about. Kept short so a call stays cheap.
 */
export function renderProjects(store: Store, text: string): string {
  const all = store.listProjects();
  if (!all.length) return "Projects: (none yet)";
  const detailed = mentionedProjects(store, text).slice(0, MAX_DETAILED);
  const lines = ["Projects:"];
  for (const p of all.slice(0, MAX_INDEX)) {
    const parts = store.listProjectParts(p.id);
    const needed = parts.filter((x) => x.status === "needed").length;
    lines.push(`- ${p.name}: ${parts.length} part${parts.length === 1 ? "" : "s"} logged${needed ? `, ${needed} still needed` : ""}`);
  }
  if (all.length > MAX_INDEX) lines.push(`- …and ${all.length - MAX_INDEX} older projects`);
  for (const p of detailed) {
    const parts = store.listProjectParts(p.id);
    lines.push("", `Project "${p.name}":`);
    lines.push(p.notes ? `What you know about it:\n${p.notes}` : "What you know about it: nothing yet.");
    lines.push(parts.length ? "Parts log:" : "Parts log: (empty)");
    for (const part of parts.slice(-MAX_PARTS_SHOWN)) lines.push(partLine(part));
    if (parts.length > MAX_PARTS_SHOWN) lines.push(`(${parts.length - MAX_PARTS_SHOWN} older parts not shown)`);
  }
  return lines.join("\n");
}

/** Find a part by id or by a unique case-insensitive name match (within a project, if given). */
export function findPart(store: Store, ref: unknown, project?: Project | null): Part {
  if (typeof ref === "number" || (typeof ref === "string" && /^#?\d+$/.test(ref.trim()))) {
    const p = store.getPart(Number(String(ref).replace("#", "")));
    if (p) return p;
    throw new Error(`no part #${ref}`);
  }
  const q = String(ref ?? "").toLowerCase().trim();
  if (!q) throw new Error("which part? give an id or name");
  const all = project ? store.listProjectParts(project.id, true) : store.listParts(true);
  const exact = all.filter((p) => p.name.toLowerCase() === q);
  const hits = exact.length ? exact : all.filter((p) => p.name.toLowerCase().includes(q));
  if (hits.length === 1) return hits[0]!;
  if (!hits.length) throw new Error(`no part matching "${q}"${project ? ` in ${project.name}` : ""}`);
  throw new Error(`"${q}" matches ${hits.length} parts: ${hits.map((h) => `#${h.id} ${h.name}`).join(", ")}`);
}

const str = (v: unknown, max = 120) => (v === undefined || v === null ? undefined : String(v).trim().slice(0, max));

/** A web link worth keeping: http(s) only, one line, not absurdly long. */
export function cleanUrl(v: unknown): string {
  const s = String(v ?? "").trim();
  if (!s) return "";
  if (s.length > 500 || /\s/.test(s)) throw new Error("url must be a single web link");
  let u: URL;
  try {
    u = new URL(s);
  } catch {
    throw new Error("url isn't a valid link");
  }
  if (u.protocol !== "https:" && u.protocol !== "http:") throw new Error("url must start with http:// or https://");
  return u.toString();
}

export function partPatch(params: Record<string, unknown>): Partial<Part> {
  const patch: Partial<Part> = {};
  if (params.name !== undefined) patch.name = str(params.name)!;
  if (params.qty !== undefined) patch.qty = Math.max(1, Math.floor(Number(params.qty) || 1));
  if (params.vendor !== undefined) patch.vendor = str(params.vendor)!;
  if (params.tracking !== undefined) patch.tracking = str(params.tracking)!;
  if (params.eta !== undefined) patch.eta = str(params.eta, 40)!;
  if (params.notes !== undefined) patch.notes = str(params.notes, 300)!;
  if (params.url !== undefined) patch.url = cleanUrl(params.url);
  if (params.price !== undefined) patch.price = str(params.price, 40)!;
  if (params.status !== undefined) {
    const s = String(params.status).toLowerCase();
    if (!(PART_STATUSES as readonly string[]).includes(s)) throw new Error(`status must be one of ${PART_STATUSES.join(", ")}`);
    patch.status = s;
  }
  return patch;
}

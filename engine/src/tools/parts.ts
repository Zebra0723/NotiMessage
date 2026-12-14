// Gremlin's parts-in-transit list (stored in SQLite; updated from chat).
import type { Part, Store } from "../db";

export const PART_STATUSES = ["ordered", "shipped", "arrived", "cancelled"] as const;

export function renderParts(parts: Part[]): string {
  if (!parts.length) return "Parts in transit: (none)";
  const rows = parts.map((p) => {
    const bits = [`#${p.id} ${p.name}`, p.qty !== 1 ? `x${p.qty}` : "", p.vendor && `from ${p.vendor}`, p.status, p.eta && `ETA ${p.eta}`, p.tracking && `tracking ${p.tracking}`, p.notes && `(${p.notes})`];
    return "- " + bits.filter(Boolean).join(" · ");
  });
  return ["Parts in transit:", ...rows].join("\n");
}

/** Find a part by id or by a unique case-insensitive name match. */
export function findPart(store: Store, ref: unknown): Part {
  if (typeof ref === "number" || (typeof ref === "string" && /^#?\d+$/.test(ref.trim()))) {
    const p = store.getPart(Number(String(ref).replace("#", "")));
    if (p) return p;
    throw new Error(`no part #${ref}`);
  }
  const q = String(ref ?? "").toLowerCase().trim();
  if (!q) throw new Error("which part? give an id or name");
  const all = store.listParts(true);
  const exact = all.filter((p) => p.name.toLowerCase() === q);
  const hits = exact.length ? exact : all.filter((p) => p.name.toLowerCase().includes(q));
  if (hits.length === 1) return hits[0]!;
  if (!hits.length) throw new Error(`no part matching "${q}"`);
  throw new Error(`"${q}" matches ${hits.length} parts: ${hits.map((h) => `#${h.id} ${h.name}`).join(", ")}`);
}

const str = (v: unknown, max = 120) => (v === undefined || v === null ? undefined : String(v).trim().slice(0, max));

export function partPatch(params: Record<string, unknown>): Partial<Part> {
  const patch: Partial<Part> = {};
  if (params.name !== undefined) patch.name = str(params.name)!;
  if (params.qty !== undefined) patch.qty = Math.max(1, Math.floor(Number(params.qty) || 1));
  if (params.vendor !== undefined) patch.vendor = str(params.vendor)!;
  if (params.tracking !== undefined) patch.tracking = str(params.tracking)!;
  if (params.eta !== undefined) patch.eta = str(params.eta, 40)!;
  if (params.notes !== undefined) patch.notes = str(params.notes, 300)!;
  if (params.status !== undefined) {
    const s = String(params.status).toLowerCase();
    if (!(PART_STATUSES as readonly string[]).includes(s)) throw new Error(`status must be one of ${PART_STATUSES.join(", ")}`);
    patch.status = s;
  }
  return patch;
}

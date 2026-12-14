#!/usr/bin/env bun
// End-to-end demo: boots a throwaway engine in DEMO mode (fake Claude, fake tmux), connects a
// WebSocket like the Mac app does, runs a short conversation and prints the transcript.
//   bun run scripts/e2e.ts
import { testEngine } from "../test/helpers";
import type { ChatDTO, MessageDTO, ServerEvent } from "../src/types";

const e = testEngine();
const H = { Authorization: `Bearer ${e.token}`, "Content-Type": "application/json" };
const api = async <T>(method: string, path: string, body?: unknown): Promise<T> =>
  (await (await fetch(e.base + path, { method, headers: H, body: body ? JSON.stringify(body) : undefined })).json()) as T;

const events: ServerEvent[] = [];
const ws = new WebSocket(e.base.replace("http", "ws") + "/ws", { headers: { Authorization: `Bearer ${e.token}` } } as unknown as string[]);
await new Promise<void>((res, rej) => {
  ws.onopen = () => res();
  ws.onerror = () => rej(new Error("websocket failed"));
});
ws.onmessage = (m) => events.push(JSON.parse(String(m.data)));

await api("PATCH", "/agents/moth", { settings: { sshHost: "demo" } });
const chat = await api<ChatDTO>("POST", "/chats", { kind: "group", title: "The Crew", members: ["comet", "moth", "gremlin"] });

const names: Record<string, string> = { me: "Me", system: "·" };
for (const a of await api<Array<{ id: string; name: string; emoji: string }>>("GET", "/agents")) names[a.id] = `${a.emoji} ${a.name}`;

const script = [
  "morning! anyone up?", // no mention: nobody answers (rule 1)
  "@comet morning! what happened overnight on the server?", // Comet hands off to Moth
  "@moth kill the broken one", // approval card
  "@gremlin I ordered an esp32-s3 devkit from aliexpress", // parts list
  "@bob you there?", // unknown -> Comet answers
];
for (const text of script) {
  await api("POST", `/chats/${chat.id}/messages`, { text });
  await e.crew.idle();
}
const card = (await api<MessageDTO[]>("GET", `/chats/${chat.id}/messages?limit=100`)).find((m) => m.kind === "approval");
if (card?.approval) await api("POST", `/approvals/${card.approval.id}/approve`);
await Bun.sleep(100);

const msgs = await api<MessageDTO[]>("GET", `/chats/${chat.id}/messages?limit=100`);
console.log(`\n=== #${chat.title} ===\n`);
for (const m of msgs) {
  const who = names[m.sender] ?? m.sender;
  const extra = m.approval ? `  [APPROVAL CARD: ${m.approval.status}${m.approval.result ? ` → ${m.approval.result}` : ""}]` : "";
  const tier = m.meta.tier ? `  (${m.meta.tier}${m.meta.escalatedFrom ? ` ↑ from ${m.meta.escalatedFrom}` : ""}${m.meta.handoffFrom ? `, handoff from ${m.meta.handoffFrom}` : ""})` : "";
  const read = m.sender === "me" && m.readBy.length ? `  ✓ read by ${m.readBy.join(", ")}` : "";
  console.log(`${who.padEnd(11)} ${m.text.replace(/\n/g, "\n            ")}${extra}${tier}${read}`);
}
const usage = await api<{ agents: Array<{ agentId: string; requests: number; inputTokens: number; outputTokens: number; byTier: Record<string, number> }> }>("GET", "/usage");
console.log("\n=== usage (logged per agent in SQLite) ===");
for (const u of usage.agents) console.log(`${u.agentId.padEnd(8)} ${u.requests} call(s), ${u.inputTokens} in / ${u.outputTokens} out, tiers ${JSON.stringify(u.byTier)}`);
const kinds = events.reduce<Record<string, number>>((a, ev) => ((a[ev.type] = (a[ev.type] ?? 0) + 1), a), {});
console.log(`\n=== websocket events the app received ===\n${JSON.stringify(kinds)}`);
ws.close();
e.cleanup();
process.exit(0);

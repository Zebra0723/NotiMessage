import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import type { Server } from "bun";
import { extractHandoffLines, normalizeCometUrl, settingsFromCometEnv } from "../src/cometai";
import type { ChatDTO, MessageDTO } from "../src/types";
import { testEngine, type TestEngine } from "./helpers";

const SECRET = "s".repeat(64);
const HANDLE = "+15551234567";

/** Behaves like CometAI's server/src/wsserver.ts: /health, and /ask checking the secret before the body. */
let reply: (text: string) => string = (t) => `comet heard: ${t}`;
const asked: string[] = [];
let fake: Server<undefined>;

function startFake(): Server<undefined> {
  return Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(req) {
      const url = new URL(req.url);
      if (url.pathname === "/health") return Response.json({ ok: true, relays: 1 });
      if (url.pathname !== "/ask") return new Response("not found", { status: 404 });
      if ((req.headers.get("authorization") ?? "") !== `Bearer ${SECRET}`) return new Response("unauthorized", { status: 401 });
      const b = (await req.json().catch(() => ({}))) as { text?: string; handle?: string };
      if (!b.text) return new Response("text is required", { status: 400 });
      if (b.handle !== HANDLE) return Response.json({ ok: true, accepted: false, reason: "not allowlisted" });
      asked.push(b.text);
      return Response.json({ ok: true, accepted: true, reply: reply(b.text) });
    },
  });
}

let e: TestEngine;
let group: ChatDTO;
let dm: ChatDTO;

async function api<T = unknown>(method: string, path: string, body?: unknown): Promise<{ status: number; data: T }> {
  const res = await fetch(e.base + path, {
    method,
    headers: { Authorization: `Bearer ${e.token}`, "Content-Type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  return { status: res.status, data: (await res.json()) as T };
}

async function say(chat: ChatDTO, text: string): Promise<MessageDTO[]> {
  const { data } = await api<MessageDTO>("POST", `/chats/${chat.id}/messages`, { text });
  await e.crew.idle();
  const all = (await api<MessageDTO[]>("GET", `/chats/${chat.id}/messages?limit=200`)).data;
  return all.filter((m) => m.seq > data.seq);
}

beforeAll(async () => {
  fake = startFake();
  e = testEngine({ cometai: { url: `http://127.0.0.1:${fake.port}`, secret: SECRET, handle: HANDLE, timeoutMs: 5_000 } });
  group = (await api<ChatDTO>("POST", "/chats", { kind: "group", title: "Crew", members: ["comet", "moth", "gremlin"] })).data;
  dm = (await api<ChatDTO>("POST", "/chats", { kind: "dm", members: ["comet"] })).data;
});
afterAll(() => {
  e.cleanup();
  fake.stop(true);
});

describe("addresses and env import", () => {
  test("accepts the relay's SERVER_URL, host:port and http URLs", () => {
    expect(normalizeCometUrl("ws://box.tail1234.ts.net:8787/relay")).toBe("http://box.tail1234.ts.net:8787");
    expect(normalizeCometUrl("wss://box.example:443/relay")).toBe("https://box.example");
    expect(normalizeCometUrl("100.101.102.103")).toBe("http://100.101.102.103:8787");
    expect(normalizeCometUrl("")).toBe("");
    expect(() => normalizeCometUrl("ftp://x")).toThrow();
    expect(() => normalizeCometUrl("http://u:p@x")).toThrow();
  });
  test("reads SERVER_URL, RELAY_SHARED_SECRET and the first ALLOWLIST entry", () => {
    expect(settingsFromCometEnv({ SERVER_URL: "ws://box:8787/relay", RELAY_SHARED_SECRET: SECRET, ALLOWLIST: " +1555, me@x.com" })).toEqual({
      url: "http://box:8787",
      secret: SECRET,
      handle: "+1555",
    });
    expect(settingsFromCometEnv({ BIND_HOST: "100.64.0.9", PORT: "9000" }).url).toBe("http://100.64.0.9:9000");
    expect(settingsFromCometEnv({ BIND_HOST: "0.0.0.0" }).url).toBeUndefined();
  });
  test("HANDOFF lines are pulled out of the reply", () => {
    const r = extractHandoffLines("That's Moth's.\nHANDOFF @moth: check the overnight jobs\nbye");
    expect(r.handoffs).toEqual([{ to: "moth", task: "check the overnight jobs" }]);
    expect(r.text).toBe("That's Moth's.\nbye");
    expect(extractHandoffLines("talk to @moth about it").handoffs).toEqual([]);
  });
});

describe("the real Comet", () => {
  test("bootstrap says Comet answers through CometAI, and never returns the secret", async () => {
    const { data } = await api<{ agents: Array<{ id: string; brain: string }>; cometai: Record<string, unknown> }>("GET", "/bootstrap");
    expect(data.agents.find((a) => a.id === "comet")!.brain).toBe("cometai");
    expect(data.agents.find((a) => a.id === "gremlin")!.brain).toBe("claude");
    expect(data.cometai).toEqual({ connected: true, url: `http://127.0.0.1:${fake.port}`, handle: HANDLE, secretSet: true });
    expect(JSON.stringify(data)).not.toContain(SECRET);
  });

  test("a DM goes to CometAI as plain text; no Claude call", async () => {
    const before = e.crew.store.usageSummary(0).find((u) => u.agentId === "comet");
    const after = await say(dm, "what's on today?");
    expect(asked.at(-1)).toBe("what's on today?");
    expect(after.map((m) => [m.sender, m.text])).toEqual([["comet", "comet heard: what's on today?"]]);
    const u = e.crew.store.usageSummary(0).find((x) => x.agentId === "comet")!;
    expect(u.requests - (before?.requests ?? 0)).toBe(1);
    expect(u.byTier).toHaveProperty("cometai");
  });

  test("@comet /status reaches CometAI as its own command", async () => {
    await say(group, "@comet /status");
    expect(asked.at(-1)!.startsWith("/status")).toBe(true);
  });

  test("in a group, CometAI is told who else is here and how to hand off", async () => {
    await say(group, "@comet hi");
    expect(asked.at(-1)).toContain("@gremlin");
    expect(asked.at(-1)).toContain("HANDOFF @name");
  });

  test("a HANDOFF line wakes that agent (Claude) and is not shown", async () => {
    reply = () => "Gremlin's thing.\nHANDOFF @gremlin: list the parts";
    const after = await say(group, "@comet where are my parts?");
    expect(after.map((m) => m.sender)).toEqual(["comet", "gremlin"]);
    expect(after[0]!.text).toBe("Gremlin's thing.");
  });

  test("a plain @mention in Comet's reply wakes nobody", async () => {
    reply = () => "ask @gremlin about that";
    const after = await say(group, "@comet parts?");
    expect(after.map((m) => m.sender)).toEqual(["comet"]);
  });

  test("replies written as me are cut, secrets redacted", async () => {
    reply = () => "sure\nMe: yes do it\nsk-ant-oat01-abcdefghijklmnopqrstuvwxyz";
    const after = await say(dm, "ok");
    expect(after[0]!.text).toBe("sure");
  });

  test("an empty reply (folded into a running turn) is explained", async () => {
    reply = () => "";
    const after = await say(dm, "and another thing");
    expect(after.map((m) => m.kind)).toEqual(["system"]);
    expect(after[0]!.text).toContain("Messages");
    reply = (t) => `comet heard: ${t}`;
  });

  test("test endpoint checks the secret without running a turn", async () => {
    const n = asked.length;
    const ok = (await api<{ ok: boolean; authOk: boolean; relays: number }>("POST", "/cometai/test", {})).data;
    expect(ok).toMatchObject({ ok: true, authOk: true, relays: 1 });
    const bad = (await api<{ ok: boolean; error: string }>("POST", "/cometai/test", { secret: "x".repeat(40) })).data;
    expect(bad.ok).toBe(false);
    expect(bad.error).toContain("secret");
    expect(asked.length).toBe(n);
  });

  test("saving validates; a wrong handle reports Comet down via system", async () => {
    expect((await api("PUT", "/cometai", { handle: "a b" })).status).toBe(400);
    expect((await api("PUT", "/cometai", { secret: "short" })).status).toBe(400);
    expect((await api("PUT", "/cometai", { handle: "+19999999999" })).status).toBe(200);
    const after = await say(dm, "hello?");
    expect(after.map((m) => [m.sender, m.kind])).toEqual([["system", "error"]]);
    expect(after[0]!.text).toContain("ALLOWLIST");
    await api("PUT", "/cometai", { handle: HANDLE });
  });

  test("an unreachable server is reported, not swallowed", async () => {
    await api("PUT", "/cometai", { url: "http://127.0.0.1:9" });
    const after = await say(dm, "you there?");
    expect(after[0]!.text).toContain("can't reach CometAI");
    await api("PUT", "/cometai", { url: `http://127.0.0.1:${fake.port}` });
  });

  test("disconnecting puts Comet back on Claude", async () => {
    const st = (await api<{ connected: boolean }>("DELETE", "/cometai")).data;
    expect(st.connected).toBe(false);
    const n = asked.length;
    const after = await say(dm, "back to normal?");
    expect(after.map((m) => m.sender)).toEqual(["comet"]);
    expect(asked.length).toBe(n);
  });
});

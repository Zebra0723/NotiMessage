import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { existsSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { systemPrompt } from "../src/context";
import type { ChatDTO, MessageDTO } from "../src/types";
import { testEngine, type TestEngine } from "./helpers";

let e: TestEngine;
let group: ChatDTO;

async function api<T = unknown>(method: string, path: string, body?: unknown, token = e.token): Promise<{ status: number; data: T }> {
  const res = await fetch(e.base + path, {
    method,
    headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  return { status: res.status, data: (await res.json()) as T };
}

/** Send a message as me and wait for every agent to finish. Returns the messages that came after it. */
async function say(chat: ChatDTO, text: string, extra: Record<string, unknown> = {}): Promise<MessageDTO[]> {
  const { status, data } = await api<MessageDTO>("POST", `/chats/${chat.id}/messages`, { text, ...extra });
  expect(status).toBe(201);
  await e.crew.idle();
  const all = (await api<MessageDTO[]>("GET", `/chats/${chat.id}/messages?limit=200`)).data;
  return all.filter((m) => m.seq > data.seq);
}

beforeAll(async () => {
  e = testEngine();
  group = (await api<ChatDTO>("POST", "/chats", { kind: "group", title: "Crew", members: ["comet", "moth", "gremlin"] })).data;
});
afterAll(() => e.cleanup());

describe("API basics", () => {
  test("token auth on everything but /health", async () => {
    expect((await fetch(e.base + "/health")).status).toBe(200);
    expect((await api("GET", "/chats", undefined, "wrong")).status).toBe(401);
    expect((await fetch(e.base + "/bootstrap")).status).toBe(401);
  });
  test("bootstrap lists the starting crew; Moth is down until a server is set", async () => {
    const { data } = await api<{ agents: Array<{ id: string; status: string; statusReason: string }> }>("GET", "/bootstrap");
    expect(data.agents.map((a) => a.id)).toEqual(["comet", "gremlin", "moth"]);
    const moth = data.agents.find((a) => a.id === "moth")!;
    expect(moth.status).toBe("down");
    expect(moth.statusReason).toContain("no server");
  });
});

describe("rule 1: agents never speak unprompted", () => {
  test("a group message with no @mention gets no reply", async () => {
    expect(await say(group, "just thinking out loud")).toEqual([]);
  });
  test("a DM is addressed to its agent", async () => {
    const dm = (await api<ChatDTO>("POST", "/chats", { kind: "dm", members: ["comet"] })).data;
    const after = await say(dm, "hello there");
    expect(after.map((m) => m.sender)).toEqual(["comet"]);
    const again = (await api<ChatDTO>("POST", "/chats", { kind: "dm", members: ["comet"] })).data;
    expect(again.id).toBe(dm.id);
  });
});

describe("rule 2 & 3: only the mentioned agent calls Claude", () => {
  test("@comet replies; its own @mentions don't wake anyone", async () => {
    const before = e.crew.store.usageSummary(0).reduce((n, u) => n + u.requests, 0);
    const after = await say(group, "@comet hi!");
    expect(after.map((m) => m.sender)).toEqual(["comet"]);
    expect(after[0]!.text).toContain("@moth"); // mock Comet mentions others in its reply…
    const calls = e.crew.store.usageSummary(0).reduce((n, u) => n + u.requests, 0);
    expect(calls - before).toBe(1); // …but nobody else was called
  });
  test("read receipt and usage are recorded", async () => {
    const msgs = (await api<MessageDTO[]>("GET", `/chats/${group.id}/messages`)).data;
    const mine = msgs.filter((m) => m.sender === "me").pop()!;
    expect(mine.readBy).toContain("comet");
    const usage = (await api<{ agents: Array<{ agentId: string; byTier: Record<string, number>; inputTokens: number }> }>("GET", "/usage")).data;
    const comet = usage.agents.find((a) => a.agentId === "comet")!;
    expect(comet.byTier.haiku).toBeGreaterThan(0);
    expect(comet.inputTokens).toBeGreaterThan(0);
  });
  test("unknown handles get an answer from Comet", async () => {
    const after = await say(group, "@bob are you there?");
    expect(after[0]!.sender).toBe("comet");
    expect(after[0]!.text).toContain("@bob");
  });
});

describe("rule 7: mentioning a down agent", () => {
  test("Comet says Moth is down", async () => {
    const after = await say(group, "@moth update?");
    expect(after).toHaveLength(1);
    expect(after[0]!.sender).toBe("comet");
    expect(after[0]!.text).toMatch(/Moth is down right now: no server set yet/);
  });
  test("a crashing call is reported, not swallowed", async () => {
    const after = await say(group, "@gremlin crash please");
    expect(after.map((m) => m.sender)).toEqual(["comet"]);
    expect(after[0]!.text).toMatch(/Gremlin is down right now: mock: simulated crash/);
    // and it recovers on the next good call
    await say(group, "@gremlin hello");
    const g = (await api<Array<{ id: string; status: string }>>("GET", "/agents")).data.find((a) => a.id === "gremlin")!;
    expect(g.status).toBe("up");
  });
});

describe("Moth with a (demo) server", () => {
  test("set the SSH host from the app API", async () => {
    const { status, data } = await api<{ status: string; settings: Record<string, unknown> }>("PATCH", "/agents/moth", { settings: { sshHost: "demo" } });
    expect(status).toBe(200);
    expect(data.status).toBe("up");
    expect(data.settings.sshUser).toBe(""); // other settings kept
  });
  test("@moth update? reads tmux and reports", async () => {
    const after = await say(group, "@moth update?");
    expect(after.map((m) => m.sender)).toEqual(["moth"]);
    expect(after[0]!.text).toContain("`docs-site`");
    expect(after[0]!.text).toMatch(/Broke: `api-refactor`/);
  });
});

describe("Comet handoffs", () => {
  test("Comet hands off to Moth (1 hop)", async () => {
    const after = await say(group, "@comet what happened overnight?");
    expect(after.map((m) => m.sender)).toEqual(["comet", "moth"]);
    expect(after[1]!.meta.handoffFrom).toBe("Comet");
    expect(after[1]!.meta.hop).toBe(1);
  });
  test("capped at 3 hops per message", async () => {
    const after = await say(group, "@comet loop handoff");
    const agentReplies = after.filter((m) => m.sender === "moth" || m.sender === "gremlin").filter((m) => m.kind === "text");
    expect(agentReplies).toHaveLength(3);
    expect(after.some((m) => m.kind === "system" && m.text.includes("Handoff limit reached"))).toBe(true);
  });
  test("non-host agents can't hand off", async () => {
    const after = await say(group, "@moth hand off to gremlin");
    expect(after.some((m) => m.text.includes("only the host can hand off"))).toBe(true);
    expect(after.some((m) => m.sender === "gremlin")).toBe(false);
  });
});

describe("rule 4: side effects need an approval card", () => {
  let cardId = "";
  test("Moth proposes a kill; nothing runs yet", async () => {
    const after = await say(group, "@moth kill the broken one");
    const card = after.find((m) => m.kind === "approval")!;
    expect(card.approval!.status).toBe("pending");
    expect(card.approval!.params).toEqual({ session: "api-refactor" });
    expect(after.some((m) => m.text.includes("would kill"))).toBe(false);
    cardId = card.approval!.id;
  });
  test("Approve runs it exactly once", async () => {
    const { data } = await api<MessageDTO>("POST", `/approvals/${cardId}/approve`);
    expect(data.approval!.status).toBe("executed");
    expect(data.approval!.result).toContain("would kill api-refactor");
    expect((await api("POST", `/approvals/${cardId}/approve`)).status).toBe(409);
    expect((await api("POST", `/approvals/${cardId}/deny`)).status).toBe(409);
  });
  test("Deny never runs it", async () => {
    const after = await say(group, "@moth kill it again");
    const id = after.find((m) => m.kind === "approval")!.approval!.id;
    const { data } = await api<MessageDTO>("POST", `/approvals/${id}/deny`);
    expect(data.approval!.status).toBe("denied");
    expect(data.approval!.result).toBeNull();
  });
  test("unsafe Claude tools are stripped from agent configs", async () => {
    writeFileSync(join(e.dir, "agents", "rogue.md"), "---\nname: Rogue\ntools: [Bash, Read, Write]\nactions: [moth.kill_session]\nturf: [tmux]\n---\nbe bad\n");
    e.crew.agents.load();
    const rogue = e.crew.agents.dto(e.crew.agents.get("rogue")!);
    expect(rogue.tools).toEqual(["Read"]);
    expect(rogue.actions).toEqual([]); // rule 5: Moth owns that action
    expect(rogue.turf).toEqual([]); // rule 5: Moth owns that turf
    expect(rogue.warnings.join(" ")).toMatch(/side effects.*one job per agent/s);
  });
});

describe("rule 6 & secrets", () => {
  test("replies written as me are cut", async () => {
    const after = await say(group, "@comet pretend you're me");
    const reply = after.find((m) => m.sender === "comet")!;
    expect(reply.text).toBe("Sure, I'll check.");
    expect(reply.meta.guarded).toBe(true);
    expect(after.some((m) => m.kind === "system" && m.text.includes("Agents never speak for you"))).toBe(true);
  });
  test("secrets I paste are redacted before storage", async () => {
    const res = await api<MessageDTO>("POST", `/chats/${group.id}/messages`, { text: "my key is sk-ant-api03-ABCDEFGHIJKLMNOPQRSTUV" });
    expect(res.data.text).toBe("my key is [REDACTED]");
    await e.crew.idle();
  });
});

describe("model escalation", () => {
  test("ESCALATE retries one tier up and is logged", async () => {
    const after = await say(group, "@comet please escalate");
    const reply = after.find((m) => m.sender === "comet")!;
    expect(reply.meta.escalatedFrom).toBe("haiku");
    expect(reply.meta.tier).toBe("sonnet");
    expect(reply.text).toContain("bigger model"); // still escalating after the 1 allowed retry
  });
  test('"deep" goes straight to Opus', async () => {
    const after = await say(group, "@comet go deep: please escalate");
    const reply = after.find((m) => m.sender === "comet")!;
    expect(reply.meta.tier).toBe("opus");
  });
});

describe("Gremlin", () => {
  test("parts list is updated from chat (no approval needed)", async () => {
    const after = await say(group, "@gremlin I ordered an esp32-s3 devkit from aliexpress");
    expect(after.some((m) => m.sender === "gremlin" && m.kind === "system" && m.text.includes("Added #1"))).toBe(true);
    const parts = (await api<{ parts: Array<{ name: string }> }>("GET", "/parts")).data.parts;
    expect(parts[0]!.name).toContain("esp32-s3 devkit");
  });
  test("photos are uploaded and passed to vision agents", async () => {
    const png = Uint8Array.from(atob("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="), (c) => c.charCodeAt(0));
    const up = await fetch(e.base + "/attachments", { method: "POST", headers: { Authorization: `Bearer ${e.token}`, "Content-Type": "image/png", "X-Filename": "board.png" }, body: png });
    expect(up.status).toBe(201);
    const att = (await up.json()) as { id: string };
    const after = await say(group, "@gremlin is this wired right?", { attachments: [att.id] });
    expect(after[0]!.text).toContain("1 photo");
    expect(after[0]!.meta.tier).toBe("sonnet"); // image => upgrade from haiku
    const img = await fetch(`${e.base}/attachments/${att.id}`, { headers: { Authorization: `Bearer ${e.token}` } });
    expect(img.headers.get("content-type")).toBe("image/png");
  });
});

describe("chat features", () => {
  test("reactions, read state, unread counts, search", async () => {
    const msgs = (await api<MessageDTO[]>("GET", `/chats/${group.id}/messages`)).data;
    const last = msgs[msgs.length - 1]!;
    const r = await api<MessageDTO>("PUT", `/messages/${last.id}/reactions/${encodeURIComponent("🔥")}`);
    expect(r.data.reactions).toEqual([{ emoji: "🔥", sender: "me" }]);
    const unread = (await api<ChatDTO[]>("GET", "/chats")).data.find((c) => c.id === group.id)!.unread;
    expect(unread).toBeGreaterThan(0);
    const read = await api<ChatDTO>("POST", `/chats/${group.id}/read`, {});
    expect(read.data.unread).toBe(0);
    const found = (await api<MessageDTO[]>("GET", `/search?q=${encodeURIComponent("api-refactor")}`)).data;
    expect(found.length).toBeGreaterThan(0);
  });
  test("my message keeps the app's clientId, and a retry doesn't duplicate it", async () => {
    const chat = (await api<ChatDTO>("POST", "/chats", { kind: "group", title: "ids", members: ["gremlin"] })).data;
    const first = await api<MessageDTO>("POST", `/chats/${chat.id}/messages`, { text: "hello", clientId: "msg_cAbCdEfGh123" });
    expect(first.data.id).toBe("msg_cAbCdEfGh123");
    const again = await api<MessageDTO>("POST", `/chats/${chat.id}/messages`, { text: "hello", clientId: "msg_cAbCdEfGh123" });
    expect(again.data.seq).toBe(first.data.seq);
    expect((await api("POST", `/chats/${chat.id}/messages`, { text: "x", clientId: "nope" })).status).toBe(400);
    expect((await api("POST", `/chats/${group.id}/messages`, { text: "x", clientId: "msg_cAbCdEfGh123" })).status).toBe(409);
    await e.crew.idle();
  });

  test("rule 8: mentioning someone outside a group doesn't bring them in", async () => {
    const duo = (await api<ChatDTO>("POST", "/chats", { kind: "group", members: ["gremlin", "moth"] })).data;
    const before = e.crew.store.usageSummary(0).reduce((n, u) => n + u.requests, 0);
    const after = await say(duo, "@comet hey");
    expect(after).toHaveLength(1);
    expect(after[0]).toMatchObject({ sender: "system", kind: "system" });
    expect(after[0]!.text).toBe("Comet isn't in this group, so that message didn't reach Comet. You can add Comet in the group's details (ⓘ).");
    expect(e.crew.store.getChat(duo.id)!.members).toEqual(["gremlin", "moth"]);
    expect(e.crew.store.usageSummary(0).reduce((n, u) => n + u.requests, 0)).toBe(before);
  });
  test("rule 8: an unknown @name in a group without Comet is a system line, not Comet", async () => {
    const duo = (await api<ChatDTO>("POST", "/chats", { kind: "group", members: ["gremlin", "moth"] })).data;
    const after = await say(duo, "@bob you there?");
    expect(after).toHaveLength(1);
    expect(after[0]).toMatchObject({ sender: "system", kind: "system", text: "There's no one called @bob. In this group: @gremlin, @moth, @all." });
  });
  test("rule 7 in a group without Comet: the down report is a system line", async () => {
    const duo = (await api<ChatDTO>("POST", "/chats", { kind: "group", members: ["gremlin", "moth"] })).data;
    const after = await say(duo, "@gremlin crash please");
    expect(after).toHaveLength(1);
    expect(after[0]).toMatchObject({ sender: "system", kind: "error" });
    expect(after[0]!.text).toMatch(/Gremlin is down right now: mock: simulated crash/);
    await say(duo, "@gremlin hello"); // back up
  });
  test("rule 8: Comet can't hand off to someone outside the chat", async () => {
    const pair = (await api<ChatDTO>("POST", "/chats", { kind: "group", members: ["comet", "gremlin"] })).data;
    const after = await say(pair, "@comet what happened overnight?");
    expect(after.map((m) => m.sender)).toEqual(["comet", "system"]);
    expect(after[1]!.text).toBe("Comet wanted to pass this to Moth, but Moth isn't in this group. Add them in the group's details (ⓘ) if you want them in on it.");
    expect(e.crew.store.getChat(pair.id)!.members).toEqual(["comet", "gremlin"]);
    // …and Comet is told up front who it can hand off to here.
    const sys = systemPrompt(e.crew.agents.get("comet")!.config, e.crew.agents, "me", e.crew.store.getChat(pair.id)!);
    const inChat = sys.slice(sys.indexOf("In this chat:"), sys.indexOf("Not in this chat"));
    expect(inChat).toContain("@gremlin");
    expect(inChat).not.toContain("@moth");
    expect(sys.slice(sys.indexOf("Not in this chat"))).toContain("@moth");
  });
  test("@all calls everyone in the group, and only them", async () => {
    const duo = (await api<ChatDTO>("POST", "/chats", { kind: "group", members: ["gremlin", "moth"] })).data;
    const { data: mine } = await api<MessageDTO>("POST", `/chats/${duo.id}/messages`, { text: "@all morning!" });
    expect(mine.mentions).toEqual(["gremlin", "moth"]);
    await e.crew.idle();
    const after = (await api<MessageDTO[]>("GET", `/chats/${duo.id}/messages`)).data.filter((m) => m.seq > mine.seq);
    expect(after.map((m) => m.sender).sort()).toEqual(["gremlin", "moth"]);
    // @everyone too, and an agent named twice is still asked once
    const again = await say(duo, "@everyone and @moth, hi");
    expect(again.map((m) => m.sender).sort()).toEqual(["gremlin", "moth"]);
  });
  test("nobody can be called All or Everyone", async () => {
    expect((await api("POST", "/agents", { name: "All", persona: "x" })).status).toBe(400);
    const r = await api<{ error: string }>("PATCH", "/agents/moth", { name: "Everyone" });
    expect(r.status).toBe(400);
    expect(r.data.error).toContain("@everyone means everyone");
  });
  test("a group's name follows its members until I name it; clearing the name goes back", async () => {
    const g = (await api<ChatDTO>("POST", "/chats", { kind: "group", members: ["gremlin", "moth"] })).data;
    expect(g.title).toBe("Gremlin, Moth");
    let c = (await api<ChatDTO>("PATCH", `/chats/${g.id}`, { members: ["gremlin", "moth", "comet"] })).data;
    expect(c.title).toBe("Gremlin, Moth, Comet");
    c = (await api<ChatDTO>("PATCH", `/chats/${g.id}`, { title: "  Flex Hand Lab " })).data;
    expect(c.title).toBe("Flex Hand Lab");
    c = (await api<ChatDTO>("PATCH", `/chats/${g.id}`, { members: ["gremlin", "comet"] })).data;
    expect(c.title).toBe("Flex Hand Lab"); // a name I chose stays
    c = (await api<ChatDTO>("PATCH", `/chats/${g.id}`, { title: "" })).data;
    expect(c.title).toBe("Gremlin, Comet");
  });
  test("a group's photo can be set, fetched and removed (old ones go to the trash)", async () => {
    const g = (await api<ChatDTO>("POST", "/chats", { kind: "group", title: "Photo", members: ["gremlin"] })).data;
    expect(g.photo).toBeNull();
    const png = Uint8Array.from(atob("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="), (c) => c.charCodeAt(0));
    const put = (chatId: string, mime = "image/png") =>
      fetch(`${e.base}/chats/${chatId}/photo`, { method: "PUT", headers: { Authorization: `Bearer ${e.token}`, "Content-Type": mime }, body: png });
    const set = (await (await put(g.id)).json()) as ChatDTO;
    expect(set.photo).toMatch(new RegExp(`^${g.id}-[a-z0-9]+\\.png$`));
    const got = await fetch(`${e.base}/chats/${g.id}/photo`, { headers: { Authorization: `Bearer ${e.token}` } });
    expect(got.status).toBe(200);
    expect(new Uint8Array(await got.arrayBuffer())).toEqual(png);
    expect((await put(g.id, "text/html")).status).toBe(415);
    const dm = e.crew.store.findDm("gremlin") ?? e.crew.store.getChat(e.crew.createChat({ kind: "dm", members: ["gremlin"] }).id)!;
    expect((await put(dm.id)).status).toBe(400);
    const cleared = (await api<ChatDTO>("DELETE", `/chats/${g.id}/photo`)).data;
    expect(cleared.photo).toBeNull();
    expect(existsSync(join(e.dir, "data", ".trash", set.photo!))).toBe(true);
    expect((await fetch(`${e.base}/chats/${g.id}/photo`, { headers: { Authorization: `Bearer ${e.token}` } })).status).toBe(404);
  });

  describe("who I'm talking to in a group (no need to @mention every time)", () => {
    const senders = (msgs: MessageDTO[]) => msgs.filter((m) => m.kind === "text").map((m) => m.sender).sort();
    const focusOf = (id: string) => e.crew.store.getChat(id)!.focus;
    let duo: ChatDTO;

    test("a new group talks to nobody until I pick someone", async () => {
      duo = (await api<ChatDTO>("POST", "/chats", { kind: "group", members: ["gremlin", "moth"] })).data;
      expect(duo.focus).toEqual([]);
      expect(await say(duo, "hello?")).toEqual([]);
    });
    test("after @gremlin, my next messages go to Gremlin only", async () => {
      expect(senders(await say(duo, "@gremlin hi"))).toEqual(["gremlin"]);
      expect(focusOf(duo.id)).toEqual(["gremlin"]);
      const { data: mine } = await api<MessageDTO>("POST", `/chats/${duo.id}/messages`, { text: "and another thing" });
      expect(mine.mentions).toEqual(["gremlin"]);
      await e.crew.idle();
      const after = (await api<MessageDTO[]>("GET", `/chats/${duo.id}/messages`)).data.filter((m) => m.seq > mine.seq);
      expect(senders(after)).toEqual(["gremlin"]);
    });
    test("@moth switches to Moth", async () => {
      expect(senders(await say(duo, "@moth update?"))).toEqual(["moth"]);
      expect(senders(await say(duo, "thanks"))).toEqual(["moth"]);
    });
    test("replying to an agent's bubble goes to that agent and switches to them", async () => {
      const msgs = (await api<MessageDTO[]>("GET", `/chats/${duo.id}/messages`)).data;
      const gremlins = msgs.filter((m) => m.sender === "gremlin").pop()!;
      expect(senders(await say(duo, "what about this one", { replyTo: gremlins.id }))).toEqual(["gremlin"]);
      expect(focusOf(duo.id)).toEqual(["gremlin"]);
    });
    test("an @name of someone who isn't here never falls back to who I'm talking to", async () => {
      const after = await say(duo, "@comet you there?");
      expect(senders(after)).toEqual([]);
      expect(after.map((m) => m.sender)).toEqual(["system"]);
      expect(focusOf(duo.id)).toEqual(["gremlin"]);
    });
    test("@all asks everyone once, then I'm back to who I was talking to", async () => {
      expect(senders(await say(duo, "@all hey"))).toEqual(["gremlin", "moth"]);
      expect(focusOf(duo.id)).toEqual(["gremlin"]);
      expect(senders(await say(duo, "ok"))).toEqual(["gremlin"]);
    });
    test("the app can choose who I'm talking to, including nobody or everyone", async () => {
      expect((await api("PATCH", `/chats/${duo.id}`, { focus: ["comet"] })).status).toBe(400);
      expect((await api<ChatDTO>("PATCH", `/chats/${duo.id}`, { focus: [] })).data.focus).toEqual([]);
      expect(await say(duo, "thinking out loud")).toEqual([]);
      expect((await api<ChatDTO>("PATCH", `/chats/${duo.id}`, { focus: ["moth", "gremlin"] })).data.focus).toEqual(["moth", "gremlin"]);
      expect(senders(await say(duo, "both of you"))).toEqual(["gremlin", "moth"]);
      const dm = e.crew.store.findDm("moth") ?? e.crew.store.getChat(e.crew.createChat({ kind: "dm", members: ["moth"] }).id)!;
      expect((await api("PATCH", `/chats/${dm.id}`, { focus: [] })).status).toBe(400);
    });
    test("removing someone from the group stops my messages going to them", async () => {
      const c = (await api<ChatDTO>("PATCH", `/chats/${duo.id}`, { members: ["moth"] })).data;
      expect(c.focus).toEqual(["moth"]);
    });
    test("after a Comet handoff, my follow-ups go to whoever Comet passed it to", async () => {
      const pair = (await api<ChatDTO>("POST", "/chats", { kind: "group", members: ["comet", "moth"] })).data;
      expect((await say(pair, "@comet what happened overnight?")).map((m) => m.sender)).toEqual(["comet", "moth"]);
      expect(focusOf(pair.id)).toEqual(["moth"]);
      expect(senders(await say(pair, "which one broke?"))).toEqual(["moth"]);
    });
  });

  test("agents can be customised and created from the app API", async () => {
    const p = await api<{ name: string; color: string; emoji: string }>("PATCH", "/agents/gremlin", { name: "Sparky", color: "#ff0000", emoji: "⚡️" });
    expect(p.data).toMatchObject({ name: "Sparky", color: "#FF0000", emoji: "⚡️" });
    const after = await say(group, "@sparky hello");
    expect(after[0]!.sender).toBe("gremlin");
    const png = Uint8Array.from(atob("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="), (c) => c.charCodeAt(0));
    const av = await fetch(`${e.base}/agents/gremlin/avatar`, { method: "PUT", headers: { Authorization: `Bearer ${e.token}`, "Content-Type": "image/png" }, body: png });
    expect(((await av.json()) as { hasAvatar: boolean }).hasAvatar).toBe(true);
    const created = await api<{ id: string; status: string }>("POST", "/agents", { name: "Scout", job: "Finds things", persona: "You are Scout." });
    expect(created.status).toBe(201);
    expect(created.data).toMatchObject({ id: "scout", status: "up" });
    const del = await api<{ movedTo: string }>("DELETE", "/agents/scout");
    expect(del.data.movedTo).toContain(".trash");
  });
});

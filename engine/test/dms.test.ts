import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import type { ChatDTO } from "../src/types";
import { testEngine, type TestEngine } from "./helpers";

let e: TestEngine;

async function api<T = unknown>(method: string, path: string, body?: unknown): Promise<{ status: number; data: T }> {
  const res = await fetch(e.base + path, {
    method,
    headers: { Authorization: `Bearer ${e.token}`, "Content-Type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  return { status: res.status, data: (await res.json()) as T };
}

const dmOf = (chats: ChatDTO[], id: string) => chats.filter((c) => c.kind === "dm" && c.members.length === 1 && c.members[0] === id);

beforeAll(() => {
  e = testEngine();
});
afterAll(() => e.cleanup());

describe("a chat with each agent", () => {
  test("a fresh install gets a DM with every agent and The Crew on top, and nobody speaks", async () => {
    e.crew.welcomeIfNew();
    e.crew.ensureDms(); // what startup does next: nothing more to make
    const chats = (await api<ChatDTO[]>("GET", "/chats")).data;
    expect(chats[0]!.title).toBe("The Crew");
    for (const id of ["comet", "moth", "gremlin"]) expect(dmOf(chats, id)).toHaveLength(1);
    expect(chats).toHaveLength(4);
    for (const c of chats.filter((c) => c.kind === "dm")) {
      const msgs = (await api<unknown[]>("GET", `/chats/${c.id}/messages`)).data;
      expect(msgs).toHaveLength(0);
    }
  });

  test("welcome runs once", async () => {
    e.crew.welcomeIfNew();
    expect((await api<ChatDTO[]>("GET", "/chats")).data).toHaveLength(4);
  });

  test("a DM you deleted stays deleted", async () => {
    const moth = dmOf((await api<ChatDTO[]>("GET", "/chats")).data, "moth")[0]!;
    expect((await api("DELETE", `/chats/${moth.id}`)).status).toBe(200);
    e.crew.ensureDms();
    expect(dmOf((await api<ChatDTO[]>("GET", "/chats")).data, "moth")).toHaveLength(0);
    // Starting a DM with Moth again makes a fresh one.
    const again = await api<ChatDTO>("POST", "/chats", { kind: "dm", members: ["moth"] });
    expect(again.status).toBe(201);
    expect(again.data.id).not.toBe(moth.id);
  });

  test("a new agent gets its own chat straight away", async () => {
    const created = await api<{ id: string }>("POST", "/agents", { name: "Scout", job: "Finds things", persona: "You are Scout." });
    expect(created.status).toBe(201);
    const dm = dmOf((await api<ChatDTO[]>("GET", "/chats")).data, "scout");
    expect(dm).toHaveLength(1);
  });
});

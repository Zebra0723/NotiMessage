import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { Database } from "bun:sqlite";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { normalizeAgent, splitFrontmatter, upgradeAgent } from "../src/agents";
import { ROOT_DIR } from "../src/config";
import { Store } from "../src/db";
import { linkDeps, linksIn, parsePreview, previewLink } from "../src/tools/links";
import { findProject, mentionedProjects, projectFor, projectKey, renderProjects } from "../src/tools/parts";
import type { ChatDTO, MessageDTO } from "../src/types";
import { testEngine, type TestEngine } from "./helpers";

describe("projects in the store", () => {
  test("names are matched loosely: the flex hand, Flex-Hand and flexhand are one project", () => {
    const store = new Store(":memory:");
    expect(projectKey("The Flex-Hand")).toBe("flexhand");
    const { project, created } = projectFor(store, "the flex hand");
    expect(created).toBe(true);
    expect(project.name).toBe("Flex Hand");
    expect(projectFor(store, "Flex-Hand").project.id).toBe(project.id);
    expect(projectFor(store, "my flexhand project").project.id).toBe(project.id);
    expect(findProject(store, "flex")?.id).toBe(project.id); // the only project containing it
    expect(projectFor(store, "ESP32 rover").project.name).toBe("ESP32 rover"); // my capitals stay
    expect(mentionedProjects(store, "For the flex hand, log this part").map((p) => p.name)).toEqual(["Flex Hand"]);
    expect(mentionedProjects(store, "what's the alarm clock doing")).toEqual([]);
  });

  test("a database from before projects gets the new columns and keeps its parts", () => {
    const dir = mkdtempSync(join(tmpdir(), "crew-db-"));
    try {
      const path = join(dir, "crew.sqlite");
      const old = new Database(path, { create: true });
      old.exec(`CREATE TABLE parts (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, qty INTEGER NOT NULL DEFAULT 1,
        vendor TEXT NOT NULL DEFAULT '', tracking TEXT NOT NULL DEFAULT '', eta TEXT NOT NULL DEFAULT '',
        status TEXT NOT NULL DEFAULT 'ordered', notes TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL)`);
      old.query(`INSERT INTO parts (name, created_at, updated_at) VALUES ('10k resistor pack', 1, 1)`).run();
      old.close();
      const store = new Store(path);
      const [part] = store.listParts();
      expect(part).toMatchObject({ name: "10k resistor pack", status: "ordered", url: "", price: "", projectId: null });
      const hand = projectFor(store, "flex hand").project;
      expect(store.updatePart(part!.id, { projectId: hand.id })!.projectId).toBe(hand.id);
      store.close();
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

describe("link previews", () => {
  test("links are found without trailing punctuation", () => {
    expect(linksIn("log this (https://www.adafruit.com/product/169). thanks")).toEqual(["https://www.adafruit.com/product/169"]);
  });
  test("reads the title, shop and price a page declares", () => {
    const p = parsePreview(
      `<html><head><title>ignored</title><meta property="og:title" content="Micro Servo &amp; Horns - MG90S">
       <meta content="Adafruit" property="og:site_name"><meta property="product:price:amount" content="9.95">
       <meta property="product:price:currency" content="USD"></head></html>`,
      "https://www.adafruit.com/product/169",
    );
    expect(p).toMatchObject({ title: "Micro Servo & Horns - MG90S", site: "Adafruit", price: "9.95 USD" });
  });
  test("private and local addresses are never opened", async () => {
    for (const url of ["http://127.0.0.1:4747/chats", "http://localhost/", "http://192.168.1.10/", "http://my-server.tailnet.ts.net/", "http://100.101.102.103/"]) {
      const r = await previewLink(url);
      expect("error" in r && r.error).toContain("not a public web address");
    }
  });
});

describe("agent upgrades", () => {
  test("a Gremlin from before projects is upgraded to what the current default says", () => {
    const current = splitFrontmatter(readFileSync(join(ROOT_DIR, "agents", "gremlin.md"), "utf8"));
    const now = normalizeAgent("gremlin", Bun.YAML.parse(current.front) as Record<string, unknown>, current.body, []);
    const legacy = normalizeAgent(
      "gremlin",
      {
        ...(Bun.YAML.parse(current.front) as Record<string, unknown>),
        name: "Sparky", // something I changed myself
        job: "Workbench buddy: checks photos of wiring, breadboards and parts, and keeps my parts-in-transit list.",
        turf: ["wiring", "breadboard", "electronics", "pinout", "parts"],
        actions: ["gremlin.parts_add", "gremlin.parts_update"],
      },
      current.body.replace(
        /You also keep my parts, project by project[\s\S]*$/,
        `You also keep my parts-in-transit list (shown to you as "Parts in transit"). When I mention ordering, shipping or receiving parts, update it with the parts actions, then confirm in one line.`,
      ),
      [],
    );
    const up = upgradeAgent(legacy);
    expect(up.name).toBe("Sparky");
    expect(up.job).toBe(now.job);
    expect(up.persona).toBe(now.persona);
    expect(up.actions).toEqual(now.actions);
    expect(up.turf).toEqual(now.turf);
    // An edited persona is left alone.
    const mine = upgradeAgent(normalizeAgent("gremlin", { actions: ["gremlin.parts_add"] }, "My own words.", []));
    expect(mine.persona).toBe("My own words.");
    expect(mine.actions).toContain("gremlin.project_note");
  });
});

describe("Gremlin keeps a parts log per project", () => {
  let e: TestEngine;
  let dm: ChatDTO;
  let shop: ReturnType<typeof Bun.serve>;
  const realCheckHost = linkDeps.checkHost;

  async function api<T = unknown>(method: string, path: string, body?: unknown): Promise<T> {
    const res = await fetch(e.base + path, {
      method,
      headers: { Authorization: `Bearer ${e.token}`, "Content-Type": "application/json" },
      body: body === undefined ? undefined : JSON.stringify(body),
    });
    return (await res.json()) as T;
  }
  async function say(text: string): Promise<MessageDTO[]> {
    const sent = await api<MessageDTO>("POST", `/chats/${dm.id}/messages`, { text });
    await e.crew.idle();
    return (await api<MessageDTO[]>("GET", `/chats/${dm.id}/messages?limit=200`)).filter((m) => m.seq > sent.seq);
  }
  type ProjectsDTO = { projects: Array<{ name: string; notes: string; parts: Array<{ name: string; status: string; url: string; price: string }> }> };

  beforeAll(async () => {
    e = testEngine();
    dm = await api<ChatDTO>("POST", "/chats", { kind: "dm", members: ["gremlin"] });
    // A pretend shop on this machine; only this test lets the link reader open it.
    shop = Bun.serve({
      port: 0,
      fetch: () =>
        new Response(
          `<html><head><meta property="og:title" content="Micro Servo - MG90S Metal Gear"><meta property="og:site_name" content="Adafruit">
           <meta property="product:price:amount" content="9.95"><meta property="product:price:currency" content="USD"></head></html>`,
          { headers: { "content-type": "text/html; charset=utf-8" } },
        ),
    });
    linkDeps.checkHost = async () => null;
  });
  afterAll(() => {
    linkDeps.checkHost = realCheckHost;
    shop.stop(true);
    e.cleanup();
  });

  test('"for the flex hand log this part <name>" starts the project and logs it', async () => {
    const after = await say("for the flex hand log this part 5x MG90S servo");
    const note = after.find((m) => m.kind === "system" && m.sender === "gremlin");
    expect(note?.text).toContain("Logged #1 5x MG90S servo for Flex Hand (needed)");
    expect(note?.text).toContain("started a new project, Flex Hand");
    const { projects } = await api<ProjectsDTO>("GET", "/projects");
    expect(projects.map((p) => p.name)).toEqual(["Flex Hand"]);
    expect(projects[0]!.parts[0]).toMatchObject({ name: "5x MG90S servo", status: "needed" });
  });

  test("a pasted link is read for the part's name and price, and kept", async () => {
    const link = `${shop.url}product/169`;
    const after = await say(`for the Flex-Hand log this part ${link}`);
    expect(after.find((m) => m.kind === "system")?.text).toContain("Logged #2 Micro Servo - MG90S Metal Gear for Flex Hand");
    const { projects } = await api<ProjectsDTO>("GET", "/projects");
    expect(projects).toHaveLength(1); // same project, however it's written
    expect(projects[0]!.parts[1]).toMatchObject({ url: link, price: "9.95 USD" });
  });

  test("facts about a project are remembered and shown when the project comes up", async () => {
    const after = await say("remember the flex hand uses an ESP32-S3 and tendon cables");
    expect(after.find((m) => m.kind === "system")?.text).toContain("Noted for Flex Hand: uses an ESP32-S3");
    const store = Store.open(join(e.dir, "data"));
    const ctx = renderProjects(store, "what's on the flex hand list?");
    expect(ctx).toContain("uses an ESP32-S3 and tendon cables");
    expect(ctx).toContain("#2 Micro Servo - MG90S Metal Gear");
    // Not mentioned: just the one-line summary, so the call stays small.
    expect(renderProjects(store, "hello")).toContain("- Flex Hand: 2 parts logged, 2 still needed");
    expect(renderProjects(store, "hello")).not.toContain("tendon cables");
    store.close();
  });

  test("asking about a project reads its log back", async () => {
    const after = await say("what's on the flex hand list?");
    const reply = after.find((m) => m.sender === "gremlin" && m.kind === "text")!;
    expect(reply.text).toContain("5x MG90S servo");
    expect(reply.text).toContain("Micro Servo - MG90S Metal Gear");
  });
});

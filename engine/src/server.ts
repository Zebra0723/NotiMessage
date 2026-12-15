// REST + WebSocket API (token auth on everything except /health).
import { createHash, timingSafeEqual } from "node:crypto";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import type { Server, ServerWebSocket } from "bun";
import { SOUND_PRESETS } from "./agents";
import { VERSION, type Config } from "./config";
import { Crew, HttpError } from "./crew";
import { newId } from "./db";
import { renderParts } from "./tools/parts";
import type { ServerEvent } from "./types";

type Params = Record<string, string>;
type Handler = (req: Request, p: Params, url: URL) => Promise<Response> | Response;

const MAX_UPLOAD = 20 * 1024 * 1024;
const MIME_EXT: Record<string, string> = {
  "image/png": ".png",
  "image/jpeg": ".jpg",
  "image/gif": ".gif",
  "image/webp": ".webp",
  "image/heic": ".heic",
  "application/pdf": ".pdf",
  "text/plain": ".txt",
};

/** Run an edit whose plain errors mean "you asked for something not allowed" (400, not 500). */
function refusal<T>(f: () => T): T {
  try {
    return f();
  } catch (e) {
    if (e instanceof HttpError) throw e;
    throw new HttpError(400, (e as Error).message);
  }
}

const json = (data: unknown, status = 200) =>
  new Response(JSON.stringify(data), { status, headers: { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" } });

function tokenOk(given: string | null, expected: string): boolean {
  if (!given || !expected) return false;
  const a = createHash("sha256").update(given).digest();
  const b = createHash("sha256").update(expected).digest();
  return timingSafeEqual(a, b);
}

function bearer(req: Request): string | null {
  const h = req.headers.get("authorization") ?? "";
  const m = h.match(/^Bearer\s+(.+)$/i);
  return m ? m[1]!.trim() : null;
}

async function body(req: Request): Promise<Record<string, unknown>> {
  try {
    const v = await req.json();
    return v && typeof v === "object" ? (v as Record<string, unknown>) : {};
  } catch {
    throw new HttpError(400, "body must be JSON");
  }
}

export interface CrewServer {
  server: Server<undefined>;
  url: string;
  broadcast: (ev: ServerEvent) => void;
  stop: () => void;
}

export function createApp(crew: Crew, cfg: Config) {
  const routes: Array<{ method: string; re: RegExp; keys: string[]; h: Handler }> = [];
  const on = (method: string, path: string, h: Handler) => {
    const keys: string[] = [];
    const re = new RegExp(
      "^" +
        path.replace(/:([a-zA-Z]+)/g, (_m, k: string) => {
          keys.push(k);
          return "([^/]+)";
        }) +
        "$",
    );
    routes.push({ method, re, keys, h });
  };
  const agents = crew.agents;
  const store = crew.store;
  const agentOr404 = (id: string) => {
    const s = agents.get(id);
    if (!s) throw new HttpError(404, `no agent ${id}`);
    return s;
  };

  on("GET", "/bootstrap", () =>
    json({
      version: VERSION,
      userName: cfg.userName,
      demo: cfg.demo,
      agents: agents.dtos(),
      chats: crew.chatDTOs(),
      pendingApprovals: store.listApprovals("pending"),
      soundPresets: SOUND_PRESETS,
      cometai: crew.comet.status(),
    }),
  );

  // ---- the real Comet (CometAI bridge). The secret goes in, never comes back out. ----
  on("GET", "/cometai", () => json(crew.comet.status()));
  on("PUT", "/cometai", async (req) => {
    let status;
    try {
      status = crew.comet.save(await body(req));
    } catch (e) {
      if (e instanceof HttpError) throw e;
      throw new HttpError(400, (e as Error).message);
    }
    crew.emitAgents();
    return json(status);
  });
  on("DELETE", "/cometai", () => {
    const status = crew.comet.disconnect();
    crew.emitAgents();
    return json(status);
  });
  on("POST", "/cometai/test", async (req) => json(await crew.comet.test(await body(req).catch(() => ({})))));

  // ---- agents ----
  on("GET", "/agents", () => json(agents.dtos()));
  on("POST", "/agents", async (req) => {
    const b = await body(req);
    if (typeof b.name !== "string" || !b.name.trim()) throw new HttpError(400, "name is required");
    const s = refusal(() => agents.create(b as Parameters<typeof agents.create>[0]));
    crew.emitAgents();
    crew.ensureDms();
    return json(agents.dto(s), 201);
  });
  on("GET", "/agents/:id", (_r, p) => json(agents.dto(agentOr404(p.id!))));
  on("PATCH", "/agents/:id", async (req, p) => {
    agentOr404(p.id!);
    const patch = await body(req);
    const s = refusal(() => agents.update(p.id!, patch));
    crew.emitAgents();
    return json(agents.dto(s));
  });
  on("DELETE", "/agents/:id", (_r, p) => {
    agentOr404(p.id!);
    const movedTo = agents.remove(p.id!);
    crew.emitAgents();
    return json({ ok: true, movedTo });
  });
  on("GET", "/agents/:id/avatar", (_r, p) => {
    agentOr404(p.id!);
    const f = agents.avatarFile(p.id!);
    if (!f) throw new HttpError(404, "no avatar");
    return new Response(Bun.file(f), { headers: { "Cache-Control": "private, max-age=86400" } });
  });
  on("PUT", "/agents/:id/avatar", async (req, p) => {
    agentOr404(p.id!);
    const mime = (req.headers.get("content-type") ?? "").split(";")[0]!.trim();
    const bytes = new Uint8Array(await req.arrayBuffer());
    const s = agents.setAvatar(p.id!, bytes, mime);
    crew.emitAgents();
    return json(agents.dto(s));
  });
  on("DELETE", "/agents/:id/avatar", (_r, p) => {
    agentOr404(p.id!);
    const s = agents.clearAvatar(p.id!);
    crew.emitAgents();
    return json(agents.dto(s));
  });
  on("GET", "/agents/:id/notes", (_r, p) => {
    agentOr404(p.id!);
    return json({ text: agents.readNotes(p.id!) });
  });
  on("PUT", "/agents/:id/notes", async (req, p) => {
    agentOr404(p.id!);
    agents.writeNotes(p.id!, String((await body(req)).text ?? ""));
    return json({ ok: true });
  });

  // ---- shared memory about me ----
  on("GET", "/memory", () => json({ text: agents.readSharedMemory() }));
  on("PUT", "/memory", async (req) => {
    agents.writeSharedMemory(String((await body(req)).text ?? "").slice(0, 100_000));
    return json({ ok: true });
  });

  // ---- chats & messages ----
  on("GET", "/chats", () => json(crew.chatDTOs()));
  on("POST", "/chats", async (req) => json(crew.createChat(await body(req)), 201));
  on("PATCH", "/chats/:id", async (req, p) => json(crew.updateChat(p.id!, await body(req))));
  on("DELETE", "/chats/:id", (_r, p) => {
    crew.archiveChat(p.id!);
    return json({ ok: true });
  });
  on("GET", "/chats/:id/photo", (_r, p) => {
    const f = crew.chatPhotoFile(p.id!);
    if (!f) throw new HttpError(404, "no photo");
    return new Response(Bun.file(f), { headers: { "Cache-Control": "private, max-age=31536000, immutable" } });
  });
  on("PUT", "/chats/:id/photo", async (req, p) => {
    const mime = (req.headers.get("content-type") ?? "").split(";")[0]!.trim();
    return json(crew.setChatPhoto(p.id!, new Uint8Array(await req.arrayBuffer()), mime));
  });
  on("DELETE", "/chats/:id/photo", (_r, p) => json(crew.clearChatPhoto(p.id!)));
  on("GET", "/chats/:id/messages", (_r, p, url) => {
    if (!store.getChat(p.id!)) throw new HttpError(404, "no such chat");
    const before = url.searchParams.get("before");
    const limit = url.searchParams.get("limit");
    const msgs = store.listMessages(p.id!, { beforeSeq: before ? Number(before) : undefined, limit: limit ? Number(limit) : 60 });
    return json(msgs.map((m) => crew.messageDTO(m)));
  });
  on("POST", "/chats/:id/messages", async (req, p) => json(crew.postUserMessage(p.id!, await body(req)), 201));
  on("POST", "/chats/:id/read", async (req, p) => {
    const b = await body(req).catch(() => ({}) as Record<string, unknown>);
    return json(crew.markRead(p.id!, typeof b.seq === "number" ? b.seq : undefined));
  });
  on("PUT", "/messages/:id/reactions/:emoji", (_r, p) => json(crew.react(p.id!, decodeURIComponent(p.emoji!), true)));
  on("DELETE", "/messages/:id/reactions/:emoji", (_r, p) => json(crew.react(p.id!, decodeURIComponent(p.emoji!), false)));
  on("GET", "/search", (_r, _p, url) => {
    const q = (url.searchParams.get("q") ?? "").trim();
    if (q.length < 2) return json([]);
    return json(store.searchMessages(q, url.searchParams.get("chatId") ?? undefined).map((m) => crew.messageDTO(m)));
  });

  // ---- attachments ----
  on("POST", "/attachments", async (req) => {
    const mime = (req.headers.get("content-type") ?? "application/octet-stream").split(";")[0]!.trim();
    const ext = MIME_EXT[mime];
    if (!ext) throw new HttpError(415, `unsupported file type ${mime}`);
    const len = Number(req.headers.get("content-length") ?? 0);
    if (len > MAX_UPLOAD) throw new HttpError(413, "file is larger than 20 MB");
    const bytes = new Uint8Array(await req.arrayBuffer());
    if (bytes.byteLength > MAX_UPLOAD) throw new HttpError(413, "file is larger than 20 MB");
    const filename = (decodeURIComponent(req.headers.get("x-filename") ?? "") || `file${ext}`).replace(/[^\w.\- ]+/g, "_").slice(0, 120);
    const id = newId("att");
    const path = join(cfg.dataDir, "attachments", id + ext);
    writeFileSync(path, bytes);
    return json(store.addAttachment({ id, filename, mime, size: bytes.byteLength, path }), 201);
  });
  on("GET", "/attachments/:id", (_r, p) => {
    const a = store.getAttachment(p.id!);
    if (!a) throw new HttpError(404, "no such attachment");
    return new Response(Bun.file(a.path), { headers: { "Content-Type": a.mime, "Cache-Control": "private, max-age=31536000, immutable" } });
  });

  // ---- approvals ----
  on("GET", "/approvals", (_r, _p, url) => json(store.listApprovals(url.searchParams.get("status") ?? undefined)));
  on("POST", "/approvals/:id/approve", async (_r, p) => json(await crew.decide(p.id!, "approve")));
  on("POST", "/approvals/:id/deny", async (_r, p) => json(await crew.decide(p.id!, "deny")));

  // ---- usage ----
  on("GET", "/usage", (_r, _p, url) => {
    const days = Math.min(Math.max(Number(url.searchParams.get("days") ?? 30), 1), 365);
    const since = Date.now() - days * 86_400_000;
    const agentsSummary = store.usageSummary(since);
    const total = agentsSummary.reduce(
      (t, a) => ({
        requests: t.requests + a.requests,
        inputTokens: t.inputTokens + a.inputTokens,
        outputTokens: t.outputTokens + a.outputTokens,
        cacheReadTokens: t.cacheReadTokens + a.cacheReadTokens,
        cacheWriteTokens: t.cacheWriteTokens + a.cacheWriteTokens,
        costUsd: t.costUsd + a.costUsd,
      }),
      { requests: 0, inputTokens: 0, outputTokens: 0, cacheReadTokens: 0, cacheWriteTokens: 0, costUsd: 0 },
    );
    return json({ days, agents: agentsSummary, total, daily: store.usageDaily(since) });
  });

  // ---- parts (Gremlin) ----
  on("GET", "/parts", (_r, _p, url) => {
    const parts = store.listParts(url.searchParams.get("all") === "1");
    return json({ parts, text: renderParts(parts) });
  });

  // My projects with their parts logs and what Gremlin knows about each (read-only).
  on("GET", "/projects", () => {
    const projects = store.listProjects().map((p) => ({ ...p, parts: store.listProjectParts(p.id) }));
    return json({ projects });
  });

  async function handle(req: Request, url: URL): Promise<Response> {
    for (const r of routes) {
      if (r.method !== req.method) continue;
      const m = url.pathname.match(r.re);
      if (!m) continue;
      const params: Params = {};
      r.keys.forEach((k, i) => (params[k] = decodeURIComponent(m[i + 1]!)));
      return await r.h(req, params, url);
    }
    const pathExists = routes.some((r) => r.re.test(url.pathname));
    return json({ error: pathExists ? "method not allowed" : "not found" }, pathExists ? 405 : 404);
  }

  return { handle };
}

export function startServer(crew: Crew, cfg: Config, hostname: string, port = cfg.port): CrewServer {
  const app = createApp(crew, cfg);
  const server: Server<undefined> = Bun.serve<undefined>({
    hostname,
    port,
    maxRequestBodySize: MAX_UPLOAD + 1024,
    async fetch(req, srv) {
      const url = new URL(req.url);
      if (url.pathname === "/health") return json({ ok: true, name: "crew", version: VERSION });
      if (!tokenOk(bearer(req), cfg.token)) return json({ error: "unauthorized" }, 401);
      if (url.pathname === "/ws") {
        if (srv.upgrade(req, { data: undefined })) return undefined as unknown as Response;
        return json({ error: "expected a websocket upgrade" }, 400);
      }
      try {
        return await app.handle(req, url);
      } catch (e) {
        if (e instanceof HttpError) return json({ error: e.message }, e.status);
        console.error("[crew]", e);
        return json({ error: (e as Error).message || "internal error" }, 500);
      }
    },
    websocket: {
      open(ws: ServerWebSocket<undefined>) {
        ws.subscribe("crew");
        ws.send(JSON.stringify({ type: "hello", version: VERSION }));
      },
      message(ws: ServerWebSocket<undefined>, msg) {
        try {
          const m = JSON.parse(String(msg)) as { type?: string };
          if (m.type === "ping") ws.send(JSON.stringify({ type: "pong" }));
        } catch {
          /* ignore */
        }
      },
      close(ws: ServerWebSocket<undefined>) {
        ws.unsubscribe("crew");
      },
      idleTimeout: 120,
    },
  });
  const broadcast = (ev: ServerEvent) => {
    server.publish("crew", JSON.stringify(ev));
  };
  return { server, url: `http://${hostname.includes(":") ? `[${hostname}]` : hostname}:${server.port}`, broadcast, stop: () => server.stop(true) };
}

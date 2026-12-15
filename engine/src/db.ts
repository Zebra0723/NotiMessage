// SQLite storage: chats, messages, reactions, approvals, usage, attachments, parts, projects.
import { Database } from "bun:sqlite";
import { join } from "node:path";
import type {
  Approval,
  AttachmentRef,
  Chat,
  ChatDTO,
  ChatRow,
  Message,
  MessageDTO,
  MessageRow,
  Reaction,
  Tier,
  UsageRecord,
} from "./types";

const SCHEMA = `
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;
CREATE TABLE IF NOT EXISTS chats (
  id TEXT PRIMARY KEY,
  kind TEXT NOT NULL CHECK (kind IN ('group','dm')),
  title TEXT NOT NULL DEFAULT '',
  members TEXT NOT NULL DEFAULT '[]',
  pinned INTEGER NOT NULL DEFAULT 0,
  muted INTEGER NOT NULL DEFAULT 0,
  archived INTEGER NOT NULL DEFAULT 0,
  last_read_seq INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS messages (
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  id TEXT NOT NULL UNIQUE,
  chat_id TEXT NOT NULL REFERENCES chats(id),
  sender TEXT NOT NULL,
  kind TEXT NOT NULL DEFAULT 'text',
  text TEXT NOT NULL DEFAULT '',
  reply_to TEXT,
  attachments TEXT NOT NULL DEFAULT '[]',
  mentions TEXT NOT NULL DEFAULT '[]',
  meta TEXT NOT NULL DEFAULT '{}',
  read_by TEXT NOT NULL DEFAULT '[]',
  created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS messages_chat_seq ON messages(chat_id, seq);
CREATE TABLE IF NOT EXISTS reactions (
  message_id TEXT NOT NULL,
  sender TEXT NOT NULL,
  emoji TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  PRIMARY KEY (message_id, sender, emoji)
);
CREATE TABLE IF NOT EXISTS approvals (
  id TEXT PRIMARY KEY,
  chat_id TEXT NOT NULL,
  message_id TEXT NOT NULL,
  agent_id TEXT NOT NULL,
  action TEXT NOT NULL,
  params TEXT NOT NULL DEFAULT '{}',
  summary TEXT NOT NULL DEFAULT '',
  status TEXT NOT NULL DEFAULT 'pending',
  result TEXT,
  created_at INTEGER NOT NULL,
  decided_at INTEGER
);
CREATE INDEX IF NOT EXISTS approvals_message ON approvals(message_id);
CREATE TABLE IF NOT EXISTS usage (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  agent_id TEXT NOT NULL,
  chat_id TEXT,
  message_id TEXT,
  model TEXT NOT NULL,
  tier TEXT NOT NULL,
  input_tokens INTEGER NOT NULL DEFAULT 0,
  output_tokens INTEGER NOT NULL DEFAULT 0,
  cache_read_tokens INTEGER NOT NULL DEFAULT 0,
  cache_write_tokens INTEGER NOT NULL DEFAULT 0,
  cost_usd REAL NOT NULL DEFAULT 0,
  duration_ms INTEGER NOT NULL DEFAULT 0,
  escalated INTEGER NOT NULL DEFAULT 0,
  ok INTEGER NOT NULL DEFAULT 1,
  created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS usage_agent_time ON usage(agent_id, created_at);
CREATE TABLE IF NOT EXISTS attachments (
  id TEXT PRIMARY KEY,
  filename TEXT NOT NULL,
  mime TEXT NOT NULL,
  size INTEGER NOT NULL,
  path TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS parts (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name TEXT NOT NULL,
  qty INTEGER NOT NULL DEFAULT 1,
  vendor TEXT NOT NULL DEFAULT '',
  tracking TEXT NOT NULL DEFAULT '',
  eta TEXT NOT NULL DEFAULT '',
  status TEXT NOT NULL DEFAULT 'ordered',
  notes TEXT NOT NULL DEFAULT '',
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS projects (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  key TEXT NOT NULL UNIQUE,
  name TEXT NOT NULL,
  notes TEXT NOT NULL DEFAULT '',
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);
`;

/** Columns added after the first release, for databases made before them. */
const ADDED_COLUMNS: Array<[table: string, column: string, ddl: string]> = [
  ["chats", "photo", "TEXT"],
  ["chats", "focus", "TEXT NOT NULL DEFAULT '[]'"],
  ["parts", "project_id", "INTEGER"],
  ["parts", "url", "TEXT NOT NULL DEFAULT ''"],
  ["parts", "price", "TEXT NOT NULL DEFAULT ''"],
];

export function newId(prefix: string): string {
  const rand = crypto.getRandomValues(new Uint8Array(8));
  const hex = Array.from(rand, (b) => b.toString(16).padStart(2, "0")).join("");
  return `${prefix}_${Date.now().toString(36)}${hex}`;
}

function parseJson<T>(s: string | null | undefined, fallback: T): T {
  if (!s) return fallback;
  try {
    return JSON.parse(s) as T;
  } catch {
    return fallback;
  }
}

export interface Part {
  id: number;
  name: string;
  qty: number;
  vendor: string;
  tracking: string;
  eta: string;
  status: string;
  notes: string;
  url: string;
  price: string; // as the shop showed it, e.g. "4.95 USD"
  projectId: number | null;
  createdAt: number;
  updatedAt: number;
}

/** Something I'm building, with its own parts log and what Gremlin has learned about it. */
export interface Project {
  id: number;
  key: string; // name folded for matching: "The Flex-Hand" -> "flexhand"
  name: string;
  notes: string; // facts Gremlin was told, one "- " line each
  createdAt: number;
  updatedAt: number;
}

export interface UsageSummary {
  agentId: string;
  requests: number;
  failures: number;
  escalations: number;
  inputTokens: number;
  outputTokens: number;
  cacheReadTokens: number;
  cacheWriteTokens: number;
  costUsd: number;
  byTier: Record<string, number>;
}

export class Store {
  readonly db: Database;

  constructor(path: string) {
    this.db = new Database(path, { create: true });
    this.db.exec(SCHEMA);
    for (const [table, column, ddl] of ADDED_COLUMNS) {
      const cols = this.db.query(`PRAGMA table_info(${table})`).all() as Array<{ name: string }>;
      if (!cols.some((c) => c.name === column)) this.db.exec(`ALTER TABLE ${table} ADD COLUMN ${column} ${ddl}`);
    }
    this.db.exec(`CREATE INDEX IF NOT EXISTS parts_project ON parts(project_id)`);
  }

  static open(dataDir: string): Store {
    return new Store(join(dataDir, "crew.sqlite"));
  }

  close(): void {
    this.db.close();
  }

  // ---------------- chats ----------------

  private chatFromRow(r: ChatRow): Chat {
    return {
      id: r.id,
      kind: r.kind,
      title: r.title,
      members: parseJson<string[]>(r.members, []),
      pinned: !!r.pinned,
      muted: !!r.muted,
      archived: !!r.archived,
      lastReadSeq: r.last_read_seq,
      photo: r.photo || null,
      focus: parseJson<string[]>(r.focus, []),
      createdAt: r.created_at,
      updatedAt: r.updated_at,
    };
  }

  createChat(input: { kind: "group" | "dm"; title: string; members: string[]; at?: number }): Chat {
    const now = input.at ?? Date.now();
    const id = newId("chat");
    this.db
      .query(`INSERT INTO chats (id, kind, title, members, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?)`)
      .run(id, input.kind, input.title, JSON.stringify(input.members), now, now);
    return this.getChat(id)!;
  }

  getChat(id: string): Chat | null {
    const r = this.db.query(`SELECT * FROM chats WHERE id = ?`).get(id) as ChatRow | null;
    return r ? this.chatFromRow(r) : null;
  }

  /** The agent's DM. With includeArchived, also one the user deleted. */
  findDm(agentId: string, includeArchived = false): Chat | null {
    const rows = this.db
      .query(`SELECT * FROM chats WHERE kind = 'dm' ${includeArchived ? "" : "AND archived = 0"} ORDER BY archived ASC, updated_at DESC`)
      .all() as ChatRow[];
    const r = rows.find((row) => {
      const m = parseJson<string[]>(row.members, []);
      return m.length === 1 && m[0] === agentId;
    });
    return r ? this.chatFromRow(r) : null;
  }

  listChats(includeArchived = false): Chat[] {
    const rows = this.db
      .query(`SELECT * FROM chats ${includeArchived ? "" : "WHERE archived = 0"} ORDER BY updated_at DESC`)
      .all() as ChatRow[];
    return rows.map((r) => this.chatFromRow(r));
  }

  updateChat(id: string, patch: Partial<Pick<Chat, "title" | "members" | "pinned" | "muted" | "archived" | "photo" | "focus">>): Chat | null {
    const cur = this.getChat(id);
    if (!cur) return null;
    const next = { ...cur, ...patch };
    // Only people in the chat can be the ones I'm talking to.
    next.focus = next.focus.filter((a) => next.members.includes(a));
    this.db
      .query(`UPDATE chats SET title = ?, members = ?, pinned = ?, muted = ?, archived = ?, photo = ?, focus = ? WHERE id = ?`)
      .run(next.title, JSON.stringify(next.members), next.pinned ? 1 : 0, next.muted ? 1 : 0, next.archived ? 1 : 0, next.photo, JSON.stringify(next.focus), id);
    return this.getChat(id);
  }

  touchChat(id: string, at = Date.now()): void {
    this.db.query(`UPDATE chats SET updated_at = ? WHERE id = ?`).run(at, id);
  }

  markRead(chatId: string, seq?: number): void {
    const max = (this.db.query(`SELECT MAX(seq) AS s FROM messages WHERE chat_id = ?`).get(chatId) as { s: number | null }).s ?? 0;
    const target = Math.min(seq ?? max, max);
    this.db.query(`UPDATE chats SET last_read_seq = MAX(last_read_seq, ?) WHERE id = ?`).run(target, chatId);
  }

  unreadCount(chat: Chat): number {
    const r = this.db
      .query(`SELECT COUNT(*) AS n FROM messages WHERE chat_id = ? AND seq > ? AND sender != 'me'`)
      .get(chat.id, chat.lastReadSeq) as { n: number };
    return r.n;
  }

  chatDTO(chat: Chat): ChatDTO {
    const last = this.db
      .query(`SELECT * FROM messages WHERE chat_id = ? ORDER BY seq DESC LIMIT 1`)
      .get(chat.id) as MessageRow | null;
    return { ...chat, unread: this.unreadCount(chat), lastMessage: last ? this.messageDTO(this.messageFromRow(last)) : null };
  }

  // ---------------- messages ----------------

  messageFromRow(r: MessageRow): Message {
    return {
      seq: r.seq,
      id: r.id,
      chatId: r.chat_id,
      sender: r.sender,
      kind: r.kind as Message["kind"],
      text: r.text,
      replyTo: r.reply_to,
      attachments: parseJson<AttachmentRef[]>(r.attachments, []),
      mentions: parseJson<string[]>(r.mentions, []),
      meta: parseJson<Record<string, unknown>>(r.meta, {}),
      readBy: parseJson<string[]>(r.read_by, []),
      createdAt: r.created_at,
    };
  }

  addMessage(input: {
    chatId: string;
    sender: string;
    kind?: Message["kind"];
    text: string;
    replyTo?: string | null;
    attachments?: AttachmentRef[];
    mentions?: string[];
    meta?: Record<string, unknown>;
    id?: string;
  }): Message {
    const now = Date.now();
    const id = input.id ?? newId("msg");
    this.db
      .query(
        `INSERT INTO messages (id, chat_id, sender, kind, text, reply_to, attachments, mentions, meta, created_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      )
      .run(
        id,
        input.chatId,
        input.sender,
        input.kind ?? "text",
        input.text,
        input.replyTo ?? null,
        JSON.stringify(input.attachments ?? []),
        JSON.stringify(input.mentions ?? []),
        JSON.stringify(input.meta ?? {}),
        now,
      );
    this.touchChat(input.chatId, now);
    return this.getMessage(id)!;
  }

  getMessage(id: string): Message | null {
    const r = this.db.query(`SELECT * FROM messages WHERE id = ?`).get(id) as MessageRow | null;
    return r ? this.messageFromRow(r) : null;
  }

  updateMessageMeta(id: string, patch: Record<string, unknown>): void {
    const m = this.getMessage(id);
    if (!m) return;
    this.db.query(`UPDATE messages SET meta = ? WHERE id = ?`).run(JSON.stringify({ ...m.meta, ...patch }), id);
  }

  markReadBy(id: string, agentId: string): boolean {
    const m = this.getMessage(id);
    if (!m || m.readBy.includes(agentId)) return false;
    this.db.query(`UPDATE messages SET read_by = ? WHERE id = ?`).run(JSON.stringify([...m.readBy, agentId]), id);
    return true;
  }

  listMessages(chatId: string, opts: { beforeSeq?: number; limit?: number } = {}): Message[] {
    const limit = Math.min(Math.max(opts.limit ?? 50, 1), 500);
    const rows = this.db
      .query(`SELECT * FROM messages WHERE chat_id = ? AND seq < ? ORDER BY seq DESC LIMIT ?`)
      .all(chatId, opts.beforeSeq ?? Number.MAX_SAFE_INTEGER, limit) as MessageRow[];
    return rows.reverse().map((r) => this.messageFromRow(r));
  }

  /** The last `limit` messages up to and including `uptoSeq`. */
  recentMessages(chatId: string, uptoSeq: number, limit: number): Message[] {
    return this.listMessages(chatId, { beforeSeq: uptoSeq + 1, limit });
  }

  searchMessages(q: string, chatId?: string, limit = 100): Message[] {
    const like = `%${q.replace(/[\\%_]/g, (c) => "\\" + c)}%`;
    const rows = (
      chatId
        ? this.db
            .query(`SELECT * FROM messages WHERE chat_id = ? AND text LIKE ? ESCAPE '\\' ORDER BY seq DESC LIMIT ?`)
            .all(chatId, like, limit)
        : this.db.query(`SELECT * FROM messages WHERE text LIKE ? ESCAPE '\\' ORDER BY seq DESC LIMIT ?`).all(like, limit)
    ) as MessageRow[];
    return rows.map((r) => this.messageFromRow(r));
  }

  messageDTO(m: Message): MessageDTO {
    return { ...m, reactions: this.reactionsFor(m.id), approval: m.kind === "approval" ? this.approvalForMessage(m.id) : null };
  }

  // ---------------- reactions ----------------

  reactionsFor(messageId: string): Reaction[] {
    return this.db
      .query(`SELECT emoji, sender FROM reactions WHERE message_id = ? ORDER BY created_at`)
      .all(messageId) as Reaction[];
  }

  setReaction(messageId: string, sender: string, emoji: string, on: boolean): void {
    if (on) {
      this.db
        .query(`INSERT OR IGNORE INTO reactions (message_id, sender, emoji, created_at) VALUES (?, ?, ?, ?)`)
        .run(messageId, sender, emoji, Date.now());
    } else {
      this.db.query(`DELETE FROM reactions WHERE message_id = ? AND sender = ? AND emoji = ?`).run(messageId, sender, emoji);
    }
  }

  // ---------------- approvals ----------------

  private approvalFromRow(r: Record<string, unknown>): Approval {
    return {
      id: r.id as string,
      chatId: r.chat_id as string,
      messageId: r.message_id as string,
      agentId: r.agent_id as string,
      action: r.action as string,
      params: parseJson<Record<string, unknown>>(r.params as string, {}),
      summary: r.summary as string,
      status: r.status as Approval["status"],
      result: (r.result as string | null) ?? null,
      createdAt: r.created_at as number,
      decidedAt: (r.decided_at as number | null) ?? null,
    };
  }

  createApproval(input: Omit<Approval, "id" | "status" | "result" | "createdAt" | "decidedAt">): Approval {
    const id = newId("apr");
    this.db
      .query(
        `INSERT INTO approvals (id, chat_id, message_id, agent_id, action, params, summary, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
      )
      .run(id, input.chatId, input.messageId, input.agentId, input.action, JSON.stringify(input.params), input.summary, Date.now());
    return this.getApproval(id)!;
  }

  getApproval(id: string): Approval | null {
    const r = this.db.query(`SELECT * FROM approvals WHERE id = ?`).get(id) as Record<string, unknown> | null;
    return r ? this.approvalFromRow(r) : null;
  }

  approvalForMessage(messageId: string): Approval | null {
    const r = this.db.query(`SELECT * FROM approvals WHERE message_id = ?`).get(messageId) as Record<string, unknown> | null;
    return r ? this.approvalFromRow(r) : null;
  }

  listApprovals(status?: string): Approval[] {
    const rows = (
      status
        ? this.db.query(`SELECT * FROM approvals WHERE status = ? ORDER BY created_at DESC`).all(status)
        : this.db.query(`SELECT * FROM approvals ORDER BY created_at DESC LIMIT 200`).all()
    ) as Record<string, unknown>[];
    return rows.map((r) => this.approvalFromRow(r));
  }

  /** Atomically move a pending approval to a decision. Returns false if it was not pending. */
  decideApproval(id: string, status: "approved" | "denied" | "expired"): boolean {
    const r = this.db
      .query(`UPDATE approvals SET status = ?, decided_at = ? WHERE id = ? AND status = 'pending'`)
      .run(status, Date.now(), id);
    return r.changes === 1;
  }

  finishApproval(id: string, status: "executed" | "failed", result: string): void {
    this.db.query(`UPDATE approvals SET status = ?, result = ? WHERE id = ?`).run(status, result, id);
  }

  // ---------------- usage ----------------

  logUsage(u: UsageRecord): void {
    this.db
      .query(
        `INSERT INTO usage (agent_id, chat_id, message_id, model, tier, input_tokens, output_tokens, cache_read_tokens,
          cache_write_tokens, cost_usd, duration_ms, escalated, ok, created_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      )
      .run(
        u.agentId,
        u.chatId,
        u.messageId,
        u.model,
        u.tier,
        u.inputTokens,
        u.outputTokens,
        u.cacheReadTokens,
        u.cacheWriteTokens,
        u.costUsd,
        u.durationMs,
        u.escalated ? 1 : 0,
        u.ok ? 1 : 0,
        Date.now(),
      );
  }

  usageSummary(sinceMs: number): UsageSummary[] {
    const rows = this.db
      .query(
        `SELECT agent_id, tier, COUNT(*) AS requests, SUM(1 - ok) AS failures, SUM(escalated) AS escalations,
                SUM(input_tokens) AS input_tokens, SUM(output_tokens) AS output_tokens,
                SUM(cache_read_tokens) AS cache_read, SUM(cache_write_tokens) AS cache_write, SUM(cost_usd) AS cost
         FROM usage WHERE created_at >= ? GROUP BY agent_id, tier`,
      )
      .all(sinceMs) as Array<Record<string, number | string>>;
    const byAgent = new Map<string, UsageSummary>();
    for (const r of rows) {
      const id = r.agent_id as string;
      const s =
        byAgent.get(id) ??
        ({
          agentId: id,
          requests: 0,
          failures: 0,
          escalations: 0,
          inputTokens: 0,
          outputTokens: 0,
          cacheReadTokens: 0,
          cacheWriteTokens: 0,
          costUsd: 0,
          byTier: {},
        } as UsageSummary);
      s.requests += Number(r.requests);
      s.failures += Number(r.failures);
      s.escalations += Number(r.escalations);
      s.inputTokens += Number(r.input_tokens);
      s.outputTokens += Number(r.output_tokens);
      s.cacheReadTokens += Number(r.cache_read);
      s.cacheWriteTokens += Number(r.cache_write);
      s.costUsd += Number(r.cost);
      s.byTier[r.tier as Tier] = (s.byTier[r.tier as Tier] ?? 0) + Number(r.requests);
      byAgent.set(id, s);
    }
    return [...byAgent.values()].sort((a, b) => b.inputTokens + b.outputTokens - (a.inputTokens + a.outputTokens));
  }

  usageDaily(sinceMs: number): Array<{ day: string; agentId: string; tokens: number; requests: number }> {
    return (
      this.db
        .query(
          `SELECT strftime('%Y-%m-%d', created_at / 1000, 'unixepoch', 'localtime') AS day, agent_id,
                  SUM(input_tokens + output_tokens + cache_read_tokens + cache_write_tokens) AS tokens, COUNT(*) AS requests
           FROM usage WHERE created_at >= ? GROUP BY day, agent_id ORDER BY day`,
        )
        .all(sinceMs) as Array<{ day: string; agent_id: string; tokens: number; requests: number }>
    ).map((r) => ({ day: r.day, agentId: r.agent_id, tokens: r.tokens, requests: r.requests }));
  }

  // ---------------- attachments ----------------

  addAttachment(a: { id: string; filename: string; mime: string; size: number; path: string }): AttachmentRef {
    this.db
      .query(`INSERT INTO attachments (id, filename, mime, size, path, created_at) VALUES (?, ?, ?, ?, ?, ?)`)
      .run(a.id, a.filename, a.mime, a.size, a.path, Date.now());
    return { id: a.id, filename: a.filename, mime: a.mime, size: a.size };
  }

  getAttachment(id: string): (AttachmentRef & { path: string }) | null {
    return (this.db.query(`SELECT id, filename, mime, size, path FROM attachments WHERE id = ?`).get(id) as
      | (AttachmentRef & { path: string })
      | null);
  }

  // ---------------- parts (Gremlin's parts-in-transit list) ----------------

  private partFromRow(r: Record<string, unknown>): Part {
    return {
      id: r.id as number,
      name: r.name as string,
      qty: r.qty as number,
      vendor: r.vendor as string,
      tracking: r.tracking as string,
      eta: r.eta as string,
      status: r.status as string,
      notes: r.notes as string,
      url: (r.url as string | null) ?? "",
      price: (r.price as string | null) ?? "",
      projectId: (r.project_id as number | null) ?? null,
      createdAt: r.created_at as number,
      updatedAt: r.updated_at as number,
    };
  }

  /** Parts on their way (ordered or shipped); with includeDone, every part ever logged. */
  listParts(includeDone = false): Part[] {
    const rows = this.db
      .query(`SELECT * FROM parts ${includeDone ? "" : "WHERE status IN ('ordered','shipped')"} ORDER BY id`)
      .all() as Record<string, unknown>[];
    return rows.map((r) => this.partFromRow(r));
  }

  /** A project's parts log, cancelled ones left out unless asked for. */
  listProjectParts(projectId: number, includeCancelled = false): Part[] {
    const rows = this.db
      .query(`SELECT * FROM parts WHERE project_id = ? ${includeCancelled ? "" : "AND status != 'cancelled'"} ORDER BY id`)
      .all(projectId) as Record<string, unknown>[];
    return rows.map((r) => this.partFromRow(r));
  }

  getPart(id: number): Part | null {
    const r = this.db.query(`SELECT * FROM parts WHERE id = ?`).get(id) as Record<string, unknown> | null;
    return r ? this.partFromRow(r) : null;
  }

  addPart(p: {
    name: string;
    qty?: number;
    vendor?: string;
    tracking?: string;
    eta?: string;
    status?: string;
    notes?: string;
    url?: string;
    price?: string;
    projectId?: number | null;
  }): Part {
    const now = Date.now();
    const r = this.db
      .query(
        `INSERT INTO parts (name, qty, vendor, tracking, eta, status, notes, url, price, project_id, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      )
      .run(p.name, p.qty ?? 1, p.vendor ?? "", p.tracking ?? "", p.eta ?? "", p.status ?? "ordered", p.notes ?? "", p.url ?? "", p.price ?? "", p.projectId ?? null, now, now);
    if (p.projectId) this.touchProject(p.projectId);
    return this.getPart(Number(r.lastInsertRowid))!;
  }

  updatePart(id: number, patch: Partial<Omit<Part, "id" | "createdAt" | "updatedAt">>): Part | null {
    const cur = this.getPart(id);
    if (!cur) return null;
    const n = { ...cur, ...patch };
    this.db
      .query(`UPDATE parts SET name = ?, qty = ?, vendor = ?, tracking = ?, eta = ?, status = ?, notes = ?, url = ?, price = ?, project_id = ?, updated_at = ? WHERE id = ?`)
      .run(n.name, n.qty, n.vendor, n.tracking, n.eta, n.status, n.notes, n.url, n.price, n.projectId, Date.now(), id);
    if (n.projectId) this.touchProject(n.projectId);
    return this.getPart(id);
  }

  // ---------------- projects (what I'm building; Gremlin keeps a parts log for each) ----------------

  private projectFromRow(r: Record<string, unknown>): Project {
    return {
      id: r.id as number,
      key: r.key as string,
      name: r.name as string,
      notes: r.notes as string,
      createdAt: r.created_at as number,
      updatedAt: r.updated_at as number,
    };
  }

  /** Most recently worked on first. */
  listProjects(): Project[] {
    const rows = this.db.query(`SELECT * FROM projects ORDER BY updated_at DESC, id DESC`).all() as Record<string, unknown>[];
    return rows.map((r) => this.projectFromRow(r));
  }

  getProject(id: number): Project | null {
    const r = this.db.query(`SELECT * FROM projects WHERE id = ?`).get(id) as Record<string, unknown> | null;
    return r ? this.projectFromRow(r) : null;
  }

  projectByKey(key: string): Project | null {
    const r = this.db.query(`SELECT * FROM projects WHERE key = ?`).get(key) as Record<string, unknown> | null;
    return r ? this.projectFromRow(r) : null;
  }

  createProject(name: string, key: string): Project {
    const now = Date.now();
    const r = this.db.query(`INSERT INTO projects (key, name, notes, created_at, updated_at) VALUES (?, ?, '', ?, ?)`).run(key, name, now, now);
    return this.getProject(Number(r.lastInsertRowid))!;
  }

  updateProject(id: number, patch: { name?: string; key?: string; notes?: string }): Project | null {
    const cur = this.getProject(id);
    if (!cur) return null;
    const n = { ...cur, ...patch };
    this.db.query(`UPDATE projects SET key = ?, name = ?, notes = ?, updated_at = ? WHERE id = ?`).run(n.key, n.name, n.notes, Date.now(), id);
    return this.getProject(id);
  }

  private touchProject(id: number): void {
    this.db.query(`UPDATE projects SET updated_at = ? WHERE id = ?`).run(Date.now(), id);
  }
}

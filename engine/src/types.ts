// Shared types for the Crew engine. JSON field names are what the Mac app decodes.

export type Tier = "haiku" | "sonnet" | "opus";
export const TIERS: Tier[] = ["haiku", "sonnet", "opus"];
export type Effort = "low" | "medium" | "high";

export interface AgentConfig {
  id: string; // file name without .md; never changes
  name: string;
  emoji: string;
  color: string; // #RRGGBB
  sound: string; // chime preset the Mac app synthesises
  avatar: string | null; // file name inside agents/avatars
  job: string; // one-line job description (its turf)
  turf: string[]; // keywords; must not overlap with any other agent
  role: "host" | "agent";
  model: Tier; // default tier (haiku | sonnet; opus only via "deep" or ESCALATE)
  maxModel: Tier;
  effort: Effort; // thinking effort by default
  maxTurns: number;
  tools: string[]; // Claude Code built-in tools to load
  actions: string[]; // engine actions this agent may propose
  context: string[]; // context providers run before the Claude call
  vision: boolean;
  escalation: { upgradeOn: string[]; honourEscalate: boolean };
  enabled: boolean;
  settings: Record<string, string | number | boolean>;
  persona: string; // markdown body of the agent file
}

export interface AgentState {
  config: AgentConfig;
  file: string;
  warnings: string[];
  loadError?: string;
  runtimeError?: string; // last call failure (cleared on success)
}

export interface AgentDTO {
  id: string;
  name: string;
  emoji: string;
  color: string;
  sound: string;
  hasAvatar: boolean;
  avatarVersion: number;
  job: string;
  turf: string[];
  role: string;
  model: Tier;
  maxModel: Tier;
  effort: Effort;
  maxTurns: number;
  tools: string[];
  actions: string[];
  context: string[];
  vision: boolean;
  escalation: { upgradeOn: string[]; honourEscalate: boolean };
  enabled: boolean;
  settings: Record<string, string | number | boolean>;
  persona: string;
  /** Who answers for this agent: Claude here, or the user's own CometAI server (the host only). */
  brain: "claude" | "cometai";
  status: "up" | "down";
  statusReason: string | null;
  warnings: string[];
}

export interface ChatRow {
  id: string;
  kind: "group" | "dm";
  title: string;
  members: string; // JSON array of agent ids
  pinned: number;
  muted: number;
  archived: number;
  last_read_seq: number;
  photo: string | null; // file name in data/chat-photos (groups only)
  focus: string; // JSON array: who my messages without an @name go to (groups only)
  created_at: number;
  updated_at: number;
}

export interface Chat {
  id: string;
  kind: "group" | "dm";
  title: string;
  members: string[];
  pinned: boolean;
  muted: boolean;
  archived: boolean;
  lastReadSeq: number;
  /** A group's own photo: a file name in data/chat-photos that changes with every new photo, so it doubles as a cache key. */
  photo: string | null;
  /** Who I'm talking to in a group: my messages with no @name go to them. Set by my @mentions, my replies to an agent's bubble, a Comet handoff, or the app. */
  focus: string[];
  createdAt: number;
  updatedAt: number;
}

export interface AttachmentRef {
  id: string;
  filename: string;
  mime: string;
  size: number;
}

export interface MessageRow {
  seq: number;
  id: string;
  chat_id: string;
  sender: string;
  kind: string;
  text: string;
  reply_to: string | null;
  attachments: string;
  mentions: string;
  meta: string;
  read_by: string;
  created_at: number;
}

export interface Message {
  seq: number;
  id: string;
  chatId: string;
  sender: string; // "me" | agent id | "system"
  kind: "text" | "approval" | "system" | "error";
  text: string;
  replyTo: string | null;
  attachments: AttachmentRef[];
  mentions: string[];
  meta: Record<string, unknown>;
  readBy: string[];
  createdAt: number;
}

export interface Reaction {
  emoji: string;
  sender: string;
}

export interface Approval {
  id: string;
  chatId: string;
  messageId: string;
  agentId: string;
  action: string;
  params: Record<string, unknown>;
  summary: string;
  status: "pending" | "approved" | "denied" | "executed" | "failed" | "expired";
  result: string | null;
  createdAt: number;
  decidedAt: number | null;
}

export interface MessageDTO extends Message {
  reactions: Reaction[];
  approval: Approval | null;
}

export interface ChatDTO extends Chat {
  unread: number;
  lastMessage: MessageDTO | null;
}

export interface UsageRecord {
  agentId: string;
  chatId: string | null;
  messageId: string | null;
  model: string;
  tier: Tier | "cometai"; // "cometai": answered by the user's CometAI server (its tokens aren't visible here)
  inputTokens: number;
  outputTokens: number;
  cacheReadTokens: number;
  cacheWriteTokens: number;
  costUsd: number;
  durationMs: number;
  escalated: boolean;
  ok: boolean;
}

export type ServerEvent =
  | { type: "message"; message: MessageDTO }
  | { type: "message_updated"; message: MessageDTO }
  | { type: "typing"; chatId: string; agentId: string; typing: boolean }
  | { type: "chat"; chat: ChatDTO }
  | { type: "chat_removed"; chatId: string }
  | { type: "agents"; agents: AgentDTO[] }
  | { type: "hello"; version: string };

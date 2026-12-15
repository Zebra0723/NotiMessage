// The orchestrator. Every crew rule that decides WHO speaks lives here, in code.
import { actionById, providerById } from "./actions";
import type { AgentRegistry } from "./agents";
import type { ClaudeResult, ClaudeRunner } from "./claude";
import type { Config } from "./config";
import { extractHandoffLines, type CometAIBridge } from "./cometai";
import { buildUserContent, systemPrompt, triggerHasImages } from "./context";
import { newId, type Store } from "./db";
import { pickRoute, nextTier, minTier, type Route } from "./router";
import { extractMentions, guardImpersonation, mentionKey, parseAgentOutput, redactSecrets, type ParsedOutput } from "./rules";
import type { AgentConfig, Chat, ChatDTO, Message, MessageDTO, ServerEvent, Tier } from "./types";

export class HttpError extends Error {
  constructor(
    readonly status: number,
    message: string,
  ) {
    super(message);
  }
}

interface HopBudget {
  hops: number;
}

interface InvokeOpts {
  budget: HopBudget;
  hop: number;
  handoff?: { from: string; task: string };
}

const APPROVAL_TTL_MS = 24 * 60 * 60 * 1000;
const MAX_TEXT = 20_000;

export class Crew {
  /** Resolves when all agent work for a message is done (tests await this). */
  private inflight = new Set<Promise<void>>();

  constructor(
    readonly store: Store,
    readonly agents: AgentRegistry,
    readonly cfg: Config,
    private runner: ClaudeRunner,
    private emit: (ev: ServerEvent) => void,
    readonly comet: CometAIBridge,
  ) {}

  async idle(): Promise<void> {
    while (this.inflight.size) await Promise.all([...this.inflight]);
  }

  // ---------------- event helpers ----------------

  messageDTO(m: Message): MessageDTO {
    return this.store.messageDTO(m);
  }

  /** First run of a fresh install: a chat with each agent, then one group chat with everyone and a how-to note (it sorts first). Agents stay quiet. */
  welcomeIfNew(): void {
    if (this.store.listChats(true).some((c) => c.kind === "group")) return;
    const members = this.agents.list().filter((s) => !s.loadError).map((s) => s.config.id);
    if (!members.length) return;
    this.ensureDms(Date.now() - 1000);
    const chat = this.createChat({ kind: "group", title: "The Crew", members });
    const m = this.store.addMessage({
      chatId: chat.id,
      sender: "system",
      kind: "system",
      text: "Welcome to Crew! Agents only reply when you @mention them. Try “@comet what can you all do?”. Change anyone's photo, name and colour in Settings › Agents.",
    });
    this.emitMessage(m);
  }

  private emitMessage(m: Message, updated = false): void {
    this.emit({ type: updated ? "message_updated" : "message", message: this.messageDTO(m) });
  }

  private emitChat(chatId: string): void {
    const c = this.store.getChat(chatId);
    if (c) this.emit({ type: "chat", chat: this.store.chatDTO(c) });
  }

  emitAgents(): void {
    this.emit({ type: "agents", agents: this.agents.dtos() });
  }

  private post(chat: Chat, input: Parameters<Store["addMessage"]>[0]): Message {
    const m = this.store.addMessage(input);
    this.emitMessage(m);
    this.emitChat(chat.id);
    return m;
  }

  private note(chat: Chat, text: string, sender = "system"): Message {
    return this.post(chat, { chatId: chat.id, sender, kind: "system", text });
  }

  private name(id: string): string {
    return this.agents.get(id)?.config.name ?? id;
  }

  // ---------------- chats ----------------

  chatDTOs(): ChatDTO[] {
    return this.store.listChats().map((c) => this.store.chatDTO(c));
  }

  /**
   * Every agent gets its own chat, like a contact in Messages. Runs at startup and when an agent is added.
   * A DM you deleted stays deleted: only agents that never had one get a new one. Agents stay quiet.
   */
  ensureDms(at?: number): ChatDTO[] {
    const made: ChatDTO[] = [];
    for (const s of this.agents.list()) {
      if (s.loadError || this.store.findDm(s.config.id, true)) continue;
      made.push(this.createChat({ kind: "dm", members: [s.config.id] }, at));
    }
    return made;
  }

  createChat(input: { kind?: string; title?: string; members?: unknown }, at?: number): ChatDTO {
    const kind = input.kind === "dm" ? "dm" : "group";
    const members = Array.isArray(input.members) ? [...new Set(input.members.map(String))] : [];
    for (const id of members) if (!this.agents.get(id)) throw new HttpError(400, `no agent called ${id}`);
    if (kind === "dm") {
      if (members.length !== 1) throw new HttpError(400, "a DM has exactly one agent");
      const existing = this.store.findDm(members[0]!);
      if (existing) return this.store.chatDTO(existing);
    }
    if (kind === "group" && !members.length) throw new HttpError(400, "pick at least one agent");
    const title = String(input.title ?? "").trim().slice(0, 80) || (kind === "dm" ? this.name(members[0]!) : members.map((m) => this.name(m)).join(", "));
    const chat = this.store.createChat({ kind, title, members, at });
    const dto = this.store.chatDTO(chat);
    this.emit({ type: "chat", chat: dto });
    return dto;
  }

  updateChat(id: string, patch: Record<string, unknown>): ChatDTO {
    const chat = this.store.getChat(id);
    if (!chat) throw new HttpError(404, "no such chat");
    const next: Parameters<Store["updateChat"]>[1] = {};
    if (typeof patch.title === "string") next.title = patch.title.trim().slice(0, 80) || chat.title;
    if (typeof patch.pinned === "boolean") next.pinned = patch.pinned;
    if (typeof patch.muted === "boolean") next.muted = patch.muted;
    if (Array.isArray(patch.members)) {
      if (chat.kind === "dm") throw new HttpError(400, "can't change who's in a DM");
      const members = [...new Set(patch.members.map(String))];
      for (const m of members) if (!this.agents.get(m)) throw new HttpError(400, `no agent called ${m}`);
      if (!members.length) throw new HttpError(400, "a group needs at least one agent");
      next.members = members;
    }
    const updated = this.store.updateChat(id, next)!;
    const dto = this.store.chatDTO(updated);
    this.emit({ type: "chat", chat: dto });
    return dto;
  }

  /** Archive (hide) a chat. Messages stay in the database. */
  archiveChat(id: string): void {
    if (!this.store.updateChat(id, { archived: true })) throw new HttpError(404, "no such chat");
    this.emit({ type: "chat_removed", chatId: id });
  }

  markRead(chatId: string, seq?: number): ChatDTO {
    const chat = this.store.getChat(chatId);
    if (!chat) throw new HttpError(404, "no such chat");
    this.store.markRead(chatId, seq);
    const dto = this.store.chatDTO(this.store.getChat(chatId)!);
    this.emit({ type: "chat", chat: dto });
    return dto;
  }

  react(messageId: string, emoji: string, on: boolean): MessageDTO {
    const m = this.store.getMessage(messageId);
    if (!m) throw new HttpError(404, "no such message");
    if (!emoji || [...emoji].length > 8) throw new HttpError(400, "reaction must be a short emoji or symbol");
    this.store.setReaction(messageId, "me", emoji, on);
    this.emitMessage(m, true);
    return this.messageDTO(m);
  }

  // ---------------- my messages ----------------

  /** Store my message, then dispatch agents in the background. Returns immediately. */
  postUserMessage(chatId: string, input: { text?: unknown; replyTo?: unknown; attachments?: unknown; clientId?: unknown }): MessageDTO {
    const chat = this.store.getChat(chatId);
    if (!chat || chat.archived) throw new HttpError(404, "no such chat");
    // The app shows my bubble before the server answers, under an id it made up; keep that id so the
    // echo replaces the bubble instead of adding a second one. A retry of the same send is a no-op.
    let id: string | undefined;
    if (input.clientId !== undefined) {
      if (typeof input.clientId !== "string" || !/^msg_c[A-Za-z0-9_-]{8,40}$/.test(input.clientId)) throw new HttpError(400, "bad clientId");
      const existing = this.store.getMessage(input.clientId);
      if (existing) {
        if (existing.chatId !== chatId || existing.sender !== "me") throw new HttpError(409, "clientId already used");
        return this.messageDTO(existing);
      }
      id = input.clientId;
    }
    const rawText = String(input.text ?? "").slice(0, MAX_TEXT);
    const attachments = (Array.isArray(input.attachments) ? input.attachments : [])
      .slice(0, 10)
      .map((id) => this.store.getAttachment(String(id)))
      .filter((a): a is NonNullable<typeof a> => !!a)
      .map(({ path: _p, ...ref }) => ref);
    if (!rawText.trim() && !attachments.length) throw new HttpError(400, "empty message");
    const replyTo = typeof input.replyTo === "string" && this.store.getMessage(input.replyTo)?.chatId === chatId ? input.replyTo : null;
    const { text, redacted } = redactSecrets(rawText);
    const mentions = extractMentions(text, this.agents.mentionTargets());
    const msg = this.store.addMessage({ id, chatId, sender: "me", text, replyTo, attachments, mentions: mentions.ids });
    this.emitMessage(msg);
    this.emitChat(chatId);
    if (redacted) {
      this.note(chat, `🔒 Crew redacted ${redacted === 1 ? "something that looks" : `${redacted} things that look`} like a secret before anyone saw it. If it was real, rotate it.`);
    }
    const work = this.dispatch(chat, msg, mentions).catch((e) => {
      this.note(chat, `Crew engine error: ${(e as Error).message}`);
    });
    this.inflight.add(work);
    work.finally(() => this.inflight.delete(work));
    return this.messageDTO(this.store.getMessage(msg.id)!);
  }

  /** Rules 1, 3 & 7: only mentioned agents (or the DM's agent) are called; nobody else speaks. */
  private async dispatch(chat: Chat, msg: Message, mentions: { ids: string[]; unknown: string[] }): Promise<void> {
    let targets: string[] = [];
    if (chat.kind === "dm") {
      const dmAgent = chat.members[0]!;
      targets = [dmAgent];
      const others = mentions.ids.filter((id) => id !== dmAgent);
      if (others.length) {
        this.note(chat, `${others.map((o) => this.name(o)).join(" and ")} ${others.length > 1 ? "aren't" : "isn't"} in this DM. Start a group chat (⌘N) to bring them in.`);
      }
    } else {
      targets = mentions.ids;
      const missing = targets.filter((id) => !chat.members.includes(id));
      if (missing.length) {
        const updated = this.store.updateChat(chat.id, { members: [...chat.members, ...missing] })!;
        chat.members = updated.members;
        this.note(chat, `${missing.map((m) => this.name(m)).join(" and ")} joined the chat.`);
      }
    }
    if (mentions.unknown.length) {
      const crew = this.agents.list().filter((s) => !s.loadError).map((s) => `@${s.config.id}`).join(", ");
      this.hostSays(chat, `I don't know anyone called ${mentions.unknown.map((u) => "@" + u).join(", ")}. The crew is: ${crew}.`);
    }
    const budget: HopBudget = { hops: 0 };
    await Promise.all(targets.map((id) => this.invoke(id, chat, msg, { budget, hop: 0 })));
  }

  /** A message from Comet (the host), or from "system" if the host itself is down. */
  private hostSays(chat: Chat, text: string, meta: Record<string, unknown> = {}, about?: string): Message {
    const host = this.agents.host();
    const hostId = host?.config.id;
    const hostOk = hostId && hostId !== about && !this.agents.hardDownReason(hostId) && !host.runtimeError;
    return this.post(chat, { chatId: chat.id, sender: hostOk ? hostId : "system", kind: hostOk ? "text" : "error", text, meta });
  }

  /** Rule 7: no silent failures. */
  private reportDown(chat: Chat, agentId: string, reason: string): void {
    this.hostSays(chat, `⚠️ ${this.name(agentId)} is down right now: ${reason.replace(/\.$/, "")}.`, { down: agentId }, agentId);
  }

  private async invoke(agentId: string, chat: Chat, trigger: Message, opts: InvokeOpts): Promise<void> {
    const hard = this.agents.hardDownReason(agentId);
    if (hard) return this.reportDown(chat, agentId, hard);
    const agent = this.agents.get(agentId)!.config;
    if (this.store.markReadBy(trigger.id, agentId)) this.emitMessage(this.store.getMessage(trigger.id)!, true);
    this.emit({ type: "typing", chatId: chat.id, agentId, typing: true });
    try {
      if (this.agents.brainOf(agent) === "cometai") return await this.askCometAI(agent, chat, trigger, opts);
      const taskText = opts.handoff ? opts.handoff.task : trigger.text;
      const providerTexts: string[] = [];
      for (const pid of agent.context) {
        const r = await providerById(pid)!.run({ store: this.store, agent, text: taskText, isHandoff: !!opts.handoff });
        if (r.error) {
          this.markRuntime(agentId, r.error);
          return this.reportDown(chat, agentId, r.error);
        }
        if (r.text) providerTexts.push(r.text);
      }
      const route = pickRoute(agent, { text: opts.handoff ? `${trigger.text}\n${taskText}` : taskText, hasImages: agent.vision && triggerHasImages(this.store, trigger) });
      const sys = systemPrompt(agent, this.agents, this.cfg.userName);
      const { content } = buildUserContent(this.store, this.agents, {
        agent,
        chat,
        trigger,
        handoff: opts.handoff,
        providerTexts,
        contextMessages: this.cfg.contextMessages,
        userName: this.cfg.userName,
      });
      const { result, parsed, tier, escalatedFrom } = await this.callWithEscalation(agent, route, sys, content, chat, trigger);
      if (!result.ok || !parsed) {
        this.markRuntime(agentId, result.error ?? "unknown error");
        return this.reportDown(chat, agentId, result.error ?? "unknown error");
      }
      this.markRuntime(agentId, undefined);
      await this.handleOutput(agent, chat, trigger, parsed, opts, {
        tier,
        model: result.model,
        route: route.reason,
        escalatedFrom,
        hop: opts.hop,
        handoffFrom: opts.handoff?.from,
        tokens: result.usage.inputTokens + result.usage.outputTokens + result.usage.cacheReadTokens + result.usage.cacheWriteTokens,
      });
    } catch (e) {
      this.markRuntime(agentId, (e as Error).message);
      this.reportDown(chat, agentId, (e as Error).message);
    } finally {
      this.emit({ type: "typing", chatId: chat.id, agentId, typing: false });
    }
  }

  /**
   * The real Comet: one turn on the user's CometAI server. Crew still decides who is asked and caps
   * handoffs; CometAI decides what Comet does on the server, under its own rails and audit log.
   */
  private async askCometAI(agent: AgentConfig, chat: Chat, trigger: Message, opts: InvokeOpts): Promise<void> {
    const started = Date.now();
    const r = await this.comet.ask(this.cometText(agent, chat, trigger));
    this.store.logUsage({
      agentId: agent.id,
      chatId: chat.id,
      messageId: trigger.id,
      model: "cometai",
      tier: "cometai",
      inputTokens: 0,
      outputTokens: 0,
      cacheReadTokens: 0,
      cacheWriteTokens: 0,
      costUsd: 0,
      durationMs: Date.now() - started,
      escalated: false,
      ok: r.ok,
    });
    if (!r.ok) {
      this.markRuntime(agent.id, r.error);
      return this.reportDown(chat, agent.id, r.error);
    }
    this.markRuntime(agent.id, undefined);
    if (!r.reply.trim()) {
      this.note(chat, `${agent.name} was already busy with something (maybe a text from your phone), so it added this to that. Its answer goes to Messages.`);
      return;
    }
    // CometAI's reply is output from another system: same guards as any agent reply, and only
    // explicit HANDOFF lines (or crew blocks) can wake another agent.
    const parsed = parseAgentOutput(r.reply);
    const lines = extractHandoffLines(parsed.text);
    parsed.text = lines.text;
    parsed.handoffs.push(...lines.handoffs);
    parsed.escalate = false;
    await this.handleOutput(agent, chat, trigger, parsed, opts, { brain: "cometai", hop: opts.hop, durationMs: Date.now() - started });
  }

  /** What CometAI is sent: my message, plus (in a group) who else is here and how to hand off. */
  private cometText(agent: AgentConfig, chat: Chat, trigger: Message): string {
    // "@comet /status" should reach CometAI as "/status", so its commands keep working from Crew.
    const own = new RegExp(`^\\s*@(?:${[agent.id, agent.name].map((n) => n.replace(/[^A-Za-z0-9_-]/g, "")).filter(Boolean).join("|")})\\b[\\s,:]*`, "i");
    let text = trigger.text.replace(own, "").trim() || trigger.text.trim();
    if (trigger.replyTo) {
      const quoted = this.store.getMessage(trigger.replyTo);
      if (quoted?.text) text = `[Replying to ${quoted.sender === "me" ? "my own message" : this.name(quoted.sender)}: "${quoted.text.slice(0, 300)}"]\n${text}`;
    }
    if (trigger.attachments.length) text += `\n[I attached ${trigger.attachments.length} file(s) in Crew that can't be forwarded yet.]`;
    const others = chat.members
      .filter((id) => id !== agent.id && !this.agents.hardDownReason(id))
      .map((id) => this.agents.get(id)!.config)
      .map((c) => `@${c.id}${c.job ? ` (${c.job.replace(/\s+/g, " ").slice(0, 80)})` : ""}`);
    if (chat.kind === "group" && others.length) {
      text += `\n\n[Sent from Crew, a group chat where ${others.join(", ")} also work. If one of them should do this instead, answer with just a line "HANDOFF @name: the task".]`;
    }
    return text;
  }

  private markRuntime(agentId: string, err: string | undefined): void {
    if (this.agents.setRuntimeError(agentId, err)) this.emitAgents();
  }

  /** Cheapest model first; on ESCALATE retry one tier up (capped). Every call is logged to usage. */
  private async callWithEscalation(
    agent: AgentConfig,
    route: Route,
    sys: string,
    content: Parameters<ClaudeRunner>[0]["content"],
    chat: Chat,
    trigger: Message,
  ): Promise<{ result: ClaudeResult; parsed: ParsedOutput | null; tier: Tier; escalatedFrom: Tier | null }> {
    let tier = route.tier;
    let escalations = 0;
    let escalatedFrom: Tier | null = null;
    for (;;) {
      const result = await this.runner({ agentId: agent.id, tier, effort: route.effort, systemPrompt: sys, content, tools: agent.tools, maxTurns: agent.maxTurns });
      this.store.logUsage({
        agentId: agent.id,
        chatId: chat.id,
        messageId: trigger.id,
        model: result.model || tier,
        tier,
        ...result.usage,
        costUsd: result.costUsd,
        durationMs: result.durationMs,
        escalated: escalations > 0,
        ok: result.ok,
      });
      if (!result.ok) return { result, parsed: null, tier, escalatedFrom };
      const parsed = parseAgentOutput(result.text);
      if (parsed.escalate && agent.escalation.honourEscalate && escalations < this.cfg.maxEscalations) {
        const up = nextTier(tier, minTier(agent.maxModel, "opus"));
        if (up) {
          escalatedFrom ??= tier;
          tier = up;
          escalations++;
          continue;
        }
      }
      return { result, parsed, tier, escalatedFrom };
    }
  }

  private async handleOutput(
    agent: AgentConfig,
    chat: Chat,
    trigger: Message,
    parsed: ParsedOutput,
    opts: InvokeOpts,
    meta: Record<string, unknown>,
  ): Promise<void> {
    let text = parsed.escalate
      ? `This one needs a bigger model than I'm allowed to use. Say it again with "deep" if you want me to go all in.`
      : parsed.text;
    const guard = guardImpersonation(text, this.cfg.userName);
    text = redactSecrets(guard.text).text;
    if (guard.guarded) meta.guarded = true;
    if (text) {
      this.post(chat, { chatId: chat.id, sender: agent.id, text, meta });
    } else if (!parsed.actions.length && !parsed.handoffs.length && !parsed.notes.length) {
      this.post(chat, { chatId: chat.id, sender: agent.id, kind: "system", text: `${agent.name} had nothing to say.`, meta });
    }
    if (guard.guarded) {
      this.note(chat, `✂️ Part of ${agent.name}'s reply was cut because it was written as if it came from you. Agents never speak for you.`);
    }
    for (const n of parsed.notes) this.agents.appendNote(agent.id, redactSecrets(n).text);
    for (const e of parsed.errors) this.note(chat, `${agent.name} sent a malformed crew block (ignored): ${e}`);

    for (const a of parsed.actions) await this.proposeAction(agent, chat, a);

    // Rule 2: only the host can hand off, capped per message.
    for (const h of parsed.handoffs) {
      if (agent.role !== "host") {
        this.note(chat, `${agent.name} tried to hand off to @${h.to}, but only the host can hand off. Ignored.`);
        continue;
      }
      const target = this.agents.list().find((s) => mentionKey(s.config.id) === mentionKey(h.to) || mentionKey(s.config.name) === mentionKey(h.to));
      if (!target) {
        this.note(chat, `${agent.name} tried to hand off to @${h.to}, who doesn't exist.`);
        continue;
      }
      if (target.config.id === agent.id) continue;
      if (opts.budget.hops >= this.cfg.maxHops) {
        this.note(chat, `Handoff limit reached (${this.cfg.maxHops} per message), so ${target.config.name} wasn't asked.`);
        break;
      }
      opts.budget.hops++;
      if (chat.kind === "group" && !chat.members.includes(target.config.id)) {
        chat.members = this.store.updateChat(chat.id, { members: [...chat.members, target.config.id] })!.members;
        this.note(chat, `${target.config.name} joined the chat.`);
      }
      await this.invoke(target.config.id, chat, trigger, { budget: opts.budget, hop: opts.hop + 1, handoff: { from: agent.name, task: h.task || trigger.text } });
    }
  }

  /** Rule 4: side effects become approval cards. Internal bookkeeping runs at once. */
  private async proposeAction(agent: AgentConfig, chat: Chat, a: ParsedOutput["actions"][number]): Promise<void> {
    const def = actionById(a.action);
    if (!def || !agent.actions.includes(a.action)) {
      this.note(chat, `${agent.name} tried to use "${a.action}", which isn't one of its actions. Ignored.`);
      return;
    }
    const invalid = def.validate(a.params);
    if (invalid) {
      this.note(chat, `${agent.name}'s ${def.id} request was invalid (${invalid}). Ignored.`);
      return;
    }
    if (def.sideEffect) {
      const messageId = newId("msg");
      const summary = (a.summary || def.summarize(a.params)).slice(0, 200);
      this.store.createApproval({ chatId: chat.id, messageId, agentId: agent.id, action: def.id, params: a.params, summary });
      this.post(chat, { id: messageId, chatId: chat.id, sender: agent.id, kind: "approval", text: summary, meta: { action: def.id } });
      return;
    }
    try {
      const result = await def.execute(a.params, { store: this.store, agent });
      this.note(chat, `${agent.emoji} ${result}`, agent.id);
    } catch (e) {
      this.note(chat, `${agent.name} couldn't ${def.summarize(a.params).toLowerCase()}: ${(e as Error).message}`, agent.id);
    }
  }

  // ---------------- approvals ----------------

  async decide(approvalId: string, decision: "approve" | "deny"): Promise<MessageDTO> {
    const a = this.store.getApproval(approvalId);
    if (!a) throw new HttpError(404, "no such approval");
    const chat = this.store.getChat(a.chatId)!;
    const card = () => this.store.getMessage(a.messageId)!;
    if (a.status !== "pending") throw new HttpError(409, `already ${a.status}`);
    if (decision === "deny") {
      if (!this.store.decideApproval(a.id, "denied")) throw new HttpError(409, "already decided");
      this.emitMessage(card(), true);
      return this.messageDTO(card());
    }
    if (Date.now() - a.createdAt > APPROVAL_TTL_MS) {
      this.store.decideApproval(a.id, "expired");
      this.emitMessage(card(), true);
      throw new HttpError(410, "this card is more than 24 hours old; ask again");
    }
    const def = actionById(a.action);
    const agent = this.agents.get(a.agentId);
    if (!this.store.decideApproval(a.id, "approved")) throw new HttpError(409, "already decided");
    this.emitMessage(card(), true);
    if (!def || !agent || agent.loadError || !agent.config.actions.includes(a.action)) {
      this.store.finishApproval(a.id, "failed", "this action isn't allowed for that agent any more");
    } else {
      try {
        const result = await def.execute(a.params, { store: this.store, agent: agent.config });
        this.store.finishApproval(a.id, "executed", result);
        this.note(chat, `✅ ${result}`, agent.config.id);
      } catch (e) {
        this.store.finishApproval(a.id, "failed", (e as Error).message);
        this.note(chat, `❌ Couldn't do it: ${(e as Error).message}`, agent.config.id);
      }
    }
    this.emitMessage(card(), true);
    this.emitChat(chat.id);
    return this.messageDTO(card());
  }
}

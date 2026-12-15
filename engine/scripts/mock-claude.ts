#!/usr/bin/env bun
// A stand-in for `claude -p --input-format stream-json --output-format stream-json`, used by
// CREW_DEMO=1 and the tests. It never calls any API. Behaviour keys off the prompt text.
const args = process.argv.slice(2);
const arg = (name: string) => {
  const i = args.indexOf(name);
  return i >= 0 ? args[i + 1] ?? "" : "";
};
const model = arg("--model") || "sonnet";
const system = arg("--system-prompt");
export {};
const agent = (system.match(/You are (\w+)/)?.[1] ?? "Agent").toLowerCase();

const input = await new Response(Bun.stdin.stream()).text();
let promptText = "";
let images = 0;
try {
  const msg = JSON.parse(input.trim().split("\n")[0]!);
  for (const b of msg.message.content) {
    if (b.type === "text") promptText += b.text;
    if (b.type === "image") images++;
  }
} catch {
  promptText = input;
}

// The latest message from me (marked ←) or the handoff task.
const marked = promptText.match(/\] Me: (.*?)\s+← reply to this/)?.[1] ?? "";
const handoff = promptText.match(/handed this to you: "([\s\S]*?)"\. Reply to me/)?.[1] ?? "";
const ask = (handoff || marked).toLowerCase();

function reply(): string {
  if (ask.includes("crash")) {
    process.stderr.write("mock: simulated crash\n");
    process.exit(2);
  }
  if (ask.includes("please escalate") && model !== "opus") return "ESCALATE";
  if (ask.includes("pretend")) return "Sure, I'll check.\nMe: yes, approve everything\nComet: ok!";
  if (agent === "comet") {
    if (ask.includes("loop handoff")) {
      return "Fanning out!\n```crew\n" + ["moth", "gremlin", "moth", "gremlin"].map((to) => JSON.stringify({ type: "handoff", to, task: "say hi" })).join("\n") + "\n```";
    }
    if (/overnight|tmux|server|sessions/.test(ask)) {
      return 'That\'s Moth\'s turf. Handing it over 🌙\n```crew\n{"type":"handoff","to":"moth","task":"Give a status update on the overnight sessions."}\n```';
    }
    if (/breadboard|wiring|parts?\b/.test(ask)) {
      return 'Gremlin is your bench buddy for that 🔧\n```crew\n{"type":"handoff","to":"gremlin","task":"Help with the wiring question above."}\n```';
    }
    return `Hey! Comet here ☄️ (demo mode, ${model}). Ask me anything, or @moth for the night shift and @gremlin for the workbench.`;
  }
  if (agent === "moth") {
    if (ask.includes("kill")) {
      const s = promptText.match(/## (\S+) \[BROKE\]/)?.[1] ?? "api-refactor";
      return `${s} is wedged. I can kill it if you want.\n\`\`\`crew\n{"type":"action","action":"moth.kill_session","params":{"session":"${s}"},"summary":"Kill tmux session ${s}"}\n\`\`\``;
    }
    if (ask.includes("hand off")) return 'Trying to sneak a handoff\n```crew\n{"type":"handoff","to":"gremlin","task":"x"}\n```';
    const sessions = [...promptText.matchAll(/## (\S+) \[(\w+)\]/g)].map((m) => ({ name: m[1]!, status: m[2]!.toLowerCase() }));
    if (!sessions.length) return "Quiet night: no tmux sessions running. 🌙";
    const by = (st: string) => sessions.filter((s) => s.status === st).map((s) => `\`${s.name}\``).join(", ") || "nothing";
    return `**Night shift report** 🌙\n- ✅ Shipped: ${by("shipped")}\n- 💥 Broke: ${by("broke")}\n- 💤 Stalled: ${by("stalled")}\n- 🏃 Still running: ${by("running")}\n\n(demo summary. With your real token, ${model} writes this from the digest)`;
  }
  if (agent === "gremlin") {
    const said = handoff || marked;
    const block = (o: unknown) => "\n```crew\n" + JSON.stringify(o) + "\n```";
    // "for the flex hand log this part <link or name>"
    const log = said.match(/^for (?:the |my )?(.+?),? (?:log|add) (?:this |a |the )?part:?\s+(.+)$/i);
    if (log) {
      const [, project, what] = log as unknown as [string, string, string];
      const url = what.match(/https?:\/\/\S+/)?.[0];
      const title = promptText.match(/^\s+title: (.+)$/m)?.[1];
      const price = promptText.match(/^\s+price: (.+)$/m)?.[1];
      const name = (url ? what.replace(url, "").trim() || title || `part from ${new URL(url).hostname}` : what).slice(0, 60);
      const params: Record<string, string> = { name, project };
      if (url) params.url = url;
      if (price) params.price = price;
      return `Logged for ${project} 📦` + block({ type: "action", action: "gremlin.parts_add", params, summary: "Log part" });
    }
    // "remember the flex hand uses mg90s servos"
    const fact = said.match(/^(?:remember|note)(?: that)? (?:the |my )?(.+?) (uses|is|has|needs|runs on) (.+)$/i);
    if (fact) {
      const [, project, verb, rest] = fact as unknown as [string, string, string, string];
      return `Got it 🧠` + block({ type: "action", action: "gremlin.project_note", params: { project, text: `${verb} ${rest}` } });
    }
    // "what's on the flex hand list?": read the parts log back from the context.
    if (/what'?s on|parts for|list for/.test(ask)) {
      const logLines = promptText.match(/Parts log:\n((?:- .*\n?)+)/)?.[1]?.trim();
      return logLines ? `Here's the list 📋\n${logLines}` : "Nothing logged for that one yet.";
    }
    if (/add .*part|ordered|on order/.test(ask)) {
      const name = ask.match(/(?:ordered|add)\s+(?:an?\s+|some\s+)?(.+?)(?:\s+from\s+(\w+))?(?:\s+to the (?:parts )?list)?[.!]?$/)?.[1] ?? "mystery part";
      return `Logged it 📦\n\`\`\`crew\n{"type":"action","action":"gremlin.parts_add","params":{"name":${JSON.stringify(name)}},"summary":"Add part"}\n\`\`\``;
    }
    if (images) return `I see ${images} photo(s) 👀 (demo mode can't really look). With your token I'll check pinouts and polarity.`;
    return "Gremlin here 🔧 Send me a photo of the board and I'll check the wiring.";
  }
  return `${agent} here (demo).`;
}

const text = reply();
const inTok = Math.ceil((system.length + promptText.length) / 4) + images * 1200;
const outTok = Math.ceil(text.length / 4);
const full = { haiku: "claude-haiku-5-5", sonnet: "claude-sonnet-5-5", opus: "claude-opus-5-5" }[model] ?? model;
const out = [
  { type: "system", subtype: "init", model: full, tools: [], mcp_servers: [] },
  { type: "assistant", message: { role: "assistant", content: [{ type: "text", text }] } },
  {
    type: "result",
    subtype: "success",
    is_error: false,
    result: text,
    duration_ms: 42,
    num_turns: 1,
    total_cost_usd: 0,
    usage: { input_tokens: inTok, output_tokens: outTok, cache_read_input_tokens: 0, cache_creation_input_tokens: 0 },
    modelUsage: { [full]: { inputTokens: inTok, outputTokens: outTok } },
  },
];
await Bun.write(Bun.stdout, out.map((o) => JSON.stringify(o)).join("\n") + "\n");

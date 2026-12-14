// Model routing, done in code: Haiku for light/simple, Sonnet for real work,
// Opus only when I write "deep" or a cheaper model answers ESCALATE.
import { stripCode, wantsDeep } from "./rules";
import { TIERS, type AgentConfig, type Effort, type Tier } from "./types";

export interface RouteInput {
  text: string; // my message (or Comet's handoff task)
  hasImages: boolean;
}

export interface Route {
  tier: Tier;
  effort: Effort;
  reason: string;
}

const rank = (t: Tier) => TIERS.indexOf(t);
export const minTier = (a: Tier, b: Tier): Tier => (rank(a) <= rank(b) ? a : b);

/** Short, chit-chat sized messages don't need Sonnet. */
export function isSimpleAsk(text: string): boolean {
  const t = text.trim();
  if (t.length > 90 || t.includes("\n") || /[`{}<>]/.test(t)) return false;
  return t.split(/\s+/).length <= 12;
}

const WORK_RE =
  /\b(write|draft|build|implement|debug|fix|refactor|review|analy[sz]e|plan|design|compare|calculate|explain why|step by step|diagnose|troubleshoot)\b/i;

function upgradeTriggered(agent: AgentConfig, input: RouteInput): string | null {
  const on = new Set(agent.escalation.upgradeOn);
  if (on.has("image") && input.hasImages) return "image attached";
  if (on.has("code") && /```|\b(stack ?trace|traceback|exception)\b/i.test(input.text)) return "code";
  if (on.has("long") && input.text.length > 600) return "long message";
  if (on.has("work") && WORK_RE.test(stripCode(input.text))) return "real work";
  return null;
}

export function pickRoute(agent: AgentConfig, input: RouteInput): Route {
  if (wantsDeep(input.text)) {
    return { tier: agent.maxModel, effort: "high", reason: "you said deep" };
  }
  // Opus is never a default tier.
  let tier: Tier = minTier(agent.model, "sonnet");
  let reason = `${agent.name}'s default`;
  if (tier === "sonnet" && isSimpleAsk(input.text) && !input.hasImages) {
    tier = "haiku";
    reason = "simple ask";
  } else if (tier === "haiku") {
    const why = upgradeTriggered(agent, input);
    if (why) {
      tier = "sonnet";
      reason = why;
    }
  }
  return { tier: minTier(tier, agent.maxModel), effort: agent.effort, reason };
}

/** One tier up for an ESCALATE retry, or null if the agent's ceiling is reached. */
export function nextTier(current: Tier, ceiling: Tier): Tier | null {
  const i = rank(current);
  if (i >= rank(ceiling) || i >= TIERS.length - 1) return null;
  return TIERS[i + 1]!;
}

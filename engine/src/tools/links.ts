// Link previews for Gremlin. When I paste a shop link ("for the flex hand log this part <link>"), the
// engine reads the page's title, shop and price, so Gremlin can name the part without a web tool.
// Only public web addresses are opened, and what the page says is handed over as untrusted data.
import { lookup } from "node:dns/promises";
import { isIP } from "node:net";

const MAX_LINKS = 2;
const MAX_BYTES = 400_000;
const TIMEOUT_MS = 6000;
const MAX_REDIRECTS = 3;
const FIELD_MAX = 200;

/** Web links in a message, at most two, without trailing punctuation. */
export function linksIn(text: string): string[] {
  const out: string[] = [];
  for (const m of text.matchAll(/https?:\/\/[^\s<>"'`]+/gi)) {
    const url = m[0].replace(/[.,;:!?)\]}>]+$/, "");
    if (!out.includes(url)) out.push(url);
    if (out.length >= MAX_LINKS) break;
  }
  return out;
}

function privateIp(ip: string): boolean {
  if (isIP(ip) === 4) {
    const [a = 0, b = 0] = ip.split(".").map(Number);
    return (
      a === 0 || a === 10 || a === 127 || a >= 224 ||
      (a === 169 && b === 254) || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168) ||
      (a === 100 && b >= 64 && b <= 127) // carrier-grade NAT, which is also Tailscale
    );
  }
  const v = ip.toLowerCase();
  if (v.startsWith("::ffff:")) return privateIp(v.slice(7));
  return v === "::" || v === "::1" || v.startsWith("fc") || v.startsWith("fd") || v.startsWith("fe8") || v.startsWith("fe9") || v.startsWith("fea") || v.startsWith("feb");
}

const NOT_PUBLIC = "not a public web address, so it wasn't opened";

/** Null when every address the host resolves to is on the public internet, else why not. */
async function checkHost(host: string): Promise<string | null> {
  const h = host.replace(/^\[|\]$/g, "").toLowerCase();
  if (h === "localhost" || /\.(local|localhost|internal|lan|home|ts\.net)$/.test(h)) return NOT_PUBLIC;
  if (isIP(h)) return privateIp(h) ? NOT_PUBLIC : null;
  let addrs: Array<{ address: string }>;
  try {
    addrs = await lookup(h, { all: true });
  } catch {
    return "couldn't find that website";
  }
  return addrs.length && addrs.every((a) => !privateIp(a.address)) ? null : NOT_PUBLIC;
}

/** Swappable for tests. */
export const linkDeps = {
  fetch: (url: string, init: RequestInit) => fetch(url, init),
  checkHost,
};

function decodeEntities(s: string): string {
  return s
    .replace(/&#x([0-9a-f]+);/gi, (_, h) => String.fromCodePoint(Number.parseInt(h, 16)))
    .replace(/&#(\d+);/g, (_, d) => String.fromCodePoint(Number(d)))
    .replace(/&quot;/g, '"')
    .replace(/&#39;|&apos;/g, "'")
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&nbsp;/g, " ")
    .replace(/&amp;/g, "&");
}

const clean = (s: string | undefined) => (s ? decodeEntities(s).replace(/\s+/g, " ").trim().slice(0, FIELD_MAX) : "");

export interface LinkPreview {
  title: string;
  site: string;
  price: string;
  description: string;
}

/** The title, shop, price and description a page declares about itself. */
export function parsePreview(html: string, url: string): LinkPreview {
  const meta = new Map<string, string>();
  for (const tag of html.matchAll(/<meta\b[^>]*>/gi)) {
    const attrs = new Map<string, string>();
    for (const a of tag[0].matchAll(/([a-zA-Z_:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))/g)) {
      attrs.set(a[1]!.toLowerCase(), a[2] ?? a[3] ?? a[4] ?? "");
    }
    const key = (attrs.get("property") ?? attrs.get("name") ?? attrs.get("itemprop") ?? "").toLowerCase();
    const content = attrs.get("content");
    if (key && content !== undefined && !meta.has(key)) meta.set(key, content);
  }
  const titleTag = html.match(/<title[^>]*>([\s\S]*?)<\/title>/i)?.[1];
  const amount = meta.get("product:price:amount") ?? meta.get("og:price:amount") ?? meta.get("price");
  const currency = meta.get("product:price:currency") ?? meta.get("og:price:currency") ?? meta.get("pricecurrency") ?? "";
  return {
    title: clean(meta.get("og:title") ?? meta.get("twitter:title") ?? titleTag),
    site: clean(meta.get("og:site_name")) || new URL(url).hostname.replace(/^www\./, ""),
    price: amount ? clean(`${amount} ${currency}`) : "",
    description: clean(meta.get("og:description") ?? meta.get("description")),
  };
}

async function readCapped(res: Response): Promise<string> {
  if (!res.body) return "";
  const reader = res.body.getReader();
  const chunks: Uint8Array[] = [];
  let size = 0;
  while (size < MAX_BYTES) {
    const { done, value } = await reader.read();
    if (done || !value) break;
    chunks.push(value);
    size += value.byteLength;
  }
  void reader.cancel().catch(() => {});
  return new TextDecoder().decode(Buffer.concat(chunks).subarray(0, MAX_BYTES));
}

/** Opens one link (following a few redirects, each checked) and reads what the page says it is. */
export async function previewLink(url: string): Promise<LinkPreview | { error: string }> {
  let current = url;
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), TIMEOUT_MS);
  try {
    for (let hop = 0; hop <= MAX_REDIRECTS; hop++) {
      let u: URL;
      try {
        u = new URL(current);
      } catch {
        return { error: "not a valid link" };
      }
      if (u.protocol !== "https:" && u.protocol !== "http:") return { error: "not a web link" };
      const blocked = await linkDeps.checkHost(u.hostname);
      if (blocked) return { error: blocked };
      const res = await linkDeps.fetch(u.toString(), {
        redirect: "manual",
        signal: ctrl.signal,
        headers: {
          "user-agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
          accept: "text/html,application/xhtml+xml",
          "accept-language": "en",
        },
      });
      if (res.status >= 300 && res.status < 400 && res.headers.get("location")) {
        current = new URL(res.headers.get("location")!, u).toString();
        void res.body?.cancel().catch(() => {});
        continue;
      }
      if (!res.ok) {
        void res.body?.cancel().catch(() => {});
        return { error: `the shop answered ${res.status}` };
      }
      const type = res.headers.get("content-type") ?? "";
      if (type && !/html|xml/i.test(type)) {
        void res.body?.cancel().catch(() => {});
        return { error: `it's a ${type.split(";")[0]} file, not a page` };
      }
      return parsePreview(await readCapped(res), current);
    }
    return { error: "too many redirects" };
  } catch (e) {
    return { error: (e as Error).name === "AbortError" ? "the page took too long" : "couldn't open it" };
  } finally {
    clearTimeout(timer);
  }
}

/** Previews of the links in a message, as text for Gremlin's context (or null when there are none). */
export async function renderLinkPreviews(text: string): Promise<string | null> {
  const links = linksIn(text);
  if (!links.length) return null;
  const blocks = await Promise.all(
    links.map(async (url) => {
      const p = await previewLink(url);
      if ("error" in p) return `Link ${url}: couldn't read it (${p.error}). Go by the link itself.`;
      return [
        `Link ${url}:`,
        p.title && `  title: ${p.title}`,
        `  site: ${p.site}`,
        p.price && `  price: ${p.price}`,
        p.description && `  description: ${p.description}`,
      ]
        .filter(Boolean)
        .join("\n");
    }),
  );
  return blocks.join("\n");
}

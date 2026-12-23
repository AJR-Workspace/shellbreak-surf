// Hang 10 updates: lists the finished updates (open pull requests) and puts one live (merges it).
// Only the owner's account may use it, checked here on every call. The GitHub key never reaches the game.
// Needs the secret GITHUB_MERGE_KEY: a fine-grained key for this one repository, with
// Contents (read and write) and Pull requests (read).
const REPO = "AJR-Workspace/shellbreak-surf";
const ORIGINS = ["https://hang10.surf", "https://www.hang10.surf", "https://ajr-workspace.github.io"];
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

// The words a person needs from a pull request, without the bookkeeping lines
export function plain(body: unknown): string {
  return String(body || "")
    .replace(/<!--[\s\S]*?-->/g, "")
    .split(/\r?\n/)
    .filter((l) => !/^\s*(_?Requested by |🤖|_?Generated (by|with) |https:\/\/claude\.ai\/|---\s*$)/.test(l))
    .join("\n")
    .replace(/\[([^\]]+)\]\([^)]*\)/g, "$1")
    .replace(/\*\*|`/g, "")
    .replace(/^#+\s*/gm, "")
    .replace(/^(\s*)[-*]\s+/gm, "$1• ")
    .replace(/\n{3,}/g, "\n\n")
    .trim()
    .slice(0, 1500);
}

// Only updates made in this repository count: anyone on the internet can open one from their own copy
// deno-lint-ignore no-explicit-any
export const ours = (p: any) =>
  p?.state === "open" && p?.base?.ref === "main" && p?.head?.repo?.full_name?.toLowerCase() === REPO.toLowerCase();

// deno-lint-ignore no-explicit-any
export function stateOf(p: any): string {
  if (p.draft) return "draft";
  if (p.mergeable === false || p.mergeable_state === "dirty") return "clash";
  if (p.mergeable == null || p.mergeable_state === "unknown") return "checking";
  if (p.mergeable_state === "clean" || p.mergeable_state === "has_hooks") return "ready";
  return "waiting"; // a check is running or failing, or GitHub is holding it back
}

export async function handler(req: Request): Promise<Response> {
  const origin = req.headers.get("origin") || "";
  const cors = {
    "Access-Control-Allow-Origin": ORIGINS.includes(origin) ? origin : ORIGINS[0],
    "Vary": "Origin",
    "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
  };
  const out = (body: unknown, status = 200) =>
    new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json", "Cache-Control": "no-store" } });
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return out({ error: "method" }, 405);
  // deno-lint-ignore no-explicit-any
  let b: any;
  try { b = await req.json(); } catch { return out({ error: "bad_json" }, 400); }
  if (!UUID.test(String(b?.token))) return out({ error: "not_signed_in" }, 401);

  try {
    // 1. who is asking?
    const service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const who = await fetch(Deno.env.get("SUPABASE_URL") + "/rest/v1/rpc/surf_dev_owner", {
      method: "POST",
      headers: { apikey: service, Authorization: "Bearer " + service, "Content-Type": "application/json" },
      body: JSON.stringify({ p_token: b.token }),
    });
    const owner = await who.json().catch(() => null);
    if (!who.ok) {
      const m = String(owner?.message);
      const code = ["not_signed_in", "blocked", "not_dev"].find((c) => m === c);
      return out({ error: code || "db" }, code === "not_signed_in" ? 401 : code ? 403 : 502);
    }
    if (owner !== true) return out({ error: "not_owner" }, 403);

    // 2. talk to GitHub
    const key = (Deno.env.get("GITHUB_MERGE_KEY") || "").trim();
    const gh = async (path: string, init: RequestInit = {}) => {
      const r = await fetch("https://api.github.com/repos/" + REPO + path, {
        ...init,
        headers: {
          Accept: "application/vnd.github+json",
          "X-GitHub-Api-Version": "2022-11-28",
          "User-Agent": "hang10-game-updates",
          ...(key ? { Authorization: "Bearer " + key } : {}),
        },
      });
      return { status: r.status, ok: r.ok, j: await r.json().catch(() => null) };
    };
    const bad = (s: number) => out({ error: s === 401 ? "bad_key" : s === 403 || s === 429 ? "refused" : "github" }, 502);

    if (b.action === "list") {
      const l = await gh("/pulls?state=open&base=main&sort=created&direction=desc&per_page=50");
      if (!l.ok || !Array.isArray(l.j)) return bad(l.status);
      const full = await Promise.all(l.j.filter(ours).slice(0, 20).map((p) => gh("/pulls/" + p.number)));
      const items = full.filter((r) => r.ok && ours(r.j)).map(({ j: p }) => ({
        n: p.number, title: p.title, text: plain(p.body), by: p.user?.login, at: p.created_at,
        sha: p.head.sha, state: stateOf(p),
      }));
      return out({ items, key: !!key });
    }

    if (b.action === "merge") {
      const n = Number(b.n), sha = String(b.sha);
      if (!Number.isInteger(n) || n < 1 || !/^[0-9a-f]{40}$/.test(sha)) return out({ error: "bad_update" }, 400);
      if (!key) return out({ error: "no_key" }, 503);
      const p = await gh("/pulls/" + n);
      if (p.status === 404) return out({ error: "gone" }, 409);
      if (!p.ok) return bad(p.status);
      if (p.j.merged) return out({ ok: true, already: true });
      if (!ours(p.j)) return out({ error: "gone" }, 409);
      if (p.j.head.sha !== sha) return out({ error: "changed" }, 409); // what was shown is not what would go live
      const st = stateOf(p.j);
      if (st !== "ready") return out({ error: "not_ready", state: st }, 409);
      const m = await gh("/pulls/" + n + "/merge", { method: "PUT", body: JSON.stringify({ sha, merge_method: "merge" }) });
      if (m.ok && m.j?.merged) return out({ ok: true });
      if (m.status === 409) return out({ error: "changed" }, 409);
      if (m.status === 405) return out({ error: "not_ready" }, 409);
      // GitHub answers 403 or 404 when the key lacks write access to this repository
      if (m.status === 403 || m.status === 404) return out({ error: "refused" }, 502);
      return bad(m.status);
    }
    return out({ error: "bad_action" }, 400);
  } catch (e) {
    console.error("game-updates", (e as Error)?.message);
    return out({ error: "github" }, 502);
  }
}
Deno.serve(handler);

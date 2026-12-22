// Hang 10 shop: starts a Stripe Checkout for a shell pack or the season pass.
// Prices live HERE on the server; the game only sends which pack (sku) it wants.
// Needs the secret STRIPE_SECRET_KEY (sk_test_... while testing, sk_live_... when real).
import { createClient } from "npm:@supabase/supabase-js@2";

const SKUS: Record<string, { kind: "shells" | "pass"; shells: number; cents: number; name: string }> = {
  shells_s: { kind: "shells", shells: 3000, cents: 199, name: "Hang 10: 3,000 shells" },
  shells_m: { kind: "shells", shells: 8500, cents: 499, name: "Hang 10: 8,500 shells" },
  shells_l: { kind: "shells", shells: 18000, cents: 999, name: "Hang 10: 18,000 shells" },
  pass: { kind: "pass", shells: 0, cents: 499, name: "Hang 10: Season Pass (this season)" },
};
const CURRENCY = "aud";
const TAX_CODE = "txcd_10201003"; // Video Games - streamed - non subscription
const MONTHLY_CAP_CENTS = 5000; // most a player can spend in any 30 days (A$50)
const GAME_URL = "https://hang10.surf/";
const ORIGINS = ["https://hang10.surf", "https://www.hang10.surf", "https://ajr-workspace.github.io"];

Deno.serve(async (req) => {
  const origin = req.headers.get("origin") || "";
  const cors = {
    "Access-Control-Allow-Origin": ORIGINS.includes(origin) ? origin : ORIGINS[0],
    "Vary": "Origin",
    "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
  };
  const out = (body: unknown, status = 200) =>
    new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return out({ error: "method" }, 405);
  const key = Deno.env.get("STRIPE_SECRET_KEY") || "";
  if (!key.startsWith("sk_")) return out({ error: "not_configured" }, 503);
  const live = key.startsWith("sk_live_");

  let b: any;
  try { b = await req.json(); } catch { return out({ error: "bad_json" }, 400); }
  const item = SKUS[String(b?.sku)];
  const email = String(b?.parent_email || "").trim().toLowerCase();
  const year = Number(b?.parent_birth_year);
  const nowY = new Date().getUTCFullYear();
  if (!item) return out({ error: "bad_sku" }, 400);
  if (b?.parent_ok !== true || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email) || !(year >= nowY - 100 && year <= nowY - 18))
    return out({ error: "parent_needed" }, 400);
  if (!/^[0-9a-f-]{36}$/i.test(String(b?.token))) return out({ error: "not_signed_in" }, 401);

  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
    auth: { persistSession: false },
  });
  const { data: p, error } = await db.rpc("surf_shop_begin", {
    p_token: b.token, p_sku: b.sku, p_kind: item.kind, p_shells: item.shells, p_cents: item.cents,
    p_currency: CURRENCY, p_email: email, p_live: live, p_cap: MONTHLY_CAP_CENTS,
  });
  if (error) {
    const m = String(error.message);
    const code = ["not_signed_in", "too_many", "cap"].find((c) => m.includes(c)) || "db";
    return out({ error: code, cap: MONTHLY_CAP_CENTS }, 400);
  }

  const f = new URLSearchParams();
  f.set("mode", "payment");
  f.set("line_items[0][quantity]", "1");
  f.set("line_items[0][price_data][currency]", CURRENCY);
  f.set("line_items[0][price_data][unit_amount]", String(item.cents));
  f.set("line_items[0][price_data][product_data][name]", item.name);
  // Stripe Managed Payments needs a digital-goods tax code: browser (streamed) video game, non-subscription
  f.set("line_items[0][price_data][product_data][tax_code]", TAX_CODE);
  f.set("line_items[0][price_data][tax_behavior]", "inclusive"); // A$1.99 means A$1.99 including GST
  f.set("line_items[0][price_data][product_data][description]",
    item.kind === "pass" ? "Premium reward track for the current season. One payment, no auto-renew." : "In-game shells for player " + p.name + ". Cosmetics only.");
  f.set("customer_email", email);
  f.set("client_reference_id", p.id);
  f.set("metadata[purchase_id]", p.id);
  f.set("metadata[player]", p.name);
  f.set("metadata[sku]", b.sku);
  f.set("payment_intent_data[metadata][purchase_id]", p.id);
  f.set("success_url", GAME_URL + "?shop=ok&sid={CHECKOUT_SESSION_ID}");
  f.set("cancel_url", GAME_URL + "?shop=cancel");
  f.set("expires_at", String(Math.floor(Date.now() / 1000) + 30 * 60));

  const r = await fetch("https://api.stripe.com/v1/checkout/sessions", {
    method: "POST",
    headers: {
      Authorization: "Bearer " + key,
      "Content-Type": "application/x-www-form-urlencoded",
      "Idempotency-Key": "hang10-" + p.id, // a retried request can't create a second checkout
    },
    body: f,
  });
  const s = await r.json();
  if (!r.ok || !s?.url) return out({ error: "stripe", detail: s?.error?.message }, 502);
  await db.rpc("surf_shop_attach", { p_id: p.id, p_session: s.id });
  return out({ url: s.url, test: !live });
});

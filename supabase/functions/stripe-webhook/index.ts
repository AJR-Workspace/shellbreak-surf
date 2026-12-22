// Hang 10 shop: Stripe calls this after a payment. Only a correctly signed event
// credits shells or the season pass, so a player can never give themselves shells.
// Needs the secret STRIPE_WEBHOOK_SECRET (whsec_...) from the Stripe webhook page.
import { createClient } from "npm:@supabase/supabase-js@2";

const enc = new TextEncoder();
async function verify(payload: string, header: string, secret: string): Promise<boolean> {
  const items = header.split(",").map((kv) => kv.trim());
  const t = Number((items.find((kv) => kv.startsWith("t=")) || "").slice(2));
  const sigs = items.filter((kv) => kv.startsWith("v1=")).map((kv) => kv.slice(3));
  if (!t || !sigs.length || Math.abs(Date.now() / 1000 - t) > 300) return false;
  const k = await crypto.subtle.importKey("raw", enc.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const mac = new Uint8Array(await crypto.subtle.sign("HMAC", k, enc.encode(t + "." + payload)));
  const hex = Array.from(mac, (x) => x.toString(16).padStart(2, "0")).join("");
  return sigs.some((s) => s.length === hex.length && [...s].reduce((a, c, i) => a | (c.charCodeAt(0) ^ hex.charCodeAt(i)), 0) === 0);
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("method", { status: 405 });
  const secret = (Deno.env.get("STRIPE_WEBHOOK_SECRET") || "").trim();
  if (!secret.startsWith("whsec_")) return new Response("not configured", { status: 503 });
  const body = await req.text();
  const sigHeader = req.headers.get("stripe-signature") || "";
  if (!(await verify(body, sigHeader, secret))) {
    // log only shapes, never the secret
    console.log("bad signature", JSON.stringify({ secretLen: secret.length, header: sigHeader.replace(/=([0-9a-f]{6})[0-9a-f]+/g, "=$1…") }));
    return new Response("bad signature", { status: 400 });
  }

  const ev = JSON.parse(body);
  const o = ev.data?.object || {};
  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
    auth: { persistSession: false },
  });

  if ((ev.type === "checkout.session.completed" || ev.type === "checkout.session.async_payment_succeeded") && o.payment_status === "paid") {
    const args = { p_session: o.id, p_payment: o.payment_intent, p_cents: o.amount_subtotal }; // price before any tax Stripe adds
    let { data, error } = await db.rpc("surf_shop_fulfil", args);
    // if the checkout's id never got saved against the purchase, link it by our purchase id and try again
    if (!error && data?.why === "unknown_session" && o.metadata?.purchase_id) {
      await db.rpc("surf_shop_attach", { p_id: o.metadata.purchase_id, p_session: o.id });
      ({ data, error } = await db.rpc("surf_shop_fulfil", args));
    }
    if (error) return new Response("fulfil failed: " + error.message, { status: 500 }); // Stripe retries
    return Response.json(data);
  }
  if (ev.type === "checkout.session.expired" || ev.type === "checkout.session.async_payment_failed") {
    await db.rpc("surf_shop_status", { p_session: o.id, p_status: "expired" });
  }
  if (ev.type === "charge.refunded" && o.payment_intent) {
    // marked refunded so it shows on the record; shells already spent are not clawed back
    await db.rpc("surf_shop_refund", { p_payment: o.payment_intent });
  }
  return Response.json({ received: true });
});

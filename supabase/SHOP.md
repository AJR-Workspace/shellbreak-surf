# Shell Shop (Stripe)

- `functions/shop-checkout`: game sends `{token, sku, parent_email, parent_birth_year, parent_ok}`; server looks up the price (never trusts the client), checks the A$50 / 30-day cap, creates a Stripe Checkout Session, returns its URL.
- `functions/stripe-webhook`: verifies the `Stripe-Signature` header, then `surf_shop_fulfil` marks the purchase paid (once only) and either adds shells to `surf.players.shell_grant` (collected in game by `claimGrant`) or extends `surf.players.pass_until` (to the end of the current UTC month; bought in the last 7 days it also covers next month).
- Public RPCs: `surf_pass_status(p_token)` -> `{premium, until, dev}` (dev accounts always premium), `surf_my_purchases(p_token)`.
- Secrets (Supabase > Edge Functions > Secrets): `STRIPE_SECRET_KEY`, `STRIPE_WEBHOOK_SECRET`.
- Webhook URL: `https://oueezojubdwmdcgfhjwd.supabase.co/functions/v1/stripe-webhook`, events `checkout.session.completed`, `checkout.session.async_payment_succeeded`, `checkout.session.async_payment_failed`, `checkout.session.expired`, `charge.refunded`.
- Game address: https://hang10.surf (success/cancel return there; CORS allows hang10.surf, www, and the github.io page).
- Season Pass card only shows once the season page (window.__onl.SZN, PR 76) is in the game.
- Going live: swap both secrets for live ones and set `SHOP.testMode=false` in index.html.

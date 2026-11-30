// VreauBilet – configurare unică: creează webhook-ul în contul Stripe VreauBilet
// (cu cheia VB_STRIPE_SECRET_KEY) și salvează secretul lui în vb_private (k='vb_whsec').
// Protejată cu un token de unică folosință din vb_private (k='setup_token').
// Rulare (SQL Editor): insert un setup_token nou, apoi net.http_post către funcție cu {token}.
import { createClient } from "jsr:@supabase/supabase-js@2";

const KEY = Deno.env.get("VB_STRIPE_SECRET_KEY") ?? "";
const URL_WH = `${Deno.env.get("SUPABASE_URL")}/functions/v1/vreaubilet-stripe-webhook`;
const stripe = (path: string, method = "GET", body?: URLSearchParams) => fetch(`https://api.stripe.com/v1/${path}`, {
  method, headers: { Authorization: `Bearer ${KEY}`, "Content-Type": "application/x-www-form-urlencoded" }, body,
}).then(async (r) => ({ ok: r.ok, j: await r.json() }));

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("ok");
  if (!KEY) return Response.json({ error: "VB_STRIPE_SECRET_KEY lipsește" }, { status: 503 });
  const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  let body: { token?: string } = {};
  try { body = await req.json(); } catch { /* gol */ }
  const { data: tok } = await sb.from("vb_private").select("v").eq("k", "setup_token").maybeSingle();
  if (!tok?.v || body.token !== tok.v) return Response.json({ error: "token greșit" }, { status: 403 });

  const acct = await stripe("account");
  const list = await stripe("webhook_endpoints?limit=100");
  if (!list.ok) return Response.json({ error: "stripe", detail: list.j?.error?.message }, { status: 502 });
  // deno-lint-ignore no-explicit-any
  for (const e of (list.j.data ?? []).filter((e: any) => e.url === URL_WH)) await stripe(`webhook_endpoints/${e.id}`, "DELETE");
  const f = new URLSearchParams();
  f.set("url", URL_WH);
  f.append("enabled_events[]", "checkout.session.completed");
  f.append("enabled_events[]", "checkout.session.async_payment_succeeded");
  f.set("description", "VreauBilet – plata taxei de emitere");
  const c = await stripe("webhook_endpoints", "POST", f);
  if (!c.ok || !c.j.secret) return Response.json({ error: "stripe", detail: c.j?.error?.message }, { status: 502 });
  await sb.from("vb_private").upsert({ k: "vb_whsec", v: c.j.secret, updated_at: new Date().toISOString() });
  await sb.from("vb_private").delete().eq("k", "setup_token");
  return Response.json({ ok: true, endpoint: c.j.id, livemode: c.j.livemode, account: acct.j?.settings?.dashboard?.display_name ?? acct.j?.business_profile?.name ?? acct.j?.id, charges_enabled: acct.j?.charges_enabled, currency: acct.j?.default_currency });
});

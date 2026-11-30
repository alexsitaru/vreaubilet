// VreauBilet – deschide plata cu cardul a taxei de emitere pentru o lună încheiată.
// Plată unică, pornită de club, fără card salvat. Cheia: secretul VB_STRIPE_SECRET_KEY
// (contul Stripe „VreauBilet”, separat de „Aplicații Utile”). Autentificarea o face funcția (getUser).
import { createClient } from "jsr:@supabase/supabase-js@2";

const KEY = Deno.env.get("VB_STRIPE_SECRET_KEY") ?? "";
const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (o: unknown, status = 200) => new Response(JSON.stringify(o), { status, headers: { ...CORS, "Content-Type": "application/json" } });
const OK_ORIGINS = ["https://vreaubilet.aplicatii-utile.ro", "http://localhost:8765"];
const lunaRo = (m: string) => new Date(m + "-15T12:00:00Z").toLocaleDateString("ro-RO", { month: "long", year: "numeric", timeZone: "Europe/Bucharest" });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "Metodă greșită." }, 405);
  if (!KEY) return json({ error: "Plata cu cardul nu e încă pornită. Poți plăti prin transfer bancar, pe factura primită." }, 503);

  let body: { month?: string; return_url?: string } = {};
  try { body = await req.json(); } catch { /* gol */ }
  const month = String(body.month ?? "");
  if (!/^\d{4}-\d{2}$/.test(month)) return json({ error: "Luna lipsește." }, 400);
  let back = OK_ORIGINS[0];
  try { const u = new URL(String(body.return_url ?? "")); if (OK_ORIGINS.includes(u.origin)) back = u.origin; } catch { /* implicit */ }

  const uc = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_ANON_KEY")!, {
    global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } }, auth: { persistSession: false },
  });
  const { data: u } = await uc.auth.getUser();
  if (!u?.user) return json({ error: "Intră din nou în cont." }, 401);
  const { data: club } = await uc.from("vb_clubs").select("id,name,cui").maybeSingle();
  if (!club) return json({ error: "Clubul nu există." }, 404);
  const { data: dues, error } = await uc.rpc("vb_my_dues");
  if (error) return json({ error: error.message }, 500);
  // deno-lint-ignore no-explicit-any
  const d = (dues ?? []).find((x: any) => x.month === month);
  if (!d || !d.incheiata) return json({ error: "Se plătesc doar lunile încheiate." }, 400);
  if (d.platit) return json({ error: "Luna aceasta e deja plătită." }, 400);
  const amount = Math.round(Number(d.taxa) * 100);
  if (amount < 200) return json({ error: "Suma e prea mică pentru plata cu cardul; o adăugăm la luna următoare." }, 400);

  const f = new URLSearchParams();
  f.set("mode", "payment");
  f.set("locale", "ro");
  f.set("line_items[0][quantity]", "1");
  f.set("line_items[0][price_data][currency]", "ron");
  f.set("line_items[0][price_data][unit_amount]", String(amount));
  f.set("line_items[0][price_data][product_data][name]", `VreauBilet – taxă de emitere, ${lunaRo(month)}`);
  f.set("line_items[0][price_data][product_data][description]", `${d.taxabile} bilete · ${club.name} (CUI ${club.cui})`);
  if (u.user.email) f.set("customer_email", u.user.email);
  f.set("customer_creation", "always");
  f.set("billing_address_collection", "required");
  f.set("tax_id_collection[enabled]", "true");
  for (const [k, v] of Object.entries({ app: "vreaubilet", club_id: club.id, month })) {
    f.set(`metadata[${k}]`, v);
    f.set(`payment_intent_data[metadata][${k}]`, v);
  }
  f.set("success_url", `${back}/?plata=ok&luna=${month}`);
  f.set("cancel_url", `${back}/?plata=anulat`);

  const r = await fetch("https://api.stripe.com/v1/checkout/sessions", {
    method: "POST",
    headers: { Authorization: `Bearer ${KEY}`, "Content-Type": "application/x-www-form-urlencoded" },
    body: f,
  });
  const s = await r.json();
  if (!r.ok) { console.error("stripe", JSON.stringify(s)); return json({ error: "Nu s-a putut deschide plata. Încearcă din nou." }, 502); }
  return json({ url: s.url });
});

// VreauBilet – primește confirmarea plății de la Stripe (contul „VreauBilet”) și
// marchează luna ca plătită. Stripe → Webhooks: adresa
//   https://ukyrcbgwecsgnkuheidz.supabase.co/functions/v1/vreaubilet-stripe-webhook
// evenimentele checkout.session.completed și checkout.session.async_payment_succeeded.
// Secretul: din vb_private (k='vb_whsec', pus de vreaubilet-stripe-setup) sau din VB_STRIPE_WEBHOOK_SECRET.
import { createClient } from "jsr:@supabase/supabase-js@2";

const ENV_SECRETS = [Deno.env.get("VB_STRIPE_WEBHOOK_SECRET"), Deno.env.get("VB_STRIPE_WEBHOOK_SECRET_TEST")].filter(Boolean) as string[];
const RESEND_KEY = Deno.env.get("RESEND_API_KEY") ?? "";
const OBLIO_EMAIL = Deno.env.get("OBLIO_EMAIL") ?? "";
const OBLIO_SECRET = Deno.env.get("OBLIO_SECRET") ?? "";
const OBLIO_SERIES = Deno.env.get("VB_OBLIO_SERIES") ?? "APP";
const azi = () => new Date().toLocaleDateString("sv-SE", { timeZone: "Europe/Bucharest" }); // AAAA-LL-ZZ

// Emite factura în Oblio (firma noastră, neplătitoare de TVA), încasată cu cardul.
// deno-lint-ignore no-explicit-any
async function factureazaOblio(club: any, cd: any, email: string, month: string, taxabile: number, lei: number, sessionId: string) {
  if (!OBLIO_EMAIL || !OBLIO_SECRET) throw new Error("Oblio neconfigurat");
  const tr = await fetch("https://www.oblio.eu/api/authorize/token", { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" }, body: new URLSearchParams({ client_id: OBLIO_EMAIL, client_secret: OBLIO_SECRET }) });
  const tj = await tr.json();
  if (!tj.access_token) throw new Error("Oblio: autentificare eșuată");
  const h = { Authorization: `Bearer ${tj.access_token}`, "Content-Type": "application/json" };
  const cj = await (await fetch("https://www.oblio.eu/api/nomenclature/companies", { headers: h })).json();
  const cif = String(cj?.data?.[0]?.cif ?? "");
  const addr = cd?.address ?? {};
  const cui = String(club?.cui ?? "").replace(/\s+/g, "").toUpperCase();
  const doc = {
    cif,
    client: {
      cif: cui, name: club?.name || cd?.name || "Client", email,
      address: club?.address || [addr.line1, addr.line2].filter(Boolean).join(", "),
      city: club?.town || addr.city || "", state: addr.state || "", country: "România",
      vatPayer: cui.startsWith("RO") ? 1 : 0, save: 1,
    },
    issueDate: azi(), dueDate: azi(), seriesName: OBLIO_SERIES, language: "RO", precision: 2, currency: "RON",
    products: [{
      name: `Taxă de emitere bilete VreauBilet – ${lunaRo(month)}`, description: `${taxabile} bilete taxabile`,
      price: lei, measuringUnit: "buc", currency: "RON", quantity: 1, productType: "Serviciu", vatIncluded: 1,
    }],
    collect: { type: "Card", documentNumber: sessionId.slice(-20) },
    mentions: `Plată cu cardul prin Stripe, ${sessionId}`,
  };
  const r = await fetch("https://www.oblio.eu/api/docs/invoice", { method: "POST", headers: h, body: JSON.stringify(doc) });
  const j = await r.json().catch(() => ({}));
  if (!r.ok || !j?.data?.number) throw new Error(`Oblio: ${j?.statusMessage ?? r.status}`);
  return { series: String(j.data.seriesName), number: String(j.data.number), link: String(j.data.link ?? "") };
}
const enc = new TextEncoder();
const hex = (b: ArrayBuffer) => [...new Uint8Array(b)].map((x) => x.toString(16).padStart(2, "0")).join("");
const lunaRo = (m: string) => new Date(m + "-15T12:00:00Z").toLocaleDateString("ro-RO", { month: "long", year: "numeric", timeZone: "Europe/Bucharest" });

async function verify(payload: string, header: string, secret: string): Promise<boolean> {
  const items = header.split(",");
  const t = (items.find((p) => p.startsWith("t=")) ?? "").slice(2);
  const sigs = items.filter((p) => p.startsWith("v1=")).map((p) => p.slice(3));
  if (!t || !sigs.length || Math.abs(Date.now() / 1000 - Number(t)) > 600) return false;
  const key = await crypto.subtle.importKey("raw", enc.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return sigs.includes(hex(await crypto.subtle.sign("HMAC", key, enc.encode(`${t}.${payload}`))));
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("ok");
  const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  const { data: priv } = await sb.from("vb_private").select("v").eq("k", "vb_whsec").maybeSingle();
  const SECRETS = [...ENV_SECRETS, ...(priv?.v ? [priv.v] : [])];
  if (!SECRETS.length) return new Response("Plățile nu sunt pornite", { status: 503 });
  const payload = await req.text();
  const sig = req.headers.get("stripe-signature") ?? "";
  let ok = false;
  for (const s of SECRETS) if (await verify(payload, sig, s)) { ok = true; break; }
  if (!ok) return new Response("semnătură invalidă", { status: 400 });

  // deno-lint-ignore no-explicit-any
  const ev: any = JSON.parse(payload);
  if (!["checkout.session.completed", "checkout.session.async_payment_succeeded"].includes(ev.type)) return new Response("ignorat");
  const s = ev.data.object;
  if (s.payment_status !== "paid") return new Response("neplătit încă");
  const md = s.metadata ?? {};
  if (md.app !== "vreaubilet" || !md.club_id || !/^\d{4}-\d{2}$/.test(md.month ?? "")) return new Response("fără date VreauBilet");
  if ((s.currency ?? "").toLowerCase() !== "ron") return new Response("monedă neașteptată", { status: 400 });

  const { data: m } = await sb.rpc("vb_club_month", { p_club: md.club_id, p_month: md.month });
  const expected = Math.round(Number(m?.[0]?.taxa ?? 0) * 100);
  if (s.amount_total < expected) console.error("Sumă mai mică decât calculul", s.id, s.amount_total, expected);
  const email = s.customer_details?.email ?? s.customer_email ?? "";
  const { data: st, error } = await sb.rpc("vb_pay_record", { p_club: md.club_id, p_month: md.month, p_amount_bani: s.amount_total, p_session: s.id, p_email: email });
  if (error) { console.error(error); return new Response("eroare la salvare", { status: 500 }); }
  if (st === "deja") return new Response("deja procesat");

  // factura în Oblio (o singură dată, doar la prima confirmare)
  const { data: club } = await sb.from("vb_clubs").select("name,cui,address,town").eq("id", md.club_id).maybeSingle();
  let inv: { series: string; number: string; link: string } | null = null;
  try {
    inv = await factureazaOblio(club, s.customer_details, email, md.month, Number(m?.[0]?.taxabile ?? 0), s.amount_total / 100, s.id);
    await sb.from("vb_payments").update({ invoice_series: inv.series, invoice_number: inv.number, invoice_link: inv.link, invoice_error: null }).eq("stripe_session_id", s.id);
  } catch (e) {
    console.error("factura", String(e));
    await sb.from("vb_payments").update({ invoice_error: String(e).slice(0, 300) }).eq("stripe_session_id", s.id);
  }

  if (RESEND_KEY && email) {
    const html = `<div style="font-family:Arial,sans-serif;max-width:540px;margin:0 auto;color:#12201a">
      <div style="background:#14502e;color:#fff;padding:14px 18px;border-radius:12px 12px 0 0"><b style="font-size:18px">VreauBilet</b></div>
      <div style="border:1px solid #dfe7e1;border-top:0;padding:18px;border-radius:0 0 12px 12px">
      <p>Mulțumim! Am primit plata taxei de emitere pentru <b>${lunaRo(md.month)}</b>${club?.name ? `, ${club.name}` : ""}: <b>${(s.amount_total / 100).toLocaleString("ro-RO", { minimumFractionDigits: 2 })} lei</b>.</p>
      ${inv?.link ? `<p><a href="${inv.link}" style="display:inline-block;background:#f2c230;color:#12201a;text-decoration:none;padding:10px 16px;border-radius:10px;font-weight:bold">Descarcă factura ${inv.series} ${inv.number}</a></p>` : `<p>Factura fiscală o primești separat. Dacă nu ajunge în 24 de ore, răspunde la acest e-mail.</p>`}
      <p><a href="https://vreaubilet.aplicatii-utile.ro">Deschide VreauBilet</a></p>
      <p style="font-size:12px;color:#5b6b62">aplicatii-utile.ro · ASE FOOTBALL MANAGEMENT SRL</p></div></div>`;
    try {
      await fetch("https://api.resend.com/emails", {
        method: "POST", headers: { Authorization: `Bearer ${RESEND_KEY}`, "Content-Type": "application/json" },
        body: JSON.stringify({ from: "VreauBilet <plati@aplicatii-utile.ro>", to: [email], subject: `VreauBilet: plata pentru ${lunaRo(md.month)} a fost primită${inv ? ` – factura ${inv.series} ${inv.number}` : ""}`, html }),
      });
    } catch (e) { console.error("mail", String(e)); }
  }
  return new Response("ok");
});

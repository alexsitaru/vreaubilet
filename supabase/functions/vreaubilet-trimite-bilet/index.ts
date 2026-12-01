// VreauBilet – trimite biletele pe e-mail (Resend). Apelată din aplicație de club,
// după emitere la casă sau din butonul „Trimite pe e-mail”.
// Corpul: { ids: string[], email: string, pdf?: string (base64, opțional) }
// Autentificarea o face funcția: biletele se citesc cu tokenul clubului (reguli RLS).
import { createClient } from "jsr:@supabase/supabase-js@2";

const RESEND_KEY = Deno.env.get("RESEND_API_KEY") ?? "";
const SITE = "https://vreaubilet.aplicatii-utile.ro";
const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (o: unknown, status = 200) => new Response(JSON.stringify(o), { status, headers: { ...CORS, "Content-Type": "application/json" } });
const esc = (s: unknown) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]!));
const pad = (n: number, w: number) => String(n).padStart(w, "0");
const okEmail = (e: string) => /^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(e);
const dataRo = (d: string | null) => d ? new Date(d + "T12:00:00Z").toLocaleDateString("ro-RO", { weekday: "long", day: "numeric", month: "long", year: "numeric", timeZone: "Europe/Bucharest" }) : "";
const lei = (n: number) => `${Number(n).toLocaleString("ro-RO", { minimumFractionDigits: Number(n) % 1 ? 2 : 0 })} ${Number(n) === 1 ? "leu" : "lei"}`;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "Metodă greșită." }, 405);
  if (!RESEND_KEY) return json({ error: "Trimiterea pe e-mail nu e pornită." }, 503);

  // deno-lint-ignore no-explicit-any
  let body: any = {};
  try { body = await req.json(); } catch { /* gol */ }
  const email = String(body.email ?? "").trim().toLowerCase();
  const ids: string[] = Array.isArray(body.ids) ? body.ids.map(String).slice(0, 20) : [];
  if (!okEmail(email)) return json({ error: "E-mailul nu pare corect." }, 400);
  if (!ids.length) return json({ error: "Niciun bilet de trimis." }, 400);
  const pdf = typeof body.pdf === "string" && body.pdf.length < 6_000_000 ? body.pdf.replace(/^data:[^,]+,/, "") : "";

  const uc = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_ANON_KEY")!, {
    global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } }, auth: { persistSession: false },
  });
  const { data: u } = await uc.auth.getUser();
  if (!u?.user) return json({ error: "Intră din nou în cont." }, 401);
  // biletele se văd doar dacă sunt ale clubului utilizatorului (reguli RLS)
  const { data: tickets, error } = await uc.from("vb_tickets")
    .select("id,event_id,serie,nr,gen,cat_name,price,kind,demo,access_code,seat_sector,seat_row,seat_no").in("id", ids).order("nr");
  if (error) return json({ error: error.message }, 500);
  if (!tickets?.length || tickets.length !== ids.length) return json({ error: "Biletele nu au fost găsite." }, 404);
  if (tickets.some((t) => t.kind === "anulat")) return json({ error: "Un bilet anulat nu se trimite." }, 400);
  const evIds = [...new Set(tickets.map((t) => t.event_id))];
  if (evIds.length !== 1) return json({ error: "Trimite biletele unui singur eveniment odată." }, 400);
  const { data: ev } = await uc.from("vb_events").select("id,name,ev_date,ev_time").eq("id", evIds[0]).single();
  const { data: club } = await uc.from("vb_clubs").select("id,name,cui,address").single();
  const { data: venue } = await uc.from("vb_venues").select("name").maybeSingle();
  if (!ev || !club) return json({ error: "Evenimentul nu a fost găsit." }, 404);

  const demo = tickets.some((t) => t.demo);
  const rows = tickets.map((t) => {
    const link = `${SITE}/?b=${ev.id}&c=${t.access_code}`;
    const name = t.kind === "invitatie" ? "Invitație" : t.cat_name;
    return `<tr><td style="padding:12px 0;border-bottom:1px solid #dfe7e1">
      <div style="font-size:18px;font-weight:bold;color:#14502e">${esc(name)}${t.kind === "invitatie" ? "" : ` · ${esc(lei(t.price))}`}</div>
      ${t.seat_row ? `<div style="font-size:18px;font-weight:bold">${t.kind === "invitatie" && t.seat_sector ? esc(t.seat_sector) + " · " : ""}Rândul ${t.seat_row} · Locul ${t.seat_no}</div>` : ""}
      <div style="font-size:13px;color:#5b6b62">${t.demo ? "Bilet de test (DEMO – nevalabil)" : `Seria ${esc(t.serie)} nr. ${pad(t.nr, 6)} · Nr. general ${pad(t.gen, 7)}`}</div>
      <div style="margin:8px 0;font:bold 26px 'Courier New',monospace;letter-spacing:3px">${esc(t.access_code)}</div>
      <a href="${link}" style="display:inline-block;background:#f2c230;color:#12201a;text-decoration:none;padding:10px 16px;border-radius:10px;font-weight:bold">Deschide biletul (cod QR)</a>
    </td></tr>`;
  }).join("");
  const n = tickets.length;
  const html = `<div style="font-family:Arial,Helvetica,sans-serif;max-width:560px;margin:0 auto;color:#12201a">
    <div style="background:#14502e;color:#fff;padding:16px 20px;border-radius:12px 12px 0 0"><b style="font-size:20px;color:#f2c230">VREAUBILET</b><div style="font-size:14px">${esc(club.name)}</div></div>
    <div style="border:1px solid #dfe7e1;border-top:0;padding:18px 20px;border-radius:0 0 12px 12px">
      ${demo ? `<p style="border:2px solid #d64545;color:#d64545;padding:6px;text-align:center;font-weight:bold">DEMO – BILET DE TEST, NEVALABIL</p>` : ""}
      <h2 style="margin:0 0 4px;font-size:22px">${esc(ev.name)}</h2>
      <div>${esc(dataRo(ev.ev_date))}${ev.ev_time ? ` · ora ${esc(ev.ev_time)}` : ""}</div>
      <div style="color:#5b6b62">${esc(venue?.name ?? "")}</div>
      <p style="margin:14px 0 0">${n === 1 ? "Biletul tău" : `Cele ${n} bilete ale tale`}${pdf ? " (și în PDF, atașat)" : ""}. La intrare arăți codul QR de pe telefon sau spui codul de 6 cifre.</p>
      <table style="width:100%;border-collapse:collapse">${rows}</table>
      <p style="font-size:12px;color:#5b6b62;margin-top:14px">Fiecare bilet e valabil pentru o singură intrare. Biletul se va păstra pentru control.<br>${esc(club.name)} · CUI ${esc(club.cui)}${club.address ? ` · ${esc(club.address)}` : ""}</p>
      <p style="font-size:12px;color:#5b6b62">Bilete emise cu VreauBilet · aplicatii-utile.ro</p>
    </div></div>`;

  const first = tickets[0];
  const payload: Record<string, unknown> = {
    from: `${club.name.replace(/[<>"]/g, "").slice(0, 60)} prin VreauBilet <bilete@aplicatii-utile.ro>`,
    to: [email],
    subject: `${demo ? "[TEST] " : ""}${n === 1 ? "Biletul tău" : `Biletele tale (${n})`}: ${ev.name}`,
    html,
  };
  if (pdf) payload.attachments = [{ filename: `bilet-${first.serie}-${pad(first.nr, 6)}.pdf`, content: pdf }];
  const r = await fetch("https://api.resend.com/emails", {
    method: "POST", headers: { Authorization: `Bearer ${RESEND_KEY}`, "Content-Type": "application/json" }, body: JSON.stringify(payload),
  });
  if (!r.ok) { console.error("resend", r.status, await r.text()); return json({ error: "E-mailul nu a putut fi trimis. Încearcă din nou." }, 502); }

  const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  await sb.from("vb_tickets").update({ email, emailed_at: new Date().toISOString() }).in("id", tickets.map((t) => t.id));
  return json({ ok: true, sent: n });
});

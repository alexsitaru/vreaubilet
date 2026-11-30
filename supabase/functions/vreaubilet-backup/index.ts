// VreauBilet – backup săptămânal pe e-mail (duminică noaptea, pg_cron).
// Exportă toate tabelele vb_* în JSON, le comprimă (gzip) și le trimite administratorilor (vb_admins)
// ca atașament. Protejată cu tokenul din vb_private (k='backup_token').
import { createClient } from "jsr:@supabase/supabase-js@2";

const RESEND_KEY = Deno.env.get("RESEND_API_KEY") ?? "";
const TABLES = ["vb_clubs", "vb_venues", "vb_events", "vb_tickets", "vb_payments"];

async function all(sb: ReturnType<typeof createClient>, t: string) {
  const out: unknown[] = [];
  for (let from = 0; ; from += 1000) {
    const { data, error } = await sb.from(t).select("*").range(from, from + 999);
    if (error) throw new Error(`${t}: ${error.message}`);
    out.push(...(data ?? []));
    if (!data || data.length < 1000) break;
  }
  return out;
}
async function gzipB64(text: string) {
  const stream = new Blob([text]).stream().pipeThrough(new CompressionStream("gzip"));
  const buf = new Uint8Array(await new Response(stream).arrayBuffer());
  let bin = ""; for (let i = 0; i < buf.length; i += 0x8000) bin += String.fromCharCode(...buf.subarray(i, i + 0x8000));
  return { b64: btoa(bin), size: buf.length };
}

Deno.serve(async (req) => {
  const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  const { data: tok } = await sb.from("vb_private").select("v").eq("k", "backup_token").maybeSingle();
  if (!tok?.v || new URL(req.url).searchParams.get("t") !== tok.v) return new Response("nu", { status: 403 });
  if (!RESEND_KEY) return new Response("fără Resend", { status: 503 });

  const data: Record<string, unknown[]> = {};
  for (const t of TABLES) data[t] = await all(sb, t);
  const { data: admins } = await sb.from("vb_admins").select("user_id");
  const to: string[] = [];
  for (const a of admins ?? []) { const { data: u } = await sb.auth.admin.getUserById(a.user_id); if (u?.user?.email) to.push(u.user.email); }
  if (!to.length) return new Response("fără administratori");

  const zi = new Date().toLocaleDateString("sv-SE", { timeZone: "Europe/Bucharest" });
  const json = JSON.stringify({ app: "VreauBilet", generat: new Date().toISOString(), tabele: data });
  const gz = await gzipB64(json);
  const real = (data.vb_tickets as { demo: boolean }[]).filter((t) => !t.demo).length;
  const html = `<div style="font-family:Arial,sans-serif;max-width:540px;color:#12201a">
    <h2 style="color:#14502e">Backup VreauBilet – ${zi}</h2>
    <p>Atașat: toate datele VreauBilet (fișier JSON comprimat, ${(gz.size / 1024).toFixed(0)} KB).</p>
    <ul><li>Cluburi: ${data.vb_clubs.length}</li><li>Evenimente: ${data.vb_events.length}</li><li>Bilete reale: ${real}</li><li>Plăți: ${data.vb_payments.length}</li></ul>
    <p style="font-size:12px;color:#5b6b62">Păstrează e-mailul. Dacă s-ar pierde datele din Supabase, se pun la loc din acest fișier. Se trimite automat în fiecare duminică noaptea.</p></div>`;
  const r = await fetch("https://api.resend.com/emails", {
    method: "POST", headers: { Authorization: `Bearer ${RESEND_KEY}`, "Content-Type": "application/json" },
    body: JSON.stringify({ from: "VreauBilet <backup@aplicatii-utile.ro>", to, subject: `Backup VreauBilet ${zi}`, html,
      attachments: [{ filename: `vreaubilet-backup-${zi}.json.gz`, content: gz.b64 }] }),
  });
  if (!r.ok) { console.error("resend", r.status, await r.text()); return new Response("eroare e-mail", { status: 502 }); }
  return new Response(`ok ${to.length} destinatari, ${gz.size} bytes`);
});

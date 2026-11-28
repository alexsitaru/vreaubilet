# VreauBilet

Bilete pentru cluburi mici și medii, teatre și alte evenimente fără locuri numerotate — https://vreaubilet.aplicatii-utile.ro
Parte din aplicatii-utile.ro · ASE FOOTBALL MANAGEMENT SRL

## Etapa 1 (ce face acum)
- Cont club (e-mail + parolă), date club (CUI, prefixul seriei), stadion cu capacitate blocată și tribune.
- Evenimente cu cod (intră în serie: prefix + cod, ex. CSD14) și tribune cu preț și bilete puse la vânzare.
- Vânzare la casă: „Emite și tipărește” (imprimantă termică 80 mm), PDF.
- Invitații cu limită gratuită după capacitate (10% / 3% / 2%).
- Dublă numerotare: număr pe eveniment + număr general al clubului, fără goluri (se dau doar în baza de date, prin `vb_issue`).
- Poartă: cod de 6 cifre sau poză la QR; verde / roșu (deja folosit).
- Raport lunar cu taxa de emitere; desfășurător pe eveniment, descărcabil (CSV pentru Excel).

## Structură
- `public/` – aplicația (ce se publică pe site). Cloudflare Pages publică DOAR acest folder.
- `supabase/` – scripturile bazei de date (se rulează manual în Supabase → SQL Editor). NU se publică.

## Cloudflare Pages
- Framework preset: None
- Build command: (gol)
- Build output directory: `public`
- Domeniu: vreaubilet.aplicatii-utile.ro

## Administrare (din Supabase → Table Editor)
- Activare club (după contract): tabelul `vb_clubs`, coloana `status` → `activ`. Biletele demo ale clubului se șterg singure, iar numerotarea reală pornește de la 1. Dezactivare (ex. neplată): `status` → `demo`.
- Orice club nou pornește în `demo`: bilete de test „DEMO – NEVALABIL”, fără numerotare fiscală, maximum 30 pe eveniment.
- Deblocare capacitate: tabelul `vb_venues`, coloana `locked` → false, schimbi `capacity`, apoi `locked` → true.

## Documente pentru primărie (03_vreaubilet_primarie.sql)
Rulează `supabase/03_vreaubilet_primarie.sql` în SQL Editor (după 01 și 02; se poate rula de mai multe ori).
- Eveniment: locuri aprobate (plaja 000001 – N), viza primăriei, închiderea vânzării.
- Club: sediu, localitate, reprezentant, cota impozitului (opțional).
- Redeschiderea vânzării (doar admin): `update public.vb_events set closed_at = null where id = ...;`

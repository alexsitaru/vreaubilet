-- =====================================================================
-- VreauBilet – biletele pe e-mail (30.11.2026)
-- Se rulează DUPĂ 01–06. Se poate rula din nou fără probleme.
-- • vb_tickets.emailed_at: când a plecat ultima dată biletul pe e-mail.
-- • vb_ticket_public: pagina publică a biletului (linkul din e-mail),
--   găsit după evenimentul (cod lung, de neghicit) + codul de acces de 6 cifre.
-- =====================================================================
alter table public.vb_tickets add column if not exists emailed_at timestamptz;

create or replace function public.vb_ticket_public(p_event uuid, p_code text)
returns json language sql stable security definer set search_path = public
as $$
  select json_build_object(
    'ev', json_build_object('id', e.id, 'name', e.name, 'date', e.ev_date, 'time', e.ev_time),
    'club', json_build_object('name', c.name, 'cui', c.cui, 'address', c.address),
    'stadium', json_build_object('name', coalesce(v.name, '')),
    't', json_build_object('id', t.id, 'serie', t.serie, 'nr', t.nr, 'gen', t.gen, 'cat_name', t.cat_name, 'price', t.price,
                           'kind', t.kind, 'demo', t.demo, 'access_code', t.access_code, 'used_at', t.used_at, 'created_at', t.created_at))
  from vb_tickets t join vb_events e on e.id = t.event_id join vb_clubs c on c.id = t.club_id
  left join vb_venues v on v.club_id = c.id
  where t.event_id = p_event and t.access_code = p_code and t.kind <> 'anulat'
  limit 1
$$;
revoke all on function public.vb_ticket_public(uuid, text) from public;
grant execute on function public.vb_ticket_public(uuid, text) to anon, authenticated;

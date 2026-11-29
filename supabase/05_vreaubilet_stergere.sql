-- =====================================================================
-- VreauBilet – ștergerea unui eveniment (29.11.2026)
-- Se rulează DUPĂ 01–04. Se poate rula din nou fără probleme.
-- Se poate șterge doar un eveniment fără bilete reale (creat greșit sau de test);
-- biletele demo se șterg odată cu el. Evenimentele cu bilete reale rămân
-- (documente fiscale) și ajung în Arhivă.
-- =====================================================================
create or replace function public.vb_delete_event(p_event uuid)
returns void language plpgsql security definer set search_path = public
as $$
declare e vb_events%rowtype;
begin
  select ev.* into e from vb_events ev join vb_clubs c on c.id = ev.club_id
   where ev.id = p_event and c.owner = auth.uid() for update of ev;
  if not found then raise exception 'Nu ai acces la acest eveniment.'; end if;
  if exists (select 1 from vb_tickets where event_id = e.id and not demo) then
    raise exception 'Evenimentul are bilete emise și nu se poate șterge. Închide vânzarea; rămâne în Arhivă.';
  end if;
  delete from vb_tickets where event_id = e.id and demo;
  delete from vb_events where id = e.id;
  if found is not true then raise exception 'Evenimentul nu s-a putut șterge.'; end if;
end $$;
revoke all on function public.vb_delete_event(uuid) from public, anon;
grant execute on function public.vb_delete_event(uuid) to authenticated;

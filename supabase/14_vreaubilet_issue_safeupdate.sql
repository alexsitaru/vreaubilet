-- VreauBilet 14: reparație la emiterea biletelor cu loc (01.12.2026)
-- Prin aplicație, Supabase rulează cu extensia safeupdate, care refuză DELETE fără WHERE
-- („DELETE requires a WHERE clause”). vb_issue golea lista temporară de locuri libere cu „delete from _vb_free;”.
do $$
declare d text;
begin
  select pg_get_functiondef('public.vb_issue(uuid,text,text,integer,text,text,jsonb)'::regprocedure) into d;
  d := replace(d, 'delete from _vb_free;', 'delete from _vb_free where true;');
  execute d;
end $$;

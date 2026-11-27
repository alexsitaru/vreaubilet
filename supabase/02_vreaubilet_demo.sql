-- =====================================================================
-- VreauBilet – modul Demo (27.11.2026)
-- Se rulează DUPĂ 01_vreaubilet_baza.sql, în Supabase → SQL Editor → Run.
-- Se poate rula din nou fără probleme.
--
-- Orice club nou pornește în "demo": poate face tot, dar biletele sunt
-- de test ("DEMO – NEVALABIL"), fără numerotare fiscală, maximum 30 pe eveniment.
-- ACTIVARE (o face administratorul): Table Editor → vb_clubs → coloana
-- status → "activ". La activare, biletele demo ale clubului se șterg singure.
-- Dezactivare (ex. neplată): status → "demo".
-- =====================================================================

alter table public.vb_clubs add column if not exists status text not null default 'demo';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'vb_clubs_status_chk') then
    alter table public.vb_clubs add constraint vb_clubs_status_chk check (status in ('demo','activ'));
  end if;
end $$;

alter table public.vb_tickets add column if not exists demo boolean not null default false;

-- Numerotarea fiscală (unică) se aplică doar biletelor reale
alter table public.vb_tickets drop constraint if exists vb_tickets_event_id_nr_key;
alter table public.vb_tickets drop constraint if exists vb_tickets_club_id_gen_key;
create unique index if not exists vb_tickets_event_nr_real on public.vb_tickets(event_id, nr) where not demo;
create unique index if not exists vb_tickets_club_gen_real on public.vb_tickets(club_id, gen) where not demo;

-- Clubul nu își poate schimba singur statusul; la activare se șterg biletele demo
create or replace function public.vb_club_guard() returns trigger language plpgsql as $$
begin
  if auth.role() = 'authenticated' and coalesce(current_setting('vb.issuing', true), '') <> '1' then
    if new.gen_next <> old.gen_next then new.gen_next := old.gen_next; end if;
    if new.status <> old.status then new.status := old.status; end if;
    if new.prefix <> old.prefix and exists (select 1 from vb_tickets where club_id = old.id and not demo) then
      raise exception 'Prefixul seriei e folosit deja și nu se mai poate schimba.';
    end if;
  end if;
  return new;
end $$;

create or replace function public.vb_club_activated() returns trigger language plpgsql as $$
begin
  if old.status = 'demo' and new.status = 'activ' then
    delete from vb_tickets where club_id = new.id and demo;
  end if;
  return null;
end $$;
drop trigger if exists vb_club_activated on public.vb_clubs;
create trigger vb_club_activated after update of status on public.vb_clubs
  for each row execute function public.vb_club_activated();

-- Evenimentul: codul se blochează doar după primul bilet REAL
create or replace function public.vb_event_guard() returns trigger language plpgsql as $$
begin
  if auth.role() = 'authenticated' and coalesce(current_setting('vb.issuing', true), '') <> '1' then
    if tg_op = 'DELETE' then
      if exists (select 1 from vb_tickets where event_id = old.id and not demo) then
        raise exception 'Evenimentul are bilete emise și nu se poate șterge.';
      end if;
      delete from vb_tickets where event_id = old.id and demo;
      return old;
    end if;
    if new.nr_next <> old.nr_next then new.nr_next := old.nr_next; end if;
    if new.code <> old.code and exists (select 1 from vb_tickets where event_id = old.id and not demo) then
      raise exception 'Codul evenimentului e folosit deja în serie și nu se mai poate schimba.';
    end if;
  end if;
  return new;
end $$;

-- Emitere: în demo, bilete de test fără numerotare fiscală, maximum 30 pe eveniment
create or replace function public.vb_issue(
  p_event uuid, p_cat text, p_kind text, p_qty int, p_buyer text default '', p_email text default ''
) returns setof public.vb_tickets
language plpgsql security definer set search_path = public
as $$
declare
  c   vb_clubs%rowtype;
  e   vb_events%rowtype;
  cat jsonb;
  issued int;
  demo_n int := 0;
  is_demo boolean;
  i int;
  code text;
  v_name text; v_price numeric;
  ids uuid[] := '{}';
  new_id uuid;
begin
  if p_qty is null or p_qty < 1 or p_qty > 200 then raise exception 'Număr de bilete invalid.'; end if;
  if p_kind not in ('casa','invitatie') then raise exception 'Tip de bilet invalid.'; end if;

  select * into e from vb_events where id = p_event for update;
  if not found then raise exception 'Evenimentul nu există.'; end if;
  select * into c from vb_clubs where id = e.club_id and owner = auth.uid() for update;
  if not found then raise exception 'Nu ai acces la acest eveniment.'; end if;
  is_demo := (c.status <> 'activ');

  if is_demo then
    select count(*) into demo_n from vb_tickets where event_id = e.id and demo;
    if demo_n + p_qty > 30 then
      raise exception 'Cont Demo: maximum 30 de bilete de test pe eveniment (mai poți emite %). Pentru bilete reale, cere activarea contului.', greatest(30 - demo_n, 0);
    end if;
  end if;

  if p_kind = 'invitatie' then
    v_name := 'Invitație'; v_price := 0;
  else
    select x into cat from jsonb_array_elements(e.cats) x where x->>'id' = p_cat;
    if cat is null then raise exception 'Tribuna nu există.'; end if;
    select count(*) into issued from vb_tickets where event_id = e.id and cat_id = p_cat and demo = is_demo;
    if issued + p_qty > (cat->>'qty')::int then
      raise exception 'Mai sunt doar % bilete la %.', greatest((cat->>'qty')::int - issued, 0), cat->>'name';
    end if;
    v_name := cat->>'name'; v_price := coalesce((cat->>'price')::numeric, 0);
  end if;

  for i in 0 .. p_qty - 1 loop
    loop
      code := lpad((floor(random() * 900000) + 100000)::int::text, 6, '0');
      exit when not exists (select 1 from vb_tickets where event_id = e.id and access_code = code);
    end loop;
    insert into vb_tickets(event_id, club_id, serie, nr, gen, cat_id, cat_name, price, kind, buyer, email, access_code, demo)
    values (e.id, c.id,
            case when is_demo then 'DEMO' else c.prefix || e.code end,
            case when is_demo then demo_n + i + 1 else e.nr_next + i end,
            case when is_demo then 0 else c.gen_next + i end,
            case when p_kind = 'invitatie' then null else p_cat end, v_name, v_price, p_kind,
            coalesce(left(p_buyer, 120), ''), coalesce(left(p_email, 160), ''), code, is_demo)
    returning id into new_id;
    ids := ids || new_id;
  end loop;

  if not is_demo then
    perform set_config('vb.issuing', '1', true);   -- doar aici se pot mări contoarele
    update vb_events set nr_next = nr_next + p_qty where id = e.id;
    update vb_clubs  set gen_next = gen_next + p_qty where id = c.id;
    perform set_config('vb.issuing', '', true);
  end if;

  return query select * from vb_tickets where id = any(ids) order by nr;
end $$;

-- Poarta: arată și dacă biletul e de test
create or replace function public.vb_check(p_event uuid, p_code text)
returns json language plpgsql security definer set search_path = public
as $$
declare t vb_tickets%rowtype;
begin
  if not exists (select 1 from vb_events ev join vb_clubs c on c.id = ev.club_id
                 where ev.id = p_event and c.owner = auth.uid()) then
    return json_build_object('status','denied');
  end if;
  select * into t from vb_tickets where event_id = p_event and access_code = p_code for update;
  if not found then return json_build_object('status','missing'); end if;
  if t.kind = 'anulat' then return json_build_object('status','void','serie',t.serie,'nr',t.nr); end if;
  if t.used_at is not null then
    return json_build_object('status','used','used_at',t.used_at,'serie',t.serie,'nr',t.nr,'cat',t.cat_name,'demo',t.demo);
  end if;
  update vb_tickets set used_at = now() where id = t.id;
  return json_build_object('status','ok','serie',t.serie,'nr',t.nr,'cat',t.cat_name,'kind',t.kind,'demo',t.demo);
end $$;

grant execute on function public.vb_issue(uuid, text, text, int, text, text) to authenticated;
grant execute on function public.vb_check(uuid, text) to authenticated;

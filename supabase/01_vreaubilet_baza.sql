-- =====================================================================
-- VreauBilet – etapa 1: baza de date
-- Se rulează în Supabase → SQL Editor → New query → Run.
-- Se poate rula din nou fără probleme (nu șterge date).
-- Folosește proiectul Supabase comun aplicatii-utile.ro.
-- =====================================================================

create extension if not exists pgcrypto;

-- 1) Clubul / organizatorul (un cont = un club, în etapa 1)
create table if not exists public.vb_clubs (
  id         uuid primary key default gen_random_uuid(),
  owner      uuid not null unique references auth.users(id) on delete cascade,
  name       text not null,
  cui        text not null default '',
  prefix     text not null,                       -- prefixul seriei, ex. CSD
  slug       text unique,                         -- pentru linkul public, ex. cs-drobeta
  gen_next   bigint not null default 1,           -- următorul număr general (continuu)
  fee_mode   text not null default 'club',        -- cine plătește taxa de emitere online: club / spectator
  created_at timestamptz not null default now()
);

-- 2) Stadionul / sala (unul pe club în etapa 1)
create table if not exists public.vb_venues (
  id         uuid primary key default gen_random_uuid(),
  club_id    uuid not null unique references public.vb_clubs(id) on delete cascade,
  name       text not null,
  capacity   int  not null check (capacity > 0),
  locked     boolean not null default true,       -- capacitatea se blochează după salvare
  sectors    jsonb not null default '[]'::jsonb,  -- [{name, qty}] tribunele
  updated_at timestamptz not null default now()
);

-- 3) Evenimente
create table if not exists public.vb_events (
  id         uuid primary key default gen_random_uuid(),
  club_id    uuid not null references public.vb_clubs(id) on delete cascade,
  code       text not null,                       -- intră în serie: prefix + cod, ex. CSD14
  name       text not null,
  ev_date    date,
  ev_time    text,
  cats       jsonb not null default '[]'::jsonb,  -- [{id, name, price, qty}]
  nr_next    int not null default 1,              -- următorul număr pe eveniment
  created_at timestamptz not null default now(),
  unique (club_id, code)
);

-- 4) Bilete (se creează DOAR prin funcția vb_issue, ca numerele să nu se repete și să nu sară)
create table if not exists public.vb_tickets (
  id          uuid primary key default gen_random_uuid(),
  event_id    uuid not null references public.vb_events(id) on delete restrict,
  club_id     uuid not null references public.vb_clubs(id) on delete cascade,
  serie       text not null,
  nr          int  not null,
  gen         bigint not null,
  cat_id      text,
  cat_name    text not null,
  price       numeric(10,2) not null default 0,
  fee         numeric(10,2) not null default 0,
  kind        text not null check (kind in ('casa','online','invitatie','anulat')),
  buyer       text not null default '',
  email       text not null default '',
  access_code text not null,
  created_at  timestamptz not null default now(),
  used_at     timestamptz,
  unique (event_id, nr),
  unique (club_id, gen),
  unique (event_id, access_code)
);
create index if not exists vb_tickets_event_idx on public.vb_tickets(event_id);

-- ---------------------------------------------------------------------
-- Reguli de acces: fiecare club vede și modifică doar ale lui
-- ---------------------------------------------------------------------
alter table public.vb_clubs   enable row level security;
alter table public.vb_venues  enable row level security;
alter table public.vb_events  enable row level security;
alter table public.vb_tickets enable row level security;

create or replace function public.vb_my_club()
returns uuid language sql stable security definer set search_path = public
as $$ select id from vb_clubs where owner = auth.uid() $$;

drop policy if exists "vb club - al tau" on public.vb_clubs;
create policy "vb club - al tau" on public.vb_clubs for select using (owner = auth.uid());
drop policy if exists "vb club - creezi" on public.vb_clubs;
create policy "vb club - creezi" on public.vb_clubs for insert with check (owner = auth.uid());
drop policy if exists "vb club - modifici" on public.vb_clubs;
create policy "vb club - modifici" on public.vb_clubs for update using (owner = auth.uid()) with check (owner = auth.uid());

drop policy if exists "vb stadion - al tau" on public.vb_venues;
create policy "vb stadion - al tau" on public.vb_venues for all
  using (club_id = public.vb_my_club()) with check (club_id = public.vb_my_club());

drop policy if exists "vb evenimente - ale tale" on public.vb_events;
create policy "vb evenimente - ale tale" on public.vb_events for all
  using (club_id = public.vb_my_club()) with check (club_id = public.vb_my_club());

drop policy if exists "vb bilete - citesti ale tale" on public.vb_tickets;
create policy "vb bilete - citesti ale tale" on public.vb_tickets for select using (club_id = public.vb_my_club());
-- Fără insert / update / delete direct: biletele se emit și se verifică doar prin funcțiile de mai jos.

-- ---------------------------------------------------------------------
-- Protecții
-- ---------------------------------------------------------------------
-- Capacitatea blocată nu se poate schimba din aplicație (doar administratorul, din Table Editor)
create or replace function public.vb_venue_guard() returns trigger language plpgsql as $$
begin
  if tg_op = 'UPDATE' and old.locked and new.capacity <> old.capacity and auth.role() = 'authenticated' then
    raise exception 'Capacitatea e blocată. O poate schimba doar administratorul VreauBilet.';
  end if;
  if tg_op = 'UPDATE' and old.locked and not new.locked and auth.role() = 'authenticated' then
    raise exception 'Capacitatea e blocată. O poate debloca doar administratorul VreauBilet.';
  end if;
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists vb_venue_guard on public.vb_venues;
create trigger vb_venue_guard before update on public.vb_venues for each row execute function public.vb_venue_guard();

-- Prefixul și contorul general nu se schimbă din aplicație după primul bilet
create or replace function public.vb_club_guard() returns trigger language plpgsql as $$
begin
  if auth.role() = 'authenticated' and coalesce(current_setting('vb.issuing', true), '') <> '1' then
    if new.gen_next <> old.gen_next then new.gen_next := old.gen_next; end if;
    if new.prefix <> old.prefix and exists (select 1 from vb_tickets where club_id = old.id) then
      raise exception 'Prefixul seriei e folosit deja și nu se mai poate schimba.';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists vb_club_guard on public.vb_clubs;
create trigger vb_club_guard before update on public.vb_clubs for each row execute function public.vb_club_guard();

-- Codul evenimentului nu se schimbă după primul bilet; contorul nu se atinge din aplicație;
-- un eveniment cu bilete nu se șterge
create or replace function public.vb_event_guard() returns trigger language plpgsql as $$
begin
  if auth.role() = 'authenticated' and coalesce(current_setting('vb.issuing', true), '') <> '1' then
    if tg_op = 'DELETE' then
      if exists (select 1 from vb_tickets where event_id = old.id) then
        raise exception 'Evenimentul are bilete emise și nu se poate șterge.';
      end if;
      return old;
    end if;
    if new.nr_next <> old.nr_next then new.nr_next := old.nr_next; end if;
    if new.code <> old.code and exists (select 1 from vb_tickets where event_id = old.id) then
      raise exception 'Codul evenimentului e folosit deja în serie și nu se mai poate schimba.';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists vb_event_guard on public.vb_events;
create trigger vb_event_guard before update or delete on public.vb_events for each row execute function public.vb_event_guard();

-- ---------------------------------------------------------------------
-- Emitere bilete: numerotare pe eveniment + număr general, fără goluri
-- ---------------------------------------------------------------------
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

  if p_kind = 'invitatie' then
    v_name := 'Invitație'; v_price := 0;
  else
    select x into cat from jsonb_array_elements(e.cats) x where x->>'id' = p_cat;
    if cat is null then raise exception 'Tribuna nu există.'; end if;
    select count(*) into issued from vb_tickets where event_id = e.id and cat_id = p_cat;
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
    insert into vb_tickets(event_id, club_id, serie, nr, gen, cat_id, cat_name, price, kind, buyer, email, access_code)
    values (e.id, c.id, c.prefix || e.code, e.nr_next + i, c.gen_next + i,
            case when p_kind = 'invitatie' then null else p_cat end, v_name, v_price, p_kind,
            coalesce(left(p_buyer, 120), ''), coalesce(left(p_email, 160), ''), code)
    returning id into new_id;
    ids := ids || new_id;
  end loop;

  perform set_config('vb.issuing', '1', true);   -- doar aici se pot mări contoarele
  update vb_events set nr_next = nr_next + p_qty where id = e.id;
  update vb_clubs  set gen_next = gen_next + p_qty where id = c.id;
  perform set_config('vb.issuing', '', true);

  return query select * from vb_tickets where id = any(ids) order by nr;
end $$;

-- ---------------------------------------------------------------------
-- Verificare la poartă
-- ---------------------------------------------------------------------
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
    return json_build_object('status','used','used_at',t.used_at,'serie',t.serie,'nr',t.nr,'cat',t.cat_name);
  end if;
  update vb_tickets set used_at = now() where id = t.id;
  return json_build_object('status','ok','serie',t.serie,'nr',t.nr,'cat',t.cat_name,'kind',t.kind);
end $$;

-- ---------------------------------------------------------------------
-- Permisiuni
-- ---------------------------------------------------------------------
grant usage on schema public to anon, authenticated;
grant select, insert, update on public.vb_clubs  to authenticated;
grant select, insert, update on public.vb_venues to authenticated;
grant select, insert, update, delete on public.vb_events to authenticated;
grant select on public.vb_tickets to authenticated;
grant execute on function public.vb_my_club() to authenticated;
grant execute on function public.vb_issue(uuid, text, text, int, text, text) to authenticated;
grant execute on function public.vb_check(uuid, text) to authenticated;
revoke execute on function public.vb_issue(uuid, text, text, int, text, text) from anon;
revoke execute on function public.vb_check(uuid, text) from anon;

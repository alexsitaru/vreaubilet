-- =====================================================================
-- VreauBilet – administrare: situația lunară, status „blocat” (28.11.2026)
-- Se rulează DUPĂ 01, 02, 03. Se poate rula din nou fără probleme.
--
-- • Taxa de emitere: primele 500 de bilete din lună × 1 leu, restul × 0,50 lei.
-- • Status club: demo / activ / blocat. „Blocat” (ex. neplată): nu mai poate
--   crea evenimente noi; evenimentele existente, vânzarea la ele și poarta merg.
-- • Administratorii (tabelul vb_admins) văd în aplicație ecranul „Admin”.
--   Adăugare administrator: insert into public.vb_admins(user_id)
--     select id from auth.users where email = 'adresa@exemplu.ro';
-- =====================================================================

alter table public.vb_clubs drop constraint if exists vb_clubs_status_chk;
alter table public.vb_clubs add constraint vb_clubs_status_chk check (status in ('demo','activ','blocat'));

create table if not exists public.vb_admins (user_id uuid primary key references auth.users(id) on delete cascade);
alter table public.vb_admins enable row level security;
revoke all on public.vb_admins from anon, authenticated;

create or replace function public.vb_is_admin() returns boolean
language sql stable security definer set search_path = public
as $$ select exists (select 1 from vb_admins where user_id = auth.uid()) $$;

create or replace function public.vb_fee(n int) returns numeric language sql immutable
as $$ select least(n, 500) * 1.0 + greatest(n - 500, 0) * 0.5 $$;

create or replace function public.vb_free_inv(cap int) returns int language sql immutable
as $$ select floor(least(cap,1000)*0.10 + greatest(0, least(cap,5000)-1000)*0.03 + greatest(0, cap-5000)*0.02)::int $$;

-- Club blocat: nu poate crea evenimente noi
create or replace function public.vb_event_block() returns trigger language plpgsql as $$
begin
  if auth.role() = 'authenticated' and exists (select 1 from vb_clubs where id = new.club_id and status = 'blocat') then
    raise exception 'Contul clubului e blocat (factură neplătită). Nu poți crea evenimente noi; evenimentele existente merg în continuare. Contactează VreauBilet.';
  end if;
  return new;
end $$;
drop trigger if exists vb_event_block on public.vb_events;
create trigger vb_event_block before insert on public.vb_events for each row execute function public.vb_event_block();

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
  real_n int := 0;
  lim int;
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
  if e.closed_at is not null then raise exception 'Vânzarea la acest eveniment e închisă.'; end if;
  is_demo := (c.status = 'demo');   -- „blocat” emite în continuare bilete reale la evenimentele existente

  if is_demo then
    select count(*) into demo_n from vb_tickets where event_id = e.id and demo;
    if demo_n + p_qty > 30 then
      raise exception 'Cont Demo: maximum 30 de bilete de test pe eveniment (mai poți emite %). Pentru bilete reale, cere activarea contului.', greatest(30 - demo_n, 0);
    end if;
  else
    select count(*) into real_n from vb_tickets where event_id = e.id and not demo;
    select coalesce(e.approved_seats, v.capacity) into lim from vb_venues v where v.club_id = c.id;
    if lim is not null and real_n + p_qty > lim then
      raise exception 'Ai ajuns la limita locurilor aprobate (%). Mai poți emite %.', lim, greatest(lim - real_n, 0);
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
    perform set_config('vb.issuing', '1', true);
    update vb_events set nr_next = nr_next + p_qty where id = e.id;
    update vb_clubs  set gen_next = gen_next + p_qty where id = c.id;
    perform set_config('vb.issuing', '', true);
  end if;

  return query select * from vb_tickets where id = any(ids) order by nr;
end $$;


grant execute on function public.vb_issue(uuid, text, text, int, text, text) to authenticated;

-- Situația lunară a tuturor cluburilor (doar administratori). p_month = 'AAAA-LL'
create or replace function public.vb_admin_month(p_month text)
returns table(club_id uuid, club text, cui text, email text, status text, casa int, online int, gratuite int, peste_limita int, taxabile int, taxa numeric)
language plpgsql stable security definer set search_path = public
as $$
declare d1 timestamptz; d2 timestamptz;
begin
  if not vb_is_admin() then raise exception 'Doar pentru administratori.'; end if;
  d1 := (p_month || '-01')::date::timestamptz;
  d2 := ((p_month || '-01')::date + interval '1 month')::timestamptz;
  return query
  with inv as (
    select t.club_id, t.created_at,
           row_number() over (partition by t.event_id order by t.gen) as rk,
           vb_free_inv(coalesce(e.approved_seats, v.capacity, 0)) as lim
    from vb_tickets t join vb_events e on e.id = t.event_id left join vb_venues v on v.club_id = t.club_id
    where t.kind = 'invitatie' and not t.demo
  ), agg as (
    select c.id,
      (select count(*) from vb_tickets t where t.club_id = c.id and not t.demo and t.kind = 'casa'   and t.created_at >= d1 and t.created_at < d2)::int as casa,
      (select count(*) from vb_tickets t where t.club_id = c.id and not t.demo and t.kind = 'online' and t.created_at >= d1 and t.created_at < d2)::int as online,
      (select count(*) from inv i where i.club_id = c.id and i.created_at >= d1 and i.created_at < d2)::int as gratuite,
      (select count(*) from inv i where i.club_id = c.id and i.rk > i.lim and i.created_at >= d1 and i.created_at < d2)::int as peste
    from vb_clubs c
  )
  select c.id, c.name, c.cui, u.email::text, c.status, a.casa, a.online, a.gratuite, a.peste,
         a.casa + a.online + a.peste, vb_fee(a.casa + a.online + a.peste)
  from vb_clubs c join agg a on a.id = c.id left join auth.users u on u.id = c.owner
  order by (a.casa + a.online + a.peste) desc, c.name;
end $$;

-- Schimbarea statusului unui club (doar administratori)
create or replace function public.vb_admin_set_status(p_club uuid, p_status text)
returns text language plpgsql security definer set search_path = public
as $$
begin
  if not vb_is_admin() then raise exception 'Doar pentru administratori.'; end if;
  if p_status not in ('demo','activ','blocat') then raise exception 'Status invalid.'; end if;
  perform set_config('vb.issuing', '1', true);
  update vb_clubs set status = p_status where id = p_club;
  perform set_config('vb.issuing', '', true);
  return p_status;
end $$;

revoke all on function public.vb_admin_month(text) from public, anon;
revoke all on function public.vb_admin_set_status(uuid, text) from public, anon;
grant execute on function public.vb_is_admin() to authenticated;
grant execute on function public.vb_admin_month(text) to authenticated;
grant execute on function public.vb_admin_set_status(uuid, text) to authenticated;

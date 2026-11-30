-- =====================================================================
-- VreauBilet – plata lunară a taxei de emitere (30.11.2026)
-- Se rulează DUPĂ 01–05. Se poate rula din nou fără probleme.
-- • Clubul vede în „Raport lunar” lunile încheiate de plată și plătește cu cardul
--   (plată unică, pornită de el, fără card salvat) sau prin transfer bancar.
-- • Plata cu cardul se marchează singură (funcțiile vreaubilet-plata și
--   vreaubilet-stripe-webhook); transferul îl marchează administratorul în „Admin”.
-- =====================================================================

create table if not exists public.vb_payments (
  club_id    uuid not null references public.vb_clubs(id) on delete cascade,
  month      text not null check (month ~ '^\d{4}-\d{2}$'),
  amount     numeric not null default 0,
  tickets    int not null default 0,
  method     text not null check (method in ('card','transfer')),
  stripe_session_id text unique,
  email      text not null default '',
  paid_at    timestamptz not null default now(),
  primary key (club_id, month)
);
alter table public.vb_payments enable row level security;
drop policy if exists "vb plati - citesti ale tale" on public.vb_payments;
create policy "vb plati - citesti ale tale" on public.vb_payments for select using (club_id = public.vb_my_club());
revoke insert, update, delete on public.vb_payments from anon, authenticated;
grant select on public.vb_payments to authenticated;

-- Calculul unei luni pentru un club (ora României)
create or replace function public.vb_club_month(p_club uuid, p_month text)
returns table(casa int, online int, gratuite int, peste_limita int, taxabile int, taxa numeric)
language plpgsql stable security definer set search_path = public
as $$
declare d1 timestamptz; d2 timestamptz; c int; o int; g int; p int;
begin
  d1 := ((p_month || '-01')::date)::timestamp at time zone 'Europe/Bucharest';
  d2 := (((p_month || '-01')::date + interval '1 month')::date)::timestamp at time zone 'Europe/Bucharest';
  select count(*) into c from vb_tickets t where t.club_id = p_club and not t.demo and t.kind = 'casa'   and t.created_at >= d1 and t.created_at < d2;
  select count(*) into o from vb_tickets t where t.club_id = p_club and not t.demo and t.kind = 'online' and t.created_at >= d1 and t.created_at < d2;
  select count(*), count(*) filter (where i.rk > i.lim) into g, p from (
    select t.created_at,
           row_number() over (partition by t.event_id order by t.gen) as rk,
           vb_free_inv(coalesce(e.approved_seats, v.capacity, 0)) as lim
    from vb_tickets t join vb_events e on e.id = t.event_id left join vb_venues v on v.club_id = t.club_id
    where t.club_id = p_club and t.kind = 'invitatie' and not t.demo) i
   where i.created_at >= d1 and i.created_at < d2;
  return query select c, o, g, p, c + o + p, vb_fee(c + o + p);
end $$;
revoke all on function public.vb_club_month(uuid, text) from public, anon, authenticated;

-- Lunile clubului (ultimele 12 încheiate + luna curentă), cu suma și dacă e plătită
create or replace function public.vb_my_dues()
returns table(month text, taxabile int, taxa numeric, platit boolean, paid_at timestamptz, method text, incheiata boolean)
language plpgsql stable security definer set search_path = public
as $$
declare cid uuid := vb_my_club(); m text; i int; cur text := to_char(now() at time zone 'Europe/Bucharest', 'YYYY-MM'); r record; pay vb_payments%rowtype;
begin
  if cid is null then return; end if;
  for i in 0..12 loop
    m := to_char((date_trunc('month', now() at time zone 'Europe/Bucharest') - make_interval(months => i))::date, 'YYYY-MM');
    select * into r from vb_club_month(cid, m);
    select * into pay from vb_payments p where p.club_id = cid and p.month = m;
    if r.taxa > 0 or pay.club_id is not null then
      month := m; taxabile := r.taxabile; taxa := r.taxa; platit := pay.club_id is not null;
      paid_at := pay.paid_at; method := pay.method; incheiata := (m < cur);
      return next;
    end if;
  end loop;
end $$;
grant execute on function public.vb_my_dues() to authenticated;

-- Situația lunară (admin) – acum și cu plata
drop function if exists public.vb_admin_month(text);
create or replace function public.vb_admin_month(p_month text)
returns table(club_id uuid, club text, cui text, email text, status text, casa int, online int, gratuite int, peste_limita int, taxabile int, taxa numeric, platit boolean, metoda text, platit_la timestamptz)
language plpgsql stable security definer set search_path = public
as $$
begin
  if not vb_is_admin() then raise exception 'Doar pentru administratori.'; end if;
  return query
  select c.id, c.name, c.cui, u.email::text, c.status, m.casa, m.online, m.gratuite, m.peste_limita, m.taxabile, m.taxa,
         p.club_id is not null, p.method, p.paid_at
  from vb_clubs c cross join lateral vb_club_month(c.id, p_month) m
  left join auth.users u on u.id = c.owner
  left join vb_payments p on p.club_id = c.id and p.month = p_month
  order by m.taxabile desc, c.name;
end $$;
revoke all on function public.vb_admin_month(text) from public, anon;
grant execute on function public.vb_admin_month(text) to authenticated;

-- Admin: marchează plătit prin transfer / anulează marcajul
create or replace function public.vb_admin_mark_paid(p_club uuid, p_month text, p_paid boolean)
returns boolean language plpgsql security definer set search_path = public
as $$
declare r record;
begin
  if not vb_is_admin() then raise exception 'Doar pentru administratori.'; end if;
  if p_paid then
    select * into r from vb_club_month(p_club, p_month);
    insert into vb_payments(club_id, month, amount, tickets, method)
    values (p_club, p_month, r.taxa, r.taxabile, 'transfer') on conflict (club_id, month) do nothing;
  else
    delete from vb_payments where club_id = p_club and month = p_month and method = 'transfer';
  end if;
  return p_paid;
end $$;
revoke all on function public.vb_admin_mark_paid(uuid, text, boolean) from public, anon;
grant execute on function public.vb_admin_mark_paid(uuid, text, boolean) to authenticated;

-- Folosit doar de funcția de confirmare Stripe (cheia de serviciu)
create or replace function public.vb_pay_record(p_club uuid, p_month text, p_amount_bani int, p_session text, p_email text)
returns text language plpgsql security definer set search_path = public
as $$
declare r record;
begin
  if exists (select 1 from vb_payments where stripe_session_id = p_session) then return 'deja'; end if;
  select * into r from vb_club_month(p_club, p_month);
  insert into vb_payments(club_id, month, amount, tickets, method, stripe_session_id, email)
  values (p_club, p_month, p_amount_bani / 100.0, r.taxabile, 'card', p_session, coalesce(p_email, ''))
  on conflict (club_id, month) do nothing;
  return 'ok';
end $$;
revoke all on function public.vb_pay_record(uuid, text, int, text, text) from public, anon, authenticated;

-- Funcțiile interne le poate folosi doar serverul (cheia de serviciu)
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.vb_club_month(uuid, text) to service_role';
    execute 'grant execute on function public.vb_pay_record(uuid, text, int, text, text) to service_role';
    execute 'grant select on public.vb_clubs to service_role';
  end if;
end $$;

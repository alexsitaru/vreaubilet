-- =====================================================================
-- VreauBilet – documente pentru primărie (28.11.2026)
-- Se rulează DUPĂ 01 și 02, în Supabase → SQL Editor → Run.
-- Se poate rula din nou fără probleme.
--
-- Ce adaugă:
--  • la eveniment: "locuri aprobate pentru vânzare" (plaja de numere declarată
--    la primărie: 000001 – locuri aprobate), nr./data vizei primăriei și
--    închiderea vânzării (după închidere nu se mai emit bilete, iar numerele
--    neemise intră în procesul-verbal de anulare);
--  • la club: sediul, localitatea (primăria), reprezentantul legal și cota
--    impozitului pe spectacole (opțional, doar pentru estimarea din raport).
-- =====================================================================

alter table public.vb_events add column if not exists approved_seats int;
alter table public.vb_events add column if not exists viza text not null default '';
alter table public.vb_events add column if not exists closed_at timestamptz;

alter table public.vb_clubs add column if not exists address text not null default '';
alter table public.vb_clubs add column if not exists town text not null default '';
alter table public.vb_clubs add column if not exists rep text not null default '';
alter table public.vb_clubs add column if not exists tax_rate numeric;

-- Evenimentul: reguli pentru locuri aprobate și închiderea vânzării
create or replace function public.vb_event_guard() returns trigger language plpgsql as $$
declare
  real_n int;
  cap int;
begin
  if auth.role() = 'authenticated' and coalesce(current_setting('vb.issuing', true), '') <> '1' then
    if tg_op = 'DELETE' then
      if exists (select 1 from vb_tickets where event_id = old.id and not demo) then
        raise exception 'Evenimentul are bilete emise și nu se poate șterge.';
      end if;
      delete from vb_tickets where event_id = old.id and demo;
      return old;
    end if;
    if tg_op = 'INSERT' then
      new.closed_at := null;
      if new.approved_seats is not null then
        select capacity into cap from vb_venues where club_id = new.club_id;
        if new.approved_seats < 1 or (cap is not null and new.approved_seats > cap) then
          raise exception 'Locurile aprobate trebuie să fie între 1 și capacitatea stadionului.';
        end if;
      end if;
      return new;
    end if;
    -- UPDATE
    if new.nr_next <> old.nr_next then new.nr_next := old.nr_next; end if;
    select count(*) into real_n from vb_tickets where event_id = old.id and not demo;
    if new.code <> old.code and real_n > 0 then
      raise exception 'Codul evenimentului e folosit deja în serie și nu se mai poate schimba.';
    end if;
    if old.closed_at is not null then
      if new.closed_at is distinct from old.closed_at then
        raise exception 'Vânzarea e închisă. Redeschiderea o poate face doar administratorul VreauBilet.';
      end if;
      if new.approved_seats is distinct from old.approved_seats or new.cats::text <> old.cats::text then
        raise exception 'Vânzarea e închisă: locurile și tribunele nu se mai modifică.';
      end if;
    end if;
    if new.closed_at is not null and old.closed_at is null then
      new.closed_at := now();
    end if;
    if new.approved_seats is distinct from old.approved_seats then
      if new.approved_seats is null then
        raise exception 'Pune numărul de locuri aprobate.';
      end if;
      select capacity into cap from vb_venues where club_id = old.club_id;
      if new.approved_seats < greatest(real_n, 1) or (cap is not null and new.approved_seats > cap) then
        raise exception 'Locurile aprobate trebuie să fie între % (bilete deja emise) și capacitatea stadionului.', greatest(real_n, 1);
      end if;
    end if;
  end if;
  return new;
end $$;

drop trigger if exists vb_event_guard on public.vb_events;
create trigger vb_event_guard before insert or update or delete on public.vb_events
  for each row execute function public.vb_event_guard();

-- Emitere: respectă locurile aprobate și închiderea vânzării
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
  is_demo := (c.status <> 'activ');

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

-- ADMIN: redeschiderea vânzării unui eveniment (doar din SQL Editor):
--   update public.vb_events set closed_at = null where id = '...';

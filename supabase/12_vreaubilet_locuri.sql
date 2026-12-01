-- =====================================================================
-- VreauBilet – locuri numerotate (rând și loc) pe tribune (01.12.2026)
-- • Tribuna (vb_venues.sectors[]) poate avea: seated=true, rows, perRow, rowSizes[] (opțional,
--   locuri pe fiecare rând), blocked[] ("rând-loc" indisponibile).
-- • Categoria evenimentului (vb_events.cats[]) are "sec" = numele tribunei de care ține.
-- • Biletul primește seat_sector / seat_row / seat_no. Un loc nu se poate vinde de două ori.
-- • vb_issue: p_seats (opțional) = locurile alese [{"r":7,"s":12},...]; fără el, alocare automată
--   (locuri alăturate, cât mai în față și cât mai la mijlocul rândului).
-- =====================================================================
alter table public.vb_tickets add column if not exists seat_sector text;
alter table public.vb_tickets add column if not exists seat_row int;
alter table public.vb_tickets add column if not exists seat_no int;
create unique index if not exists vb_tickets_seat_unic on public.vb_tickets (event_id, seat_sector, seat_row, seat_no, demo)
  where seat_row is not null and kind <> 'anulat';

-- Dispunerea locurilor unei tribune: (rând, loc) disponibile
create or replace function public.vb_sector_seats(p_sec jsonb)
returns table(r int, s int) language plpgsql immutable as $$
declare n int; i int; j int; sz int; blk text[];
begin
  if p_sec is null or coalesce((p_sec->>'seated')::boolean, false) is not true then return; end if;
  n := coalesce((p_sec->>'rows')::int, 0);
  blk := coalesce(array(select jsonb_array_elements_text(coalesce(p_sec->'blocked', '[]'::jsonb))), '{}');
  for i in 1..n loop
    sz := coalesce((p_sec->'rowSizes'->>(i - 1))::int, (p_sec->>'perRow')::int, 0);
    for j in 1..sz loop
      if not ((i || '-' || j) = any(blk)) then r := i; s := j; return next; end if;
    end loop;
  end loop;
end $$;

drop function if exists public.vb_issue(uuid, text, text, int, text, text);
create or replace function public.vb_issue(
  p_event uuid, p_cat text, p_kind text, p_qty int, p_buyer text default '', p_email text default '', p_seats jsonb default null
) returns setof public.vb_tickets
language plpgsql security definer set search_path = public
as $$
declare
  c   vb_clubs%rowtype;
  e   vb_events%rowtype;
  cat jsonb;
  sec jsonb;
  sec_name text;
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
  seat_r int[] := '{}';
  seat_s int[] := '{}';
  rr record; run_start int; run_len int; best_r int; best_s int; best_d numeric; prev int; mid numeric; k int; sz int;
begin
  if p_qty is null or p_qty < 1 or p_qty > 200 then raise exception 'Număr de bilete invalid.'; end if;
  if p_kind not in ('casa','invitatie') then raise exception 'Tip de bilet invalid.'; end if;

  select * into e from vb_events where id = p_event for update;
  if not found then raise exception 'Evenimentul nu există.'; end if;
  select * into c from vb_clubs where id = e.club_id and owner = auth.uid() for update;
  if not found then raise exception 'Nu ai acces la acest eveniment.'; end if;
  if e.closed_at is not null then raise exception 'Vânzarea la acest eveniment e închisă.'; end if;
  is_demo := (c.status = 'demo');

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

  -- categoria (la invitații: categoria aleasă dă tribuna, dacă e dată)
  if p_cat is not null then
    select x into cat from jsonb_array_elements(e.cats) x where x->>'id' = p_cat;
  end if;
  if p_kind = 'invitatie' then
    v_name := 'Invitație'; v_price := 0;
  else
    if cat is null then raise exception 'Tribuna nu există.'; end if;
    select count(*) into issued from vb_tickets where event_id = e.id and cat_id = p_cat and demo = is_demo and kind <> 'anulat';
    if issued + p_qty > (cat->>'qty')::int then
      raise exception 'Mai sunt doar % bilete la %.', greatest((cat->>'qty')::int - issued, 0), cat->>'name';
    end if;
    v_name := cat->>'name'; v_price := coalesce((cat->>'price')::numeric, 0);
  end if;

  -- locuri numerotate
  sec_name := coalesce(nullif(cat->>'sec', ''), cat->>'name');
  if sec_name is not null then
    select x into sec from vb_venues v, jsonb_array_elements(v.sectors) x where v.club_id = c.id and x->>'name' = sec_name;
    if sec is null or coalesce((sec->>'seated')::boolean, false) is not true then sec_name := null; end if;
  end if;
  if sec_name is not null then
    create temp table if not exists _vb_free(r int, s int) on commit drop;
    delete from _vb_free where true;  -- Supabase (safeupdate) refuză DELETE fără WHERE
    insert into _vb_free
      select l.r, l.s from vb_sector_seats(sec) l
      where not exists (select 1 from vb_tickets t where t.event_id = e.id and t.seat_sector = sec_name
                        and t.seat_row = l.r and t.seat_no = l.s and t.demo = is_demo and t.kind <> 'anulat');
    if p_seats is not null and jsonb_typeof(p_seats) = 'array' and jsonb_array_length(p_seats) > 0 then
      if jsonb_array_length(p_seats) <> p_qty then raise exception 'Ai ales % locuri pentru % bilete.', jsonb_array_length(p_seats), p_qty; end if;
      for rr in select (x->>'r')::int as r, (x->>'s')::int as s from jsonb_array_elements(p_seats) x loop
        if not exists (select 1 from _vb_free f where f.r = rr.r and f.s = rr.s) then
          raise exception 'Locul rândul %, locul % nu mai e liber. Alege altul.', rr.r, rr.s;
        end if;
        if rr.r = any(seat_r) and exists (select 1 from generate_subscripts(seat_r,1) g where seat_r[g] = rr.r and seat_s[g] = rr.s) then
          raise exception 'Același loc ales de două ori.';
        end if;
        seat_r := seat_r || rr.r; seat_s := seat_s || rr.s;
      end loop;
    else
      -- automat: locuri alăturate, rândurile din față întâi, cât mai la mijloc
      best_r := null;
      for rr in select distinct f.r from _vb_free f order by f.r loop
        sz := coalesce((sec->'rowSizes'->>(rr.r - 1))::int, (sec->>'perRow')::int, 0);
        mid := (sz + 1) / 2.0; prev := -9; run_len := 0; run_start := 0;
        for k in select f.s from _vb_free f where f.r = rr.r order by f.s loop
          if k = prev + 1 then run_len := run_len + 1; else run_start := k; run_len := 1; end if;
          prev := k;
          if run_len >= p_qty then
            if best_r is null or abs((k - p_qty + 1 + k) / 2.0 - mid) < best_d then
              best_r := rr.r; best_s := k - p_qty + 1; best_d := abs((k - p_qty + 1 + k) / 2.0 - mid);
            end if;
          end if;
        end loop;
        exit when best_r is not null;
      end loop;
      if best_r is not null then
        for k in 0 .. p_qty - 1 loop seat_r := seat_r || best_r; seat_s := seat_s || (best_s + k); end loop;
      else
        for rr in select f.r, f.s from _vb_free f order by f.r, f.s limit p_qty loop
          seat_r := seat_r || rr.r; seat_s := seat_s || rr.s;
        end loop;
        if coalesce(array_length(seat_r, 1), 0) < p_qty then raise exception 'Nu mai sunt % locuri libere la %.', p_qty, sec_name; end if;
      end if;
    end if;
  end if;

  for i in 0 .. p_qty - 1 loop
    loop
      code := lpad((floor(random() * 900000) + 100000)::int::text, 6, '0');
      exit when not exists (select 1 from vb_tickets where event_id = e.id and access_code = code);
    end loop;
    insert into vb_tickets(event_id, club_id, serie, nr, gen, cat_id, cat_name, price, kind, buyer, email, access_code, demo, seat_sector, seat_row, seat_no)
    values (e.id, c.id,
            case when is_demo then 'DEMO' else c.prefix || e.code end,
            case when is_demo then demo_n + i + 1 else e.nr_next + i end,
            case when is_demo then 0 else c.gen_next + i end,
            case when p_kind = 'invitatie' then null else p_cat end, v_name, v_price, p_kind,
            coalesce(left(p_buyer, 120), ''), coalesce(left(p_email, 160), ''), code, is_demo,
            case when sec_name is not null then sec_name end,
            case when sec_name is not null then seat_r[i + 1] end,
            case when sec_name is not null then seat_s[i + 1] end)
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
grant execute on function public.vb_issue(uuid, text, text, int, text, text, jsonb) to authenticated;

-- poarta: arată și rândul și locul
create or replace function public.vb_check(p_event uuid, p_code text)
returns json language plpgsql security definer set search_path to 'public'
as $$
declare t vb_tickets%rowtype;
begin
  if not exists (select 1 from vb_events ev join vb_clubs c on c.id = ev.club_id where ev.id = p_event and c.owner = auth.uid()) then
    return json_build_object('status','denied');
  end if;
  select * into t from vb_tickets where event_id = p_event and access_code = p_code for update;
  if not found then return json_build_object('status','missing'); end if;
  if t.kind = 'anulat' then return json_build_object('status','void','serie',t.serie,'nr',t.nr); end if;
  if t.used_at is not null then
    return json_build_object('status','used','used_at',t.used_at,'serie',t.serie,'nr',t.nr,'cat',t.cat_name,'demo',t.demo,'row',t.seat_row,'seat',t.seat_no);
  end if;
  update vb_tickets set used_at = now() where id = t.id;
  return json_build_object('status','ok','serie',t.serie,'nr',t.nr,'cat',t.cat_name,'kind',t.kind,'demo',t.demo,'row',t.seat_row,'seat',t.seat_no);
end $$;

-- pagina publică a biletului: și locul
create or replace function public.vb_ticket_public(p_event uuid, p_code text)
returns json language sql stable security definer set search_path = public
as $$
  select json_build_object(
    'ev', json_build_object('id', e.id, 'name', e.name, 'date', e.ev_date, 'time', e.ev_time),
    'club', json_build_object('name', c.name, 'cui', c.cui, 'address', c.address),
    'stadium', json_build_object('name', coalesce(v.name, '')),
    't', json_build_object('id', t.id, 'serie', t.serie, 'nr', t.nr, 'gen', t.gen, 'cat_name', t.cat_name, 'price', t.price,
                           'kind', t.kind, 'demo', t.demo, 'access_code', t.access_code, 'used_at', t.used_at, 'created_at', t.created_at,
                           'seat_sector', t.seat_sector, 'seat_row', t.seat_row, 'seat_no', t.seat_no))
  from vb_tickets t join vb_events e on e.id = t.event_id join vb_clubs c on c.id = t.club_id
  left join vb_venues v on v.club_id = c.id
  where t.event_id = p_event and t.access_code = p_code and t.kind <> 'anulat'
  limit 1
$$;
revoke all on function public.vb_ticket_public(uuid, text) from public;
grant execute on function public.vb_ticket_public(uuid, text) to anon, authenticated;

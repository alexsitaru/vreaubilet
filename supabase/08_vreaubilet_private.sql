-- VreauBilet – setări private (doar serverul le citește), ex. secretul webhook-ului Stripe.
create table if not exists public.vb_private (k text primary key, v text not null, updated_at timestamptz not null default now());
alter table public.vb_private enable row level security;
revoke all on public.vb_private from anon, authenticated;
grant all on public.vb_private to service_role;
-- token de unică folosință pentru funcția vreaubilet-stripe-setup:
-- insert into public.vb_private(k, v) values ('setup_token', encode(gen_random_bytes(24), 'hex')) on conflict (k) do update set v = excluded.v;

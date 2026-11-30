-- VreauBilet – backup săptămânal pe e-mail + drepturi pentru cheia de server (30.11.2026). Rulat.
grant select, insert, update, delete on public.vb_clubs, public.vb_venues, public.vb_events, public.vb_tickets, public.vb_payments, public.vb_admins, public.vb_private to service_role;
insert into public.vb_private(k, v) values ('backup_token', encode(gen_random_bytes(24), 'hex')) on conflict (k) do nothing;
-- duminică 21:00 UTC (23:00 iarna / 00:00 vara, ora României)
-- select cron.schedule('vreaubilet-backup-saptamanal', '0 21 * * 0',
--   $$select net.http_post(url := 'https://ukyrcbgwecsgnkuheidz.supabase.co/functions/v1/vreaubilet-backup?t=' || (select v from public.vb_private where k='backup_token'), body := '{}'::jsonb, timeout_milliseconds := 60000)$$);

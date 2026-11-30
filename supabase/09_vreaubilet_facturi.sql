-- VreauBilet – facturi Oblio pentru plata lunară (30.11.2026). Rulat prin migrații Supabase:
-- vb_payments.invoice_series/number/link/error; vb_admin_month și vb_my_dues întorc și factura.
-- Factura o emite funcția vreaubilet-stripe-webhook prin API-ul Oblio (secretele OBLIO_EMAIL,
-- OBLIO_SECRET; seria din VB_OBLIO_SERIES, implicit APP), imediat după plata cu cardul.
alter table public.vb_payments add column if not exists invoice_series text;
alter table public.vb_payments add column if not exists invoice_number text;
alter table public.vb_payments add column if not exists invoice_link text;
alter table public.vb_payments add column if not exists invoice_error text;

-- VreauBilet 13: planul stadionului (macheta)
-- • vb_venues.plan = {kind}: 'fotbal' (implicit), 'pista' (fotbal cu pistă de atletism), 'sala', 'scena'
-- • Poziția fiecărei tribune pe machetă stă în vb_venues.sectors[]: side, over (etaj peste tribuna de dinainte),
--   box [x,y,w,h] (opțional, pusă când tribunele se mută cu mâna). Nu schimbă nimic la emiterea biletelor.
alter table public.vb_venues add column if not exists plan jsonb not null default '{}'::jsonb;

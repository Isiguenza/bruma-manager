-- Lista de espera del POS (tab "Espera" en Bruma POS iPad).
-- Aplicar a mano en Neon; nunca `npm run db:migrate` (ver CLAUDE.md).
-- Espera = resolved_at - created_at, solo para status 'seated'.
CREATE TABLE IF NOT EXISTS waitlist_entries (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name varchar(120) NOT NULL,
  party_size integer NOT NULL CHECK (party_size BETWEEN 1 AND 99),
  notes text,
  status varchar(16) NOT NULL DEFAULT 'waiting' CHECK (status IN ('waiting', 'seated', 'left')),
  created_by varchar(120),
  created_at timestamp NOT NULL DEFAULT now(),
  resolved_at timestamp
);
CREATE INDEX IF NOT EXISTS waitlist_entries_created_at_idx ON waitlist_entries (created_at DESC);
CREATE INDEX IF NOT EXISTS waitlist_entries_status_idx ON waitlist_entries (status);

-- Estimado de espera (mínimo aproximado). Correr junto con lo de arriba, ANTES de
-- desplegar: api-server y dashboard leen todas las columnas de order_items.
-- Hora en que el Pase marcó el platillo entregado (solo ajusta el estimado).
ALTER TABLE order_items ADD COLUMN IF NOT EXISTS delivered_at timestamp;
-- Mínimo que se le dijo al grupo al anotarlo (para medir si se cumplió).
ALTER TABLE waitlist_entries ADD COLUMN IF NOT EXISTS estimated_min integer;
-- Minutos de limpieza que se suman a cada mesa (Ajustes del iPad). Leída con SQL crudo.
ALTER TABLE restaurant_settings ADD COLUMN IF NOT EXISTS waitlist_cleaning_min integer NOT NULL DEFAULT 5;

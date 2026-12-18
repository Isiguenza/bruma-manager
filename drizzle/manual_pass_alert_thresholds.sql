-- Tiempos de alerta del Pase por estación (segundos), editables desde Ajustes del Pase.
-- Leída con SQL crudo (api-server/src/lib/passSettings.ts); sin la columna se usan
-- los defaults, así que el deploy no truena si esto todavía no se corre.
-- Aplicar a mano en Neon; nunca `npm run db:migrate`.
ALTER TABLE restaurant_settings ADD COLUMN IF NOT EXISTS pass_alert_thresholds jsonb;

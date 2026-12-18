import { sql } from "drizzle-orm";
import { db } from "../db";

/**
 * Tiempos de alerta del Pase, en SEGUNDOS, por estación. Una ronda con algún
 * alimento usa los de alimentos; una de puras bebidas, los de bebidas.
 * - attention: el reloj se pone amarillo
 * - warning:   naranja
 * - late:      rojo + franja "FUERA DE TIEMPO" (y es el corte de "a tiempo" en métricas)
 *
 * Vive en `restaurant_settings.pass_alert_thresholds` (jsonb), leída con SQL
 * crudo como `wallet_season`: si la columna faltara, un findFirst() de esa tabla
 * tumbaría otras rutas. Sin columna o sin valor → defaults.
 */
export type StationThresholds = { attention: number; warning: number; late: number };
export type PassThresholds = { food: StationThresholds; beverage: StationThresholds };

export const DEFAULT_PASS_THRESHOLDS: PassThresholds = {
  // Los mismos que tenía fijos el Pase (4 / 7 / 10 min).
  food: { attention: 4 * 60, warning: 7 * 60, late: 10 * 60 },
  beverage: { attention: 2 * 60, warning: 4 * 60, late: 6 * 60 },
};

const rowsOf = (result: any): any[] => result?.rows ?? result ?? [];

function validStation(value: any): StationThresholds | null {
  if (!value || typeof value !== "object") return null;
  const attention = Math.round(Number(value.attention));
  const warning = Math.round(Number(value.warning));
  const late = Math.round(Number(value.late));
  const ok = [attention, warning, late].every((n) => Number.isFinite(n) && n >= 30 && n <= 3600);
  if (!ok || !(attention < warning && warning < late)) return null;
  return { attention, warning, late };
}

/** Valida un objeto completo; null si algo no cuadra. */
export function parsePassThresholds(value: any): PassThresholds | null {
  const food = validStation(value?.food);
  const beverage = validStation(value?.beverage);
  return food && beverage ? { food, beverage } : null;
}

export async function getPassThresholds(): Promise<PassThresholds> {
  try {
    const r = rowsOf(await db.execute(sql`SELECT pass_alert_thresholds FROM restaurant_settings LIMIT 1`));
    const raw = r[0]?.pass_alert_thresholds;
    const parsed = parsePassThresholds(typeof raw === "string" ? JSON.parse(raw) : raw);
    return parsed ?? DEFAULT_PASS_THRESHOLDS;
  } catch (error) {
    console.error("[Pase] pass_alert_thresholds no disponible, uso defaults:", error);
    return DEFAULT_PASS_THRESHOLDS;
  }
}

export async function setPassThresholds(value: PassThresholds): Promise<void> {
  const json = JSON.stringify(value);
  const updated = rowsOf(
    await db.execute(sql`UPDATE restaurant_settings SET pass_alert_thresholds = ${json}::jsonb, updated_at = NOW() RETURNING id`)
  );
  if (updated.length === 0) {
    await db.execute(sql`INSERT INTO restaurant_settings (pass_alert_thresholds) VALUES (${json}::jsonb)`);
  }
}

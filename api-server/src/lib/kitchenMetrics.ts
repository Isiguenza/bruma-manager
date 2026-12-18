import { sql } from "drizzle-orm";
import { db } from "../db";
import { getPassThresholds, PassThresholds } from "./passSettings";

/**
 * Métricas de cocina: cuánto tarda cada platillo desde que entra la comanda
 * (`order_items.created_at`) hasta que el Pase lo marca entregado
 * (`order_items.delivered_at`, lo ponen batch-ready/batch-unready).
 *
 * - La unidad de "tiempo promedio" y "a tiempo" es la RONDA, igual que el board
 *   del Pase: items de una orden partidos por huecos de >30 s entre `created_at`.
 *   Tiempo de la ronda = última entrega − primera entrada.
 * - "A tiempo" = la ronda se entregó antes del umbral rojo (`late`) de su
 *   estación (alimentos si trae algún alimento).
 * - Por platillo se mide cada item. "p90" = el 90% salió en menos de eso.
 * - El tiempo en pausa NO se descuenta (no guardamos cuándo se pausó cada ronda).
 * - Se ignoran tiempos negativos o de más de 90 min (marcados al día siguiente, etc.).
 * Días y horas en CDMX. La DB guarda UTC sin zona.
 */

export type Station = "all" | "food" | "beverages";

const rowsOf = (result: any): any[] => result?.rows ?? result ?? [];
const ROUND_GAP_SECONDS = 30;
const MAX_ITEM_SECONDS = 90 * 60;

type ItemRow = {
  orderId: string;
  name: string;
  created: number; // epoch s
  delivered: number;
  bev: boolean;
  hour: number; // hora CDMX de entrada
  day: string; // YYYY-MM-DD CDMX
};

async function loadItems(from: string, to: string, station: Station): Promise<ItemRow[]> {
  const rows = rowsOf(await db.execute(sql`
    SELECT i.order_id,
           COALESCE(p.name, i.product_name) AS name,
           EXTRACT(EPOCH FROM i.created_at) AS c,
           EXTRACT(EPOCH FROM i.delivered_at) AS d,
           EXTRACT(HOUR FROM (i.created_at AT TIME ZONE 'UTC' AT TIME ZONE 'America/Mexico_City')) AS h,
           to_char(i.created_at AT TIME ZONE 'UTC' AT TIME ZONE 'America/Mexico_City', 'YYYY-MM-DD') AS day,
           (COALESCE(cat.is_beverage, false) OR EXISTS (
              SELECT 1 FROM product_flows pf WHERE pf.product_id = i.product_id AND pf.is_beverage = true
           )) AS bev
    FROM order_items i
    JOIN orders o ON o.id = i.order_id
    LEFT JOIN products p ON p.id = i.product_id
    LEFT JOIN categories cat ON cat.id = p.category_id
    WHERE i.delivered_at IS NOT NULL
      AND COALESCE(i.voided, false) = false
      AND COALESCE(o.is_practice, false) = false
      AND (i.created_at AT TIME ZONE 'UTC' AT TIME ZONE 'America/Mexico_City')::date
          BETWEEN ${from}::date AND ${to}::date
  `));
  const items: ItemRow[] = [];
  for (const r of rows) {
    const created = Number(r.c);
    const delivered = Number(r.d);
    const secs = delivered - created;
    if (!Number.isFinite(secs) || secs < 0 || secs > MAX_ITEM_SECONDS) continue;
    const bev = r.bev === true || r.bev === "t";
    if (station === "food" && bev) continue;
    if (station === "beverages" && !bev) continue;
    items.push({
      orderId: r.order_id,
      name: String(r.name ?? "").trim() || "Sin nombre",
      created,
      delivered,
      bev,
      hour: Number(r.h),
      day: String(r.day),
    });
  }
  return items;
}

type Round = { start: number; end: number; food: boolean; hour: number; day: string };

function buildRounds(items: ItemRow[]): Round[] {
  const byOrder = new Map<string, ItemRow[]>();
  for (const it of items) {
    const list = byOrder.get(it.orderId) ?? [];
    list.push(it);
    byOrder.set(it.orderId, list);
  }
  const rounds: Round[] = [];
  for (const list of byOrder.values()) {
    list.sort((a, b) => a.created - b.created);
    let current: Round | null = null;
    let lastCreated = -Infinity;
    for (const it of list) {
      if (!current || it.created - lastCreated > ROUND_GAP_SECONDS) {
        current = { start: it.created, end: it.delivered, food: !it.bev, hour: it.hour, day: it.day };
        rounds.push(current);
      } else {
        current.end = Math.max(current.end, it.delivered);
        current.food = current.food || !it.bev;
      }
      lastCreated = it.created;
    }
  }
  return rounds;
}

const avg = (xs: number[]) => (xs.length ? Math.round(xs.reduce((a, b) => a + b, 0) / xs.length) : null);

function percentile(xs: number[], p: number): number | null {
  if (!xs.length) return null;
  const s = [...xs].sort((a, b) => a - b);
  const idx = Math.min(s.length - 1, Math.max(0, Math.ceil(p * s.length) - 1));
  return Math.round(s[idx]);
}

const lateFor = (t: PassThresholds, food: boolean) => (food ? t.food.late : t.beverage.late);

function daysBetween(from: string, to: string): number {
  const a = Date.parse(`${from}T00:00:00Z`);
  const b = Date.parse(`${to}T00:00:00Z`);
  return Math.round((b - a) / 86400000) + 1;
}

function shiftDay(day: string, delta: number): string {
  const d = new Date(Date.parse(`${day}T00:00:00Z`) + delta * 86400000);
  return d.toISOString().slice(0, 10);
}

export async function computeKitchenMetrics(from: string, to: string, station: Station) {
  const thresholds = await getPassThresholds();
  const items = await loadItems(from, to, station);
  const rounds = buildRounds(items);
  const roundSecs = rounds.map((r) => r.end - r.start);

  // Periodo anterior del mismo largo, solo el promedio (para "semana pasada").
  const span = daysBetween(from, to);
  const prevFrom = shiftDay(from, -span);
  const prevTo = shiftDay(from, -1);
  const prevRounds = buildRounds(await loadItems(prevFrom, prevTo, station));

  const byHourMap = new Map<number, number[]>();
  const byDayMap = new Map<string, number[]>();
  for (const r of rounds) {
    const secs = r.end - r.start;
    byHourMap.set(r.hour, [...(byHourMap.get(r.hour) ?? []), secs]);
    byDayMap.set(r.day, [...(byDayMap.get(r.day) ?? []), secs]);
  }

  const byProductMap = new Map<string, { bev: boolean; secs: number[] }>();
  for (const it of items) {
    const entry = byProductMap.get(it.name) ?? { bev: it.bev, secs: [] };
    entry.secs.push(it.delivered - it.created);
    byProductMap.set(it.name, entry);
  }
  const byProduct = [...byProductMap.entries()]
    .map(([name, { bev, secs }]) => {
      const late = lateFor(thresholds, !bev);
      return {
        name,
        station: bev ? "beverages" : "food",
        count: secs.length,
        avgSeconds: avg(secs)!,
        p90Seconds: percentile(secs, 0.9)!,
        latePct: Math.round((secs.filter((s) => s > late).length / secs.length) * 100),
      };
    })
    .sort((a, b) => b.avgSeconds - a.avgSeconds);

  // "Más lento": solo platillos con suficientes entregas para no premiar un caso aislado.
  const minCount = span <= 1 ? 3 : 5;
  const slowest = byProduct.find((p) => p.count >= minCount) ?? null;

  const onTime = rounds.filter((r) => r.end - r.start <= lateFor(thresholds, r.food)).length;

  const days: { day: string; avgSeconds: number | null; rounds: number }[] = [];
  for (let i = 0; i < span; i++) {
    const day = shiftDay(from, i);
    const secs = byDayMap.get(day) ?? [];
    days.push({ day, avgSeconds: avg(secs), rounds: secs.length });
  }

  return {
    from,
    to,
    station,
    thresholds,
    summary: {
      rounds: rounds.length,
      items: items.length,
      avgSeconds: avg(roundSecs),
      p90Seconds: percentile(roundSecs, 0.9),
      onTimePct: rounds.length ? Math.round((onTime / rounds.length) * 100) : null,
      previousAvgSeconds: avg(prevRounds.map((r) => r.end - r.start)),
      slowest: slowest ? { name: slowest.name, avgSeconds: slowest.avgSeconds, count: slowest.count } : null,
    },
    byHour: [...byHourMap.entries()]
      .map(([hour, secs]) => ({ hour, avgSeconds: avg(secs)!, rounds: secs.length }))
      .sort((a, b) => a.hour - b.hour),
    byDay: days,
    byProduct,
  };
}

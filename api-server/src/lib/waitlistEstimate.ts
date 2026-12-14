import { sql } from "drizzle-orm";
import { db } from "../db";

// ─────────────────────────────────────────────────────────────────────────────
// Estimado de espera de la lista: un MÍNIMO aproximado, nunca un tiempo exacto.
//
// Fuente de verdad = cuánto lleva cada mesa vs. cuánto dura una mesa RÁPIDA de
// ese tamaño (p25 histórico: el 25% que más rápido se va). Encima:
//   · + minutos de limpieza (restaurant_settings.waitlist_cleaning_min, default 5)
//   · una mesa que ya pasó su tiempo cuenta como "en cualquier momento" (solo limpieza)
//   · el Pase (order_items.delivered_at) SOLO ajusta, ±10 min como tope, y solo si
//     la orden tiene todo marcado y ya hay historial suficiente de entregas.
// "Pasó" de la lista de espera NO entra al cálculo (se les olvida marcarlo).
// ─────────────────────────────────────────────────────────────────────────────

export const DEFAULT_CLEANING_MIN = 5;
/** Tope de cuánto puede mover el Pase el estimado base. */
const DELIVERY_ADJUST_CAP_MIN = 10;
/** Mínimo de mesas para confiar en el p25 de un tamaño; si no, se usa el global. */
const MIN_SAMPLES_PER_SIZE = 8;
/** Mínimo de órdenes con entregas marcadas para usar el ajuste del Pase. */
const MIN_DELIVERY_SAMPLES = 20;
/** Si no hay historia, una mesa rápida dura esto. */
const FALLBACK_DURATION_MIN = 40;
const STATS_TTL_MS = 60 * 60 * 1000;

/**
 * Mesas que necesita un grupo (6 mesas de 4 en Bruma, se juntan para grupos):
 * 1–5 = 1 (5 caben en una de 4), 6–10 = 2 (+ sillas), 11–15 = 3, 16–25 = 4 (+ sillas).
 * Más de 25 no se recibe en lista.
 */
export function tablesNeeded(partySize: number): number | null {
  if (partySize <= 5) return 1;
  if (partySize <= 10) return 2;
  if (partySize <= 15) return 3;
  if (partySize <= 25) return 4;
  return null;
}
export const MAX_PARTY_SIZE = 25;

const rowsOf = (result: any): any[] => result?.rows ?? result ?? [];

// ── Ajuste: minutos de limpieza ─────────────────────────────────────────────
// SQL crudo a propósito (como wallet_season / loyalty_discount_pct): si la
// columna faltara, un findFirst() de restaurant_settings tumbaría otras rutas.
export async function getCleaningMin(): Promise<number> {
  try {
    const r = rowsOf(await db.execute(sql`SELECT waitlist_cleaning_min FROM restaurant_settings LIMIT 1`));
    const v = Number(r[0]?.waitlist_cleaning_min);
    return Number.isFinite(v) && v >= 0 ? v : DEFAULT_CLEANING_MIN;
  } catch (error) {
    console.error("[Waitlist] waitlist_cleaning_min no disponible, uso default:", error);
    return DEFAULT_CLEANING_MIN;
  }
}

export async function setCleaningMin(min: number): Promise<void> {
  const updated = rowsOf(
    await db.execute(sql`UPDATE restaurant_settings SET waitlist_cleaning_min = ${min}, updated_at = NOW() RETURNING id`)
  );
  if (updated.length === 0) {
    await db.execute(sql`INSERT INTO restaurant_settings (waitlist_cleaning_min) VALUES (${min})`);
  }
}

// ── Historia (cacheada 1 h) ─────────────────────────────────────────────────

type HistoryStats = {
  /** p25 de duración (entra la orden → se cobra) por número de personas (1..5, 5 = 5+). */
  fastBySize: Map<number, number>;
  fastGlobal: number;
  samples: number;
  /** p25 de "todo entregado → se cobra"; null hasta tener MIN_DELIVERY_SAMPLES. */
  fastAfterDelivered: number | null;
  deliverySamples: number;
  loadedAt: number;
};

let statsCache: HistoryStats | null = null;

function p25(values: number[]): number | null {
  if (values.length === 0) return null;
  const s = [...values].sort((a, b) => a - b);
  const idx = (s.length - 1) * 0.25;
  const lo = Math.floor(idx), hi = Math.ceil(idx);
  return s[lo] + (s[hi] - s[lo]) * (idx - lo);
}

const sizeBucket = (guests: number) => Math.min(Math.max(guests || 1, 1), 5);

async function loadStats(): Promise<HistoryStats> {
  if (statsCache && Date.now() - statsCache.loadedAt < STATS_TTL_MS) return statsCache;

  // Duración de mesa = de que entra la orden a la primera venta en caja.
  // Se descartan absurdos (< 5 min: cobro inmediato; > 5 h: cuenta olvidada).
  const durations = rowsOf(await db.execute(sql`
    SELECT o.guest_count AS guests,
           EXTRACT(EPOCH FROM (MIN(t.created_at) - o.created_at)) / 60 AS mins
    FROM orders o
    JOIN cash_register_transactions t ON t.order_id = o.id AND t.type = 'sale'
    WHERE o.table_id IS NOT NULL
      AND o.payment_status = 'paid'
      AND COALESCE(o.is_practice, false) = false
      AND o.created_at > now() - interval '60 days'
    GROUP BY o.id, o.guest_count
  `)).map((r) => ({ guests: Number(r.guests) || 1, mins: Number(r.mins) }))
    .filter((r) => Number.isFinite(r.mins) && r.mins >= 5 && r.mins <= 300);

  const bySize = new Map<number, number[]>();
  for (const d of durations) {
    const b = sizeBucket(d.guests);
    bySize.set(b, [...(bySize.get(b) ?? []), d.mins]);
  }
  const fastGlobal = p25(durations.map((d) => d.mins)) ?? FALLBACK_DURATION_MIN;
  const fastBySize = new Map<number, number>();
  for (const [b, list] of bySize) {
    if (list.length >= MIN_SAMPLES_PER_SIZE) fastBySize.set(b, p25(list)!);
  }

  // Todo entregado → cobro. Solo órdenes donde el Pase marcó TODOS los platillos.
  const afterDelivered = rowsOf(await db.execute(sql`
    WITH paid AS (
      SELECT o.id, MIN(t.created_at) AS paid_at
      FROM orders o
      JOIN cash_register_transactions t ON t.order_id = o.id AND t.type = 'sale'
      WHERE o.table_id IS NOT NULL AND o.payment_status = 'paid'
        AND COALESCE(o.is_practice, false) = false
        AND o.created_at > now() - interval '60 days'
      GROUP BY o.id
    )
    SELECT EXTRACT(EPOCH FROM (p.paid_at - MAX(i.delivered_at))) / 60 AS mins
    FROM paid p
    JOIN order_items i ON i.order_id = p.id AND i.voided = false
    GROUP BY p.id, p.paid_at
    HAVING bool_and(i.delivered_at IS NOT NULL)
  `)).map((r) => Number(r.mins)).filter((m) => Number.isFinite(m) && m >= 0 && m <= 180);

  statsCache = {
    fastBySize,
    fastGlobal,
    samples: durations.length,
    fastAfterDelivered: afterDelivered.length >= MIN_DELIVERY_SAMPLES ? p25(afterDelivered) : null,
    deliverySamples: afterDelivered.length,
    loadedAt: Date.now(),
  };
  return statsCache;
}

const fastDuration = (stats: HistoryStats, guests: number) =>
  stats.fastBySize.get(sizeBucket(guests)) ?? stats.fastGlobal;

// ── Estado actual de las mesas ──────────────────────────────────────────────

type TableSlot = { tableId: string; number: string; freeInMin: number };

async function currentTableSlots(stats: HistoryStats, cleaningMin: number): Promise<TableSlot[]> {
  const tables = rowsOf(await db.execute(sql`
    SELECT id, number FROM tables WHERE active = true ORDER BY number
  `));

  // Mesa unida → su orden vive en la mesa principal.
  const merges = rowsOf(await db.execute(sql`SELECT primary_table_id, merged_table_id FROM table_merges`));
  const primaryOf = new Map<string, string>();
  for (const m of merges) primaryOf.set(m.merged_table_id, m.primary_table_id);

  const orders = rowsOf(await db.execute(sql`
    SELECT o.id, o.table_id, o.guest_count,
           EXTRACT(EPOCH FROM (now() - o.created_at)) / 60 AS elapsed,
           bool_and(i.delivered_at IS NOT NULL) FILTER (WHERE i.voided = false) AS all_delivered,
           EXTRACT(EPOCH FROM (now() - MAX(i.delivered_at))) / 60 AS since_delivered
    FROM orders o
    LEFT JOIN order_items i ON i.order_id = o.id
    WHERE o.table_id IS NOT NULL
      AND o.payment_status = 'pending'
      AND o.status <> 'cancelled'
      AND COALESCE(o.is_practice, false) = false
    GROUP BY o.id
  `));
  // Si una mesa tiene varias órdenes abiertas (tickets divididos), manda la más vieja.
  const orderByTable = new Map<string, any>();
  for (const o of orders) {
    const prev = orderByTable.get(o.table_id);
    if (!prev || Number(o.elapsed) > Number(prev.elapsed)) orderByTable.set(o.table_id, o);
  }

  // Recién cobradas: siguen ocupadas mientras se limpian.
  const recentlyPaid = rowsOf(await db.execute(sql`
    SELECT o.table_id, EXTRACT(EPOCH FROM (now() - MAX(t.created_at))) / 60 AS since_paid
    FROM orders o
    JOIN cash_register_transactions t ON t.order_id = o.id AND t.type = 'sale'
    WHERE o.table_id IS NOT NULL AND t.created_at > now() - make_interval(mins => ${cleaningMin})
    GROUP BY o.table_id
  `));
  const paidAgo = new Map<string, number>(recentlyPaid.map((r) => [r.table_id, Number(r.since_paid)]));

  return tables.map((t) => {
    const owner = primaryOf.get(t.id) ?? t.id;
    const order = orderByTable.get(owner);
    if (order) {
      const elapsed = Number(order.elapsed) || 0;
      const base = Math.max(0, fastDuration(stats, Number(order.guest_count)) - elapsed);
      let remaining = base;
      if (stats.fastAfterDelivered != null && order.all_delivered === true && order.since_delivered != null) {
        const byPase = Math.max(0, stats.fastAfterDelivered - Number(order.since_delivered));
        remaining = Math.min(base + DELIVERY_ADJUST_CAP_MIN, Math.max(base - DELIVERY_ADJUST_CAP_MIN, byPase));
        remaining = Math.max(0, remaining);
      }
      return { tableId: t.id, number: t.number, freeInMin: remaining + cleaningMin };
    }
    const ago = paidAgo.get(owner);
    if (ago != null) return { tableId: t.id, number: t.number, freeInMin: Math.max(0, cleaningMin - ago) };
    return { tableId: t.id, number: t.number, freeInMin: 0 };
  });
}

// ── Fila ────────────────────────────────────────────────────────────────────

export type WaitlistEstimate = {
  cleaningMin: number;
  tableCount: number;
  /** Minutos mínimos (sin redondear) por entrada que sigue esperando; null = no aplica. */
  byEntry: Record<string, number | null>;
  /** Para alguien que llega ahora, detrás de toda la fila, según cuántas mesas necesita. */
  forNewByTables: Record<string, number>;
  historySamples: number;
  deliverySamples: number;
  usesDeliveryAdjust: boolean;
};

export async function computeWaitlistEstimate(): Promise<WaitlistEstimate> {
  const [stats, cleaningMin] = await Promise.all([loadStats(), getCleaningMin()]);
  const slots = (await currentTableSlots(stats, cleaningMin)).map((s) => s.freeInMin);

  const waiting = rowsOf(await db.execute(sql`
    SELECT id, party_size FROM waitlist_entries WHERE status = 'waiting' ORDER BY created_at ASC
  `));

  // Cada grupo, en orden de llegada, toma las k mesas que se liberan primero
  // (las que necesite a la vez) y las vuelve a ocupar lo que dura una mesa rápida.
  const byEntry: Record<string, number | null> = {};
  for (const w of waiting) {
    const size = Number(w.party_size);
    const k = tablesNeeded(size);
    if (k == null || k > slots.length) { byEntry[w.id] = null; continue; }
    slots.sort((a, b) => a - b);
    const ready = slots[k - 1];
    byEntry[w.id] = Math.round(ready);
    const busyUntil = ready + fastDuration(stats, size) + cleaningMin;
    for (let i = 0; i < k; i++) slots[i] = busyUntil;
  }

  slots.sort((a, b) => a - b);
  const forNewByTables: Record<string, number> = {};
  for (let k = 1; k <= 4 && k <= slots.length; k++) forNewByTables[String(k)] = Math.round(slots[k - 1]);

  return {
    cleaningMin,
    tableCount: slots.length,
    byEntry,
    forNewByTables,
    historySamples: stats.samples,
    deliverySamples: stats.deliverySamples,
    usesDeliveryAdjust: stats.fastAfterDelivered != null,
  };
}

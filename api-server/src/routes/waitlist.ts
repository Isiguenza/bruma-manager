import { Router } from "express";
import { db, schema } from "../db";
import { desc, eq, getTableColumns, gte, or, sql } from "drizzle-orm";
import { emitWaitlistUpdated } from "../sockets/events";
import { computeWaitlistEstimate, getCleaningMin, setCleaningMin, MAX_PARTY_SIZE } from "../lib/waitlistEstimate";

// Lista de espera del POS. Cada cambio emite `waitlist:updated` (sin payload
// útil: los iPads vuelven a pedir la lista, que es chica).
const router = Router();

const STATUSES = new Set(["waiting", "seated", "left"]);

/** Medianoche de hoy en CDMX expresada como timestamp UTC sin zona (como guarda la DB). */
const cdmxTodayStartUtc = sql`((date_trunc('day', now() AT TIME ZONE 'America/Mexico_City') AT TIME ZONE 'America/Mexico_City') AT TIME ZONE 'UTC')`;

// GET /api/waitlist → los que siguen esperando (de cualquier día) + todo lo de hoy (CDMX).
router.get("/waitlist", async (_req, res) => {
  try {
    const t = schema.waitlistEntries;
    // `reliable`: el "Pasó" coincide con una orden de mesa abierta cerca de esa
    // hora (de 10 min antes a 20 después). Si lo marcaron muy tarde no hay orden
    // nueva cerca y las métricas de espera lo ignoran.
    const entries = await db
      .select({
        ...getTableColumns(t),
        reliable: sql<boolean>`(${t.status} = 'seated' AND EXISTS (
          SELECT 1 FROM orders o
          WHERE o.table_id IS NOT NULL
            AND COALESCE(o.is_practice, false) = false
            AND o.created_at BETWEEN ${t.resolvedAt} - interval '10 minutes'
                                 AND ${t.resolvedAt} + interval '20 minutes'
        ))`,
      })
      .from(t)
      .where(or(eq(t.status, "waiting"), gte(t.createdAt, cdmxTodayStartUtc)))
      .orderBy(desc(t.createdAt));
    res.json(entries);
  } catch (error) {
    console.error("Error fetching waitlist:", error);
    res.status(500).json({ error: "Error al obtener la lista de espera" });
  }
});

// GET /api/waitlist/estimate → mínimo aproximado por grupo y para quien llega ahora.
router.get("/waitlist/estimate", async (_req, res) => {
  try {
    res.json(await computeWaitlistEstimate());
  } catch (error) {
    console.error("Error estimating waitlist:", error);
    res.status(500).json({ error: "Error al calcular la espera" });
  }
});

// GET/PUT /api/waitlist/settings { cleaningMin } — global, se edita en Ajustes del iPad.
router.get("/waitlist/settings", async (_req, res) => {
  res.json({ cleaningMin: await getCleaningMin() });
});

router.put("/waitlist/settings", async (req, res) => {
  try {
    const min = Number(req.body?.cleaningMin);
    if (!Number.isInteger(min) || min < 0 || min > 60) {
      return res.status(400).json({ error: "Minutos de limpieza inválidos (0 a 60)" });
    }
    await setCleaningMin(min);
    emitWaitlistUpdated();
    res.json({ cleaningMin: min });
  } catch (error) {
    console.error("Error saving waitlist settings:", error);
    res.status(500).json({ error: "Error al guardar el ajuste" });
  }
});

// POST /api/waitlist { name, partySize, notes?, createdBy?, estimatedMin? }
router.post("/waitlist", async (req, res) => {
  try {
    const partySize = Number(req.body?.partySize);
    if (!Number.isInteger(partySize) || partySize < 1 || partySize > MAX_PARTY_SIZE) {
      return res.status(400).json({ error: `Número de personas inválido (1 a ${MAX_PARTY_SIZE})` });
    }
    const est = Number(req.body?.estimatedMin);
    const estimatedMin = Number.isInteger(est) && est >= 0 ? est : null;
    const rawName = typeof req.body?.name === "string" ? req.body.name.trim() : "";
    const name = (rawName || `Grupo de ${partySize}`).slice(0, 120);
    const notes = typeof req.body?.notes === "string" && req.body.notes.trim() ? req.body.notes.trim() : null;
    const createdBy = typeof req.body?.createdBy === "string" && req.body.createdBy.trim()
      ? req.body.createdBy.trim().slice(0, 120)
      : null;

    const [entry] = await db
      .insert(schema.waitlistEntries)
      .values({ name, partySize, notes, createdBy, estimatedMin })
      .returning();
    emitWaitlistUpdated();
    res.status(201).json(entry);
  } catch (error) {
    console.error("Error creating waitlist entry:", error);
    res.status(500).json({ error: "Error al anotar en la lista" });
  }
});

// PATCH /api/waitlist/:id { status?, name?, partySize?, notes? }
// status seated/left fija resolvedAt; regresar a waiting (Deshacer) lo limpia.
router.patch("/waitlist/:id", async (req, res) => {
  try {
    const updates: Partial<typeof schema.waitlistEntries.$inferInsert> = {};
    const { status, name, partySize, notes } = req.body ?? {};

    if (status !== undefined) {
      if (!STATUSES.has(status)) return res.status(400).json({ error: "Estado inválido" });
      updates.status = status;
      updates.resolvedAt = status === "waiting" ? null : new Date();
    }
    if (typeof name === "string" && name.trim()) updates.name = name.trim().slice(0, 120);
    if (partySize !== undefined) {
      const n = Number(partySize);
      if (!Number.isInteger(n) || n < 1 || n > MAX_PARTY_SIZE) return res.status(400).json({ error: "Número de personas inválido" });
      updates.partySize = n;
    }
    if (notes !== undefined) updates.notes = typeof notes === "string" && notes.trim() ? notes.trim() : null;

    if (Object.keys(updates).length === 0) return res.status(400).json({ error: "Nada que actualizar" });

    const [entry] = await db
      .update(schema.waitlistEntries)
      .set(updates)
      .where(eq(schema.waitlistEntries.id, req.params.id))
      .returning();
    if (!entry) return res.status(404).json({ error: "No encontrado" });
    emitWaitlistUpdated();
    res.json(entry);
  } catch (error) {
    console.error("Error updating waitlist entry:", error);
    res.status(500).json({ error: "Error al actualizar la lista" });
  }
});

// DELETE /api/waitlist/:id → borrar un registro capturado por error (no cuenta en métricas).
router.delete("/waitlist/:id", async (req, res) => {
  try {
    const [entry] = await db
      .delete(schema.waitlistEntries)
      .where(eq(schema.waitlistEntries.id, req.params.id))
      .returning();
    if (!entry) return res.status(404).json({ error: "No encontrado" });
    emitWaitlistUpdated();
    res.json({ ok: true });
  } catch (error) {
    console.error("Error deleting waitlist entry:", error);
    res.status(500).json({ error: "Error al borrar de la lista" });
  }
});

export default router;

import { Router } from "express";
import { computeKitchenMetrics, Station } from "../lib/kitchenMetrics";
import { getPassThresholds, parsePassThresholds, setPassThresholds } from "../lib/passSettings";
import { emitPassSettingsUpdated } from "../sockets/events";

// Métricas de cocina (tab "Cocina" del Pase y página Cocina del dashboard) y
// tiempos de alerta del Pase. Ver lib/kitchenMetrics.ts para las definiciones.
const router = Router();

const DAY = /^\d{4}-\d{2}-\d{2}$/;
const STATIONS = new Set<Station>(["all", "food", "beverages"]);

/** Hoy en CDMX como YYYY-MM-DD. */
function todayCdmx(): string {
  return new Intl.DateTimeFormat("en-CA", { timeZone: "America/Mexico_City" }).format(new Date());
}

// GET /api/kitchen/metrics?from=YYYY-MM-DD&to=YYYY-MM-DD&station=all|food|beverages
// Sin fechas = hoy. Máximo 92 días.
router.get("/kitchen/metrics", async (req, res) => {
  try {
    const today = todayCdmx();
    const from = typeof req.query.from === "string" && DAY.test(req.query.from) ? req.query.from : today;
    const to = typeof req.query.to === "string" && DAY.test(req.query.to) ? req.query.to : from;
    const station = STATIONS.has(req.query.station as Station) ? (req.query.station as Station) : "all";
    if (to < from) return res.status(400).json({ error: "El rango de fechas está al revés" });
    const span = (Date.parse(`${to}T00:00:00Z`) - Date.parse(`${from}T00:00:00Z`)) / 86400000 + 1;
    if (span > 92) return res.status(400).json({ error: "Máximo 92 días" });
    res.json(await computeKitchenMetrics(from, to, station));
  } catch (error) {
    console.error("Error computing kitchen metrics:", error);
    res.status(500).json({ error: "Error al calcular las métricas de cocina" });
  }
});

// GET /api/pass/settings → { thresholds: { food: {attention, warning, late}, beverage: {...} } } en segundos
router.get("/pass/settings", async (_req, res) => {
  res.json({ thresholds: await getPassThresholds() });
});

// PUT /api/pass/settings { thresholds }
router.put("/pass/settings", async (req, res) => {
  try {
    const thresholds = parsePassThresholds(req.body?.thresholds);
    if (!thresholds) {
      return res.status(400).json({
        error: "Tiempos inválidos: de 30 s a 60 min y en orden (atención < retraso < fuera de tiempo)",
      });
    }
    await setPassThresholds(thresholds);
    emitPassSettingsUpdated();
    res.json({ thresholds });
  } catch (error) {
    console.error("Error saving pass settings:", error);
    res.status(500).json({ error: "Error al guardar los tiempos" });
  }
});

export default router;

import { Router } from "express";
import { db, schema } from "../db";
import { eq } from "drizzle-orm";
import bcrypt from "bcrypt";
import { publicEmployee } from "../lib/publicEmployee";

const router = Router();

// Límite de PIN fallidos por IP (en memoria). Un PIN de 4 dígitos son 10,000
// combinaciones: sin esto se adivina en minutos. Solo cuentan los fallos, así que
// un mesero que teclea bien nunca se topa con el límite.
const PIN_FAIL_WINDOW_MS = 10 * 60 * 1000;
const PIN_FAIL_MAX = 15;
const pinFailsByIp = new Map<string, number[]>();

function clientIp(req: { headers: Record<string, unknown>; ip?: string }): string {
  return String(req.headers["x-forwarded-for"] || req.ip || "unknown").split(",")[0].trim();
}

function recentPinFails(ip: string): number[] {
  const now = Date.now();
  const recent = (pinFailsByIp.get(ip) || []).filter((t) => now - t < PIN_FAIL_WINDOW_MS);
  if (recent.length) pinFailsByIp.set(ip, recent);
  else pinFailsByIp.delete(ip);
  return recent;
}

// POST /api/employees/verify-pin
router.post("/employees/verify-pin", async (req, res) => {
  try {
    const { pin } = req.body;
    const ip = clientIp(req);
    if (recentPinFails(ip).length >= PIN_FAIL_MAX) {
      console.warn("🚫 [verify-pin] Demasiados intentos fallidos desde", ip);
      return res.status(429).json({ error: "Demasiados intentos. Espera unos minutos." });
    }

    // Nunca escribir el PIN en logs.
    if (typeof pin !== "string" || !/^\d{4}$/.test(pin)) {
      return res.status(400).json({ error: "PIN debe tener 4 dígitos" });
    }

    // Get all active employees
    const allEmployees = await db.query.userProfiles.findMany({
      where: eq(schema.userProfiles.active, true),
    });

    // Check PIN against each employee's hashed PIN
    let matchedEmployee = null;
    for (const emp of allEmployees) {
      if (emp.pinHash) {
        const isMatch = await bcrypt.compare(pin, emp.pinHash);
        if (isMatch) {
          matchedEmployee = emp;
          break;
        }
      }
    }

    if (!matchedEmployee) {
      pinFailsByIp.set(ip, [...recentPinFails(ip), Date.now()]);
      return res.status(401).json({ error: "PIN inválido o empleado inactivo" });
    }

    console.log("✅ [verify-pin] Acceso:", matchedEmployee.name);
    res.json({ employee: publicEmployee(matchedEmployee) });
  } catch (error) {
    console.error("💥 [verify-pin] Error:", error);
    res.status(500).json({ error: "Error al verificar PIN" });
  }
});

export default router;

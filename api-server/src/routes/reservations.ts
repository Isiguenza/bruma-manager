import { Router } from "express";
import { db, schema } from "../db";
import { eq, and, gte, lte } from "drizzle-orm";
import { emitReservationNew } from "../sockets/events";
import { unmergeByReservationId } from "../lib/tableMerges";

const MONTHS_ES = [
  "enero","febrero","marzo","abril","mayo","junio",
  "julio","agosto","septiembre","octubre","noviembre","diciembre",
];

function formatDateES(dateStr: string): string {
  const [y, m, d] = dateStr.split("-").map(Number);
  return `${d} de ${MONTHS_ES[m - 1]} de ${y}`;
}

const WEEKDAYS_ES = ["domingo", "lunes", "martes", "miércoles", "jueves", "viernes", "sábado"];

/** "2026-12-12" → "sábado 12 de diciembre" (para WhatsApp; sin año, se lee mejor). */
function formatDateWithWeekdayES(dateStr: string): string {
  const [y, m, d] = dateStr.split("-").map(Number);
  // UTC para que el día de la semana no dependa de la zona del proceso.
  const weekday = WEEKDAYS_ES[new Date(Date.UTC(y, m - 1, d)).getUTCDay()];
  return `${weekday} ${d} de ${MONTHS_ES[m - 1]}`;
}

/** "14:00:00" / "14:00" → "2:00 pm". Si no se entiende, se regresa tal cual. */
function formatTime12h(time: string): string {
  const match = /^(\d{1,2}):(\d{2})/.exec(time || "");
  if (!match) return time;
  const h = Number(match[1]);
  const suffix = h >= 12 ? "pm" : "am";
  const h12 = h % 12 === 0 ? 12 : h % 12;
  return `${h12}:${match[2]} ${suffix}`;
}

async function sendConfirmationEmail(params: {
  customerName: string;
  customerEmail: string;
  reservationDate: string;
  reservationTime: string;
  guestCount: number;
  occasion?: string | null;
}) {
  const apiKey = process.env.MAILGUN_API_KEY;
  const domain = process.env.MAILGUN_DOMAIN;
  const from = process.env.MAILGUN_FROM;
  if (!apiKey || !domain || !from) return;

  const { customerName, customerEmail, reservationDate, reservationTime, guestCount, occasion } = params;
  const dateDisplay = formatDateES(reservationDate);
  const firstName = customerName.split(" ")[0];
  const heroUrl = process.env.MAILGUN_HERO_URL ?? "";

  const rows = [
    ["Fecha",    dateDisplay],
    ["Hora",     `${reservationTime} hrs`],
    ["Personas", `${guestCount} ${guestCount === 1 ? "persona" : "personas"}`],
    ...(occasion ? [["Ocasión", occasion]] : []),
  ];

  const html = `<!DOCTYPE html>
<html lang="es">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width,initial-scale=1">
  <meta name="color-scheme" content="light dark">
  <meta name="supported-color-schemes" content="light dark">
  <style>
    /* ── Dark mode overrides ── */
    @media (prefers-color-scheme: dark) {
      .em-body   { background-color: #0d1412 !important; }
      .em-card   { background-color: #141f1c !important; border-color: #1e2e2a !important; }
      .em-accent { background-color: #2d7a74 !important; }
      .em-title  { color: #e8e8e4 !important; }
      .em-sub    { color: #7a8a88 !important; }
      .em-label  { color: #5a6a68 !important; border-color: #1e2e2a !important; }
      .em-value  { color: #7ecfcb !important; border-color: #1e2e2a !important; }
      .em-strip  { background-color: #0f1917 !important; border-color: #1e2e2a !important; }
      .em-addr   { color: #5a6a68 !important; }
      .em-tel    { color: #7ecfcb !important; }
      .em-footer { color: #3a4a48 !important; }
      .em-wordmark { color: #7ecfcb !important; }
      .em-tagline  { color: #3a4a48 !important; }
      .em-hero   { border-radius: 10px !important; }
    }
  </style>
</head>
<body class="em-body" style="margin:0;padding:0;background:#f6f5f1;-webkit-font-smoothing:antialiased;">
<table class="em-body" width="100%" cellpadding="0" cellspacing="0" style="background:#f6f5f1;">
  <tr><td align="center" style="padding:48px 16px 40px;">
  <table width="100%" cellpadding="0" cellspacing="0" style="max-width:480px;">

    <!-- Wordmark -->
    <tr><td align="center" style="padding-bottom:28px;">
      <div class="em-wordmark" style="font-family:Georgia,'Times New Roman',serif;font-size:30px;font-weight:700;letter-spacing:8px;color:#004b49;text-transform:uppercase;">BRUMA</div>
      <div class="em-tagline" style="font-family:Helvetica Neue,Helvetica,Arial,sans-serif;font-size:10px;letter-spacing:3px;text-transform:uppercase;color:#bbb;margin-top:5px;">Marisquería &nbsp;·&nbsp; Coyoacán</div>
    </td></tr>

    <!-- Hero photo (set MAILGUN_HERO_URL in .env to enable) -->
    ${heroUrl ? `
    <tr><td style="padding-bottom:24px;">
      <img class="em-hero" src="${heroUrl}" width="480" alt="" style="display:block;width:100%;max-height:220px;object-fit:cover;border-radius:12px;">
    </td></tr>` : ""}

    <!-- Card -->
    <tr><td class="em-card" style="background:#ffffff;border-radius:16px;border:1px solid #e8e8e4;overflow:hidden;">

      <!-- Accent bar -->
      <table width="100%" cellpadding="0" cellspacing="0">
        <tr><td class="em-accent" style="background:#004b49;height:3px;font-size:0;line-height:0;">&nbsp;</td></tr>

        <!-- Body -->
        <tr><td style="padding:36px 40px 32px;">
          <p class="em-title" style="margin:0 0 6px;font-family:Georgia,'Times New Roman',serif;font-size:22px;font-weight:400;color:#1a1a18;letter-spacing:-0.2px;">
            Reservación confirmada
          </p>
          <p class="em-sub" style="margin:0 0 30px;font-size:14px;color:#999;font-family:Helvetica Neue,Helvetica,Arial,sans-serif;line-height:1.5;">
            Hola ${firstName}, te esperamos en BRUMA.
          </p>

          <!-- Details rows -->
          <table width="100%" cellpadding="0" cellspacing="0">
            ${rows.map(([k, v]) => `
            <tr>
              <td class="em-label" style="padding:11px 0;border-top:1px solid #f0efeb;font-size:11px;color:#bbb;font-family:Helvetica Neue,Helvetica,Arial,sans-serif;text-transform:uppercase;letter-spacing:1px;">${k}</td>
              <td class="em-value" align="right" style="padding:11px 0;border-top:1px solid #f0efeb;font-size:15px;color:#004b49;font-weight:600;font-family:Helvetica Neue,Helvetica,Arial,sans-serif;">${v}</td>
            </tr>`).join("")}
          </table>
        </td></tr>

        <!-- Address strip -->
        <tr><td class="em-strip" style="background:#f6f5f1;border-top:1px solid #eeede9;padding:18px 40px;">
          <p class="em-addr" style="margin:0;font-size:12px;color:#b0b0aa;font-family:Helvetica Neue,Helvetica,Arial,sans-serif;line-height:1.8;">
            Av. Panamericana, Casa B14 · Pedregal de Carrasco, Coyoacán<br>
            <a class="em-tel" href="tel:5635555587" style="color:#004b49;text-decoration:none;">56 3555 5587</a>
          </p>
        </td></tr>
      </table>

    </td></tr>

    <!-- Footer -->
    <tr><td align="center" style="padding-top:24px;">
      <p class="em-footer" style="margin:0;font-size:10px;color:#ccc;font-family:Helvetica Neue,Helvetica,Arial,sans-serif;letter-spacing:3px;text-transform:uppercase;">
        Bruma &nbsp;·&nbsp; Coyoacán, CDMX
      </p>
    </td></tr>

  </table>
  </td></tr>
</table>
</body>
</html>`;

  const form = new FormData();
  form.append("from", from);
  form.append("to", customerEmail);
  form.append("subject", `Reservación confirmada en BRUMA — ${dateDisplay}`);
  form.append("html", html);

  try {
    const resp = await fetch(`https://api.mailgun.net/v3/${domain}/messages`, {
      method: "POST",
      headers: {
        Authorization: "Basic " + Buffer.from(`api:${apiKey}`).toString("base64"),
      },
      body: form as any,
    });
    if (!resp.ok) {
      const err = await resp.text();
      console.error("❌ Mailgun error:", resp.status, err);
    } else {
      console.log(`📧 Confirmation email sent to ${customerEmail}`);
    }
  } catch (err) {
    console.error("❌ Mailgun fetch error:", err);
  }
}

/** Componente `header` de la plantilla de reserva. Meta solo admite UN
 * encabezado y, sea imagen o mapa, se manda en CADA envío (la plantilla no lo
 * guarda). Imagen (RESERVATION_HEADER_IMAGE_URL, pública, JPG/PNG) gana sobre
 * ubicación (RESERVATION_LOCATION_LAT/LNG); sin ninguna, no va encabezado. */
function reservationLocationHeader(): any[] {
  const imageUrl = process.env.RESERVATION_HEADER_IMAGE_URL?.trim();
  if (imageUrl) {
    return [{ type: "header", parameters: [{ type: "image", image: { link: imageUrl } }] }];
  }
  const latitude = process.env.RESERVATION_LOCATION_LAT?.trim();
  const longitude = process.env.RESERVATION_LOCATION_LNG?.trim();
  if (!latitude || !longitude) return [];
  return [{
    type: "header",
    parameters: [{
      type: "location",
      location: {
        latitude,
        longitude,
        name: process.env.RESERVATION_LOCATION_NAME?.trim() || "BRUMA Marisquería",
        address: process.env.RESERVATION_LOCATION_ADDRESS?.trim() || "",
      },
    }],
  }];
}

async function sendWhatsAppConfirmation(params: {
  phone: string;
  name: string;
  date: string;
  time: string;
  guestCount: number;
}) {
  const phoneId  = process.env.META_WA_PHONE_ID;
  const token    = process.env.META_WA_TOKEN;
  const template = process.env.META_WA_TEMPLATE ?? "reservaciones";
  if (!phoneId || !token) return;

  const { phone, name, date, time, guestCount } = params;
  const normalized   = phone.replace(/\D/g, "");
  const withCountry  = normalized.startsWith("52") ? normalized : `52${normalized}`;
  // Plantilla `reserva_confirmada_bruma` (ver docs/WHATSAPP_SETUP.md):
  // {{1}} nombre, {{2}} "sábado 12 de diciembre", {{3}} "2:00 pm", {{4}} personas.
  // Mismo orden que la plantilla vieja `reservacion_confirmada`, así que
  // cambiar META_WA_TEMPLATE en el .env basta para pasar de una a otra.
  const dateDisplay  = formatDateWithWeekdayES(date);
  const timeDisplay  = formatTime12h(time);
  const firstName    = (name.trim().split(/\s+/)[0] || name).replace(/^./, (c) => c.toLocaleUpperCase("es-MX"));

  try {
    const resp = await fetch(
      `https://graph.facebook.com/v19.0/${phoneId}/messages`,
      {
        method: "POST",
        headers: {
          Authorization: `Bearer ${token}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          messaging_product: "whatsapp",
          to: withCountry,
          type: "template",
          template: {
            name: template,
            // El idioma debe ser EXACTAMENTE el de la plantilla en Meta: las
            // de pedidos están en `es`; `reserva_confirmada_bruma` se creó en
            // Español (MX) → META_WA_TEMPLATE_LANG=es_MX junto con su nombre.
            language: { code: process.env.META_WA_TEMPLATE_LANG?.trim() || "es" },
            components: [
              // Encabezado de UBICACIÓN: en Meta es siempre dinámico (la plantilla
              // no guarda dirección), así que se manda en cada envío. Si la
              // plantilla tiene ese encabezado y aquí no va, Meta rechaza el
              // mensaje — por eso las RESERVATION_LOCATION_* van juntas con
              // el cambio de META_WA_TEMPLATE.
              ...reservationLocationHeader(),
              {
                type: "body",
                parameters: [
                  { type: "text", text: firstName },
                  { type: "text", text: dateDisplay },
                  { type: "text", text: timeDisplay },
                  { type: "text", text: String(guestCount) },
                ],
              },
            ],
          },
        }),
      }
    );
    if (!resp.ok) {
      const err = await resp.text();
      console.error("❌ WhatsApp error:", resp.status, err);
    } else {
      console.log(`📱 WhatsApp confirmation sent to ${withCountry}`);
    }
  } catch (err) {
    console.error("❌ WhatsApp fetch error:", err);
  }
}

const router = Router();

// GET /api/reservations?date=YYYY-MM-DD&status=pending
router.get("/reservations", async (req, res) => {
  try {
    const { date, status } = req.query;

    const conditions = [];
    if (date) {
      conditions.push(gte(schema.reservations.reservationDate, date as string));
      conditions.push(lte(schema.reservations.reservationDate, date as string));
    }
    if (status) {
      conditions.push(eq(schema.reservations.status, status as string));
    }

    const reservations = await db.query.reservations.findMany({
      where: conditions.length > 0 ? and(...conditions) : undefined,
      with: { table: true },
      orderBy: (r, { asc, desc }) =>
        date ? [asc(r.reservationDate)] : [desc(r.reservationDate)],
    });

    res.json(reservations);
  } catch (error) {
    console.error("Error fetching reservations:", error);
    res.status(500).json({ error: "Error al obtener reservaciones" });
  }
});

// POST /api/reservations
router.post("/reservations", async (req, res) => {
  try {
    const {
      tableId,
      customerName,
      customerLastName,
      customerPhone,
      customerEmail,
      guestCount,
      partySize,
      reservationDate,
      reservationTime,
      occasion,
      notes,
      duration,
    } = req.body;

    const actualGuestCount = guestCount ?? partySize;
    const fullName = customerLastName
      ? `${customerName} ${customerLastName}`.trim()
      : customerName;

    if (!fullName || !actualGuestCount || !reservationDate || !reservationTime) {
      return res.status(400).json({ error: "Faltan campos requeridos" });
    }

    const [newReservation] = await db
      .insert(schema.reservations)
      .values({
        tableId: tableId ?? null,
        customerName: fullName,
        customerPhone: customerPhone ?? null,
        customerEmail: customerEmail ?? null,
        guestCount: Number(actualGuestCount),
        reservationDate,
        reservationTime,
        occasion: occasion ?? null,
        notes: notes ?? null,
        duration: duration ?? 120,
        status: "pending",
      })
      .returning();

    // Notify POS via WebSocket
    emitReservationNew(newReservation);

    // Send confirmation email (non-blocking)
    if (customerEmail) {
      sendConfirmationEmail({
        customerName: fullName,
        customerEmail,
        reservationDate,
        reservationTime,
        guestCount: Number(actualGuestCount),
        occasion: occasion ?? null,
      }).catch(() => {});
    }

    // Send WhatsApp confirmation (non-blocking)
    if (customerPhone) {
      sendWhatsAppConfirmation({
        phone: customerPhone,
        name: fullName,
        date: reservationDate,
        time: reservationTime,
        guestCount: Number(actualGuestCount),
      }).catch(() => {});
    }

    res.status(201).json(newReservation);
  } catch (error) {
    console.error("Error creating reservation:", error);
    res.status(500).json({ error: "Error al crear reservación" });
  }
});

// PATCH /api/reservations/:id
router.patch("/reservations/:id", async (req, res) => {
  try {
    const { id } = req.params;
    const updates = req.body;

    const [updatedReservation] = await db
      .update(schema.reservations)
      .set(updates)
      .where(eq(schema.reservations.id, id))
      .returning();

    if (!updatedReservation) {
      return res.status(404).json({ error: "Reservación no encontrada" });
    }

    if (updatedReservation.status === "cancelled" || updatedReservation.status === "no_show") {
      await unmergeByReservationId(id);
    }

    res.json(updatedReservation);
  } catch (error) {
    console.error("Error updating reservation:", error);
    res.status(500).json({ error: "Error al actualizar reservación" });
  }
});

// POST /api/reservations/:id/confirm  →  mark as "arrived"
router.post("/reservations/:id/confirm", async (req, res) => {
  try {
    const { id } = req.params;

    const [updated] = await db
      .update(schema.reservations)
      .set({ status: "arrived" })
      .where(eq(schema.reservations.id, id))
      .returning();

    if (!updated) {
      return res.status(404).json({ error: "Reservación no encontrada" });
    }

    res.json(updated);
  } catch (error) {
    console.error("Error confirming reservation:", error);
    res.status(500).json({ error: "Error al confirmar reservación" });
  }
});

// DELETE /api/reservations/:id/permanent  →  borra la fila de verdad (botón
// "Borrar reserva" del POS, para capturas de prueba o errores). Primero
// deshace las uniones de mesas (table_merges tiene ON DELETE CASCADE, pero
// unmerge además regresa las mesas a su estado normal).
router.delete("/reservations/:id/permanent", async (req, res) => {
  try {
    const { id } = req.params;
    await unmergeByReservationId(id);
    const deleted = await db
      .delete(schema.reservations)
      .where(eq(schema.reservations.id, id))
      .returning({ id: schema.reservations.id });
    if (!deleted.length) {
      return res.status(404).json({ error: "Reservación no encontrada" });
    }
    res.json({ success: true, id });
  } catch (error) {
    console.error("Error deleting reservation permanently:", error);
    res.status(500).json({ error: "Error al borrar reservación" });
  }
});

// DELETE /api/reservations/:id  →  mark as "cancelled"
router.delete("/reservations/:id", async (req, res) => {
  try {
    const { id } = req.params;

    const [updated] = await db
      .update(schema.reservations)
      .set({ status: "cancelled" })
      .where(eq(schema.reservations.id, id))
      .returning();

    if (!updated) {
      return res.status(404).json({ error: "Reservación no encontrada" });
    }

    await unmergeByReservationId(id);

    res.json({ success: true, id });
  } catch (error) {
    console.error("Error deleting reservation:", error);
    res.status(500).json({ error: "Error al cancelar reservación" });
  }
});

export default router;

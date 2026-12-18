// Comanda de cocina dibujada como IMAGEN (Montserrat) en vez de texto de la
// impresora. La impresora térmica solo trae su letra monoespaciada y Latin-1;
// como imagen se ve como el diseño aprobado (tamaños, pesos, acentos, franja
// negra de REIMPRESIÓN) y sale idéntica en cualquier impresora de 80 mm.
//
// - Recibe un MODELO ya resuelto (qué se imprime lo decide server.js con la
//   misma lógica que el ticket de texto: paquetes, asientos, tiempos, notas).
// - La fuente vive en ./fonts (OFL) y se carga con FONTCONFIG_FILE: la imagen
//   de Docker es Alpine y no trae fuentes. En macOS el sharp precompilado usa
//   CoreText e ignora esa fuente: probar el dibujo en Linux/Docker
//   (POST /print-comanda/preview devuelve el PNG).
// - Si algo falla, server.js cae al ticket de texto de siempre.

const path = require("path");

if (!process.env.FONTCONFIG_FILE) {
  process.env.FONTCONFIG_FILE = path.join(__dirname, "fonts", "fonts.conf");
}
const sharp = require("sharp");

const GS = "\x1D";
const WIDTH = 576; // puntos de la térmica de 80 mm
const MARGIN = 22;
const CONTENT = WIDTH - MARGIN * 2;
const FONT = "Montserrat";

/** Pango markup: escapar SIEMPRE el texto que viene de la orden. */
function esc(text) {
  return String(text ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;");
}

/** Un span con tamaño (px) y peso (100–900). */
function span(text, { size, weight = 700, spacing = 0, color } = {}) {
  const attrs = [`size="${Math.round(size * 1024)}"`, `weight="${weight}"`];
  if (spacing) attrs.push(`letter_spacing="${Math.round(spacing * 1024)}"`);
  if (color) attrs.push(`foreground="${color}"`);
  return `<span ${attrs.join(" ")}>${esc(text)}</span>`;
}

async function renderText(markup, { align = "left", width = CONTENT } = {}) {
  const { data, info } = await sharp({
    text: { text: markup, font: `${FONT} 20`, width, align, rgba: true, dpi: 72, wrap: "word" },
  })
    .png()
    .toBuffer({ resolveWithObject: true });
  return { data, width: info.width, height: info.height };
}

/**
 * Un renglón con altura fija para su tamaño de letra. La imagen de texto se
 * recorta a la tinta, así que "1x" y "CALDO DE CAMARÓN" salían con distinta
 * altura y desalineados. Un "puntal" blanco (acento arriba, descendente abajo)
 * al final del renglón iguala la altura de todos; al imprimir es blanco.
 */
async function renderLine(markup, size) {
  const strut = `<span size="${Math.round(size * 1024)}" weight="800" foreground="#ffffff">  ÓÁg|</span>`;
  return renderText(markup + strut, { width: 2000 });
}

/** Ancho en puntos de un texto (sin puntal). */
async function measure(markup) {
  return (await renderText(markup, { width: 2000 })).width;
}

/** Parte un texto en renglones que quepan en `maxWidth` (por palabras). */
async function wrapLine(text, style, maxWidth) {
  const words = String(text).split(/\s+/).filter(Boolean);
  const lines = [];
  let current = "";
  for (const word of words) {
    const candidate = current ? `${current} ${word}` : word;
    if (!current || (await measure(span(candidate, style))) <= maxWidth) {
      current = candidate;
    } else {
      lines.push(span(current, style));
      current = word;
    }
  }
  if (current) lines.push(span(current, style));
  return lines.length ? lines : [span("", style)];
}

/**
 * modelo = {
 *   isReprint, isPractice, title, headline ("MESA 3" | "PARA LLEVAR"),
 *   orderNumber, meta (["4 personas", "Lourdes"]), platform ("Uber #1234" | null),
 *   groups: [{ title: "ASIENTO A1" | null, courses: [{ title: "TIEMPO 2" | null, items: [
 *     { qty, name, badge, child (bool), from (paquete del que viene | null),
 *       details: [{ type: "mod" | "note", text }] } ] }] }],
 *   footer: "18/12/2026 · 1:15 p.m."
 * }
 */
async function renderComandaPng(model) {
  const parts = []; // { kind: "img" | "gap" | "rule" | "band", ... }
  const gap = (h) => parts.push({ kind: "gap", h });
  const rule = (h, dashed = false) => parts.push({ kind: "rule", h, dashed });
  const text = async (markup, opts) => parts.push({ kind: "img", align: opts?.align ?? "left", offset: opts?.offset ?? 0, ...(await renderText(markup, { ...opts, width: CONTENT - (opts?.offset ?? 0) })) });
  const band = async (label) => {
    const img = await renderText(span(label, { size: 44, weight: 900, spacing: 1.5, color: "white" }), { align: "centre" });
    parts.push({ kind: "band", ...img });
  };

  gap(10);
  if (model.isReprint) { await band("REIMPRESIÓN"); gap(14); }
  if (model.isPractice) { await band("MODO PRÁCTICA"); gap(14); }

  await text(span(model.title, { size: 34, weight: 800, spacing: 3 }), { align: "centre" });
  gap(14);
  rule(4);
  gap(20);

  // Encabezado: mesa grande, número de orden y datos chicos.
  await text(
    `${span(model.headline, { size: 46, weight: 800 })}${span(`  #${model.orderNumber}`, { size: 30, weight: 600 })}`
  );
  if (model.platform) {
    gap(4);
    await text(span(model.platform, { size: 34, weight: 800 }));
  }
  if (model.meta?.length) {
    gap(10);
    await text(span(model.meta.join("  ·  "), { size: 24, weight: 500 }));
  }
  gap(18);
  rule(2, true);
  gap(20);

  for (let g = 0; g < model.groups.length; g++) {
    const group = model.groups[g];
    if (group.title) {
      await text(span(group.title, { size: 22, weight: 700, spacing: 2 }));
      gap(8);
    }
    for (const course of group.courses) {
      if (course.title) {
        await text(span(course.title, { size: 20, weight: 600, spacing: 2 }));
        gap(6);
      }
      for (const item of course.items) {
        // Platillo (cantidad + nombre) y, abajo, sus detalles como bloque aparte
        // corrido a la derecha: así "· Verde" y "NOTA:" quedan en la misma columna.
        const base = item.child ? 36 : 0;
        const size = item.child ? 27 : 32;
        // Cantidad en su propia columna y el nombre a su derecha: si el nombre
        // brinca de renglón, sigue alineado debajo del nombre, no de "2x".
        const qty = item.child ? `+ ${item.qty}x` : `${item.qty}x`;
        const qtyImg = await renderLine(span(qty, { size, weight: 800 }), size);
        const nameLeft = base + (await measure(span(qty, { size, weight: 800 }))) + 12;
        const nameLines = await wrapLine(item.name, { size, weight: 800 }, CONTENT - nameLeft);
        if (item.badge) {
          const last = nameLines.length - 1;
          const withBadge = nameLines[last] + span(`  ${item.badge}`, { size: 20, weight: 700, spacing: 1 });
          if ((await measure(withBadge)) <= CONTENT - nameLeft) nameLines[last] = withBadge;
          else nameLines.push(span(item.badge, { size: 20, weight: 700, spacing: 1 }));
        }
        for (let i = 0; i < nameLines.length; i++) {
          const lineImg = await renderLine(nameLines[i], size);
          const cells = [{ ...lineImg, left: nameLeft }];
          if (i === 0) cells.unshift({ ...qtyImg, left: base });
          parts.push({ kind: "row", height: lineImg.height, cells });
        }
        const lines = [];
        if (item.from) lines.push(span(`Del paquete: ${item.from}`, { size: 22, weight: 500 }));
        for (const d of item.details) {
          lines.push(d.type === "note"
            ? span(`NOTA: ${d.text}`, { size: 25, weight: 800 })
            : span(`· ${d.text}`, { size: 25, weight: 600 }));
        }
        if (lines.length) {
          gap(6);
          await text(lines.join("\n"), { offset: base + 40 });
        }
        // Aire entre platillos: en cocina se leen de lejos y de pasada.
        gap(item.child ? 18 : 34);
      }
    }
    if (g < model.groups.length - 1) {
      rule(2, true);
      gap(14);
    }
  }

  rule(2, true);
  gap(16);
  await text(span(model.footer, { size: 22, weight: 500 }), { align: "centre" });
  gap(16);

  // Componer en un lienzo blanco de 576 de ancho.
  const height = parts.reduce((sum, p) => sum + (p.kind === "gap" || p.kind === "rule" ? p.h : p.height + (p.kind === "band" ? 28 : 0)), 0);
  const composites = [];
  let y = 0;
  for (const p of parts) {
    if (p.kind === "gap") { y += p.h; continue; }
    if (p.kind === "rule") {
      if (p.dashed) {
        for (let x = MARGIN; x + 8 <= WIDTH - MARGIN; x += 14) {
          composites.push({ input: { create: { width: 8, height: p.h, channels: 4, background: "#000" } }, left: x, top: y });
        }
      } else {
        composites.push({ input: { create: { width: CONTENT, height: p.h, channels: 4, background: "#000" } }, left: MARGIN, top: y });
      }
      y += p.h;
      continue;
    }
    if (p.kind === "row") {
      for (const c of p.cells) {
        // El puntal blanco puede pasarse del papel: se recorta (no se ve).
        const room = CONTENT - c.left;
        const input = c.width > room
          ? await sharp(c.data).extract({ left: 0, top: 0, width: Math.max(1, room), height: c.height }).toBuffer()
          : c.data;
        composites.push({ input, left: MARGIN + c.left, top: y });
      }
      y += p.height;
      continue;
    }
    if (p.kind === "band") {
      const bandHeight = p.height + 28;
      composites.push({ input: { create: { width: CONTENT, height: bandHeight, channels: 4, background: "#000" } }, left: MARGIN, top: y });
      composites.push({ input: p.data, left: Math.round((WIDTH - p.width) / 2), top: y + 14 });
      y += bandHeight;
      continue;
    }
    const left = p.align === "centre" ? Math.round((WIDTH - p.width) / 2) : MARGIN + (p.offset || 0);
    composites.push({ input: p.data, left, top: y });
    y += p.height;
  }

  return sharp({ create: { width: WIDTH, height: Math.max(1, height), channels: 4, background: "#ffffff" } })
    .composite(composites)
    .flatten({ background: "#ffffff" })
    .png()
    .toBuffer();
}

/**
 * PNG → ESC/POS raster (GS v 0) en franjas de 128 renglones: una sola imagen
 * muy alta en un solo comando llena el búfer de algunas impresoras.
 */
async function pngToEscPos(png) {
  const { data, info } = await sharp(png)
    .resize({ width: WIDTH, fit: "contain", background: "#ffffff" })
    .flatten({ background: "#ffffff" })
    .greyscale()
    .threshold(150)
    .raw()
    .toBuffer({ resolveWithObject: true });
  const width = info.width;
  const height = info.height;
  const bytesPerLine = Math.ceil(width / 8);
  const BAND = 128;
  let out = "";
  for (let top = 0; top < height; top += BAND) {
    const rows = Math.min(BAND, height - top);
    let bitmap = "";
    for (let y = top; y < top + rows; y++) {
      for (let xb = 0; xb < bytesPerLine; xb++) {
        let byte = 0;
        for (let bit = 0; bit < 8; bit++) {
          const x = xb * 8 + bit;
          if (x < width && data[y * width + x] < 128) byte |= 1 << (7 - bit);
        }
        bitmap += String.fromCharCode(byte);
      }
    }
    out += GS + "v0" + String.fromCharCode(0, bytesPerLine & 0xff, (bytesPerLine >> 8) & 0xff, rows & 0xff, (rows >> 8) & 0xff) + bitmap;
  }
  return out;
}

module.exports = { renderComandaPng, pngToEscPos };

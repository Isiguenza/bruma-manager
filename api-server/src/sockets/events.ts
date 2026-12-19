import { Server as SocketServer } from "socket.io";
import { and, desc, eq, ne, or } from "drizzle-orm";
import { db, schema } from "../db";

let io: SocketServer | null = null;

// ── Pedido en línea "apartado" ───────────────────────────────────────────
// Cuando un POS entra a revisar un pedido (aceptar/rechazar), los demás dejan
// de sonar y de mostrar la pantalla verde. El apartado es de quien lo pidió
// primero y se suelta solo si ese dispositivo lo libera, se desconecta o se
// tarda demasiado: un pedido nunca se queda callado en todos lados.
// En memoria a propósito: es estado de minutos y este server es un solo proceso.
type OnlineOrderClaim = { orderId: string; deviceId: string; by: string | null; socketId: string; timer: NodeJS.Timeout };
const onlineOrderClaims = new Map<string, OnlineOrderClaim>();
/** Mayor que los 2 min que el POS deja la pantalla de revisión antes de volver a sonar. */
const ONLINE_ORDER_CLAIM_TTL_MS = 150_000;

const claimPayload = (claim: OnlineOrderClaim) => ({ orderId: claim.orderId, deviceId: claim.deviceId, by: claim.by });

function releaseOnlineOrderClaim(orderId: string, reason: string) {
  const claim = onlineOrderClaims.get(orderId);
  if (!claim) return;
  clearTimeout(claim.timer);
  onlineOrderClaims.delete(orderId);
  io?.to("room:pos").emit("online_order:released", { orderId });
  console.log(`🔓 Pedido en línea ${orderId} liberado (${reason})`);
}

export function isOnlineOrderClaimed(orderId: string): boolean {
  return onlineOrderClaims.has(orderId);
}

/** El pedido ya se aceptó o rechazó: todos los POS cierran su aviso. */
export function emitOnlineOrderResolved(orderId: string) {
  const claim = onlineOrderClaims.get(orderId);
  if (claim) {
    clearTimeout(claim.timer);
    onlineOrderClaims.delete(orderId);
  }
  io?.to("room:pos").emit("online_order:resolved", { orderId });
}

// ── Presencia: quién está en qué mesa y quién está cobrando ──────────────
// Cada POS avisa (`presence:set`) la mesa que tiene abierta y la cuenta que está
// cobrando; el servidor reparte la lista completa (`presence:sync`, ≤ un renglón
// por iPad) solo cuando algo cambia. En memoria: es estado de segundos/minutos.
// Sirve para (1) "Lourdes está en esta mesa" en las tarjetas y (2) bloquear que
// otro iPad mande platillos a una cuenta que se está cobrando (se cobraría sin
// ellos). Se suelta al cambiar de mesa, al desconectarse o a los 10 min.
type Presence = {
  deviceId: string;
  socketId: string;
  by: string | null;
  tableId: string | null;
  payingOrderId: string | null;
  at: number;
};
const presence = new Map<string, Presence>();
const PRESENCE_TTL_MS = 10 * 60_000;

function presencePayload() {
  const now = Date.now();
  return {
    devices: [...presence.values()]
      .filter((p) => now - p.at < PRESENCE_TTL_MS && (p.tableId || p.payingOrderId))
      .map((p) => ({ deviceId: p.deviceId, by: p.by, tableId: p.tableId, payingOrderId: p.payingOrderId })),
  };
}

function broadcastPresence() {
  io?.to("room:pos").emit("presence:sync", presencePayload());
}

// ── Lo que cada iPad está capturando (sin mandar) ────────────────────────
// Se reenvía SOLO a los iPads que tienen abierta esa misma mesa (por presencia),
// no a todos: es lo que más pesa (renglones completos) y a nadie más le sirve.
// Uno por dispositivo (un iPad tiene una mesa abierta a la vez). En memoria.
type CartDraft = { deviceId: string; by: string | null; tableId: string; items: unknown[] };
const cartDrafts = new Map<string, CartDraft>();
const MAX_DRAFT_ITEMS = 300;

function relayDraft(tableId: string, payload: { tableId: string; deviceId: string; by: string | null; items: unknown[] }) {
  for (const p of presence.values()) {
    if (p.tableId === tableId && p.deviceId !== payload.deviceId) {
      io?.to(p.socketId).emit("cart:draft", payload);
    }
  }
}

function dropDraft(deviceId: string) {
  const draft = cartDrafts.get(deviceId);
  if (!draft) return;
  cartDrafts.delete(deviceId);
  relayDraft(draft.tableId, { tableId: draft.tableId, deviceId, by: draft.by, items: [] });
}

/** La cuenta ya se cobró/canceló: nadie la sigue "cobrando". */
export function clearPayingLock(orderId: string) {
  let changed = false;
  for (const p of presence.values()) {
    if (p.payingOrderId === orderId) { p.payingOrderId = null; changed = true; }
  }
  if (changed) broadcastPresence();
}

setInterval(() => {
  const now = Date.now();
  let changed = false;
  for (const [id, p] of presence) {
    if (now - p.at >= PRESENCE_TTL_MS) { presence.delete(id); changed = true; dropDraft(id); }
  }
  if (changed) broadcastPresence();
}, 60_000).unref();

export function initSocket(socketServer: SocketServer) {
  io = socketServer;
  
  io.on("connection", (socket) => {
    console.log(`🔌 Client connected: ${socket.id}`);
    
    // Join rooms based on client type
    socket.on("join", (room: string) => {
      socket.join(room);
      console.log(`📍 ${socket.id} joined room: ${room}`);
      // Un POS que se conecta (o reconecta) tarde tiene que saber qué pedidos ya
      // están apartados, o sonaría por uno que otro dispositivo está atendiendo.
      if (room === "room:pos") {
        for (const claim of onlineOrderClaims.values()) socket.emit("online_order:claimed", claimPayload(claim));
        socket.emit("presence:sync", presencePayload());
      }
    });

    socket.on("online_order:claim", (payload: any) => {
      const orderId = typeof payload?.orderId === "string" ? payload.orderId : "";
      const deviceId = typeof payload?.deviceId === "string" ? payload.deviceId : "";
      if (!orderId || !deviceId) return;
      const existing = onlineOrderClaims.get(orderId);
      // Dos tocaron casi al mismo tiempo: gana el primero y al segundo se le avisa.
      if (existing && existing.deviceId !== deviceId) {
        socket.emit("online_order:claimed", claimPayload(existing));
        return;
      }
      if (existing) clearTimeout(existing.timer);
      const claim: OnlineOrderClaim = {
        orderId,
        deviceId,
        by: typeof payload?.by === "string" && payload.by.trim() ? payload.by.trim() : null,
        socketId: socket.id,
        timer: setTimeout(() => releaseOnlineOrderClaim(orderId, "expiró"), ONLINE_ORDER_CLAIM_TTL_MS),
      };
      onlineOrderClaims.set(orderId, claim);
      socket.to("room:pos").emit("online_order:claimed", claimPayload(claim));
      console.log(`🔒 Pedido en línea ${orderId} apartado por ${claim.by ?? deviceId}`);
    });

    socket.on("presence:set", (payload: any) => {
      const deviceId = typeof payload?.deviceId === "string" ? payload.deviceId : "";
      if (!deviceId) return;
      const str = (v: any) => (typeof v === "string" && v.trim() ? v.trim() : null);
      const next: Presence = {
        deviceId,
        socketId: socket.id,
        by: str(payload?.by),
        tableId: str(payload?.tableId),
        payingOrderId: str(payload?.payingOrderId),
        at: Date.now(),
      };
      const prev = presence.get(deviceId);
      presence.set(deviceId, next);
      if (prev?.tableId !== next.tableId) {
        // Se salió de esa mesa: lo que capturaba ahí deja de verse en los demás.
        if (cartDrafts.get(deviceId)?.tableId !== next.tableId) dropDraft(deviceId);
        // Entró a una mesa: ve de una vez lo que otros ya están capturando.
        if (next.tableId) {
          for (const d of cartDrafts.values()) {
            if (d.tableId === next.tableId && d.deviceId !== deviceId) {
              socket.emit("cart:draft", { tableId: d.tableId, deviceId: d.deviceId, by: d.by, items: d.items });
            }
          }
        }
      }
      if (!prev || prev.tableId !== next.tableId || prev.payingOrderId !== next.payingOrderId || prev.by !== next.by) {
        broadcastPresence();
      }
    });

    // "Liberar mesa" en un iPad: los demás que la tengan abierta salen. Hace
    // falta aparte porque una mesa con platillos capturados y SIN mandar no
    // tiene cuenta en el servidor: no hay cancelación que les avise.
    socket.on("table:release", (payload: any) => {
      const tableId = typeof payload?.tableId === "string" ? payload.tableId : "";
      const deviceId = typeof payload?.deviceId === "string" ? payload.deviceId : "";
      if (!tableId) return;
      const by = typeof payload?.by === "string" && payload.by.trim() ? payload.by.trim() : null;
      socket.to("room:pos").emit("table:released", { tableId, deviceId, by });
      console.log(`🧹 Mesa ${tableId} liberada por ${by ?? deviceId}`);
    });

    socket.on("cart:draft", (payload: any) => {
      const deviceId = typeof payload?.deviceId === "string" ? payload.deviceId : "";
      const tableId = typeof payload?.tableId === "string" ? payload.tableId : "";
      if (!deviceId || !tableId) return;
      const items = Array.isArray(payload?.items) ? payload.items.slice(0, MAX_DRAFT_ITEMS) : [];
      const by = typeof payload?.by === "string" && payload.by.trim() ? payload.by.trim() : null;
      const prev = cartDrafts.get(deviceId);
      if (prev && prev.tableId !== tableId) dropDraft(deviceId);
      if (items.length === 0) {
        if (cartDrafts.has(deviceId)) dropDraft(deviceId);
        return;
      }
      cartDrafts.set(deviceId, { deviceId, by, tableId, items });
      relayDraft(tableId, { tableId, deviceId, by, items });
    });

    socket.on("online_order:release", (payload: any) => {
      const claim = onlineOrderClaims.get(typeof payload?.orderId === "string" ? payload.orderId : "");
      if (claim && claim.deviceId === payload?.deviceId) releaseOnlineOrderClaim(claim.orderId, "lo soltó");
    });
    
    // Relay customer display updates from POS to display iPad
    socket.on("customer_display:update", (payload: any) => {
      io?.to("room:customer_display").emit("customer_display:update", payload);
      console.log(`📺 Relayed customer_display:update (mode: ${payload?.mode})`);
    });
    
    socket.on("disconnect", () => {
      console.log(`🔌 Client disconnected: ${socket.id}`);
      // Si el POS que lo tenía se cae (sin batería, sin wifi), los demás vuelven a sonar.
      for (const claim of [...onlineOrderClaims.values()]) {
        if (claim.socketId === socket.id) releaseOnlineOrderClaim(claim.orderId, "se desconectó");
      }
      let presenceChanged = false;
      for (const [id, p] of presence) {
        if (p.socketId === socket.id) { presence.delete(id); presenceChanged = true; dropDraft(id); }
      }
      if (presenceChanged) broadcastPresence();
    });
  });
}

export function getIO(): SocketServer {
  if (!io) {
    throw new Error("Socket.io not initialized");
  }
  return io;
}

// Event emitters
export function emitOrderNew(order: any) {
  if (!io) return;
  io.to("room:dispatch").emit("order:new", order);
  console.log(`📡 Emitted order:new to dispatch`);
}

// Pedido en línea recién pagado → pantalla verde del POS (aceptar/rechazar).
export function emitOnlineOrder(order: any) {
  if (!io) return;
  io.to("room:pos").emit("order:online", order);
  console.log(`📡 Emitted order:online to pos`);
}

export function emitOrderUpdated(order: any) {
  if (!io) return;
  if (order?.id && order?.status === "cancelled") clearPayingLock(order.id);
  io.to("room:dispatch").emit("order:updated", order);
  io.to("room:pos").emit("order:updated", order);
  io.to("room:waitress").emit("order:updated", order);
  console.log(`📡 Emitted order:updated`);
}

export function emitOrderPaid(order: any) {
  if (!io) return;
  if (order?.id) clearPayingLock(order.id);
  io.to("room:pos").emit("order:paid", order);
  // El Pase: una ronda pendiente que se va del board por esto dice "COBRADA".
  io.to("room:dispatch").emit("order:paid", { id: order?.id, tableId: order?.tableId ?? null });
  // Tell customer display to return to idle
  io.to("room:customer_display").emit("customer_display:update", { mode: "idle" });
  console.log(`📡 Emitted order:paid + customer_display idle`);
}

export function emitOrderItemsReady(orderItems: any[]) {
  if (!io) return;
  io.to("room:waitress").emit("order:items_ready", orderItems);
  console.log(`📡 Emitted order:items_ready - ${orderItems.length} items`);
}

/**
 * La mesa como la regresa `GET /tables/:id` (cuenta activa + unión). Se arma UNA
 * vez aquí: antes cada iPad recibía la fila cruda y hacía ~3 GET (detalle de la
 * mesa, listos y delivery) por evento — con 8 iPads en hora pico eso era el
 * grueso de la carga a Neon. `enriched: true` le dice al cliente que puede
 * aplicarlo directo.
 */
async function tableSnapshot(table: any) {
  const [active, merges] = await Promise.all([
    db.query.orders.findFirst({
      where: and(
        eq(schema.orders.tableId, table.id),
        eq(schema.orders.paymentStatus, "pending"),
        ne(schema.orders.status, "cancelled")
      ),
      orderBy: desc(schema.orders.createdAt),
      with: { items: true },
    }),
    db.select().from(schema.tableMerges).where(
      or(eq(schema.tableMerges.primaryTableId, table.id), eq(schema.tableMerges.mergedTableId, table.id))
    ),
  ]);
  const merge = merges[0];
  return {
    ...table,
    activeOrder: active
      ? {
          id: active.id,
          orderNumber: active.orderNumber,
          status: active.status,
          total: active.total,
          itemCount: active.items?.length || 0,
          items: active.items,
          createdAt: active.createdAt,
          priority: active.priority,
          onHold: active.onHold,
        }
      : null,
    mergeGroupId: merge ? merge.primaryTableId : null,
    isMergePrimary: merge ? merge.primaryTableId === table.id : null,
    enriched: true,
  };
}

export function emitTableUpdated(table: any) {
  if (!io || !table?.id) return;
  void (async () => {
    let payload = table;
    try {
      payload = await tableSnapshot(table);
    } catch (e) {
      console.error(`[table:updated] no se pudo armar la mesa ${table.id}, va cruda:`, e);
    }
    io?.to("room:pos").emit("table:updated", payload);
    io?.to("room:waitress").emit("table:updated", payload);
    io?.to("room:tables").emit("table:updated", payload);
    console.log(`📡 Emitted table:updated - ${table.id}`);
  })();
}

export function emitTableLayoutUpdated(tables: any[]) {
  if (!io) return;
  io.to("room:pos").emit("table:layout:updated", tables);
  io.to("room:waitress").emit("table:layout:updated", tables);
  io.to("room:tables").emit("table:layout:updated", tables);
  console.log(`📡 Emitted table:layout:updated - ${tables.length} tables`);
}

export function emitTableMerged(merge: any) {
  if (!io) return;
  io.to("room:pos").emit("table:merged", merge);
  io.to("room:waitress").emit("table:merged", merge);
  io.to("room:tables").emit("table:merged", merge);
  console.log(`📡 Emitted table:merged - ${merge.id}`);
}

export function emitTableUnmerged(payload: { id: string; primaryTableId: string; mergedTableId: string }) {
  if (!io) return;
  io.to("room:pos").emit("table:unmerged", payload);
  io.to("room:waitress").emit("table:unmerged", payload);
  io.to("room:tables").emit("table:unmerged", payload);
  console.log(`📡 Emitted table:unmerged - ${payload.id}`);
}

export function emitCashRegisterOpened(register: any) {
  if (!io) return;
  io.to("room:pos").emit("cash_register:opened", register);
  console.log(`📡 Emitted cash_register:opened`);
}

export function emitCashRegisterClosed(register: any) {
  if (!io) return;
  io.to("room:pos").emit("cash_register:closed", register);
  console.log(`📡 Emitted cash_register:closed`);
}

export function emitStockUpdated(item: any) {
  if (!io) return;
  io.to("room:pos").emit("stock:updated", item);
  console.log(`📡 Emitted stock:updated`);
}

export function emitDeliveryNewOrder(order: any) {
  if (!io) return;
  io.to("room:dispatch").emit("delivery:new_order", order);
  console.log(`📡 Emitted delivery:new_order`);
}

export function emitReservationNew(reservation: any) {
  if (!io) return;
  io.to("room:pos").emit("reservation:new", reservation);
  console.log(`📅 Emitted reservation:new - ${reservation.id}`);
}

export function emitOrderRush(order: any) {
  if (!io) return;
  io.to("room:dispatch").emit("order:rush", order);
  io.to("room:pos").emit("order:rush", order);
  console.log(`📡 Emitted order:rush - ${order.id}`);
}

export function emitOrderHold(order: any) {
  if (!io) return;
  io.to("room:dispatch").emit("order:hold", order);
  io.to("room:pos").emit("order:hold", order);
  console.log(`📡 Emitted order:hold - ${order.id}`);
}

export function emitPromotionsUpdated(promotion?: any) {
  if (!io) return;
  io.to("room:pos").emit("promotions:updated", promotion || {});
  io.to("room:waitress").emit("promotions:updated", promotion || {});
  console.log(`📡 Emitted promotions:updated`);
}

export function emitFlowsUpdated() {
  if (!io) return;
  io.to("room:pos").emit("flows:updated", {});
  io.to("room:waitress").emit("flows:updated", {});
  io.to("room:bar").emit("flows:updated", {});
  console.log("📡 Emitted flows:updated");
}

export function emitWaitlistUpdated() {
  if (!io) return;
  io.to("room:pos").emit("waitlist:updated", {});
  console.log("📡 Emitted waitlist:updated");
}

/** Cambiaron los tiempos de alerta del Pase: los iPads del Pase los vuelven a pedir. */
export function emitPassSettingsUpdated() {
  if (!io) return;
  io.to("room:dispatch").emit("pass:settings", {});
  console.log("📡 Emitted pass:settings");
}

import { Router } from "express";
import bcrypt from "bcrypt";
import { db, schema } from "../db";
import { eq, and, or, desc, inArray, sql, isNull } from "drizzle-orm";
import { randomUUID } from "crypto";
import {
  emitOrderNew,
  emitOrderUpdated,
  emitOrderPaid,
  emitOrderItemsReady,
  emitTableUpdated,
  emitOrderRush,
  emitOrderHold,
} from "../sockets/events";
import { sendAppleWalletPush } from "../lib/apple-push";
import { createOrUpdateGoogleWalletObject } from "../lib/google-wallet";
import { unmergeByOrderId, unmergeByTableId, hasOtherUnpaidOrdersAtTable } from "../lib/tableMerges";
import { refundStripePayment, captureStripePayment, cancelStripePaymentIntent } from "./online-orders";
import { notifyOrderReady, notifyOrderOutForDelivery } from "../lib/whatsapp";
import { printKitchenComanda } from "../lib/kitchenPrint";
import { getLoyaltyDiscountPct } from "../lib/loyaltySettings";

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

const router = Router();

class FlowItemPayloadError extends Error {}

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/**
 * Category-sourced flow options are materialized for the client with an id of
 * `<flow-option-uuid>:<product-uuid>:<variant>`. The first segment remains
 * the row id in flow_node_options; the other segments only identify the
 * materialized product/variant choice. `order_item_selections.option_id` is a
 * UUID FK, so persist the source option UUID rather than the client-only id.
 */
function selectionUuid(value: unknown, field: string, allowMaterializedOptionId = false): string | null {
  if (value === undefined || value === null || value === "") return null;
  if (typeof value !== "string") {
    throw new FlowItemPayloadError(`${field} debe ser un UUID`);
  }

  const candidate = allowMaterializedOptionId ? value.split(":", 1)[0] : value;
  if (!UUID_PATTERN.test(candidate)) {
    throw new FlowItemPayloadError(`${field} inválido`);
  }
  return candidate;
}

type PreparedOrderItemWrites = {
  parentRows: any[];
  childRows: any[];
  selectionRows: any[];
  orderSubtotal: number;
  childBeverageByItemId: Map<string, boolean>;
};

/**
 * Turns the client-side parent/child indexes into UUID references before any
 * write. The parent rows must be inserted before children and selections in a
 * single Neon db.batch because the client cannot know DB UUIDs beforehand.
 */
async function prepareOrderItemWrites(orderId: string, items: any[]): Promise<PreparedOrderItemWrites> {
  const records = items.map((item, index) => ({
    item,
    index,
    id: randomUUID(),
    parentIndex: item.parentIndex === undefined || item.parentIndex === null ? null : item.parentIndex,
  }));

  for (const record of records) {
    if (record.parentIndex === null) continue;
    if (!Number.isInteger(record.parentIndex) || record.parentIndex < 0 || record.parentIndex >= records.length) {
      throw new FlowItemPayloadError(`parentIndex inválido para el item ${record.index}`);
    }
    if (record.parentIndex === record.index || records[record.parentIndex].parentIndex !== null) {
      throw new FlowItemPayloadError(`parentIndex debe señalar a un padre para el item ${record.index}`);
    }
  }

  // Child beverage routing is always derived from the referenced product's
  // category on the server; no client-provided isBeverage value is accepted.
  const childProductIds = Array.from(
    new Set(records.filter((record) => record.parentIndex !== null).map((record) => record.item.productId).filter(Boolean))
  );
  const childProducts = childProductIds.length > 0
    ? await db.query.products.findMany({
        where: inArray(schema.products.id, childProductIds),
        columns: { id: true },
        with: { category: { columns: { isBeverage: true } } },
      })
    : [];
  const childBeverageByProductId = new Map(
    childProducts.map((product: any) => [product.id, product.category?.isBeverage === true])
  );
  if (childProducts.length !== childProductIds.length) {
    throw new FlowItemPayloadError("Un item hijo referencia un producto inexistente");
  }

  let orderSubtotal = 0;
  const parentRows: any[] = [];
  // One ms apart per row, in request order: rows inserted together otherwise
  // share created_at (now() = transaction start) and the POS can't rebuild the
  // order in which they were added (it sorts the cart by created_at).
  const batchStart = Date.now();
  const childRows: any[] = [];
  const childBeverageByItemId = new Map<string, boolean>();

  for (const record of records) {
    const { item, id, parentIndex } = record;
    const isChild = parentIndex !== null;
    const isGuestItem = item.isGuest === true;
    // Un incluido es por UNIDAD de paquete. Los POS anteriores al fix
    // mandaban 2x paquete con sus hijos en 1x (el "+" del carrito solo subía al
    // padre) y cocina preparaba una sola entrada/bebida. Si el hijo trae menos
    // que su padre, se asume que viene por unidad y se escala.
    const parentQty = isChild ? Math.max(1, parseInt(records[parentIndex].item.quantity, 10) || 1) : 1;
    const rawQty = Math.max(1, parseInt(item.quantity, 10) || 1);
    const quantity = isChild && rawQty < parentQty ? rawQty * parentQty : rawQty;
    const itemSubtotal = isChild
      ? 0
      : isGuestItem
        ? 0
        : (parseFloat(item.subtotal) || (item.quantity * item.unitPrice));
    if (!isChild) orderSubtotal += itemSubtotal;

    const row = {
      id,
      orderId,
      createdAt: new Date(batchStart + record.index),
      parentItemId: isChild ? records[parentIndex].id : null,
      packageLabel: isChild ? null : (item.packageLabel || null),
      productId: item.productId,
      productName: item.productName,
      quantity,
      unitPrice: isChild ? "0" : item.unitPrice,
      subtotal: itemSubtotal.toString(),
      notes: item.notes || null,
      frostingId: item.frostingId || null,
      frostingName: item.frostingName || null,
      dryToppingId: item.dryToppingId || null,
      dryToppingName: item.dryToppingName || null,
      extraId: item.extraId || null,
      extraName: item.extraName || null,
      customModifiers: item.customModifiers || null,
      seat: item.seat || "C",
      course: item.course || 1,
      deliveredToTable: item.deliveredToTable || false,
      isGuest: isGuestItem,
      loyaltyReward: !isChild && isGuestItem && item.loyaltyReward === true,
      promotionId: isChild ? null : (item.promotionId || null),
      promotionName: isChild ? null : (item.promotionName || null),
      originalPrice: isChild ? null : (item.originalPrice != null ? item.originalPrice.toString() : null),
      promotionDiscount: isChild ? null : (item.promotionDiscount != null ? item.promotionDiscount.toString() : null),
    };
    if (isChild) {
      childRows.push(row);
      childBeverageByItemId.set(id, childBeverageByProductId.get(item.productId) === true);
    } else {
      parentRows.push(row);
    }
  }

  const selectionRows: any[] = [];
  for (const record of records) {
    if (record.item.selections === undefined || record.item.selections === null) continue;
    if (!Array.isArray(record.item.selections)) {
      throw new FlowItemPayloadError(`selections debe ser un arreglo para el item ${record.index}`);
    }
    record.item.selections.forEach((selection: any, sortOrder: number) => {
      const childIndex = selection.childIndex === undefined || selection.childIndex === null ? null : selection.childIndex;
      if (childIndex !== null && (!Number.isInteger(childIndex) || childIndex < 0 || childIndex >= records.length)) {
        throw new FlowItemPayloadError(`childIndex inválido para la selección ${sortOrder} del item ${record.index}`);
      }
      if (childIndex !== null && records[childIndex].parentIndex !== record.index) {
        throw new FlowItemPayloadError(`childIndex debe señalar a un hijo del item ${record.index} para la selección ${sortOrder}`);
      }
      if (!selection.nodeTitle || !selection.optionLabel) {
        throw new FlowItemPayloadError(`nodeTitle y optionLabel son requeridos para la selección ${sortOrder} del item ${record.index}`);
      }
      selectionRows.push({
        id: randomUUID(),
        orderItemId: record.id,
        flowId: selectionUuid(selection.flowId, "flowId"),
        nodeId: selectionUuid(selection.nodeId, "nodeId"),
        optionId: selectionUuid(selection.optionId, "optionId", true),
        nodeTitle: selection.nodeTitle,
        optionLabel: selection.optionLabel,
        priceDelta: selection.priceDelta != null ? selection.priceDelta.toString() : "0",
        refProductId: selectionUuid(selection.refProductId, "refProductId"),
        refVariantName: selection.refVariantName || null,
        refListPrice: selection.refListPrice != null ? selection.refListPrice.toString() : null,
        childItemId: childIndex === null ? null : records[childIndex].id,
        sortOrder,
      });
    });
  }

  return { parentRows, childRows, selectionRows, orderSubtotal, childBeverageByItemId };
}

function addServerChildBeverageFlags(order: any, childBeverageByItemId: Map<string, boolean>) {
  if (!order || childBeverageByItemId.size === 0) return order;
  return {
    ...order,
    items: (order.items || []).map((item: any) =>
      childBeverageByItemId.has(item.id)
        ? { ...item, isBeverage: childBeverageByItemId.get(item.id) }
        : item
    ),
  };
}

// GET /api/orders
router.get("/orders", async (req, res) => {
  try {
    const { paymentStatus, status, tableId, cashRegisterId, noTable, userId, source, excludeSource } = req.query;

    let whereConditions: any[] = [];

    if (paymentStatus) {
      whereConditions.push(eq(schema.orders.paymentStatus, paymentStatus as any));
    } else {
      // Sin filtro explícito de pago: nunca devolver pedidos web cuyo pago
      // no se haya confirmado como exitoso (Stripe falló, se quedó a medias,
      // o nunca se completó) — si no, quedan visibles en el POS como si
      // fueran una orden real en curso aunque nadie haya cobrado nada.
      // "authorized" cuenta como confirmado: con captura manual, la tarjeta
      // ya quedó retenida con éxito (el cobro real llega después, al marcar
      // "ready") — un pedido aceptado y en cocina debe seguir visible aunque
      // todavía no se le haya hecho el cargo final.
      whereConditions.push(
        sql`(${schema.orders.source} != 'web' OR ${schema.orders.source} IS NULL OR ${schema.orders.paymentStatus} IN ('authorized', 'paid'))`
      );
    }

    if (status) {
      const statuses = (status as string).split(",");
      whereConditions.push(inArray(schema.orders.status, statuses as any));
    }

    if (tableId) {
      whereConditions.push(eq(schema.orders.tableId, tableId as string));
    }

    // Filter for takeout/delivery orders (no table)
    if (noTable === "true") {
      whereConditions.push(isNull(schema.orders.tableId));
    }

    if (cashRegisterId) {
      whereConditions.push(eq(schema.orders.cashRegisterId, cashRegisterId as string));
    }

    if (userId) {
      whereConditions.push(eq(schema.orders.userId, userId as string));
    }

    if (source) {
      whereConditions.push(eq(schema.orders.source, source as string));
    }

    if (excludeSource) {
      whereConditions.push(sql`${schema.orders.source} != ${excludeSource as string} OR ${schema.orders.source} IS NULL`);
    }

    // All known POS, Dispatch, and dashboard callers send at least one of the
    // filters below. Keep those historical, explicit views unbounded; only the
    // truly broad polling request is scoped to today's service day and 200 rows.
    const hasExplicitNarrowing = Boolean(
      paymentStatus || status || tableId || cashRegisterId || noTable === "true" || userId || source || excludeSource
    );
    if (!hasExplicitNarrowing) {
      whereConditions.push(
        sql`${schema.orders.createdAt} >= date_trunc('day', now() AT TIME ZONE 'America/Mexico_City')`
      );
    }

    const orders = await db.query.orders.findMany({
      where: whereConditions.length > 0 ? and(...whereConditions) : undefined,
      with: {
        items: {
          with: {
            product: {
              columns: {
                id: true,
                name: true,
                description: true,
                price: true,
                categoryId: true,
                groupId: true,
                hasVariants: true,
                variants: true,
                active: true,
                createdAt: true,
                updatedAt: true,
              },
              with: {
                category: {
                  columns: {
                    id: true,
                    name: true,
                    isBeverage: true,
                    createdAt: true,
                  },
                },
              },
            },
          },
        },
        table: true,
      },
      orderBy: desc(schema.orders.createdAt),
      ...(hasExplicitNarrowing ? {} : { limit: 200 }),
    });

    // Marcar cada item como bebida si su categoría es bebida O su flujo por
    // producto tiene isBeverage=true (para el ruteo "solo bebidas" del Dispatch).
    const productIds = Array.from(
      new Set(orders.flatMap((o) => (o.items || []).map((i: any) => i.productId)))
    );
    let beverageFlowIds = new Set<string>();
    if (productIds.length > 0) {
      const flows = await db
        .select({ productId: schema.productFlows.productId })
        .from(schema.productFlows)
        .where(
          and(
            inArray(schema.productFlows.productId, productIds),
            eq(schema.productFlows.isBeverage, true)
          )
        );
      beverageFlowIds = new Set(flows.map((f) => f.productId));
    }

    // Nombre del mesero (quien abrió la orden) para la tarjeta del Pase. Consulta
    // aparte con solo id+nombre: un `with: { user }` arrastraría pinHash.
    const userIds = Array.from(new Set(orders.map((o) => o.userId).filter(Boolean))) as string[];
    const waiterNames = new Map<string, string>();
    if (userIds.length > 0) {
      const users = await db
        .select({ id: schema.userProfiles.id, name: schema.userProfiles.name })
        .from(schema.userProfiles)
        .where(inArray(schema.userProfiles.id, userIds));
      for (const u of users) if (u.name) waiterNames.set(u.id, u.name);
    }

    const serialized = orders.map((o) => ({
      ...o,
      waiterName: (o.userId && waiterNames.get(o.userId)) || null,
      items: (o.items || []).map((it: any) => ({
        ...it,
        isBeverage:
          it.product?.category?.isBeverage === true ||
          beverageFlowIds.has(it.productId),
      })),
    }));

    res.json(serialized);
  } catch (error) {
    console.error("Error fetching orders:", error);
    res.status(500).json({ error: "Error al obtener órdenes" });
  }
});

// GET /api/orders/history?registerId=...
router.get("/orders/history", async (req, res) => {
  try {
    const { registerId } = req.query;

    if (!registerId) {
      return res.status(400).json({ error: "registerId es requerido" });
    }

    const orders = await db.query.orders.findMany({
      where: and(
        eq(schema.orders.cashRegisterId, registerId as string),
        eq(schema.orders.paymentStatus, "paid")
      ),
      with: {
        items: true,
        table: true,
        payments: true,
      },
      orderBy: desc(schema.orders.createdAt),
    });

    const firstOrder = orders[0];
    console.log(`[history] Found ${orders.length} orders. First order discount:`, firstOrder?.discountAmount, firstOrder?.discountName);
    res.json(orders);
  } catch (error) {
    console.error("Error fetching orders history:", error);
    res.status(500).json({ error: "Error al obtener historial de órdenes" });
  }
});

// GET /api/orders/:id
router.get("/orders/:id", async (req, res) => {
  try {
    const { id } = req.params;

    const order = await db.query.orders.findFirst({
      where: eq(schema.orders.id, id),
      with: {
        items: true,
      },
    });

    if (!order) {
      return res.status(404).json({ error: "Orden no encontrada" });
    }

    res.json(order);
  } catch (error) {
    console.error("Error fetching order:", error);
    res.status(500).json({ error: "Error al obtener orden" });
  }
});

// POST /api/orders
router.post("/orders", async (req, res) => {
  try {
    const {
      tableId,
      customerName,
      cashRegisterId,
      employeeId,
      status,
      items,
    } = req.body;

    console.log("🛎️ [POST /api/orders] status:", status, "tableId:", tableId, "items count:", items?.length);

    // Defensa server-side: si el pedido va directo a cocina (status
    // "preparing"), exigir caja abierta — protege contra clientes
    // desincronizados (offline queue, versión vieja de la app) que se
    // saltaron el gate del lado del cliente en handleSendToKitchen. Modo
    // Práctica nunca toca caja, así que queda exento.
    if (status === "preparing" && req.body.isPractice !== true) {
      const openRegister = await db.query.cashRegisters.findFirst({
        where: eq(schema.cashRegisters.status, "open"),
      });
      if (!openRegister) {
        return res.status(409).json({ error: "Caja cerrada. Abre la caja para poder comandar.", code: "REGISTER_CLOSED" });
      }
    }

    const orderId = randomUUID();

    // Prepare order items before opening the transaction so the only database
    // work inside it is the atomic order/items/totals/table-status change.
    let orderSubtotal = 0;
    let preparedItems: PreparedOrderItemWrites | null = null;
    if (items && items.length > 0) {
      preparedItems = await prepareOrderItemWrites(orderId, items);
      orderSubtotal = preparedItems.orderSubtotal;
    }

    // Neon HTTP does not support Drizzle's callback transaction API; db.batch
    // is its supported single server-side transaction endpoint.
    const statements: any[] = [
      db.insert(schema.orders).values({
        id: orderId,
        tableId: tableId || null,
        customerName: customerName || null,
        cashRegisterId: cashRegisterId || null,
        userId: req.body.userId || employeeId || null,
        guestCount: req.body.guestCount || 1,
        status: status || "pending",
        paymentStatus: "pending",
        subtotal: "0",
        total: "0",
        tip: "0",
        source: req.body.source || "pos",
        isPractice: req.body.isPractice === true,
      }),
    ];
    if (preparedItems) {
      // Keep these ordered statements in one Neon transaction: parent UUIDs,
      // then children that reference them, then selections that reference both.
      if (preparedItems.parentRows.length > 0) {
        statements.push(db.insert(schema.orderItems).values(preparedItems.parentRows));
      }
      if (preparedItems.childRows.length > 0) {
        statements.push(db.insert(schema.orderItems).values(preparedItems.childRows));
      }
      if (preparedItems.selectionRows.length > 0) {
        statements.push(db.insert(schema.orderItemSelections).values(preparedItems.selectionRows));
      }
      statements.push(
        db
          .update(schema.orders)
          .set({
            subtotal: orderSubtotal.toString(),
            total: orderSubtotal.toString(),
          })
          .where(eq(schema.orders.id, orderId))
      );
    }
    if (tableId) {
      statements.push(
        db.update(schema.tables).set({ status: "occupied" }).where(eq(schema.tables.id, tableId))
      );
    }
    await db.batch(statements as any);
    console.log("🛎️ [POST /api/orders] Created order:", orderId, "tableId:", tableId || null);

    // Both reads can run concurrently after the transaction commits.
    const [completeOrder, updatedTable] = await Promise.all([
      db.query.orders.findFirst({
        where: eq(schema.orders.id, orderId),
        with: { items: true },
      }),
      tableId
        ? db.query.tables.findFirst({ where: eq(schema.tables.id, tableId) })
        : Promise.resolve(null),
    ]);
    const tableNumber = updatedTable?.number ?? null;
    if (updatedTable) emitTableUpdated(updatedTable);

    // Trazabilidad: quién comandó qué, a qué mesa/orden, y cuándo — el primer
    // envío a cocina pasa por aquí (rondas siguientes de la misma orden pasan
    // por POST /orders/:id/send-to-kitchen).
    if (status === "preparing" && (req.body.userId || employeeId)) {
      db.insert(schema.auditLog)
        .values({
          userId: req.body.userId || employeeId,
          action: "order.sent_to_kitchen",
          entityType: "order",
          entityId: orderId,
          details: JSON.stringify({
            orderNumber: completeOrder?.orderNumber,
            tableNumber,
            itemCount: items?.length ?? 0,
            itemNames: (items ?? []).map((item: any) => item.productName),
          }),
        })
        .catch((e: unknown) => console.error("[order.sent_to_kitchen] audit log falló:", e));
    }

    const orderWithServerBeverageFlags = addServerChildBeverageFlags(
      completeOrder,
      preparedItems?.childBeverageByItemId ?? new Map()
    );
    emitOrderNew(orderWithServerBeverageFlags);
    res.json(orderWithServerBeverageFlags);

    // Imprimir la comanda DESPUÉS de responder — el pedido ya quedó guardado
    // bien independientemente de que esto tenga éxito o no (con reintentos,
    // ver lib/kitchenPrint.ts). Solo para órdenes que van directo a cocina
    // (status "preparing" con items) — drafts/split-tickets no imprimen aquí.
    if (status === "preparing" && items && items.length > 0 && completeOrder) {
      const parentNames = new Map((completeOrder.items || []).map((item: any) => [item.id, item.productName]));
      printKitchenComanda({
        orderNumber: completeOrder.orderNumber,
        tableNumber,
        customerName: customerName || null,
        guestCount: req.body.guestCount || null,
        isDelivery: !tableId,
        isPractice: completeOrder.isPractice,
        items: (completeOrder.items || []).map((item: any) => ({
          orderItemId: item.id,
          productId: item.productId,
          productName: item.productName,
          quantity: item.quantity,
          seat: item.seat,
          course: item.course,
          notes: item.notes,
          frostingName: item.frostingName,
          dryToppingName: item.dryToppingName,
          extraName: item.extraName,
          customModifiers: item.customModifiers,
          parentName: item.parentItemId ? parentNames.get(item.parentItemId) : null,
          isPackageChild: item.parentItemId !== null,
          packageLabel: item.packageLabel,
        })),
      }).catch((e) => console.error("[kitchenPrint] error imprimiendo orden nueva:", e));
    }
  } catch (error) {
    if (error instanceof FlowItemPayloadError) {
      return res.status(400).json({ error: error.message });
    }
    console.error("🛎️ [POST /api/orders] ERROR:", error);
    console.error("🛎️ [POST /api/orders] ERROR stack:", (error as Error).stack);
    res.status(500).json({ error: "Error al crear orden" });
  }
});

// POST /api/orders/:id/items
/**
 * Cuenta cobrada: lo que seguía "en preparación" ya se sirvió (o ya no importa).
 * Se marca entregado para que no quede colgado en el Pase. `delivered_at` NO se
 * toca: las métricas de cocina y el estimado de espera solo cuentan lo que el
 * Pase marcó de verdad.
 */
async function closeOutPendingItems(orderId: string) {
  await db
    .update(schema.orderItems)
    .set({ deliveredToTable: true })
    .where(and(
      eq(schema.orderItems.orderId, orderId),
      eq(schema.orderItems.voided, false),
      eq(schema.orderItems.deliveredToTable, false)
    ))
    .catch((e) => console.error("[pay] no se pudieron cerrar los platillos pendientes:", e));
}

/** Cuenta cobrada, cancelada o reembolsada: ya no acepta platillos. */
function isOrderClosed(order: { paymentStatus?: string | null; status?: string | null }) {
  return ["paid", "refunded"].includes(order.paymentStatus ?? "") || order.status === "cancelled";
}

router.post("/orders/:id/items", async (req, res) => {
  try {
    const { id } = req.params;
    const { items } = req.body;

    if (!items || items.length === 0) {
      return res.status(400).json({ error: "items es requerido" });
    }

    const order = await db.query.orders.findFirst({
      where: eq(schema.orders.id, id),
    });

    if (!order) {
      return res.status(404).json({ error: "Orden no encontrada" });
    }
    // Otro iPad ya cobró o canceló esta cuenta. Sin esto, un iPad que se quedó
    // con la mesa abierta metía platillos a una cuenta cerrada: salían a cocina,
    // nunca se cobraban y la mesa se quedaba "ocupada" sin cuenta.
    if (isOrderClosed(order)) {
      return res.status(409).json({ error: "Esta cuenta ya se cerró en otro dispositivo.", code: "ORDER_CLOSED" });
    }

    const preparedItems = await prepareOrderItemWrites(id, items);
    const itemStatements: any[] = [];
    if (preparedItems.parentRows.length > 0) {
      itemStatements.push(db.insert(schema.orderItems).values(preparedItems.parentRows));
    }
    if (preparedItems.childRows.length > 0) {
      itemStatements.push(db.insert(schema.orderItems).values(preparedItems.childRows));
    }
    if (preparedItems.selectionRows.length > 0) {
      itemStatements.push(db.insert(schema.orderItemSelections).values(preparedItems.selectionRows));
    }
    await db.batch(itemStatements as any);

    // Recalcular el subtotal desde TODOS los items en la BD (excluye anulados e
    // invitados). Esto es seguro ante concurrencia: si dos iPads agregan a la
    // misma mesa a la vez, los inserts son aditivos y el total se recomputa
    // completo — no se pisa el total con un valor viejo leído en memoria.
    const allItems = await db
      .select({
        subtotal: schema.orderItems.subtotal,
        voided: schema.orderItems.voided,
        isGuest: schema.orderItems.isGuest,
      })
      .from(schema.orderItems)
      .where(eq(schema.orderItems.orderId, id));
    const newSubtotal = allItems
      .filter((i) => !i.voided && !i.isGuest)
      .reduce((sum, i) => sum + (parseFloat(i.subtotal ?? "0") || 0), 0);

    // If order was "ready" (all previous items delivered), reset to "preparing" so KDS sees new items
    const statusUpdate: any = {
      subtotal: newSubtotal.toString(),
      total: newSubtotal.toString(),
    };
    if (order.status === "ready") {
      statusUpdate.status = "preparing";
      console.log(`🔄 Order ${id} reset from "ready" to "preparing" due to new items`);
    }

    await db
      .update(schema.orders)
      .set(statusUpdate)
      .where(eq(schema.orders.id, id));

    const updatedOrder = await db.query.orders.findFirst({
      where: eq(schema.orders.id, id),
      with: {
        items: true,
      },
    });

    const orderWithServerBeverageFlags = addServerChildBeverageFlags(
      updatedOrder,
      preparedItems.childBeverageByItemId
    );
    emitOrderUpdated(orderWithServerBeverageFlags);
    res.json(orderWithServerBeverageFlags);

    // Imprimir SOLO los items recién agregados (no toda la orden de nuevo) —
    // después de responder, con reintentos server-side (ver lib/kitchenPrint.ts).
    let tableNumber: string | null = null;
    if (order.tableId) {
      const table = await db.query.tables.findFirst({ where: eq(schema.tables.id, order.tableId) });
      tableNumber = table?.number ?? null;
    }
    const parentNames = new Map((updatedOrder?.items || []).map((item: any) => [item.id, item.productName]));
    printKitchenComanda({
      orderNumber: order.orderNumber,
      tableNumber,
      customerName: order.customerName,
      guestCount: order.guestCount,
      isDelivery: !order.tableId,
      isPractice: order.isPractice,
      items: (updatedOrder?.items || []).filter((item: any) => preparedItems.parentRows.some((row) => row.id === item.id) || preparedItems.childRows.some((row) => row.id === item.id)).map((item: any) => ({
        orderItemId: item.id,
        productId: item.productId,
        productName: item.productName,
        quantity: item.quantity,
        seat: item.seat,
        course: item.course,
        notes: item.notes,
        frostingName: item.frostingName,
        dryToppingName: item.dryToppingName,
        extraName: item.extraName,
        customModifiers: item.customModifiers,
        parentName: item.parentItemId ? parentNames.get(item.parentItemId) : null,
        isPackageChild: item.parentItemId !== null,
        packageLabel: item.packageLabel,
      })),
    }).catch((e) => console.error("[kitchenPrint] error imprimiendo items agregados:", e));
  } catch (error) {
    if (error instanceof FlowItemPayloadError) {
      return res.status(400).json({ error: error.message });
    }
    console.error("Error adding items to order:", error);
    res.status(500).json({ error: "Error al agregar items" });
  }
});

// PATCH /api/orders/:id
router.patch("/orders/:id", async (req, res) => {
  try {
    const { id } = req.params;
    const updates = req.body;

    const [updatedOrder] = await db
      .update(schema.orders)
      .set(updates)
      .where(eq(schema.orders.id, id))
      .returning();

    if (!updatedOrder) {
      return res.status(404).json({ error: "Orden no encontrada" });
    }

    const completeOrder = await db.query.orders.findFirst({
      where: eq(schema.orders.id, id),
      with: {
        items: true,
      },
    });

    emitOrderUpdated(completeOrder);
    res.json(completeOrder);
  } catch (error) {
    console.error("Error updating order:", error);
    res.status(500).json({ error: "Error al actualizar orden" });
  }
});

// PATCH /api/orders/:id/status
router.patch("/orders/:id/status", async (req, res) => {
  try {
    const { id } = req.params;
    const { status } = req.body;

    if (!status) {
      return res.status(400).json({ error: "status es requerido" });
    }

    const existingOrder = await db.query.orders.findFirst({ where: eq(schema.orders.id, id) });
    if (!existingOrder) {
      return res.status(404).json({ error: "Orden no encontrada" });
    }

    // Pedidos web con captura manual: el cobro real se hace justo aquí, al
    // marcar "ready" — para recoger es cuando ya está listo, para domicilio
    // es antes de marcarlo "delivered" (enviado), que llega en un paso
    // aparte más adelante. Si Stripe rechaza la captura (la tarjeta ya no
    // pasa, la autorización expiró, etc.) NO se marca "ready" — el staff
    // necesita saberlo y resolverlo (cobro alterno en persona) en vez de que
    // la cocina entregue algo que nunca se llegó a cobrar de verdad.
    if (
      status === "ready" &&
      existingOrder.source === "web" &&
      existingOrder.paymentStatus === "authorized" &&
      existingOrder.stripePaymentIntentId
    ) {
      try {
        await captureStripePayment(existingOrder.stripePaymentIntentId);
      } catch (captureError: any) {
        console.error("[orders/:id/status] error al capturar el cobro:", captureError);
        return res.status(402).json({
          error:
            "No se pudo cobrar el pedido — la tarjeta del cliente fue rechazada al intentar capturar el pago. El pedido NO se marcó como listo.",
          code: "CAPTURE_FAILED",
          detail: captureError?.message,
        });
      }
      // El webhook payment_intent.succeeded marca paymentStatus="paid" (y
      // engancha la caja abierta) al llegar — no se duplica aquí para evitar
      // carreras entre este request y el webhook.
    }

    const [updatedOrder] = await db
      .update(schema.orders)
      .set({ status })
      .where(eq(schema.orders.id, id))
      .returning();

    if (!updatedOrder) {
      return res.status(404).json({ error: "Orden no encontrada" });
    }

    const completeOrder = await db.query.orders.findFirst({
      where: eq(schema.orders.id, id),
      with: {
        items: true,
      },
    });

    emitOrderUpdated(completeOrder);

    // Pedidos web: avisa por WhatsApp cuando el POS marca listo / en camino.
    if (completeOrder?.source === "web" && completeOrder.customerPhone) {
      if (status === "ready") notifyOrderReady(completeOrder).catch(() => {});
      if (status === "delivered") notifyOrderOutForDelivery(completeOrder).catch(() => {});
    }

    res.json(completeOrder);
  } catch (error) {
    console.error("Error updating order status:", error);
    res.status(500).json({ error: "Error al actualizar estado" });
  }
});

// DELETE /api/orders/:id
// Soft-cancel: NO se borra la orden — se marca status="cancelled" para conservar
// el registro (auditoría). Solo aplica a órdenes NO pagadas; las pagadas deben
// reembolsarse con POST /api/orders/:id/refund (así nunca se pierde un ingreso ni
// queda una orden pagada fuera de sincronía con el corte).
router.delete("/orders/:id", async (req, res) => {
  try {
    const { id } = req.params;

    const order = await db.query.orders.findFirst({
      where: eq(schema.orders.id, id),
    });

    if (!order) {
      return res.status(404).json({ error: "Orden no encontrada" });
    }

    if (order.paymentStatus === "paid") {
      return res.status(400).json({
        error: "La orden ya está pagada; usa reembolso para anularla",
        code: "ORDER_ALREADY_PAID",
      });
    }

    // Pedido con tarjeta retenida pero aún sin cobrar (captura manual): libera
    // el hold en vez de bloquear — nunca se cobró nada, así que no hace falta
    // ningún reembolso.
    if (order.paymentStatus === "authorized" && order.stripePaymentIntentId) {
      try {
        await cancelStripePaymentIntent(order.stripePaymentIntentId);
      } catch (e) {
        console.error("[orders/:id DELETE] error al liberar la retención en Stripe:", e);
        return res.status(502).json({ error: "No se pudo liberar la retención de la tarjeta en Stripe" });
      }
    }

    const [cancelledOrder] = await db
      .update(schema.orders)
      .set({
        status: "cancelled",
        ...(order.paymentStatus === "authorized" ? { paymentStatus: "canceled" as any } : {}),
        updatedAt: new Date(),
      })
      .where(eq(schema.orders.id, id))
      .returning();

    await unmergeByOrderId(id);
    // Also dissolve any merge on the freed table itself, in case the merge was
    // created before this order existed (so it isn't linked by orderId).
    if (cancelledOrder.tableId) await unmergeByTableId(cancelledOrder.tableId);

    // Free the table if this dine-in order was occupying it — pero no si
    // quedan otros tickets (split-into-tickets) sin pagar en esa misma mesa.
    if (cancelledOrder.tableId) {
      const stillOccupied = await hasOtherUnpaidOrdersAtTable(cancelledOrder.tableId, id);
      if (!stillOccupied) {
        await db
          .update(schema.tables)
          .set({ status: "available" })
          .where(eq(schema.tables.id, cancelledOrder.tableId));
        const freedTable = await db.query.tables.findFirst({
          where: eq(schema.tables.id, cancelledOrder.tableId),
        });
        if (freedTable) emitTableUpdated(freedTable);
      }
    }

    emitOrderUpdated({ ...cancelledOrder, cancelled: true });
    res.json({ success: true, message: "Orden cancelada" });
  } catch (error) {
    console.error("Error cancelling order:", error);
    res.status(500).json({ error: "Error al cancelar orden" });
  }
});

// POST /api/orders/:id/refund  { pin, reason }
// Anula una orden YA PAGADA. Requiere PIN de gerente (rol admin). Marca la orden
// como paymentStatus="refunded" + status="cancelled" (sale del corte y de las
// listas activas), y deja una transacción "refund" con el motivo/gerente para
// auditoría. La orden NO se borra.
router.post("/orders/:id/refund", async (req, res) => {
  try {
    const { id } = req.params;
    const { pin, reason } = req.body;

    if (!pin || String(pin).length !== 4) {
      return res.status(400).json({ error: "PIN de gerente requerido (4 dígitos)" });
    }

    // Verificar PIN contra un empleado admin activo.
    const admins = await db.query.userProfiles.findMany({
      where: and(
        eq(schema.userProfiles.active, true),
        eq(schema.userProfiles.role, "admin")
      ),
    });
    let manager = null;
    for (const a of admins) {
      if (a.pinHash && (await bcrypt.compare(String(pin), a.pinHash))) {
        manager = a;
        break;
      }
    }
    if (!manager) {
      return res.status(403).json({ error: "PIN de gerente inválido" });
    }

    const order = await db.query.orders.findFirst({
      where: eq(schema.orders.id, id),
    });
    if (!order) {
      return res.status(404).json({ error: "Orden no encontrada" });
    }
    // Con captura manual, un pedido puede llegar aquí como "authorized"
    // (tarjeta retenida, nunca cobrada) — ahí no hace falta reembolso, solo
    // liberar el hold. Solo "paid" (ya capturado) necesita un reembolso real.
    if (order.paymentStatus !== "paid" && order.paymentStatus !== "authorized") {
      return res.status(400).json({ error: "Solo se pueden reembolsar órdenes pagadas o con pago autorizado" });
    }

    const isAuthorizedOnly = order.paymentStatus === "authorized";

    // Pedido online (Stripe): devolver el dinero (si ya se cobró) o liberar la
    // retención (si solo estaba autorizado) antes de actualizar la orden.
    if (order.paymentMethod === "online" && order.stripePaymentIntentId) {
      try {
        if (isAuthorizedOnly) {
          await cancelStripePaymentIntent(order.stripePaymentIntentId);
        } else {
          await refundStripePayment(order.stripePaymentIntentId);
        }
      } catch (e) {
        console.error("[refund] Stripe falló:", e);
        return res.status(502).json({
          error: isAuthorizedOnly
            ? "No se pudo liberar la retención de la tarjeta en Stripe"
            : "No se pudo emitir el reembolso en Stripe",
        });
      }
    }

    const [refundedOrder] = await db
      .update(schema.orders)
      .set({
        paymentStatus: (isAuthorizedOnly ? "canceled" : "refunded") as any,
        status: "cancelled",
        updatedAt: new Date(),
      })
      .where(eq(schema.orders.id, id))
      .returning();

    // Transacción de reembolso (auditoría). El corte excluye la orden por su
    // paymentStatus, así que no se resta doble.
    if (order.cashRegisterId) {
      await db.insert(schema.cashRegisterTransactions).values({
        registerId: order.cashRegisterId,
        type: "refund",
        amount: order.total || "0",
        paymentMethod: order.paymentMethod ?? undefined,
        orderId: id,
        userId: manager.id,
        description: `Reembolso orden #${order.orderNumber}${reason ? `: ${reason}` : ""} (por ${manager.name})`,
      });
    }

    // Liberar mesa si aplica — pero no si quedan otros tickets sin pagar.
    if (refundedOrder.tableId) {
      const stillOccupied = await hasOtherUnpaidOrdersAtTable(refundedOrder.tableId, id);
      if (!stillOccupied) {
        await db
          .update(schema.tables)
          .set({ status: "available" })
          .where(eq(schema.tables.id, refundedOrder.tableId));
        const freedTable = await db.query.tables.findFirst({
          where: eq(schema.tables.id, refundedOrder.tableId),
        });
        if (freedTable) emitTableUpdated(freedTable);
        await unmergeByTableId(refundedOrder.tableId);
      }
    }
    await unmergeByOrderId(id);

    emitOrderUpdated({ ...refundedOrder, refunded: true });
    res.json({
      success: true,
      message: isAuthorizedOnly
        ? "Orden cancelada. No se cobró nada al cliente — solo se liberó la retención de su tarjeta."
        : "Orden reembolsada. El monto cobrado se devolverá al cliente en 5–10 días hábiles.",
      order: refundedOrder,
    });
  } catch (error) {
    console.error("Error refunding order:", error);
    res.status(500).json({ error: "Error al reembolsar orden" });
  }
});

// POST /api/orders/:id/tip  { tip, tipPaymentMethod }
// Agrega/edita la propina de una orden YA PAGADA (ej. el cliente definió la
// propina después de cerrar). Actualiza tip, método y total a nivel BD; como el
// corte y la barrita leen order.tip/tipPaymentMethod en vivo, ventas del día,
// propinas y efectivo esperado se recalculan solos. No aplica a split.
router.post("/orders/:id/tip", async (req, res) => {
  try {
    const { id } = req.params;
    const { tip, tipPaymentMethod } = req.body;

    const tipAmount = parseFloat(tip ?? "0");
    if (isNaN(tipAmount) || tipAmount < 0) {
      return res.status(400).json({ error: "Propina inválida" });
    }

    const order = await db.query.orders.findFirst({
      where: eq(schema.orders.id, id),
    });
    if (!order) {
      return res.status(404).json({ error: "Orden no encontrada" });
    }
    if (order.paymentStatus !== "paid") {
      return res.status(400).json({ error: "Solo se puede agregar propina a órdenes pagadas" });
    }

    // Split: la propina vive por pago en orderPayments; no se soporta aquí.
    const splits = await db.query.orderPayments.findMany({
      where: eq(schema.orderPayments.orderId, id),
    });
    if (splits.length > 0) {
      return res.status(400).json({ error: "No disponible en órdenes con pago dividido" });
    }

    const subtotal = parseFloat(order.subtotal || "0");
    const newTotal = (subtotal + tipAmount).toFixed(2);

    const [updated] = await db
      .update(schema.orders)
      .set({
        tip: tipAmount.toFixed(2),
        tipPaymentMethod: tipPaymentMethod || order.paymentMethod || "cash",
        total: newTotal,
        updatedAt: new Date(),
      })
      .where(eq(schema.orders.id, id))
      .returning();

    emitOrderUpdated(updated);
    res.json({ success: true, order: updated });
  } catch (error) {
    console.error("Error adding tip to order:", error);
    res.status(500).json({ error: "Error al agregar propina" });
  }
});

// POST /api/orders/:id/payment-details
// Corrige los datos de pago de una orden YA PAGADA desde el historial de caja:
// método de pago general, monto de propina y método de propina. Recalcula el
// total y sincroniza la transacción de venta ligada. Como el corte/reportes
// leen order.paymentMethod / order.tip / order.tipPaymentMethod EN VIVO, todo
// lo que depende (ventas por método, propinas por método, efectivo esperado,
// comisiones) se recalcula solo — sirve para caja abierta o cerrada.
// No aplica a: órdenes con pago dividido, pedidos web/online, plataformas.
router.post("/orders/:id/payment-details", async (req, res) => {
  try {
    const { id } = req.params;
    const { paymentMethod, tip, tipPaymentMethod, employeeId } = req.body;

    const CORRECTABLE = ["cash", "card", "terminal_mercadopago", "transfer"];

    const order = await db.query.orders.findFirst({ where: eq(schema.orders.id, id) });
    if (!order) return res.status(404).json({ error: "Orden no encontrada" });
    if (order.paymentStatus !== "paid") {
      return res.status(400).json({ error: "Solo se pueden corregir órdenes pagadas" });
    }
    if (order.source === "web" || order.paymentMethod === "online" || order.paymentMethod === "platform_delivery") {
      return res.status(400).json({ error: "Los pedidos en línea o de plataforma no se editan aquí" });
    }

    const splits = await db.query.orderPayments.findMany({
      where: eq(schema.orderPayments.orderId, id),
    });
    if (splits.length > 0) {
      return res.status(400).json({ error: "No disponible en órdenes con pago dividido" });
    }

    const newPaymentMethod = (paymentMethod ?? order.paymentMethod ?? "cash") as string;
    if (!CORRECTABLE.includes(newPaymentMethod)) {
      return res.status(400).json({ error: "Método de pago no válido" });
    }

    const tipAmount = tip !== undefined && tip !== null ? parseFloat(String(tip)) : parseFloat(order.tip || "0");
    if (isNaN(tipAmount) || tipAmount < 0) {
      return res.status(400).json({ error: "Propina inválida" });
    }

    let newTipMethod = (tipPaymentMethod ?? order.tipPaymentMethod ?? newPaymentMethod) as string;
    if (tipAmount === 0) newTipMethod = newPaymentMethod;
    if (!CORRECTABLE.includes(newTipMethod)) {
      return res.status(400).json({ error: "Método de propina no válido" });
    }

    const subtotal = parseFloat(order.subtotal || "0");
    const newTotal = (subtotal + tipAmount).toFixed(2);

    const [updated] = await db
      .update(schema.orders)
      .set({
        paymentMethod: newPaymentMethod as any,
        tip: tipAmount.toFixed(2),
        tipPaymentMethod: newTipMethod as any,
        total: newTotal,
        updatedAt: new Date(),
      })
      .where(eq(schema.orders.id, id))
      .returning();

    // Mantener la transacción de venta ligada consistente con el nuevo método/total.
    await db
      .update(schema.cashRegisterTransactions)
      .set({ paymentMethod: newPaymentMethod as any, amount: newTotal })
      .where(
        and(
          eq(schema.cashRegisterTransactions.orderId, id),
          eq(schema.cashRegisterTransactions.type, "sale")
        )
      );

    await db
      .insert(schema.auditLog)
      .values({
        userId: employeeId || order.userId || null,
        action: "order.payment_details_corrected",
        entityType: "order",
        entityId: id,
        details: JSON.stringify({
          before: {
            paymentMethod: order.paymentMethod,
            tip: order.tip,
            tipPaymentMethod: order.tipPaymentMethod,
            total: order.total,
          },
          after: {
            paymentMethod: newPaymentMethod,
            tip: tipAmount.toFixed(2),
            tipPaymentMethod: newTipMethod,
            total: newTotal,
          },
        }),
      })
      .catch((e) => console.error("[payment-details] audit log falló:", e));

    emitOrderUpdated(updated);
    emitOrderPaid(updated);
    res.json({ success: true, order: updated });
  } catch (error) {
    console.error("Error corrigiendo datos de pago:", error);
    res.status(500).json({ error: "Error al corregir los datos de pago" });
  }
});

// POST /api/orders/:id/send-to-kitchen
router.post("/orders/:id/send-to-kitchen", async (req, res) => {
  try {
    const { id } = req.params;
    const { employeeId, itemNames, itemCount, course } = req.body;

    // The order lookup and register check are independent reads. Running them
    // together removes one Neon round-trip while retaining the same gate.
    const [existingOrder, openRegister] = await Promise.all([
      db.query.orders.findFirst({ where: eq(schema.orders.id, id) }),
      db.query.cashRegisters.findFirst({ where: eq(schema.cashRegisters.status, "open") }),
    ]);
    if (!existingOrder) {
      return res.status(404).json({ error: "Orden no encontrada" });
    }
    if (isOrderClosed(existingOrder)) {
      return res.status(409).json({ error: "Esta cuenta ya se cerró en otro dispositivo.", code: "ORDER_CLOSED" });
    }

    // Misma defensa que en POST /api/orders: exige caja abierta salvo Modo
    // Práctica, para clientes desincronizados que se saltaron el gate local.
    if (!existingOrder.isPractice) {
      if (!openRegister) {
        return res.status(409).json({ error: "Caja cerrada. Abre la caja para poder comandar.", code: "REGISTER_CLOSED" });
      }
    }

    // The table snapshot is independent of the status mutation, so fetch it
    // while the update is in flight instead of after the complete order read.
    const [[updatedOrder], updatedTable] = await Promise.all([
      db
        .update(schema.orders)
        .set({ status: "preparing" })
        .where(eq(schema.orders.id, id))
        .returning(),
      existingOrder.tableId
        ? db.query.tables.findFirst({ where: eq(schema.tables.id, existingOrder.tableId) })
        : Promise.resolve(null),
    ]);

    if (!updatedOrder) {
      return res.status(404).json({ error: "Orden no encontrada" });
    }

    // Get complete order with items
    const completeOrder = await db.query.orders.findFirst({
      where: eq(schema.orders.id, id),
      with: {
        items: true,
      },
    });

    console.log("📦 send-to-kitchen: completeOrder.id=", completeOrder?.id, "tableId=", completeOrder?.tableId, "status=", completeOrder?.status);
    emitOrderUpdated(completeOrder);

    // Trazabilidad: ronda adicional a una orden ya existente (la primera
    // ronda se audita en POST /api/orders). itemNames/itemCount los manda el
    // cliente porque order_items no trae un timestamp de "cuándo se mandó
    // esta ronda" — es la misma limitación que ya tiene printComanda.
    if (employeeId) {
      db.insert(schema.auditLog)
        .values({
          userId: employeeId,
          action: "order.sent_to_kitchen",
          entityType: "order",
          entityId: id,
          details: JSON.stringify({
            orderNumber: completeOrder?.orderNumber,
            itemCount: itemCount ?? null,
            itemNames: itemNames ?? null,
            course: course ?? null,
          }),
        })
        .catch((e: unknown) => console.error("[order.sent_to_kitchen] audit log falló:", e));
    }

    // Emit table:updated if dine-in so all POS clients refresh the table
    if (updatedTable) emitTableUpdated(updatedTable);

    res.json({ success: true, order: completeOrder });
  } catch (error) {
    console.error("Error sending to kitchen:", error);
    res.status(500).json({ error: "Error al enviar a cocina" });
  }
});

// POST /api/orders/:id/reprint-comanda
// Reintento manual: por si el print-server/túnel estuvo caído cuando se
// disparó la impresión automática (al crear la orden / agregar items). No
// crea ni modifica nada, solo vuelve a mandar TODOS los items activos de la
// orden a imprimir. A diferencia de la impresión automática, aquí SÍ se
// espera el resultado — el staff quiere saber al toque si funcionó.
router.post("/orders/:id/reprint-comanda", async (req, res) => {
  try {
    const { id } = req.params;
    // itemIds opcional: si viene, reimprime SOLO esos items (p.ej. una ronda
    // concreta desde el board del Pase); si no, reimprime toda la orden.
    const { itemIds } = req.body || {};
    const order = await db.query.orders.findFirst({
      where: eq(schema.orders.id, id),
      with: { items: true },
    });
    if (!order) return res.status(404).json({ error: "Orden no encontrada" });

    let activeItems = (order.items || []).filter((i: any) => !i.voided && !i.isGuest);
    if (Array.isArray(itemIds) && itemIds.length > 0) {
      const wanted = new Set(itemIds);
      activeItems = activeItems.filter((i: any) => wanted.has(i.id) || (i.parentItemId && wanted.has(i.parentItemId)));
    }
    const parentNames = new Map((order.items || []).map((item: any) => [item.id, item.productName]));
    if (activeItems.length === 0) {
      return res.status(400).json({ error: "La orden no tiene items para imprimir" });
    }

    let tableNumber: string | null = null;
    if (order.tableId) {
      const table = await db.query.tables.findFirst({ where: eq(schema.tables.id, order.tableId) });
      tableNumber = table?.number ?? null;
    }

    const success = await printKitchenComanda({
      orderNumber: order.orderNumber,
      tableNumber,
      customerName: order.customerName,
      guestCount: order.guestCount,
      isDelivery: !order.tableId,
      isPractice: order.isPractice,
      isReprint: true,
      items: activeItems.map((item: any) => ({
        orderItemId: item.id,
        productId: item.productId,
        productName: item.productName,
        quantity: item.quantity,
        seat: item.seat,
        course: item.course,
        notes: item.notes,
        frostingName: item.frostingName,
        dryToppingName: item.dryToppingName,
        extraName: item.extraName,
        customModifiers: item.customModifiers,
        parentName: item.parentItemId ? parentNames.get(item.parentItemId) : null,
        isPackageChild: item.parentItemId !== null,
        packageLabel: item.packageLabel,
      })),
    });

    if (!success) {
      return res.status(502).json({ error: "No se pudo imprimir — revisa la impresora/conexión e intenta de nuevo" });
    }
    res.json({ success: true });
  } catch (error) {
    console.error("Error reimprimiendo comanda:", error);
    res.status(500).json({ error: "Error al reimprimir" });
  }
});

// POST /api/orders/:id/pay
router.post("/orders/:id/pay", async (req, res) => {
  try {
    const { id } = req.params;
    const {
      paymentMethod,
      amountPaid,
      tip,
      tipPaymentMethod,
      loyaltyCardId,
      loyaltyStamps,
      employeeId,
      discount,
      discountName,
      discountId,
      subtotal,
    } = req.body;

    if (!paymentMethod) {
      return res.status(400).json({ error: "paymentMethod es requerido" });
    }

    const order = await db.query.orders.findFirst({
      where: eq(schema.orders.id, id),
    });

    if (!order) {
      return res.status(404).json({ error: "Orden no encontrada" });
    }

    // Anti-doble-cobro: si ya está pagada, no volver a cobrar ni duplicar la
    // transacción de caja (protege contra doble tap / reintentos de red).
    if (order.paymentStatus === "paid") {
      return res.status(409).json({ error: "La orden ya está pagada", code: "ALREADY_PAID" });
    }

    // Órdenes de Modo Práctica nunca se cobran — son solo entrenamiento.
    if (order.isPractice) {
      return res.status(400).json({ error: "Esta orden es de Modo Práctica y no se puede cobrar", code: "PRACTICE_ORDER" });
    }

    // Find open cash register
    const openRegister = await db.query.cashRegisters.findFirst({
      where: eq(schema.cashRegisters.status, "open"),
    });

    const tipAmount = parseFloat(tip || "0");
    const subtotalAmount = subtotal ? parseFloat(subtotal) : parseFloat(order.subtotal);
    const totalWithTip = (subtotalAmount + tipAmount).toString();

    const isTakeout = !order.tableId;

    const updates: any = {
      paymentMethod,
      paymentStatus: "paid",
      paidAt: new Date(),
      amountPaid: amountPaid || totalWithTip,
      tip: tip || "0",
      tipPaymentMethod: tipPaymentMethod || paymentMethod,
      subtotal: subtotalAmount.toString(),
      total: totalWithTip,
    };

    if (discount && parseFloat(discount) > 0) {
      updates.discountAmount = discount.toString();
      updates.discountName = discountName || "Descuento";
      if (discountId && UUID_RE.test(discountId)) updates.discountId = discountId;
    }

    if (openRegister) {
      updates.cashRegisterId = openRegister.id;
    }

    if (loyaltyCardId) {
      updates.loyaltyCardId = loyaltyCardId;
    }

    // Mesa o cuenta de empleado: cobrar = cerrar. Para llevar se cobra ANTES de
    // prepararse y se cierra con "Marcar listo". Las de empleado no pasan por ese
    // flujo: antes se quedaban "preparing" para siempre (hubo 79 en prod, que el
    // Pase descargaba completas en cada actualización).
    const closesOnPay = !isTakeout || order.source === "employee";
    if (closesOnPay) {
      updates.status = "completed";
    }

    console.log(`[pay] Updating order ${id} with:`, JSON.stringify(updates));
    const [updatedOrder] = await db
      .update(schema.orders)
      .set(updates)
      .where(eq(schema.orders.id, id))
      .returning();
    if (closesOnPay) await closeOutPendingItems(id);
    console.log(`[pay] Order updated. discountAmount=${updatedOrder?.discountAmount}, discountName=${updatedOrder?.discountName}`);

    // Create cash register transaction
    if (openRegister) {
      await db.insert(schema.cashRegisterTransactions).values({
        registerId: openRegister.id,
        type: "sale",
        amount: amountPaid || order.total,
        paymentMethod,
        orderId: id,
        userId: employeeId || order.userId,
        description: `Venta orden #${order.orderNumber}`,
      });
    }

    // Trazabilidad: quién cerró/cobró esta cuenta.
    if (employeeId || order.userId) {
      db.insert(schema.auditLog)
        .values({
          userId: employeeId || order.userId,
          action: "order.paid",
          entityType: "order",
          entityId: id,
          details: JSON.stringify({
            orderNumber: order.orderNumber,
            paymentMethod,
            total: totalWithTip,
            tip: tip || "0",
          }),
        })
        .catch((e: unknown) => console.error("[order.paid] audit log falló:", e));
    }

    const completeOrder = await db.query.orders.findFirst({
      where: eq(schema.orders.id, id),
      with: {
        items: true,
      },
    });

    // Free table if dine-in — pero no si quedan otros tickets sin pagar.
    if (order.tableId) {
      const stillOccupied = await hasOtherUnpaidOrdersAtTable(order.tableId, id);
      if (!stillOccupied) {
        await db
          .update(schema.tables)
          .set({ status: "available" })
          .where(eq(schema.tables.id, order.tableId));

        const updatedTable = await db.query.tables.findFirst({
          where: eq(schema.tables.id, order.tableId),
        });
        if (updatedTable) {
          emitTableUpdated(updatedTable);
        }
        await unmergeByTableId(order.tableId);
      }
    }
    await unmergeByOrderId(id);

    // Handle loyalty stamps
    if (loyaltyCardId && loyaltyStamps > 0) {
      const card = await db.query.loyaltyCards.findFirst({
        where: eq(schema.loyaltyCards.id, loyaltyCardId),
      });
      if (card) {
        const newStamps = card.stamps + loyaltyStamps;
        const newRewards = Math.floor(newStamps / card.stampsPerReward);
        const remainingStamps = newStamps % card.stampsPerReward;
        const additionalRewards = newRewards > 0 ? newRewards : 0;

        await db
          .update(schema.loyaltyCards)
          .set({
            stamps: newRewards > 0 ? remainingStamps : newStamps,
            totalStamps: card.totalStamps + loyaltyStamps,
            rewardsAvailable: card.rewardsAvailable + additionalRewards,
            updatedAt: new Date(),
          })
          .where(eq(schema.loyaltyCards.id, loyaltyCardId));

        await db.insert(schema.loyaltyTransactions).values({
          cardId: loyaltyCardId,
          orderId: id,
          stampsAdded: loyaltyStamps,
        });

        const updatedCard = await db.query.loyaltyCards.findFirst({
          where: eq(schema.loyaltyCards.id, loyaltyCardId),
        });
        if (updatedCard) {
          sendAppleWalletPush(loyaltyCardId).catch(console.error);
          createOrUpdateGoogleWalletObject(updatedCard).catch(console.error);
        }
      }
    }

    emitOrderPaid(completeOrder);
    res.json(completeOrder);
  } catch (error) {
    console.error("Error paying order:", error);
    res.status(500).json({ error: "Error al pagar orden" });
  }
});

// POST /api/orders/:id/pay-split
router.post("/orders/:id/pay-split", async (req, res) => {
  try {
    const { id } = req.params;
    const { payments, loyaltyCardId, employeeId, discount, discountName, discountId, subtotal } = req.body;

    console.log(`[pay-split] Order ID: ${id}`);
    console.log(`[pay-split] Body:`, JSON.stringify(req.body, null, 2));

    if (!payments || payments.length === 0) {
      console.log(`[pay-split] ERROR: no payments`);
      return res.status(400).json({ error: "payments es requerido" });
    }

    const order = await db.query.orders.findFirst({
      where: eq(schema.orders.id, id),
    });

    if (!order) {
      console.log(`[pay-split] ERROR: order not found`);
      return res.status(404).json({ error: "Orden no encontrada" });
    }

    // Anti-doble-cobro: si ya está pagada, no procesar el split de nuevo.
    if (order.paymentStatus === "paid") {
      console.log(`[pay-split] ERROR: order already paid`);
      return res.status(409).json({ error: "La orden ya está pagada", code: "ALREADY_PAID" });
    }

    console.log(`[pay-split] Order found: #${order.orderNumber}, total=${order.total}, subtotal=${order.subtotal}`);

    // Calculate totals — tips are separate from order subtotal
    const totalAmounts = payments.reduce(
      (sum: number, p: any) => sum + parseFloat(p.amount),
      0
    );
    const totalTips = payments.reduce(
      (sum: number, p: any) => sum + parseFloat(p.tip || "0"),
      0
    );
    const totalPaid = totalAmounts + totalTips;
    const orderTotal = subtotal ? parseFloat(subtotal) : parseFloat(order.subtotal || order.total);

    console.log(`[pay-split] totalAmounts=${totalAmounts}, totalTips=${totalTips}, totalPaid=${totalPaid}, orderTotal=${orderTotal}`);
    console.log(`[pay-split] Payments breakdown:`, payments.map((p: any) => `${p.paymentMethod} amount=${p.amount} tip=${p.tip}`));

    if (Math.abs(totalAmounts - orderTotal) > 1) {
      console.log(`[pay-split] ERROR: total mismatch`);
      return res.status(400).json({
        error: `Total pagado ($${totalAmounts.toFixed(2)}) no coincide con total de orden ($${orderTotal.toFixed(2)})`,
      });
    }

    // Find open cash register
    const openRegister = await db.query.cashRegisters.findFirst({
      where: eq(schema.cashRegisters.status, "open"),
    });
    console.log(`[pay-split] Open register: ${openRegister?.id ?? "none"}`);

    // Create payment records
    const paymentRecords = payments.map((p: any, index: number) => ({
      orderId: id,
      sequenceNumber: index + 1,
      paymentMethod: p.paymentMethod,
      amount: p.amount,
      tip: p.tip || "0",
      tipPaymentMethod: p.tipPaymentMethod || p.paymentMethod,
    }));

    console.log(`[pay-split] Inserting ${paymentRecords.length} payment records`);
    await db.insert(schema.orderPayments).values(paymentRecords);
    console.log(`[pay-split] Payment records inserted`);

    // Update order
    const totalWithTip = (orderTotal + totalTips).toString();
    const isTakeout = !order.tableId;

    const updates: any = {
      paymentMethod: "split",
      paymentStatus: "paid",
      paidAt: new Date(),
      amountPaid: totalPaid.toString(),
      tip: totalTips.toString(),
      subtotal: orderTotal.toString(),
      total: totalWithTip,
    };

    if (discount && parseFloat(discount) > 0) {
      updates.discountAmount = discount.toString();
      updates.discountName = discountName || "Descuento";
      if (discountId && UUID_RE.test(discountId)) updates.discountId = discountId;
    }

    if (openRegister) {
      updates.cashRegisterId = openRegister.id;
    }

    if (loyaltyCardId) {
      updates.loyaltyCardId = loyaltyCardId;
    }

    // Mesa o cuenta de empleado: cobrar = cerrar. Para llevar se cobra ANTES de
    // prepararse y se cierra con "Marcar listo". Las de empleado no pasan por ese
    // flujo: antes se quedaban "preparing" para siempre (hubo 79 en prod, que el
    // Pase descargaba completas en cada actualización).
    const closesOnPay = !isTakeout || order.source === "employee";
    if (closesOnPay) {
      updates.status = "completed";
    }

    console.log(`[pay-split] Updating order with:`, updates);
    await db.update(schema.orders).set(updates).where(eq(schema.orders.id, id));
    console.log(`[pay-split] Order updated`);
    if (closesOnPay) await closeOutPendingItems(id);

    // Create cash register transactions per payment
    if (openRegister) {
      for (const p of payments) {
        await db.insert(schema.cashRegisterTransactions).values({
          registerId: openRegister.id,
          type: "sale",
          amount: (parseFloat(p.amount) + parseFloat(p.tip || "0")).toString(),
          paymentMethod: p.paymentMethod,
          orderId: id,
          userId: employeeId || order.userId,
          description: `Venta dividida orden #${order.orderNumber}`,
        });
      }
      console.log(`[pay-split] Cash register transactions created`);
    }

    // Trazabilidad: quién cerró/cobró esta cuenta (pago dividido).
    if (employeeId || order.userId) {
      db.insert(schema.auditLog)
        .values({
          userId: employeeId || order.userId,
          action: "order.paid",
          entityType: "order",
          entityId: id,
          details: JSON.stringify({
            orderNumber: order.orderNumber,
            paymentMethod: "split",
            total: totalWithTip,
            tip: totalTips.toString(),
          }),
        })
        .catch((e: unknown) => console.error("[order.paid] audit log falló:", e));
    }

    const completeOrder = await db.query.orders.findFirst({
      where: eq(schema.orders.id, id),
      with: { items: true },
    });

    // Free table if dine-in — pero no si quedan otros tickets sin pagar.
    if (order.tableId) {
      const stillOccupied = await hasOtherUnpaidOrdersAtTable(order.tableId, id);
      if (!stillOccupied) {
        await db
          .update(schema.tables)
          .set({ status: "available" })
          .where(eq(schema.tables.id, order.tableId));

        const updatedTable = await db.query.tables.findFirst({
          where: eq(schema.tables.id, order.tableId),
        });
        if (updatedTable) {
          emitTableUpdated(updatedTable);
        }
        await unmergeByTableId(order.tableId);
      }
    }
    await unmergeByOrderId(id);

    emitOrderPaid(completeOrder);
    res.json(completeOrder);
  } catch (error) {
    console.error("[pay-split] Error processing split payment:", error);
    res.status(500).json({ error: "Error al procesar pago dividido" });
  }
});

/**
 * Cuántas unidades de un incluido acompañan a `take` de las `total` unidades de
 * su platillo. Si la cantidad del incluido no es múltiplo (2 paquetes con el
 * incluido en 1) ya es "por paquete" y se conserva.
 */
function splitChildQuantity(childQuantity: number, total: number, take: number): number {
  return childQuantity % total === 0 ? (childQuantity / total) * take : childQuantity;
}

// POST /api/orders/:id/split-into-tickets
// Divide una orden en N órdenes/tickets separados — cada uno se cobra después
// con el flujo normal de pago de una sola orden (un solo método por ticket).
// Reemplaza al viejo "split-payment" (una orden, N métodos de pago mezclados).
// Body: { groups: { orderItemId: string; quantity: number }[][] }
// Cada array interno es un ticket nuevo; un mismo orderItemId puede repartirse
// entre varios grupos y/o dejar parte sin asignar (se queda en la orden padre).
router.post("/orders/:id/split-into-tickets", async (req, res) => {
  try {
    const { id } = req.params;
    const { groups } = req.body as { groups: { orderItemId: string; quantity: number }[][] };

    if (!Array.isArray(groups) || groups.length === 0 || !groups.some((g) => g.length > 0)) {
      return res.status(400).json({ error: "groups es requerido" });
    }

    const order = await db.query.orders.findFirst({
      where: eq(schema.orders.id, id),
      with: { items: true },
    });
    if (!order) return res.status(404).json({ error: "Orden no encontrada" });
    if (order.paymentStatus === "paid") {
      return res.status(409).json({ error: "La orden ya está pagada", code: "ALREADY_PAID" });
    }

    const itemsById = new Map(order.items.filter((i) => !i.voided).map((i) => [i.id, i]));

    // Los incluidos de un paquete no se asignan: SIEMPRE siguen a su platillo.
    // Antes se quedaban solos en la orden original y salía un ticket de puros $0.
    const childrenByParent = new Map<string, typeof order.items>();
    for (const item of order.items) {
      if (!item.parentItemId) continue;
      childrenByParent.set(item.parentItemId, [...(childrenByParent.get(item.parentItemId) || []), item]);
    }
    const followsParent = (itemId: string) => {
      const parentId = itemsById.get(itemId)?.parentItemId;
      return !!parentId && itemsById.has(parentId);
    };
    const ticketGroups = groups
      .map((group) => group.filter(({ orderItemId }) => !followsParent(orderItemId)))
      .filter((group) => group.length > 0);
    if (ticketGroups.length === 0) {
      return res.status(400).json({ error: "Los incluidos de un paquete van con su platillo" });
    }

    // Validar: cada item existe en esta orden, cantidades son enteros
    // positivos, y no se pide más de lo que hay.
    const requestedByItem = new Map<string, number>();
    const destinationsByItem = new Map<string, number>();
    for (const group of ticketGroups) {
      for (const { orderItemId, quantity } of group) {
        if (!itemsById.has(orderItemId)) {
          return res.status(400).json({ error: `Item no encontrado en esta orden: ${orderItemId}` });
        }
        if (!Number.isInteger(quantity) || quantity <= 0) {
          return res.status(400).json({ error: "Cantidad inválida en split-into-tickets" });
        }
        requestedByItem.set(orderItemId, (requestedByItem.get(orderItemId) || 0) + quantity);
        destinationsByItem.set(orderItemId, (destinationsByItem.get(orderItemId) || 0) + 1);
      }
    }
    for (const [itemId, requested] of requestedByItem) {
      const item = itemsById.get(itemId)!;
      if (requested > item.quantity) {
        return res.status(400).json({
          error: `Se pidieron ${requested} de "${item.productName}" pero la orden solo tiene ${item.quantity}`,
        });
      }
    }

    const splitGroupId = order.splitGroupId || order.id;
    const cents = (value: string | null) => Math.round(parseFloat(value || "0") * 100);

    // Selecciones de flujo de lo que se va a clonar (reimpresión de comanda).
    const selections = await db.query.orderItemSelections.findMany({
      where: inArray(schema.orderItemSelections.orderItemId, order.items.map((i) => i.id)),
    });

    // Lo que queda por repartir de cada renglón que se parte; el último pedazo
    // se lleva el residuo para que cuadre centavo a centavo.
    const remainingByItem = new Map<string, { quantity: number; subtotal: number; promo: number }>();

    const orderRows: any[] = [];
    const itemStatements: any[] = [];
    const movedItemIds = new Set<string>();

    for (const group of ticketGroups) {
      const ticketId = randomUUID();
      let ticketSubtotal = 0;

      for (const { orderItemId, quantity } of group) {
        const item = itemsById.get(orderItemId)!;
        const children = childrenByParent.get(orderItemId) || [];

        if (destinationsByItem.get(orderItemId) === 1 && quantity === item.quantity) {
          // Todo el renglón a un solo ticket: se mueve (conserva su id) con sus incluidos.
          const ids = [item.id, ...children.map((c) => c.id)];
          ids.forEach((itemId) => movedItemIds.add(itemId));
          itemStatements.push(
            db.update(schema.orderItems).set({ orderId: ticketId }).where(inArray(schema.orderItems.id, ids))
          );
          ticketSubtotal += cents(item.subtotal);
          continue;
        }

        // Se reparte: se clona la parte pedida, con sus incluidos y selecciones.
        const left = remainingByItem.get(orderItemId) || {
          quantity: item.quantity,
          subtotal: cents(item.subtotal),
          promo: cents(item.promotionDiscount),
        };
        const isLast = quantity === left.quantity;
        const subtotal = isLast ? left.subtotal : Math.round((left.subtotal * quantity) / left.quantity);
        const promo = isLast ? left.promo : Math.round((left.promo * quantity) / left.quantity);
        remainingByItem.set(orderItemId, {
          quantity: left.quantity - quantity,
          subtotal: left.subtotal - subtotal,
          promo: left.promo - promo,
        });
        ticketSubtotal += subtotal;

        const cloneIds = new Map<string, string>([[item.id, randomUUID()]]);
        children.forEach((child) => cloneIds.set(child.id, randomUUID()));
        itemStatements.push(
          db.insert(schema.orderItems).values({
            ...item,
            id: cloneIds.get(item.id)!,
            orderId: ticketId,
            parentItemId: null,
            quantity,
            subtotal: (subtotal / 100).toFixed(2),
            promotionDiscount: item.promotionDiscount === null ? null : (promo / 100).toFixed(2),
          })
        );
        if (children.length > 0) {
          itemStatements.push(
            db.insert(schema.orderItems).values(
              children.map((child) => ({
                ...child,
                id: cloneIds.get(child.id)!,
                orderId: ticketId,
                parentItemId: cloneIds.get(item.id)!,
                quantity: splitChildQuantity(child.quantity, item.quantity, quantity),
              }))
            )
          );
        }
        const clonedSelections = selections
          .filter((selection) => cloneIds.has(selection.orderItemId))
          .map((selection) => ({
            ...selection,
            id: randomUUID(),
            orderItemId: cloneIds.get(selection.orderItemId)!,
            childItemId: selection.childItemId ? cloneIds.get(selection.childItemId) ?? null : null,
          }));
        if (clonedSelections.length > 0) {
          itemStatements.push(db.insert(schema.orderItemSelections).values(clonedSelections));
        }
      }

      orderRows.push({
        id: ticketId,
        tableId: order.tableId,
        customerName: order.customerName,
        cashRegisterId: order.cashRegisterId,
        userId: order.userId,
        guestCount: 1,
        status: order.status,
        paymentStatus: "pending",
        subtotal: (ticketSubtotal / 100).toFixed(2),
        total: (ticketSubtotal / 100).toFixed(2),
        tip: "0",
        source: order.source,
        isPractice: order.isPractice,
        // El premio en % era sobre toda la cuenta: cada ticket lo conserva. La
        // tarjeta NO se copia, o cada ticket sumaría su propio sello.
        loyaltyDiscountPct: order.loyaltyDiscountPct,
        splitGroupId,
      });
    }

    // Lo que sobró de los renglones partidos se queda en la orden original.
    for (const [itemId, left] of remainingByItem) {
      const item = itemsById.get(itemId)!;
      if (left.quantity <= 0) {
        // Los incluidos y selecciones se van en cascada.
        itemStatements.push(db.delete(schema.orderItems).where(eq(schema.orderItems.id, itemId)));
        continue;
      }
      itemStatements.push(
        db
          .update(schema.orderItems)
          .set({
            quantity: left.quantity,
            subtotal: (left.subtotal / 100).toFixed(2),
            promotionDiscount: item.promotionDiscount === null ? null : (left.promo / 100).toFixed(2),
          })
          .where(eq(schema.orderItems.id, itemId))
      );
      for (const child of childrenByParent.get(itemId) || []) {
        itemStatements.push(
          db
            .update(schema.orderItems)
            .set({ quantity: splitChildQuantity(child.quantity, item.quantity, left.quantity) })
            .where(eq(schema.orderItems.id, child.id))
        );
      }
    }

    const staying = order.items.filter(
      (i) => !i.voided && !movedItemIds.has(i.id) && (remainingByItem.get(i.id)?.quantity ?? 1) > 0
    );
    const parentIsEmpty = !staying.some((i) => !followsParent(i.id));
    const parentSubtotal = staying.reduce(
      (sum, i) => sum + (remainingByItem.get(i.id)?.subtotal ?? cents(i.subtotal)),
      0
    );
    const parentUpdates: any = {
      subtotal: (parentSubtotal / 100).toFixed(2),
      total: (parentSubtotal / 100).toFixed(2),
      updatedAt: new Date(),
      ...(parentIsEmpty ? { status: "cancelled" } : { splitGroupId }),
    };

    // Un solo batch (transacción): nunca queda una cuenta a medio dividir.
    await db.batch([
      db.insert(schema.orders).values(orderRows),
      ...itemStatements,
      db.update(schema.orders).set(parentUpdates).where(eq(schema.orders.id, id)),
    ] as any);

    const tickets = await db.query.orders.findMany({
      where: inArray(schema.orders.id, orderRows.map((row) => row.id)),
      with: { items: true },
      orderBy: schema.orders.orderNumber,
    });
    tickets.forEach((ticket) => emitOrderNew(ticket));

    const completeParent = await db.query.orders.findFirst({
      where: eq(schema.orders.id, id),
      with: { items: true },
    });
    emitOrderUpdated(completeParent);

    res.json({ parent: completeParent, tickets });
  } catch (error) {
    console.error("[split-into-tickets] Error:", error);
    res.status(500).json({ error: "Error al dividir la orden en tickets" });
  }
});

// POST /api/orders/:id/complete
// Used by POS to explicitly finalize a takeout order after payment.
// Sets status to "completed" so the order disappears from KDS.
router.post("/orders/:id/complete", async (req, res) => {
  try {
    const { id } = req.params;

    const order = await db.query.orders.findFirst({
      where: eq(schema.orders.id, id),
    });

    if (!order) {
      return res.status(404).json({ error: "Orden no encontrada" });
    }

    // "Completar orden" solo aplica a órdenes ya pagadas (flujo de llevar).
    if (order.paymentStatus !== "paid") {
      return res.status(400).json({ error: "La orden debe estar pagada para completarse" });
    }

    await db
      .update(schema.orders)
      .set({ status: "completed" })
      .where(eq(schema.orders.id, id));

    const updatedOrder = await db.query.orders.findFirst({
      where: eq(schema.orders.id, id),
      with: { items: true },
    });

    if (updatedOrder) {
      emitOrderUpdated(updatedOrder);
    }

    res.json(updatedOrder);
  } catch (error) {
    console.error("Error completing order:", error);
    res.status(500).json({ error: "Error al finalizar orden" });
  }
});

// POST /api/orders/transfer  (body: { orderId, newTableId }) — used by Bruma POS/iOS
router.post("/orders/transfer", async (req, res) => {
  try {
    const { orderId, newTableId } = req.body;

    if (!orderId || !newTableId) {
      return res.status(400).json({ error: "orderId y newTableId son requeridos" });
    }

    const order = await db.query.orders.findFirst({
      where: eq(schema.orders.id, orderId),
    });

    if (!order) {
      return res.status(404).json({ error: "Orden no encontrada" });
    }

    const oldTableId = order.tableId;

    await db
      .update(schema.orders)
      .set({ tableId: newTableId, updatedAt: new Date() })
      .where(eq(schema.orders.id, orderId));

    if (oldTableId) {
      await db
        .update(schema.tables)
        .set({ status: "available" })
        .where(eq(schema.tables.id, oldTableId));

      const oldTable = await db.query.tables.findFirst({
        where: eq(schema.tables.id, oldTableId),
      });
      if (oldTable) {
        emitTableUpdated(oldTable);
      }
    }

    await db
      .update(schema.tables)
      .set({ status: "occupied" })
      .where(eq(schema.tables.id, newTableId));

    const newTable = await db.query.tables.findFirst({
      where: eq(schema.tables.id, newTableId),
    });
    if (newTable) {
      emitTableUpdated(newTable);
    }

    const updatedOrder = await db.query.orders.findFirst({
      where: eq(schema.orders.id, orderId),
      with: { items: true },
    });

    emitOrderUpdated(updatedOrder);
    res.json(updatedOrder);
  } catch (error) {
    console.error("Error transferring order:", error);
    res.status(500).json({ error: "Error al transferir orden" });
  }
});

// POST /api/orders/:id/transfer
router.post("/orders/:id/transfer", async (req, res) => {
  try {
    const { id } = req.params;
    const { newTableId } = req.body;

    if (!newTableId) {
      return res.status(400).json({ error: "newTableId es requerido" });
    }

    const order = await db.query.orders.findFirst({
      where: eq(schema.orders.id, id),
    });

    if (!order) {
      return res.status(404).json({ error: "Orden no encontrada" });
    }

    const oldTableId = order.tableId;

    // Update order
    await db
      .update(schema.orders)
      .set({ tableId: newTableId, updatedAt: new Date() })
      .where(eq(schema.orders.id, id));

    // Free old table
    if (oldTableId) {
      await db
        .update(schema.tables)
        .set({ status: "available" })
        .where(eq(schema.tables.id, oldTableId));

      const oldTable = await db.query.tables.findFirst({
        where: eq(schema.tables.id, oldTableId),
      });
      if (oldTable) {
        emitTableUpdated(oldTable);
      }
    }

    // Occupy new table
    await db
      .update(schema.tables)
      .set({ status: "occupied" })
      .where(eq(schema.tables.id, newTableId));

    const newTable = await db.query.tables.findFirst({
      where: eq(schema.tables.id, newTableId),
    });
    if (newTable) {
      emitTableUpdated(newTable);
    }

    const updatedOrder = await db.query.orders.findFirst({
      where: eq(schema.orders.id, id),
      with: {
        items: true,
      },
    });

    emitOrderUpdated(updatedOrder);
    res.json(updatedOrder);
  } catch (error) {
    console.error("Error transferring order:", error);
    res.status(500).json({ error: "Error al transferir orden" });
  }
});

// PATCH /api/order-items/:id/void
router.patch("/order-items/:id/void", async (req, res) => {
  try {
    const { id } = req.params;
    const { voidReason, voidedBy } = req.body;
    console.log("[PATCH /order-items/:id/void] id=", id, "body=", JSON.stringify(req.body));

    const [voidedRows] = await db.batch([
      db
        .update(schema.orderItems)
        .set({
          voided: true,
          voidReason: voidReason || "Cancelado",
          voidedBy: voidedBy || null,
        })
        .where(eq(schema.orderItems.id, id))
        .returning(),
      db
        .update(schema.orderItems)
        .set({
          voided: true,
          voidReason: voidReason || "Cancelado",
          voidedBy: voidedBy || null,
        })
        .where(eq(schema.orderItems.parentItemId, id))
        .returning(),
    ] as any);
    const [voidedItem] = voidedRows as any[];

    if (!voidedItem) {
      return res.status(404).json({ error: "Item no encontrado" });
    }

    const order = await db.query.orders.findFirst({
      where: eq(schema.orders.id, voidedItem.orderId),
      with: { items: true },
    });

    emitOrderUpdated(order);
    res.json(voidedItem);
  } catch (error) {
    console.error("[PATCH /order-items/:id/void] 500 error:", error);
    res.status(500).json({ error: "Error al anular item" });
  }
});

// PATCH /api/orders/:id/items/:itemId/void  (iOS legacy path)
router.patch("/orders/:id/items/:itemId/void", async (req, res) => {
  try {
    const { itemId } = req.params;
    const { voidReason, voidedBy } = req.body;
    console.log("[PATCH /orders/:id/items/:itemId/void] itemId=", itemId, "body=", JSON.stringify(req.body));

    const [voidedRows] = await db.batch([
      db
        .update(schema.orderItems)
        .set({
          voided: true,
          voidReason: voidReason || "Cancelado",
          voidedBy: voidedBy || null,
        })
        .where(eq(schema.orderItems.id, itemId))
        .returning(),
      db
        .update(schema.orderItems)
        .set({
          voided: true,
          voidReason: voidReason || "Cancelado",
          voidedBy: voidedBy || null,
        })
        .where(eq(schema.orderItems.parentItemId, itemId))
        .returning(),
    ] as any);
    const [voidedItem] = voidedRows as any[];

    if (!voidedItem) {
      return res.status(404).json({ error: "Item no encontrado" });
    }

    const order = await db.query.orders.findFirst({
      where: eq(schema.orders.id, voidedItem.orderId),
      with: { items: true },
    });

    emitOrderUpdated(order);
    res.json(voidedItem);
  } catch (error) {
    console.error("[PATCH /orders/:id/items/:itemId/void] 500 error:", error);
    res.status(500).json({ error: "Error al anular item" });
  }
});

// POST /api/orders/:id/items/:itemId/replace
// Admin "Reemplazar item" from the POS cart, for an item already in the DB.
// Body: { items, quantity?, reason?, employeeId? } — `items` has the exact shape
// of POST /orders/:id/items (flow selections, package children with
// parentIndex), so the replacement goes through the same flow the waiter used.
// In ONE batch: voids the old item (or just `quantity` units of it), inserts the
// new rows and recalculates the subtotal. Deliberately does NOT print a
// comanda (unlike POST /orders/:id/items) — it's a correction, not a new round.
//  - Package child (entrada/bebida inside a package): exactly one top-level
//    item, re-hung under the same parent at $0 (children never charge). The
//    POS picks it in the package's own flow step and sends that step's choice
//    as `hostSelection`: the parent's selection row is re-pointed to the new
//    child, and the price difference of the options (e.g. a +$15 premium
//    drink) is applied to the parent, where package deltas always live.
//  - Package parent: always replaced whole, its children are voided with it.
//  - New rows inherit seat, course, delivered and guest state from the old one.
router.post("/orders/:id/items/:itemId/replace", async (req, res) => {
  try {
    const { id: orderId, itemId } = req.params;
    const { items, quantity, reason, employeeId, hostSelection } = req.body || {};

    if (!Array.isArray(items) || items.length === 0) {
      return res.status(400).json({ error: "items es requerido" });
    }

    const target = await db.query.orderItems.findFirst({
      where: and(eq(schema.orderItems.id, itemId), eq(schema.orderItems.orderId, orderId)),
    });
    if (!target || target.voided) {
      return res.status(404).json({ error: "Item no encontrado" });
    }

    const isChildTarget = target.parentItemId !== null;
    if (isChildTarget && (items.length !== 1 || items[0].parentIndex != null)) {
      return res.status(400).json({ error: "Un incluido del paquete solo se puede cambiar por un platillo sin paquete" });
    }

    const hasChildren = !isChildTarget && (
      await db.select({ id: schema.orderItems.id })
        .from(schema.orderItems)
        .where(and(eq(schema.orderItems.parentItemId, itemId), eq(schema.orderItems.voided, false)))
        .limit(1)
    ).length > 0;

    const requested = parseInt(quantity, 10);
    const replaceQty = isChildTarget || hasChildren || !Number.isInteger(requested)
      ? target.quantity
      : Math.min(Math.max(requested, 1), target.quantity);
    const isPartial = replaceQty < target.quantity;

    const prepared = await prepareOrderItemWrites(orderId, items);
    // created_at is inherited too, so the replacement keeps the original's place
    // in the cart (sorted by created_at) — right after it when only some units change.
    const anchor = new Date(target.createdAt).getTime() + (isPartial ? 1 : 0);
    let rowOffset = 0;
    const inherit = (row: any) => ({
      ...row,
      createdAt: new Date(anchor + rowOffset++),
      seat: target.seat,
      course: target.course,
      deliveredToTable: target.deliveredToTable,
      isGuest: target.isGuest,
      loyaltyReward: target.loyaltyReward,
      subtotal: target.isGuest ? "0" : row.subtotal,
    });
    let parentRows = prepared.parentRows.map(inherit);
    let childRows = prepared.childRows.map(inherit);
    if (isChildTarget) {
      childRows = parentRows.map((row) => ({
        ...row,
        parentItemId: target.parentItemId,
        packageLabel: null,
        quantity: target.quantity,
        unitPrice: "0",
        subtotal: "0",
        promotionId: null,
        promotionName: null,
        originalPrice: null,
        promotionDiscount: null,
      }));
      parentRows = [];
    }

    const newName = items[0].productName || "otro producto";
    const voidReason = reason || `Reemplazado por ${newName}`;
    const statements: any[] = [];
    if (isPartial) {
      const remaining = target.quantity - replaceQty;
      statements.push(
        db.update(schema.orderItems)
          .set({ quantity: remaining, subtotal: (parseFloat(target.unitPrice) * remaining).toFixed(2) })
          .where(eq(schema.orderItems.id, itemId))
      );
    } else {
      const voidFields = { voided: true, voidReason, voidedBy: employeeId || null };
      statements.push(db.update(schema.orderItems).set(voidFields).where(eq(schema.orderItems.id, itemId)));
      statements.push(db.update(schema.orderItems).set(voidFields).where(eq(schema.orderItems.parentItemId, itemId)));
    }
    if (parentRows.length > 0) statements.push(db.insert(schema.orderItems).values(parentRows));
    if (childRows.length > 0) statements.push(db.insert(schema.orderItems).values(childRows));
    if (prepared.selectionRows.length > 0) {
      statements.push(db.insert(schema.orderItemSelections).values(prepared.selectionRows));
    }

    if (isChildTarget && target.parentItemId) {
      const parentId = target.parentItemId;
      const newChildId = childRows[0].id;
      const sumDeltas = (rows: { priceDelta: string | null }[]) =>
        rows.reduce((sum, row) => sum + (parseFloat(row.priceDelta ?? "0") || 0), 0);

      // Old delta: the parent's choice that emitted this child + the child's own subflow.
      const [hostRows, ownRows] = await Promise.all([
        db.select({ id: schema.orderItemSelections.id, priceDelta: schema.orderItemSelections.priceDelta })
          .from(schema.orderItemSelections)
          .where(and(eq(schema.orderItemSelections.orderItemId, parentId), eq(schema.orderItemSelections.childItemId, itemId))),
        db.select({ priceDelta: schema.orderItemSelections.priceDelta })
          .from(schema.orderItemSelections)
          .where(eq(schema.orderItemSelections.orderItemId, itemId)),
      ]);
      const oldDelta = sumDeltas(hostRows) + sumDeltas(ownRows);
      const newDelta = (parseFloat(hostSelection?.priceDelta) || 0)
        + (items[0].selections || []).reduce((sum: number, sel: any) => sum + (parseFloat(sel.priceDelta) || 0), 0);
      const diff = newDelta - oldDelta;

      if (Math.abs(diff) > 0.001) {
        const parent = await db.query.orderItems.findFirst({ where: eq(schema.orderItems.id, parentId) });
        if (parent) {
          const unitPrice = Math.max(0, parseFloat(parent.unitPrice) + diff);
          statements.push(
            db.update(schema.orderItems)
              .set({
                unitPrice: unitPrice.toFixed(2),
                subtotal: parent.isGuest ? "0" : (unitPrice * parent.quantity).toFixed(2),
              })
              .where(eq(schema.orderItems.id, parentId))
          );
        }
      }

      if (hostSelection?.nodeTitle && hostSelection?.optionLabel) {
        const fields = {
          flowId: selectionUuid(hostSelection.flowId, "flowId"),
          nodeId: selectionUuid(hostSelection.nodeId, "nodeId"),
          optionId: selectionUuid(hostSelection.optionId, "optionId", true),
          nodeTitle: hostSelection.nodeTitle,
          optionLabel: hostSelection.optionLabel,
          priceDelta: String(parseFloat(hostSelection.priceDelta) || 0),
          refProductId: selectionUuid(hostSelection.refProductId, "refProductId"),
          refVariantName: hostSelection.refVariantName || null,
          refListPrice: hostSelection.refListPrice != null ? String(hostSelection.refListPrice) : null,
          childItemId: newChildId,
        };
        if (hostRows.length > 0) {
          statements.push(
            db.update(schema.orderItemSelections).set(fields).where(eq(schema.orderItemSelections.id, hostRows[0].id))
          );
        } else {
          statements.push(
            db.insert(schema.orderItemSelections).values({ id: randomUUID(), orderItemId: parentId, sortOrder: 0, ...fields })
          );
        }
      }
    }
    await db.batch(statements as any);

    // Same recalculation as POST /orders/:id/items (voided and guest excluded).
    const allItems = await db
      .select({ subtotal: schema.orderItems.subtotal, voided: schema.orderItems.voided, isGuest: schema.orderItems.isGuest })
      .from(schema.orderItems)
      .where(eq(schema.orderItems.orderId, orderId));
    const newSubtotal = allItems
      .filter((i) => !i.voided && !i.isGuest)
      .reduce((sum, i) => sum + (parseFloat(i.subtotal ?? "0") || 0), 0);
    await db
      .update(schema.orders)
      .set({ subtotal: newSubtotal.toString(), total: newSubtotal.toString(), updatedAt: new Date() })
      .where(eq(schema.orders.id, orderId));

    const updatedOrder = await db.query.orders.findFirst({
      where: eq(schema.orders.id, orderId),
      with: { items: true },
    });
    const orderWithFlags = addServerChildBeverageFlags(updatedOrder, prepared.childBeverageByItemId);
    emitOrderUpdated(orderWithFlags);
    res.json(orderWithFlags);

    if (employeeId) {
      db.insert(schema.auditLog)
        .values({
          userId: employeeId,
          action: "order.item_replaced",
          entityType: "order",
          entityId: orderId,
          details: JSON.stringify({
            orderNumber: updatedOrder?.orderNumber,
            from: target.productName,
            to: items.map((item: any) => item.productName),
            quantity: replaceQty,
            packageChild: isChildTarget,
          }),
        })
        .catch((e: unknown) => console.error("[order.item_replaced] audit log falló:", e));
    }
  } catch (error) {
    if (error instanceof FlowItemPayloadError) {
      return res.status(400).json({ error: error.message });
    }
    console.error("[POST /orders/:id/items/:itemId/replace] error:", error);
    res.status(500).json({ error: "Error al reemplazar item" });
  }
});

// PATCH /api/order-items/:id  (update quantity, unitPrice, and/or product)
router.patch("/order-items/:id", async (req, res) => {
  try {
    const { id } = req.params;
    const { productId, productName, quantity, unitPrice, notes, customModifiers } = req.body;
    console.log("[PATCH /api/order-items/:id] id=", id, "body=", JSON.stringify(req.body));

    const isProductChange = productId && productName && unitPrice !== undefined;
    const isQuantityChange = quantity !== undefined && unitPrice !== undefined;

    if (!isProductChange && !isQuantityChange) {
      console.log("[PATCH /api/order-items/:id] 400 - missing fields");
      return res.status(400).json({ error: "Proporciona (productId, productName, unitPrice) o (quantity, unitPrice)" });
    }

    const existing = await db
      .select({
        quantity: schema.orderItems.quantity,
        orderId: schema.orderItems.orderId,
        parentItemId: schema.orderItems.parentItemId,
      })
      .from(schema.orderItems)
      .where(eq(schema.orderItems.id, id))
      .limit(1);

    if (!existing.length) {
      console.log("[PATCH /api/order-items/:id] 404 - item not found");
      return res.status(404).json({ error: "Item no encontrado" });
    }

    if (existing[0].parentItemId !== null) {
      return res.status(409).json({ error: "Los items hijos de un paquete no se editan directamente" });
    }

    const { orderId } = existing[0];
    const finalQty = isQuantityChange ? parseInt(quantity, 10) : existing[0].quantity;
    const finalPrice = parseFloat(unitPrice);
    const newSubtotal = (finalPrice * finalQty).toFixed(2);
    console.log("[PATCH /api/order-items/:id] finalQty=", finalQty, "finalPrice=", finalPrice, "newSubtotal=", newSubtotal);

    const updateFields: Record<string, unknown> = {
      unitPrice: finalPrice.toString(),
      quantity: finalQty,
      subtotal: newSubtotal,
    };

    if (isProductChange) {
      updateFields.productId = productId;
      updateFields.productName = productName;
    }

    if (notes !== undefined) {
      updateFields.notes = notes;
    }

    if (customModifiers !== undefined) {
      updateFields.customModifiers = customModifiers;
    }

    console.log("[PATCH /api/order-items/:id] updateFields=", JSON.stringify(updateFields));

    const [updated] = await db
      .update(schema.orderItems)
      .set(updateFields)
      .where(eq(schema.orderItems.id, id))
      .returning();

    console.log("[PATCH /api/order-items/:id] updated=", updated);

    // Los incluidos de un paquete van por unidad: si el padre pasa de 2 a 1,
    // su entrada y bebida también (los hijos no se editan directo, ver 409).
    const oldQty = Math.max(1, existing[0].quantity || 1);
    if (isQuantityChange && finalQty !== oldQty) {
      const children = await db
        .select({ id: schema.orderItems.id, quantity: schema.orderItems.quantity })
        .from(schema.orderItems)
        .where(and(eq(schema.orderItems.parentItemId, id), eq(schema.orderItems.voided, false)));
      for (const child of children) {
        const perUnit = Math.max(1, Math.floor((child.quantity || 1) / oldQty));
        await db
          .update(schema.orderItems)
          .set({ quantity: perUnit * finalQty })
          .where(eq(schema.orderItems.id, child.id));
      }
    }

    // Recalc order total
    const allItems = await db
      .select({ subtotal: schema.orderItems.subtotal, voided: schema.orderItems.voided })
      .from(schema.orderItems)
      .where(eq(schema.orderItems.orderId, orderId));

    const newTotal = allItems
      .filter((i) => !i.voided)
      .reduce((sum, i) => sum + parseFloat(i.subtotal ?? "0"), 0)
      .toFixed(2);

    console.log("[PATCH /api/order-items/:id] newTotal=", newTotal);

    await db
      .update(schema.orders)
      .set({ total: newTotal, subtotal: newTotal, updatedAt: new Date() })
      .where(eq(schema.orders.id, orderId));

    const order = await db.query.orders.findFirst({
      where: eq(schema.orders.id, orderId),
      with: { items: true },
    });
    emitOrderUpdated(order);

    res.json(updated);
  } catch (error) {
    console.error("[PATCH /api/order-items/:id] 500 error:", error);
    res.status(500).json({ error: "Error al actualizar item", detail: String(error) });
  }
});

// PATCH /api/order-items/:id/deliver
router.patch("/order-items/:id/deliver", async (req, res) => {
  try {
    const { id } = req.params;
    console.log("[PATCH /order-items/:id/deliver] id=", id);

    const [deliveredItem] = await db
      .update(schema.orderItems)
      .set({
        status: "delivered",
        deliveredAt: new Date(),
      })
      .where(eq(schema.orderItems.id, id))
      .returning();

    if (!deliveredItem) {
      return res.status(404).json({ error: "Item no encontrado" });
    }

    const order = await db.query.orders.findFirst({
      where: eq(schema.orders.id, deliveredItem.orderId),
      with: { items: true },
    });

    emitOrderUpdated(order);
    res.json(deliveredItem);
  } catch (error) {
    console.error("[PATCH /order-items/:id/deliver] 500 error:", error);
    res.status(500).json({ error: "Error al entregar item" });
  }
});

// PATCH /api/orders/:id/items/:itemId/deliver  (iOS legacy path)
router.patch("/orders/:id/items/:itemId/deliver", async (req, res) => {
  try {
    const { itemId } = req.params;
    console.log("[PATCH /orders/:id/items/:itemId/deliver] itemId=", itemId);

    const [deliveredItem] = await db
      .update(schema.orderItems)
      .set({
        status: "delivered",
        deliveredAt: new Date(),
      })
      .where(eq(schema.orderItems.id, itemId))
      .returning();

    if (!deliveredItem) {
      return res.status(404).json({ error: "Item no encontrado" });
    }

    const order = await db.query.orders.findFirst({
      where: eq(schema.orders.id, deliveredItem.orderId),
      with: { items: true },
    });

    emitOrderUpdated(order);
    res.json(deliveredItem);
  } catch (error) {
    console.error("[PATCH /orders/:id/items/:itemId/deliver] 500 error:", error);
    res.status(500).json({ error: "Error al entregar item" });
  }
});

// POST /api/order-items/batch-unready
// Deshace el "entregado" de items (desde el board del Pase: tap para desmarcar,
// o "Deshacer" en la franja de órdenes recién completadas). Si la orden ya se
// había auto-completado a "ready" por tener todo entregado, la regresa a
// "preparing" para que vuelva a aparecer en el board.
router.post("/order-items/batch-unready", async (req, res) => {
  try {
    const { itemIds } = req.body;
    if (!itemIds || itemIds.length === 0) {
      return res.status(400).json({ error: "itemIds es requerido" });
    }

    await db
      .update(schema.orderItems)
      .set({ deliveredToTable: false, deliveredAt: null })
      .where(inArray(schema.orderItems.id, itemIds));

    const items = await db.query.orderItems.findMany({
      where: inArray(schema.orderItems.id, itemIds),
    });

    if (items.length > 0) {
      let order = await db.query.orders.findFirst({
        where: eq(schema.orders.id, items[0].orderId),
        with: { items: true },
      });
      // Solo revertir dine-in (mismo criterio que el auto-ready de batch-ready).
      if (order && order.tableId && order.status === "ready") {
        await db
          .update(schema.orders)
          .set({ status: "preparing" })
          .where(eq(schema.orders.id, order.id));
        order = await db.query.orders.findFirst({
          where: eq(schema.orders.id, order.id),
          with: { items: true },
        });
      }
      if (order) emitOrderUpdated(order);
      emitOrderItemsReady(items);
    }

    res.json({ success: true, count: items.length });
  } catch (error) {
    console.error("Error deshaciendo entrega de items:", error);
    res.status(500).json({ error: "Error al deshacer entrega" });
  }
});

// POST /api/order-items/batch-ready
router.post("/order-items/batch-ready", async (req, res) => {
  try {
    const { itemIds } = req.body;

    if (!itemIds || itemIds.length === 0) {
      return res.status(400).json({ error: "itemIds es requerido" });
    }

    await db
      .update(schema.orderItems)
      .set({
        deliveredToTable: true,
        // Si ya estaba entregado se conserva la hora original (re-marcar no la mueve).
        deliveredAt: sql`COALESCE(${schema.orderItems.deliveredAt}, now())`,
      })
      .where(inArray(schema.orderItems.id, itemIds));

    const readyItems = await db.query.orderItems.findMany({
      where: inArray(schema.orderItems.id, itemIds),
    });

    // Get the order to emit update to POS
    if (readyItems.length > 0) {
      const firstItem = readyItems[0];
      let order = await db.query.orders.findFirst({
        where: eq(schema.orders.id, firstItem.orderId),
        with: { items: true },
      });
      
      // If all non-voided items are deliveredToTable, mark dine-in order as ready.
      // Takeout orders stay in "preparing" until POS explicitly finalizes them.
      if (order && order.items && order.tableId) {
        const activeItems = order.items.filter((item: any) => !item.voided);
        const allDelivered = activeItems.length > 0 && activeItems.every((item: any) => item.deliveredToTable);
        console.log("🛎️ batch-ready: order", order.id, "has", activeItems.length, "active items, allDelivered=", allDelivered);
        if (allDelivered) {
          await db
            .update(schema.orders)
            .set({ status: "ready" })
            .where(eq(schema.orders.id, order.id));
          // Re-fetch to get updated status
          order = await db.query.orders.findFirst({
            where: eq(schema.orders.id, order.id),
            with: { items: true },
          });
          console.log("🛎️ Order", order?.id, "marked as ready (all active items delivered)");
        }
      }
      
      if (order) {
        emitOrderUpdated(order);
      }
    }

    emitOrderItemsReady(readyItems);
    res.json({ success: true, count: readyItems.length });
  } catch (error) {
    console.error("Error marking items ready:", error);
    res.status(500).json({ error: "Error al marcar items listos" });
  }
});

// PATCH /api/orders/:id/rush - Mark order as rush priority
router.patch("/orders/:id/rush", async (req, res) => {
  try {
    const { id } = req.params;
    const [updated] = await db
      .update(schema.orders)
      .set({ priority: 1, updatedAt: new Date() })
      .where(eq(schema.orders.id, id))
      .returning();
    if (!updated) return res.status(404).json({ error: "Order not found" });
    emitOrderRush(updated);
    res.json(updated);
  } catch (error) {
    console.error("Error setting rush:", error);
    res.status(500).json({ error: "Error al activar rush" });
  }
});

// PATCH /api/orders/:id/unrush - Remove rush priority
router.patch("/orders/:id/unrush", async (req, res) => {
  try {
    const { id } = req.params;
    const [updated] = await db
      .update(schema.orders)
      .set({ priority: 0, updatedAt: new Date() })
      .where(eq(schema.orders.id, id))
      .returning();
    if (!updated) return res.status(404).json({ error: "Order not found" });
    emitOrderRush(updated);
    res.json(updated);
  } catch (error) {
    console.error("Error removing rush:", error);
    res.status(500).json({ error: "Error al quitar rush" });
  }
});

// PATCH /api/orders/:id/hold - Pause order (hold)
router.patch("/orders/:id/hold", async (req, res) => {
  try {
    const { id } = req.params;
    const [updated] = await db
      .update(schema.orders)
      .set({ onHold: true, holdStartedAt: new Date(), updatedAt: new Date() })
      .where(eq(schema.orders.id, id))
      .returning();
    if (!updated) return res.status(404).json({ error: "Order not found" });
    emitOrderHold(updated);
    res.json(updated);
  } catch (error) {
    console.error("Error holding order:", error);
    res.status(500).json({ error: "Error al detener orden" });
  }
});

// PATCH /api/orders/:id/unhold - Resume order from hold
router.patch("/orders/:id/unhold", async (req, res) => {
  try {
    const { id } = req.params;
    // Fetch current to compute accumulated hold time
    const current = await db.query.orders.findFirst({ where: eq(schema.orders.id, id) });
    if (!current) return res.status(404).json({ error: "Order not found" });
    let accumulated = current.holdAccumulatedSeconds ?? 0;
    if (current.holdStartedAt) {
      const holdSeconds = Math.floor((Date.now() - new Date(current.holdStartedAt).getTime()) / 1000);
      accumulated += holdSeconds;
    }
    const [updated] = await db
      .update(schema.orders)
      .set({ onHold: false, holdStartedAt: null, holdAccumulatedSeconds: accumulated, updatedAt: new Date() })
      .where(eq(schema.orders.id, id))
      .returning();
    emitOrderHold(updated);
    res.json(updated);
  } catch (error) {
    console.error("Error resuming order:", error);
    res.status(500).json({ error: "Error al reanudar orden" });
  }
});

// POST /api/order-items/:id/loyalty-reward — canjea un premio del pase sobre
// este platillo: descuenta el premio de la tarjeta, deja el platillo a $0
// (is_guest) con la marca loyalty_reward, liga la tarjeta a la orden y
// recalcula el total. Si el renglón trae varias unidades, solo una es premio:
// se parte en (n-1) cobradas + 1 de premio.
router.post("/order-items/:id/loyalty-reward", async (req, res) => {
  try {
    const { id } = req.params;
    const { cardId } = req.body;
    if (!cardId) return res.status(400).json({ error: "cardId es requerido" });

    const item = await db.query.orderItems.findFirst({ where: eq(schema.orderItems.id, id) });
    if (!item || item.voided) return res.status(404).json({ error: "Platillo no encontrado" });
    if (item.parentItemId) return res.status(400).json({ error: "Los incluidos de un paquete ya van sin costo" });
    if (item.isGuest) return res.status(400).json({ error: "Ese platillo ya va sin costo" });
    const product = await db.query.products.findFirst({ where: eq(schema.products.id, item.productId) });
    if (!product?.loyaltyEligible) {
      return res.status(400).json({ error: `${item.productName} no aplica como premio de lealtad` });
    }

    const hasChildren = await db.query.orderItems.findFirst({ where: eq(schema.orderItems.parentItemId, id) });
    if (item.quantity > 1 && hasChildren) {
      return res.status(400).json({ error: "Para canjear un paquete, primero deja la cantidad en 1" });
    }

    // Descuento atómico: si dos iPads canjean a la vez, solo uno lo logra.
    const [updatedCard] = await db
      .update(schema.loyaltyCards)
      .set({
        rewardsAvailable: sql`${schema.loyaltyCards.rewardsAvailable} - 1`,
        rewardsRedeemed: sql`${schema.loyaltyCards.rewardsRedeemed} + 1`,
        updatedAt: new Date(),
      })
      .where(and(eq(schema.loyaltyCards.id, cardId), sql`${schema.loyaltyCards.rewardsAvailable} >= 1`))
      .returning();
    if (!updatedCard) return res.status(400).json({ error: "El pase no tiene premios disponibles" });

    let rewardItemId = id;
    if (item.quantity > 1) {
      const unitPrice = parseFloat(item.unitPrice) || 0;
      await db
        .update(schema.orderItems)
        .set({ quantity: item.quantity - 1, subtotal: (unitPrice * (item.quantity - 1)).toFixed(2) })
        .where(eq(schema.orderItems.id, id));
      const { id: _oldId, createdAt, ...rest } = item;
      const [clone] = await db
        .insert(schema.orderItems)
        .values({
          ...rest,
          quantity: 1,
          subtotal: "0",
          isGuest: true,
          loyaltyReward: true,
          // Justo después del original, para que el carrito lo dibuje a su lado.
          createdAt: new Date(new Date(createdAt).getTime() + 1),
        })
        .returning();
      rewardItemId = clone.id;
    } else {
      await db
        .update(schema.orderItems)
        .set({ isGuest: true, loyaltyReward: true, subtotal: "0" })
        .where(eq(schema.orderItems.id, id));
    }

    await db.insert(schema.loyaltyTransactions).values({ cardId, stampsAdded: 0, rewardRedeemed: true });

    const orderItemsList = await db.query.orderItems.findMany({ where: eq(schema.orderItems.orderId, item.orderId) });
    const newSubtotal = orderItemsList.reduce(
      (sum: number, i: any) => (i.isGuest || i.voided ? sum : sum + (parseFloat(i.subtotal) || 0)),
      0
    );
    await db
      .update(schema.orders)
      .set({ subtotal: newSubtotal.toString(), total: newSubtotal.toString(), loyaltyCardId: cardId, updatedAt: new Date() })
      .where(eq(schema.orders.id, item.orderId));

    sendAppleWalletPush(cardId).catch(console.error);
    createOrUpdateGoogleWalletObject(updatedCard).catch(console.error);

    const order = await db.query.orders.findFirst({ where: eq(schema.orders.id, item.orderId), with: { items: true } });
    emitOrderUpdated(order);
    res.json({ order, card: updatedCard, rewardItemId });
  } catch (error) {
    console.error("[POST /order-items/:id/loyalty-reward] 500 error:", error);
    res.status(500).json({ error: "Error al canjear el premio" });
  }
});

// POST /api/orders/:id/loyalty-discount — canjear el premio como % de descuento
// sobre la cuenta (el % configurado en /loyalty). Descuenta el premio de forma
// atómica, guarda el % en la orden (persiste al volver a la mesa) y liga el pase.
// El monto se calcula al cobrar, sobre lo que traiga la cuenta en ese momento.
router.post("/orders/:id/loyalty-discount", async (req, res) => {
  try {
    const { id } = req.params;
    const { cardId } = req.body;
    if (!cardId) return res.status(400).json({ error: "cardId es requerido" });

    const order = await db.query.orders.findFirst({ where: eq(schema.orders.id, id) });
    if (!order) return res.status(404).json({ error: "Orden no encontrada" });
    if (order.paymentStatus === "paid") return res.status(400).json({ error: "La orden ya está pagada" });
    if (order.loyaltyDiscountPct) return res.status(400).json({ error: "Esta cuenta ya tiene el descuento de lealtad" });

    const pct = await getLoyaltyDiscountPct();

    const [card] = await db
      .update(schema.loyaltyCards)
      .set({
        rewardsAvailable: sql`${schema.loyaltyCards.rewardsAvailable} - 1`,
        rewardsRedeemed: sql`${schema.loyaltyCards.rewardsRedeemed} + 1`,
        updatedAt: new Date(),
      })
      .where(and(eq(schema.loyaltyCards.id, cardId), sql`${schema.loyaltyCards.rewardsAvailable} >= 1`))
      .returning();
    if (!card) return res.status(400).json({ error: "El pase no tiene premios disponibles" });

    await db
      .update(schema.orders)
      .set({ loyaltyDiscountPct: pct.toString(), loyaltyCardId: cardId, updatedAt: new Date() })
      .where(eq(schema.orders.id, id));
    await db.insert(schema.loyaltyTransactions).values({ cardId, orderId: id, stampsAdded: 0, rewardRedeemed: true });

    sendAppleWalletPush(cardId).catch(console.error);
    createOrUpdateGoogleWalletObject(card).catch(console.error);

    const updatedOrder = await db.query.orders.findFirst({ where: eq(schema.orders.id, id), with: { items: true } });
    emitOrderUpdated(updatedOrder);
    res.json({ order: updatedOrder, card });
  } catch (error) {
    console.error("[POST /orders/:id/loyalty-discount] 500 error:", error);
    res.status(500).json({ error: "Error al canjear el descuento" });
  }
});

// DELETE /api/orders/:id/loyalty-discount — deshace el canje del descuento y
// devuelve el premio al pase ligado a la orden.
router.delete("/orders/:id/loyalty-discount", async (req, res) => {
  try {
    const { id } = req.params;
    const order = await db.query.orders.findFirst({ where: eq(schema.orders.id, id) });
    if (!order) return res.status(404).json({ error: "Orden no encontrada" });
    if (!order.loyaltyDiscountPct) return res.status(400).json({ error: "Esta cuenta no tiene descuento de lealtad" });
    if (order.paymentStatus === "paid") return res.status(400).json({ error: "La orden ya está pagada" });

    await db
      .update(schema.orders)
      .set({ loyaltyDiscountPct: null, updatedAt: new Date() })
      .where(eq(schema.orders.id, id));

    let card = null;
    const cardId = order.loyaltyCardId ?? req.body?.cardId ?? null;
    if (cardId) {
      [card] = await db
        .update(schema.loyaltyCards)
        .set({
          rewardsAvailable: sql`${schema.loyaltyCards.rewardsAvailable} + 1`,
          rewardsRedeemed: sql`GREATEST(${schema.loyaltyCards.rewardsRedeemed} - 1, 0)`,
          updatedAt: new Date(),
        })
        .where(eq(schema.loyaltyCards.id, cardId))
        .returning();
      if (card) {
        sendAppleWalletPush(cardId).catch(console.error);
        createOrUpdateGoogleWalletObject(card).catch(console.error);
      }
    }

    const updatedOrder = await db.query.orders.findFirst({ where: eq(schema.orders.id, id), with: { items: true } });
    emitOrderUpdated(updatedOrder);
    res.json({ order: updatedOrder, card });
  } catch (error) {
    console.error("[DELETE /orders/:id/loyalty-discount] 500 error:", error);
    res.status(500).json({ error: "Error al eliminar el canje" });
  }
});

// DELETE /api/order-items/:id/loyalty-reward — deshace un canje (el mesero se
// equivocó o el cliente ya no lo quiere): el platillo vuelve a cobrarse y el
// premio regresa al pase ligado a la orden, que puede volver a canjearlo.
router.delete("/order-items/:id/loyalty-reward", async (req, res) => {
  try {
    const { id } = req.params;
    const item = await db.query.orderItems.findFirst({ where: eq(schema.orderItems.id, id) });
    if (!item) return res.status(404).json({ error: "Platillo no encontrado" });
    if (!item.loyaltyReward) return res.status(400).json({ error: "Ese platillo no es un premio" });

    const order = await db.query.orders.findFirst({ where: eq(schema.orders.id, item.orderId) });
    const cardId = order?.loyaltyCardId ?? req.body?.cardId ?? null;

    await db
      .update(schema.orderItems)
      .set({
        isGuest: false,
        loyaltyReward: false,
        subtotal: sql`${schema.orderItems.quantity} * ${schema.orderItems.unitPrice}`,
      })
      .where(eq(schema.orderItems.id, id));

    let card = null;
    if (cardId) {
      [card] = await db
        .update(schema.loyaltyCards)
        .set({
          rewardsAvailable: sql`${schema.loyaltyCards.rewardsAvailable} + 1`,
          rewardsRedeemed: sql`GREATEST(${schema.loyaltyCards.rewardsRedeemed} - 1, 0)`,
          updatedAt: new Date(),
        })
        .where(eq(schema.loyaltyCards.id, cardId))
        .returning();
      if (card) {
        sendAppleWalletPush(cardId).catch(console.error);
        createOrUpdateGoogleWalletObject(card).catch(console.error);
      }
    }

    const orderItemsList = await db.query.orderItems.findMany({ where: eq(schema.orderItems.orderId, item.orderId) });
    const newSubtotal = orderItemsList.reduce(
      (sum: number, i: any) => (i.isGuest || i.voided ? sum : sum + (parseFloat(i.subtotal) || 0)),
      0
    );
    await db
      .update(schema.orders)
      .set({ subtotal: newSubtotal.toString(), total: newSubtotal.toString(), updatedAt: new Date() })
      .where(eq(schema.orders.id, item.orderId));

    const updatedOrder = await db.query.orders.findFirst({ where: eq(schema.orders.id, item.orderId), with: { items: true } });
    emitOrderUpdated(updatedOrder);
    res.json({ order: updatedOrder, card });
  } catch (error) {
    console.error("[DELETE /order-items/:id/loyalty-reward] 500 error:", error);
    res.status(500).json({ error: "Error al eliminar el canje" });
  }
});

// PATCH /api/order-items/:id/guest - Mark/unmark item as guest and recalculate order total
router.patch("/order-items/:id/guest", async (req, res) => {
  try {
    const { id } = req.params;
    const { isGuest } = req.body;

    const [updatedItem] = await db
      .update(schema.orderItems)
      .set({
        isGuest: isGuest === true,
        ...(isGuest === true ? {} : { loyaltyReward: false }),
        subtotal: isGuest === true ? "0" : sql`${schema.orderItems.quantity} * ${schema.orderItems.unitPrice}`,
      })
      .where(eq(schema.orderItems.id, id))
      .returning();

    if (!updatedItem) {
      return res.status(404).json({ error: "Item no encontrado" });
    }

    // Recalculate order subtotal excluding guest items
    const orderItemsList = await db.query.orderItems.findMany({
      where: eq(schema.orderItems.orderId, updatedItem.orderId),
    });
    const newSubtotal = orderItemsList.reduce((sum: number, item: any) => {
      return item.isGuest ? sum : sum + (parseFloat(item.subtotal) || 0);
    }, 0);

    await db
      .update(schema.orders)
      .set({
        subtotal: newSubtotal.toString(),
        total: newSubtotal.toString(),
        updatedAt: new Date(),
      })
      .where(eq(schema.orders.id, updatedItem.orderId));

    const order = await db.query.orders.findFirst({
      where: eq(schema.orders.id, updatedItem.orderId),
      with: { items: true },
    });

    emitOrderUpdated(order);
    res.json({ item: updatedItem, order });
  } catch (error) {
    console.error("[PATCH /order-items/:id/guest] 500 error:", error);
    res.status(500).json({ error: "Error al actualizar item" });
  }
});

// Barre órdenes de Modo Práctica viejas — son reales (imprimen, aparecen en
// el Pase) a propósito, pero no deben acumularse para siempre en la BD.
// order_items tiene onDelete: cascade, así que se van solos con la orden;
// por fila individual por si alguna llegara a tener una fila ligada sin
// cascade (no debería pasar en el flujo normal de creación de orden).
const PRACTICE_ORDER_RETENTION_HOURS = 2;

export async function cleanupPracticeOrders() {
  try {
    const cutoff = new Date(Date.now() - PRACTICE_ORDER_RETENTION_HOURS * 60 * 60 * 1000);
    const oldPracticeOrders = await db.query.orders.findMany({
      where: and(eq(schema.orders.isPractice, true), sql`${schema.orders.createdAt} < ${cutoff}`),
      columns: { id: true, orderNumber: true },
    });
    let deleted = 0;
    for (const order of oldPracticeOrders) {
      try {
        await db.delete(schema.orders).where(eq(schema.orders.id, order.id));
        deleted++;
      } catch (error) {
        console.error(`[cleanup] error borrando orden de práctica #${order.orderNumber}:`, error);
      }
    }
    if (deleted > 0) {
      console.log(`[cleanup] ${deleted} orden(es) de Modo Práctica borradas (>${PRACTICE_ORDER_RETENTION_HOURS}h)`);
    }
  } catch (error) {
    console.error("[cleanup] error limpiando órdenes de práctica:", error);
  }
}

export default router;

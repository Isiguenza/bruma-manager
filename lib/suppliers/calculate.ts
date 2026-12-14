import { db } from "@/lib/db";
import { orderItems, orders, supplierItems } from "@/lib/db/schema";
import { and, eq, isNull, sql } from "drizzle-orm";
import type { SupplierCalculationLine } from "@/lib/types";
import { cdmxDayStart, cdmxDayEnd } from "@/lib/time";

export interface SupplierBucket {
  supplierId: string;
  supplierName: string;
  lines: SupplierCalculationLine[];
  total: number;
}

export interface SupplierCalculationResult {
  dateFrom: string;
  dateTo: string;
  lines: SupplierCalculationLine[];
  bySupplier: SupplierBucket[];
  grandTotal: number;
}

// Cuenta unidades vendidas por producto/variante en el rango (órdenes
// pagadas, no-práctica, items no anulados) y multiplica por el costo
// capturado en supplier_items. Sin supplierId, calcula para TODOS los
// proveedores (usado por la vista consolidada). Vive como función pura (no
// una ruta) para que tanto /api/suppliers/calculate como
// /api/suppliers/print-data la llamen directo en el mismo proceso — un
// self-fetch por HTTP desde una route handler a otra es frágil según el
// hosting (falló en producción con ERR_SSL_WRONG_VERSION_NUMBER).
export async function calculateSupplierTotals(params: {
  supplierId?: string;
  dateFrom: string;
  dateTo: string;
}): Promise<SupplierCalculationResult> {
  const { supplierId, dateFrom, dateTo } = params;

  // Días completos en hora de CDMX: sin zona, el servidor (UTC) cortaba el
  // último día a las 5:59 pm y dejaba fuera la cena.
  const from = cdmxDayStart(dateFrom);
  const to = cdmxDayEnd(dateTo);

  // Día que cuenta para el proveedor:
  //  · cuenta de EMPLEADO → cuando se PAGÓ (primera venta en caja de esa orden).
  //    Esas cuentas se quedan abiertas días; con la fecha de apertura, un postre
  //    pedido hoy caía en un periodo viejo (quizá ya pagado al proveedor).
  //  · todo lo demás → cuando se abrió la orden (como siempre).
  // `orders` no tiene paid_at; las 71 cuentas de empleado pagadas revisadas
  // tienen su venta `sale` en cash_register_transactions.
  // Las fechas van como ISO UTC y se castean a timestamp: la DB guarda UTC sin zona.
  const saleDay = sql`CASE WHEN ${orders.source} = 'employee'
      THEN (SELECT MIN(t.created_at) FROM cash_register_transactions t
            WHERE t.order_id = ${orders.id} AND t.type = 'sale')
      ELSE ${orders.createdAt} END`;
  const inRange = sql`${saleDay} BETWEEN ${from.toISOString()}::timestamp AND ${to.toISOString()}::timestamp`;

  const items = await db.query.supplierItems.findMany({
    where: supplierId
      ? and(eq(supplierItems.supplierId, supplierId), eq(supplierItems.active, true))
      : eq(supplierItems.active, true),
    with: {
      supplier: true,
      product: { with: { category: true } },
    },
  });

  const lines: SupplierCalculationLine[] = [];

  for (const item of items) {
    if (!item.product) continue;

    const pricingType = (item.pricingType ?? "fixed_cost") as "fixed_cost" | "percentage";

    const nameFilter = item.variantName
      ? eq(orderItems.productName, `${item.product.name} - ${item.variantName}`)
      : undefined;

    // A $0 child still consumed a real supplier ingredient, so fixed_cost
    // counts it; percentage excludes children because their revenue lives on
    // the package parent and including $0 would dilute the revenue base.
    const parentItemFilter = pricingType === "percentage"
      ? isNull(orderItems.parentItemId)
      : undefined;

    const [row] = await db
      .select({
        qty: sql<string>`COALESCE(SUM(${orderItems.quantity}), 0)`,
        revenue: sql<string>`COALESCE(SUM(${orderItems.subtotal}), 0)`,
      })
      .from(orderItems)
      .innerJoin(orders, eq(orderItems.orderId, orders.id))
      .where(
        and(
          eq(orderItems.productId, item.productId),
          eq(orderItems.voided, false),
          eq(orders.paymentStatus, "paid"),
          eq(orders.isPractice, false),
          inRange,
          nameFilter,
          parentItemFilter
        )
      );

    const quantitySold = Number(row?.qty ?? 0);
    const revenue = Number(row?.revenue ?? 0);
    const costPrice = Number(item.costPrice);
    const businessCutPercent = item.businessCutPercent !== null ? Number(item.businessCutPercent) : null;
    // "percentage": el proveedor no vende el insumo a costo fijo, se queda
    // con lo que sobra de nuestro % (ej. Bruma se queda 10% -> proveedor 90%
    // de lo vendido). "fixed_cost": le pagamos costPrice por unidad vendida.
    const lineTotal =
      pricingType === "percentage" && businessCutPercent !== null
        ? revenue * ((100 - businessCutPercent) / 100)
        : quantitySold * costPrice;

    lines.push({
      supplierItemId: item.id,
      supplierId: item.supplierId,
      supplierName: item.supplier?.name ?? "",
      productId: item.productId,
      productName: item.product.name,
      variantName: item.variantName,
      categoryId: item.product.categoryId,
      categoryName: item.product.category?.name ?? null,
      pricingType,
      costPrice,
      businessCutPercent,
      quantitySold,
      revenue,
      lineTotal,
    });
  }

  const grandTotal = lines.reduce((sum, l) => sum + l.lineTotal, 0);

  const bySupplierMap = new Map<string, SupplierBucket>();
  for (const line of lines) {
    if (!bySupplierMap.has(line.supplierId)) {
      bySupplierMap.set(line.supplierId, {
        supplierId: line.supplierId,
        supplierName: line.supplierName,
        lines: [],
        total: 0,
      });
    }
    const bucket = bySupplierMap.get(line.supplierId)!;
    bucket.lines.push(line);
    bucket.total += line.lineTotal;
  }

  return {
    dateFrom,
    dateTo,
    lines,
    bySupplier: Array.from(bySupplierMap.values()),
    grandTotal,
  };
}

// Impresión de comanda disparada desde el backend — en vez de que cada
// cliente (POS, Waitress, el bar del dashboard web) le hable directo al
// print-server desde su propia red/wifi (frágil: el celular de un mesero
// puede estar fuera del wifi del restaurante y la impresión falla en
// silencio), el api-server —que cualquier dispositivo con el API alcanza
// siempre— es quien manda imprimir, con reintentos. Sigue el mismo patrón
// que ya usa POST /api/open-drawer (proxy a PRINT_SERVER_URL).
//
// PRINT_SERVER_URL debe apuntar, en producción, a un túnel público estable
// (Cloudflare Tunnel recomendado) hacia la máquina del restaurante — el
// default de Docker-Compose (print-server:3001) solo resuelve cuando ambos
// corren en la misma red interna.

import { db, schema } from "../db";
import { inArray, and, eq } from "drizzle-orm";

export interface PrintableItem {
  orderItemId?: string | null;
  productId?: string | null;
  productName: string;
  quantity: number;
  parentName?: string | null;
  isPackageChild?: boolean;
  packageLabel?: string | null;
  seat?: string | null;
  course?: number | null;
  notes?: string | null;
  frostingName?: string | null;
  dryToppingName?: string | null;
  extraName?: string | null;
  customModifiers?: string | null; // JSON string: { [stepId]: { stepName, options: [{name, price}] } }
}

interface PrintKitchenComandaOptions {
  orderNumber: number;
  tableNumber?: string | null;
  customerName?: string | null;
  guestCount?: number | null;
  isDelivery?: boolean;
  isPractice?: boolean;
  /** Reimpresión manual (botón "Reimprimir" del Pase): letrero REIMPRESION arriba. */
  isReprint?: boolean;
  items: PrintableItem[];
}

/** Estación de la comanda impresa: cocina recibe un ticket (con corte) por
 * estación, en el orden bebidas → café → postres → alimentos. Café y Postres se
 * reconocen por el NOMBRE de su categoría (Café también es isBeverage, por eso
 * se revisa antes que la bandera de bebida). */
export type KitchenStation = "bebidas" | "cafe" | "postres" | "alimentos";

function stationFor(categoryName: string | null | undefined, isBeverage: boolean): KitchenStation {
  const name = (categoryName || "").normalize("NFD").replace(/[̀-ͯ]/g, "").toLowerCase();
  if (/\bcafe/.test(name)) return "cafe";
  if (/\bpostre/.test(name)) return "postres";
  if (isBeverage) return "bebidas";
  return "alimentos";
}

async function resolveCategoryNames(productIds: string[]): Promise<Map<string, string>> {
  const map = new Map<string, string>();
  if (productIds.length === 0) return map;
  const products = await db.query.products.findMany({
    where: inArray(schema.products.id, Array.from(new Set(productIds))),
    columns: { id: true },
    with: { category: { columns: { name: true } } },
  });
  for (const p of products as any[]) {
    if (p.category?.name) map.set(p.id, p.category.name);
  }
  return map;
}

/** ¿Cuáles de estos productos son bebida? Misma lógica que GET /orders usa
 * para el ruteo "solo bebidas": categoría marcada isBeverage, o el flujo del
 * producto mismo lo marca así. */
async function resolveBeverageFlags(productIds: string[]): Promise<Set<string>> {
  if (productIds.length === 0) return new Set();
  const uniqueIds = Array.from(new Set(productIds));

  const products = await db.query.products.findMany({
    where: inArray(schema.products.id, uniqueIds),
    columns: { id: true, categoryId: true },
    with: {
      category: { columns: { isBeverage: true } },
    },
  });

  const categoryBeverageIds = new Set(
    products.filter((p: any) => p.category?.isBeverage === true).map((p) => p.id)
  );

  const flows = await db
    .select({ productId: schema.productFlows.productId })
    .from(schema.productFlows)
    .where(and(inArray(schema.productFlows.productId, uniqueIds), eq(schema.productFlows.isBeverage, true)));

  const flowBeverageIds = new Set(flows.map((f) => f.productId));

  return new Set([...categoryBeverageIds, ...flowBeverageIds]);
}

/** Solo para la comanda de cocina: invierte "Producto - Variante" a
 * "Variante - Producto" (p.ej. "Coctel Camarón - Grande" → "Grande - Coctel
 * Camarón") — en cocina se lee primero el tamaño/variante, no el nombre del
 * platillo. Mismo criterio que ya usa Bruma POS client-side (comandaItemName
 * en POSViewModel.swift): solo aplica si el nombre trae el separador " - ". */
function comandaItemName(productName: string): string {
  const idx = productName.indexOf(" - ");
  if (idx === -1) return productName;
  const product = productName.slice(0, idx);
  const variant = productName.slice(idx + 3);
  return `${variant} - ${product}`;
}

/** Nombre de subcategoría por producto — para prefijarlo en la comanda de
 * cocina ("Frío - Capuccino"), mismo criterio de lectura que la variante. */
async function resolveSubcategoryNames(
  productIds: string[]
): Promise<Map<string, string>> {
  const map = new Map<string, string>();
  if (productIds.length === 0) return map;
  const uniqueIds = Array.from(new Set(productIds));

  const products = await db.query.products.findMany({
    where: inArray(schema.products.id, uniqueIds),
    columns: { id: true, subcategoryId: true },
    with: { subcategory: { columns: { name: true } } },
  });

  for (const p of products as any[]) {
    if (p.subcategoryId && p.subcategory?.name) {
      map.set(p.id, p.subcategory.name);
    }
  }
  return map;
}

/** Convierte el customModifiers (JSON de flujo por categoría/producto) que ya
 * mandan los clientes al formato plano {name} que espera print-server. */
type KitchenFlowStep = {
  name: string;
  /** True when this selection already has its own printed package child. */
  isChildItemSelection?: boolean;
};

function moneySuffix(value: unknown): string {
  const amount = Number(value);
  if (!Number.isFinite(amount) || amount === 0) return "";
  return ` +$${Number.isInteger(amount) ? amount : amount.toFixed(2)}`;
}

function buildFlowSteps(customModifiers: string | null | undefined): KitchenFlowStep[] {
  if (!customModifiers) return [];
  try {
    const parsed = JSON.parse(customModifiers);
    const steps: KitchenFlowStep[] = [];
    for (const value of Object.values<any>(parsed)) {
      const options = value?.options;
      if (Array.isArray(options)) {
        for (const opt of options) {
          if (opt?.name && !/^sin\s+paquete$/i.test(opt.name)) {
            steps.push({ name: `${opt.name}${moneySuffix(opt.price)}` });
          }
        }
      }
    }
    return steps;
  } catch {
    return [];
  }
}

async function resolveSelectionSteps(items: PrintableItem[]): Promise<Map<string, KitchenFlowStep[]>> {
  const orderItemIds = items
    .map((item) => item.orderItemId)
    .filter((id): id is string => !!id);
  if (orderItemIds.length === 0) return new Map();

  const selections = await db
    .select({
      orderItemId: schema.orderItemSelections.orderItemId,
      nodeTitle: schema.orderItemSelections.nodeTitle,
      optionLabel: schema.orderItemSelections.optionLabel,
      priceDelta: schema.orderItemSelections.priceDelta,
      flowId: schema.orderItemSelections.flowId,
      nodeId: schema.orderItemSelections.nodeId,
      childItemId: schema.orderItemSelections.childItemId,
      sortOrder: schema.orderItemSelections.sortOrder,
    })
    .from(schema.orderItemSelections)
    .where(inArray(schema.orderItemSelections.orderItemId, orderItemIds));

  const flowIds = Array.from(new Set(
    selections.map((selection) => selection.flowId).filter((id): id is string => !!id)
  ));
  const packageGateNodeIds = new Set<string>();
  if (flowIds.length > 0) {
    const childItemFlows = await db
      .select({ flowId: schema.flowNodes.flowId })
      .from(schema.flowNodes)
      .innerJoin(
        schema.flowNodeOptions,
        eq(schema.flowNodeOptions.nodeId, schema.flowNodes.id)
      )
      .where(and(
        inArray(schema.flowNodes.flowId, flowIds),
        eq(schema.flowNodeOptions.emitsChildItem, true)
      ));
    const childItemFlowIds = Array.from(new Set(childItemFlows.map((flow) => flow.flowId)));
    if (childItemFlowIds.length > 0) {
      const packageGateNodes = await db
        .select({ nodeId: schema.flowNodes.id })
        .from(schema.flowNodes)
        .where(and(
          inArray(schema.flowNodes.flowId, childItemFlowIds),
          eq(schema.flowNodes.isEntry, true)
        ));
      for (const node of packageGateNodes) packageGateNodeIds.add(node.nodeId);
    }
  }

  const byItemId = new Map<string, (KitchenFlowStep & { sortOrder: number })[]>();
  for (const selection of selections) {
    if (
      selection.childItemId === null &&
      selection.nodeId !== null &&
      packageGateNodeIds.has(selection.nodeId)
    ) continue;
    const steps = byItemId.get(selection.orderItemId) ?? [];
    steps.push({
      name: `${selection.optionLabel}${moneySuffix(selection.priceDelta)}`,
      isChildItemSelection: selection.childItemId !== null,
      sortOrder: selection.sortOrder,
    });
    byItemId.set(selection.orderItemId, steps);
  }
  return new Map(
    Array.from(byItemId.entries()).map(([id, steps]) => [
      id,
      steps.sort((a, b) => a.sortOrder - b.sortOrder).map(({ name, isChildItemSelection }) => ({ name, isChildItemSelection })),
    ])
  );
}

async function postWithRetry(url: string, body: unknown, attempts = 3): Promise<boolean> {
  for (let attempt = 1; attempt <= attempts; attempt++) {
    try {
      const controller = new AbortController();
      const timeout = setTimeout(() => controller.abort(), 8000);
      const response = await fetch(url, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(body),
        signal: controller.signal,
      });
      clearTimeout(timeout);
      if (response.ok) return true;
      console.error(`[kitchenPrint] intento ${attempt}/${attempts} — status ${response.status}`);
    } catch (error: any) {
      console.error(`[kitchenPrint] intento ${attempt}/${attempts} — error:`, error.message);
    }
    if (attempt < attempts) {
      await new Promise((resolve) => setTimeout(resolve, attempt * 1000));
    }
  }
  return false;
}

/** Imprime la comanda de cocina para un set de items — no lanza si falla (el
 * pedido/orden ya se guardó bien independientemente de que esto imprima o
 * no); solo loguea el fallo final tras agotar los reintentos. */
export async function printKitchenComanda(opts: PrintKitchenComandaOptions): Promise<boolean> {
  if (!opts.items.length) return true;

  const printServerUrl = process.env.PRINT_SERVER_URL || "http://print-server:3001";
  const productIds = opts.items
    .map((i) => i.productId)
    .filter((id): id is string => !!id);
  const beverageIds = await resolveBeverageFlags(productIds);
  const subcategoryNames = await resolveSubcategoryNames(productIds);
  const categoryNames = await resolveCategoryNames(productIds);
  const selectionStepsByItemId = await resolveSelectionSteps(opts.items);

  const items = opts.items.map((item) => {
    const baseName = comandaItemName(item.productName);
    const subName = item.productId ? subcategoryNames.get(item.productId) : undefined;
    const selectionSteps = item.orderItemId ? selectionStepsByItemId.get(item.orderItemId) : undefined;
    const flowSteps = selectionSteps && selectionSteps.length > 0
      ? selectionSteps
      : buildFlowSteps(item.customModifiers);
    const isBeverage = item.productId ? beverageIds.has(item.productId) : false;
    return {
      name: subName ? `${subName} - ${baseName}` : baseName,
      qty: item.quantity,
      seat: item.seat || "C",
      course: item.course || 1,
      isBeverage,
      station: stationFor(item.productId ? categoryNames.get(item.productId) : null, isBeverage),
      ...(item.parentName ? { parentName: item.parentName } : {}),
      ...(item.isPackageChild ? { isPackageChild: true } : {}),
      ...(item.packageLabel ? { packageLabel: item.packageLabel } : {}),
      ...(item.notes ? { notes: item.notes } : {}),
      ...(item.frostingName ? { frosting: item.frostingName } : {}),
      ...(item.dryToppingName ? { topping: item.dryToppingName } : {}),
      ...(item.extraName ? { extra: item.extraName } : {}),
      ...(flowSteps.length > 0 ? { flowSteps } : {}),
    };
  });

  const body = {
    orderNumber: String(opts.orderNumber),
    items,
    isDelivery: opts.isDelivery ?? !opts.tableNumber,
    ...(opts.isPractice ? { isPractice: true } : {}),
    ...(opts.isReprint ? { isReprint: true } : {}),
    ...(opts.tableNumber ? { tableNumber: opts.tableNumber } : {}),
    ...(opts.customerName ? { customerName: opts.customerName } : {}),
    ...(opts.guestCount ? { guestCount: opts.guestCount } : {}),
  };

  const ok = await postWithRetry(`${printServerUrl}/print-comanda`, body);
  if (!ok) {
    console.error(`[kitchenPrint] no se pudo imprimir la comanda de la orden #${opts.orderNumber} tras varios intentos`);
  }
  return ok;
}

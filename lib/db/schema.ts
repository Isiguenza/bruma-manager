import {
  pgTable,
  uuid,
  text,
  varchar,
  decimal,
  integer,
  boolean,
  timestamp,
  pgEnum,
  jsonb,
  date,
  time,
} from "drizzle-orm/pg-core";
import type { AnyPgColumn } from "drizzle-orm/pg-core";
import { relations, sql } from "drizzle-orm";

// Enums
export const userRoleEnum = pgEnum("user_role", [
  "admin",
  "cashier",
  "bartender",
  "mesero",
  "cajero",
  "ayudante_general",
  "cocinero",
]);
export const orderStatusEnum = pgEnum("order_status", [
  "pending",
  "preparing",
  "ready",
  "delivered",
  "completed",
  "cancelled",
]);
export const paymentStatusEnum = pgEnum("payment_status", [
  "pending",
  "authorized",
  "paid",
  "failed",
  "canceled",
  "refunded",
]);
export const paymentMethodEnum = pgEnum("payment_method", [
  "cash",
  "terminal_mercadopago",
  "card",
  "transfer",
  "split",
  "platform_delivery",
  "online",
]);
export const cashRegisterStatusEnum = pgEnum("cash_register_status", [
  "open",
  "closed",
]);
export const transactionTypeEnum = pgEnum("transaction_type", [
  "sale",
  "refund",
  "adjustment",
  "cash_in",
  "cash_out",
  "withdrawal",
  "deposit",
]);
export const paymentStatusEnumForPayments = pgEnum("payment_status_payments", [
  "pending",
  "completed",
  "failed",
]);
export const tableStatusEnum = pgEnum("table_status", [
  "available",
  "occupied",
  "reserved",
]);
export const reservationStatusEnum = pgEnum("reservation_status", [
  "pending",
  "confirmed",
  "arrived",
  "cancelled",
  "no_show",
]);
export const deliveryPlatformEnum = pgEnum("delivery_platform", [
  "uber_eats",
  "rappi",
  "didi_food",
]);
export const deliveryOrderStatusEnum = pgEnum("delivery_order_status", [
  "pending",
  "accepted",
  "preparing",
  "ready",
  "completed",
  "cancelled",
]);
export const tableShapeEnum = pgEnum("table_shape", ["square", "round"]);
export const promotionTypeEnum = pgEnum("promotion_type", [
  "buy_x_get_y",
  "percentage_discount",
  "fixed_discount",
  "combo",
]);
export const promotionApplyToEnum = pgEnum("promotion_apply_to", [
  "all_products",
  "specific_products",
  "category",
]);
export const discountTypeEnum = pgEnum("discount_type", [
  "percentage",
  "fixed_amount",
  "flexible",
]);
export const flowScopeKindEnum = pgEnum("flow_scope_kind", ["global", "category", "subcategory", "product"]);
export const flowTargetModeEnum = pgEnum("flow_target_mode", ["include", "exclude"]);
export const flowSelectModeEnum = pgEnum("flow_select_mode", ["single", "multi"]);
export const flowOptionSourceEnum = pgEnum("flow_option_source", ["manual", "product", "category"]);
export const flowPriceModeEnum = pgEnum("flow_price_mode", ["free", "product_price", "delta"]);

// User profiles (extends Neon Auth users)
export const userProfiles = pgTable("user_profiles", {
  id: uuid("id").defaultRandom().primaryKey(),
  authUserId: text("auth_user_id").notNull().unique(),
  name: varchar("name", { length: 255 }).notNull(),
  email: varchar("email", { length: 255 }).notNull(),
  role: userRoleEnum("role").notNull().default("cashier"),
  pinHash: varchar("pin_hash", { length: 255 }),
  passwordHash: varchar("password_hash", { length: 255 }), // For dashboard login
  employeeCode: varchar("employee_code", { length: 20 }),
  active: boolean("active").notNull().default(true),
  createdAt: timestamp("created_at").defaultNow().notNull(),
  updatedAt: timestamp("updated_at").defaultNow().notNull(),
});

// Product groups (for organizing products in bar view)
export const groups = pgTable("groups", {
  id: uuid("id").defaultRandom().primaryKey(),
  name: varchar("name", { length: 255 }).notNull(),
  color: varchar("color", { length: 50 }).notNull().default("#6B7280"),
  sortOrder: integer("sort_order").notNull().default(0),
  active: boolean("active").notNull().default(true),
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

// Product categories
export const categories = pgTable("categories", {
  id: uuid("id").defaultRandom().primaryKey(),
  name: varchar("name", { length: 255 }).notNull(),
  description: text("description"),
  color: varchar("color", { length: 50 }),
  sortOrder: integer("sort_order").notNull().default(0),
  active: boolean("active").notNull().default(true),
  isBeverage: boolean("is_beverage").notNull().default(false),
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

// Subcategories (subdivisiones dentro de una categoría, ej. Café → Fríos/Calientes/Té)
export const subcategories = pgTable("subcategories", {
  id: uuid("id").defaultRandom().primaryKey(),
  categoryId: uuid("category_id")
    .notNull()
    .references(() => categories.id, { onDelete: "cascade" }),
  name: varchar("name", { length: 255 }).notNull(),
  sortOrder: integer("sort_order").notNull().default(0),
  active: boolean("active").notNull().default(true),
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

// Products
export const products = pgTable("products", {
  id: uuid("id").defaultRandom().primaryKey(),
  name: varchar("name", { length: 255 }).notNull(),
  description: text("description"),
  price: decimal("price", { precision: 10, scale: 2 }).notNull(),
  platformPrice: decimal("platform_price", { precision: 10, scale: 2 }), // Precio para plataformas de delivery (Uber/Rappi)
  categoryId: uuid("category_id").references(() => categories.id),
  subcategoryId: uuid("subcategory_id").references(() => subcategories.id, { onDelete: "set null" }),
  groupId: uuid("group_id").references(() => groups.id),
  imageUrl: text("image_url"),
  hasVariants: boolean("has_variants").notNull().default(false),
  variants: text("variants"), // JSON: [{ name: "Pieza", price: "50.00" }, { name: "Orden", price: "150.00" }]
  flowTags: jsonb("flow_tags").notNull().default(sql`'[]'::jsonb`),
  // Se puede canjear como premio de lealtad (switch en el detalle del platillo).
  loyaltyEligible: boolean("loyalty_eligible").notNull().default(false),
  active: boolean("active").notNull().default(true),
  menuImages: text("menu_images"), // JSON: ["url1", "url2", ...] — up to 4 images for web menu
  menuVideo: text("menu_video"),   // Single video URL for web menu
  menuWebVisible: boolean("menu_web_visible").notNull().default(true), // Show on public web menu
  deletedAt: timestamp("deleted_at"), // Soft delete - mantiene el producto en órdenes históricas
  createdAt: timestamp("created_at").defaultNow().notNull(),
  updatedAt: timestamp("updated_at").defaultNow().notNull(),
});

// Ingredients
export const ingredients = pgTable("ingredients", {
  id: uuid("id").defaultRandom().primaryKey(),
  name: varchar("name", { length: 255 }).notNull(),
  unit: varchar("unit", { length: 50 }).notNull(),
  currentStock: decimal("current_stock", { precision: 10, scale: 2 }).notNull().default("0"),
  minStock: decimal("min_stock", { precision: 10, scale: 2 }).notNull().default("0"),
  costPerUnit: decimal("cost_per_unit", { precision: 10, scale: 2 }).notNull().default("0"),
  active: boolean("active").notNull().default(true),
  createdAt: timestamp("created_at").defaultNow().notNull(),
  updatedAt: timestamp("updated_at").defaultNow().notNull(),
});

// Product ingredients (recipes)
export const productIngredients = pgTable("product_ingredients", {
  id: uuid("id").defaultRandom().primaryKey(),
  productId: uuid("product_id")
    .notNull()
    .references(() => products.id, { onDelete: "cascade" }),
  ingredientId: uuid("ingredient_id")
    .notNull()
    .references(() => ingredients.id, { onDelete: "cascade" }),
  quantityNeeded: decimal("quantity_needed", { precision: 10, scale: 3 }).notNull(),
});

// Frostings (escarchados)
export const frostings = pgTable("frostings", {
  id: uuid("id").defaultRandom().primaryKey(),
  name: varchar("name", { length: 255 }).notNull(),
  description: text("description"),
  sortOrder: integer("sort_order").notNull().default(0),
  active: boolean("active").notNull().default(true),
  createdAt: timestamp("created_at").defaultNow().notNull(),
  updatedAt: timestamp("updated_at").defaultNow().notNull(),
});

// Dry Toppings (escarchados secos - Miguelito, Tajín, etc.)
export const dryToppings = pgTable("dry_toppings", {
  id: uuid("id").defaultRandom().primaryKey(),
  name: varchar("name", { length: 255 }).notNull(),
  description: text("description"),
  sortOrder: integer("sort_order").notNull().default(0),
  active: boolean("active").notNull().default(true),
  createdAt: timestamp("created_at").defaultNow().notNull(),
  updatedAt: timestamp("updated_at").defaultNow().notNull(),
});

// Extras (shot, azúcar, etc.)
export const extras = pgTable("extras", {
  id: uuid("id").defaultRandom().primaryKey(),
  name: varchar("name", { length: 255 }).notNull(),
  description: text("description"),
  price: decimal("price", { precision: 10, scale: 2 }).notNull().default("0"),
  sortOrder: integer("sort_order").notNull().default(0),
  active: boolean("active").notNull().default(true),
  createdAt: timestamp("created_at").defaultNow().notNull(),
  updatedAt: timestamp("updated_at").defaultNow().notNull(),
});

// Modifier flow steps for categories
export const modifierStepTypeEnum = pgEnum("modifier_step_type", [
  "frosting",
  "topping",
  "extra",
  "custom",
]);

export const modifierSteps = pgTable("modifier_steps", {
  id: uuid("id").defaultRandom().primaryKey(),
  // Un flujo pertenece a una categoría O a una subcategoría (exactamente uno de
  // los dos está seteado). Los pasos de subcategoría tienen precedencia sobre
  // los de la categoría padre — ver api-server/src/routes/flows.ts.
  categoryId: uuid("category_id").references(() => categories.id, {
    onDelete: "cascade",
  }),
  subcategoryId: uuid("subcategory_id").references(() => subcategories.id, {
    onDelete: "cascade",
  }),
  stepType: modifierStepTypeEnum("step_type").notNull(),
  stepName: varchar("step_name", { length: 255 }).notNull(),
  sortOrder: integer("sort_order").notNull().default(0),
  isRequired: boolean("is_required").notNull().default(false),
  allowMultiple: boolean("allow_multiple").notNull().default(false),
  includeNoneOption: boolean("include_none_option").notNull().default(true),
  active: boolean("active").notNull().default(true),
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

// Options for custom modifier steps
export const modifierOptions = pgTable("modifier_options", {
  id: uuid("id").defaultRandom().primaryKey(),
  stepId: uuid("step_id")
    .notNull()
    .references(() => modifierSteps.id, { onDelete: "cascade" }),
  name: varchar("name", { length: 255 }).notNull(),
  description: text("description"),
  price: decimal("price", { precision: 10, scale: 2 }).notNull().default("0"),
  sortOrder: integer("sort_order").notNull().default(0),
  active: boolean("active").notNull().default(true),
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

// Flujos v2 — grafo unificado de modificadores y paquetes.
export const flowDefinitions = pgTable("flow_definitions", {
  id: uuid("id").defaultRandom().primaryKey(),
  name: varchar("name", { length: 255 }).notNull(),
  description: text("description"),
  scopeKind: flowScopeKindEnum("scope_kind").notNull(),
  priority: integer("priority").notNull().default(0),
  active: boolean("active").notNull().default(true),
  // Subflujo propio de otro flujo: nunca aplica por targets, solo por referencia.
  parentFlowId: uuid("parent_flow_id").references((): AnyPgColumn => flowDefinitions.id, { onDelete: "cascade" }),
  createdAt: timestamp("created_at").defaultNow().notNull(),
  updatedAt: timestamp("updated_at").defaultNow().notNull(),
});

export const flowTargets = pgTable("flow_targets", {
  id: uuid("id").defaultRandom().primaryKey(),
  flowId: uuid("flow_id").notNull().references(() => flowDefinitions.id, { onDelete: "cascade" }),
  mode: flowTargetModeEnum("mode").notNull(),
  categoryId: uuid("category_id").references(() => categories.id, { onDelete: "cascade" }),
  subcategoryId: uuid("subcategory_id").references(() => subcategories.id, { onDelete: "cascade" }),
  productId: uuid("product_id").references(() => products.id, { onDelete: "cascade" }),
  // Solo junto a productId y mode "exclude": saca una variante puntual del flujo.
  variantName: varchar("variant_name", { length: 255 }),
});

export const flowNodes = pgTable("flow_nodes", {
  id: uuid("id").defaultRandom().primaryKey(),
  flowId: uuid("flow_id").notNull().references(() => flowDefinitions.id, { onDelete: "cascade" }),
  title: varchar("title", { length: 255 }).notNull(),
  subtitle: text("subtitle"),
  selectMode: flowSelectModeEnum("select_mode").notNull().default("single"),
  minSelections: integer("min_selections").notNull().default(0),
  maxSelections: integer("max_selections"),
  includeNoneOption: boolean("include_none_option").notNull().default(true),
  noneLabel: varchar("none_label", { length: 255 }),
  isEntry: boolean("is_entry").notNull().default(false),
  posX: integer("pos_x").notNull().default(0),
  posY: integer("pos_y").notNull().default(0),
  sortOrder: integer("sort_order").notNull().default(0),
  active: boolean("active").notNull().default(true),
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

export const flowNodeOptions = pgTable("flow_node_options", {
  id: uuid("id").defaultRandom().primaryKey(),
  nodeId: uuid("node_id").notNull().references(() => flowNodes.id, { onDelete: "cascade" }),
  source: flowOptionSourceEnum("source").notNull(),
  label: varchar("label", { length: 255 }),
  refProductId: uuid("ref_product_id").references(() => products.id, { onDelete: "set null" }),
  refCategoryId: uuid("ref_category_id").references(() => categories.id, { onDelete: "set null" }),
  refVariantName: varchar("ref_variant_name", { length: 255 }),
  allowVariantChoice: boolean("allow_variant_choice").notNull().default(false),
  variantPriceDeltas: jsonb("variant_price_deltas"),
  // Lista de ocultos: ["<productId>", "<productId>::<variante>"].
  hiddenRefs: jsonb("hidden_refs"),
  childFlowMode: varchar("child_flow_mode", { length: 16 }).notNull().default("inherit"),
  childFlowId: uuid("child_flow_id").references(() => flowDefinitions.id, { onDelete: "set null" }),
  subflowHiddenRefs: jsonb("subflow_hidden_refs"),
  priceMode: flowPriceModeEnum("price_mode").notNull().default("delta"),
  priceDelta: decimal("price_delta", { precision: 10, scale: 2 }).notNull().default("0"),
  emitsChildItem: boolean("emits_child_item").notNull().default(false),
  sortOrder: integer("sort_order").notNull().default(0),
  active: boolean("active").notNull().default(true),
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

export const flowOptionPriceOverrides = pgTable("flow_option_price_overrides", {
  id: uuid("id").defaultRandom().primaryKey(),
  optionId: uuid("option_id").notNull().references(() => flowNodeOptions.id, { onDelete: "cascade" }),
  categoryId: uuid("category_id").references(() => categories.id, { onDelete: "cascade" }),
  subcategoryId: uuid("subcategory_id").references(() => subcategories.id, { onDelete: "cascade" }),
  productId: uuid("product_id").references(() => products.id, { onDelete: "cascade" }),
  priceDelta: decimal("price_delta", { precision: 10, scale: 2 }).notNull(),
});

export const flowEdges = pgTable("flow_edges", {
  id: uuid("id").defaultRandom().primaryKey(),
  flowId: uuid("flow_id").notNull().references(() => flowDefinitions.id, { onDelete: "cascade" }),
  fromNodeId: uuid("from_node_id").notNull().references(() => flowNodes.id, { onDelete: "cascade" }),
  fromOptionId: uuid("from_option_id").references(() => flowNodeOptions.id, { onDelete: "cascade" }),
  toNodeId: uuid("to_node_id").references(() => flowNodes.id, { onDelete: "cascade" }),
  condition: jsonb("condition"),
  sortOrder: integer("sort_order").notNull().default(0),
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

// Predefined quick notes ("abbreviations") selectable when adding a comment to a cart item.
// Global by default; productIds scopes it to specific products when set.
export const quickNotes = pgTable("quick_notes", {
  id: uuid("id").defaultRandom().primaryKey(),
  label: varchar("label", { length: 100 }).notNull(),
  productIds: text("product_ids"), // JSON array of product IDs; null/empty = applies to all products
  sortOrder: integer("sort_order").notNull().default(0),
  active: boolean("active").notNull().default(true),
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

// Orders
export const orders = pgTable("orders", {
  id: uuid("id").defaultRandom().primaryKey(),
  orderNumber: integer("order_number").notNull().default(sql`nextval('orders_order_number_seq'::regclass)`),
  status: orderStatusEnum("status").notNull().default("pending"),
  subtotal: decimal("subtotal", { precision: 10, scale: 2 }).notNull().default("0"),
  tip: decimal("tip", { precision: 10, scale: 2 }).notNull().default("0"),
  total: decimal("total", { precision: 10, scale: 2 }).notNull().default("0"),
  paymentStatus: paymentStatusEnum("payment_status").notNull().default("pending"),
  paymentMethod: paymentMethodEnum("payment_method"),
  mercadopagoPaymentId: text("mercadopago_payment_id"),
  mercadopagoPaymentIntentId: text("mercadopago_payment_intent_id"),
  userId: uuid("user_id").references(() => userProfiles.id),
  tableId: uuid("table_id").references(() => tables.id),
  customerName: varchar("customer_name", { length: 255 }),
  guestCount: integer("guest_count").default(1),
  notes: text("notes"),
  loyaltyCardId: uuid("loyalty_card_id").references(() => loyaltyCards.id),
  cashRegisterId: uuid("cash_register_id").references(() => cashRegisters.id),
  splitBillData: text("split_bill_data"), // JSON: { itemAssignments, individualPayments, individualTips, guestCount }
  // Discount fields
  discountId: uuid("discount_id").references(() => discounts.id),
  discountName: varchar("discount_name", { length: 255 }),
  discountAmount: decimal("discount_amount", { precision: 10, scale: 2 }),
  // % canjeado como premio de lealtad (null = sin canje). Ver drizzle/manual_loyalty_discount_reward.sql.
  loyaltyDiscountPct: decimal("loyalty_discount_pct", { precision: 5, scale: 2 }),
  source: varchar("source", { length: 50 }).default("pos"), // "pos", "uber_eats", "rappi", "web", etc.
  // Modo Práctica (Bruma POS Mobile): orden real (imprime, aparece en el
  // Pase) pero excluida de caja/reportes/dashboard. Ver drizzle/manual_is_practice.sql.
  isPractice: boolean("is_practice").notNull().default(false),
  deliveryOrderId: uuid("delivery_order_id"),
  tipPaymentMethod: paymentMethodEnum("tip_payment_method"),
  priority: integer("priority").default(0), // 0=normal, 1=rush
  onHold: boolean("on_hold").default(false),
  holdStartedAt: timestamp("hold_started_at"),
  holdAccumulatedSeconds: integer("hold_accumulated_seconds").default(0),
  // Pedidos en línea (web + Stripe)
  customerPhone: varchar("customer_phone", { length: 50 }),
  customerEmail: varchar("customer_email", { length: 255 }),
  // Cuenta de Clerk (BRUMA Web) ligada a este pedido, si el cliente estaba
  // logueado al ordenar o si se ligó después por coincidencia de correo.
  clerkUserId: varchar("clerk_user_id", { length: 255 }),
  deliveryType: varchar("delivery_type", { length: 20 }), // "pickup" | "delivery"
  deliveryAddress: text("delivery_address"),
  deliveryLat: decimal("delivery_lat", { precision: 10, scale: 7 }),
  deliveryLng: decimal("delivery_lng", { precision: 10, scale: 7 }),
  deliveryFee: decimal("delivery_fee", { precision: 10, scale: 2 }).default("0"),
  stripePaymentIntentId: varchar("stripe_payment_intent_id", { length: 255 }),
  // Tiempo de preparación que el POS le confirma al cliente al aceptar el
  // pedido (en minutos). Si está definido, la web lo usa en vez de calcular
  // un estimado.
  estimatedReadyMinutes: integer("estimated_ready_minutes"),
  // Liga órdenes hermanas creadas por "dividir en tickets separados" — sin
  // FK, es solo un tag compartido (el id de la orden original) para
  // mostrarlas agrupadas en el POS.
  splitGroupId: uuid("split_group_id"),
  createdAt: timestamp("created_at").defaultNow().notNull(),
  updatedAt: timestamp("updated_at").defaultNow().notNull(),
});

// Ajustes del restaurante (una sola fila) — pedidos en línea, ubicación y envío.
export const restaurantSettings = pgTable("restaurant_settings", {
  id: uuid("id").defaultRandom().primaryKey(),
  onlineOrderingEnabled: boolean("online_ordering_enabled").notNull().default(false),
  serviceHours: text("service_hours"), // JSON por día
  restaurantLat: decimal("restaurant_lat", { precision: 10, scale: 7 }),
  restaurantLng: decimal("restaurant_lng", { precision: 10, scale: 7 }),
  deliveryTiers: text("delivery_tiers"), // JSON: [{maxMeters,fee}]
  updatedAt: timestamp("updated_at").defaultNow().notNull(),
});

// Order items
export const orderItems = pgTable("order_items", {
  id: uuid("id").defaultRandom().primaryKey(),
  orderId: uuid("order_id")
    .notNull()
    .references(() => orders.id, { onDelete: "cascade" }),
  parentItemId: uuid("parent_item_id").references((): AnyPgColumn => orderItems.id, { onDelete: "cascade" }),
  packageLabel: varchar("package_label", { length: 255 }),
  productId: uuid("product_id")
    .notNull()
    .references(() => products.id),
  productName: varchar("product_name", { length: 255 }).notNull(),
  quantity: integer("quantity").notNull().default(1),
  unitPrice: decimal("unit_price", { precision: 10, scale: 2 }).notNull(),
  subtotal: decimal("subtotal", { precision: 10, scale: 2 }).notNull(),
  notes: text("notes"),
  frostingId: uuid("frosting_id").references(() => frostings.id),
  frostingName: varchar("frosting_name", { length: 255 }),
  dryToppingId: uuid("dry_topping_id").references(() => dryToppings.id),
  dryToppingName: varchar("dry_topping_name", { length: 255 }),
  extraId: uuid("extra_id").references(() => extras.id),
  extraName: varchar("extra_name", { length: 255 }),
  customModifiers: text("custom_modifiers"), // JSON string with custom modifier selections
  seat: varchar("seat", { length: 10 }), // Seat assignment: "A1", "A2", ... or "C" for shared/center
  course: integer("course").notNull().default(1), // Tiempo/curso: 1, 2, 3...
  deliveredToTable: boolean("delivered_to_table").notNull().default(false), // Track if item was delivered to table
  deliveredAt: timestamp("delivered_at"), // Cuándo lo marcó el Pase (estimado de espera). SQL: drizzle/manual_waitlist.sql
  voided: boolean("voided").notNull().default(false),
  voidReason: text("void_reason"),
  voidedBy: uuid("voided_by").references(() => userProfiles.id),
  // Promotion fields
  promotionId: uuid("promotion_id").references(() => promotions.id),
  promotionName: varchar("promotion_name", { length: 255 }),
  originalPrice: decimal("original_price", { precision: 10, scale: 2 }),
  promotionDiscount: decimal("promotion_discount", { precision: 10, scale: 2 }),
  // Guest/invited item
  isGuest: boolean("is_guest").notNull().default(false), // Item invitado (no se cobra)
  // Premio de lealtad: va con isGuest = true; solo distingue premio de cortesía.
  loyaltyReward: boolean("loyalty_reward").notNull().default(false),
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

export const orderItemSelections = pgTable("order_item_selections", {
  id: uuid("id").defaultRandom().primaryKey(),
  orderItemId: uuid("order_item_id").notNull().references(() => orderItems.id, { onDelete: "cascade" }),
  flowId: uuid("flow_id").references(() => flowDefinitions.id, { onDelete: "set null" }),
  nodeId: uuid("node_id").references(() => flowNodes.id, { onDelete: "set null" }),
  optionId: uuid("option_id").references(() => flowNodeOptions.id, { onDelete: "set null" }),
  nodeTitle: varchar("node_title", { length: 255 }).notNull(),
  optionLabel: varchar("option_label", { length: 255 }).notNull(),
  priceDelta: decimal("price_delta", { precision: 10, scale: 2 }).notNull().default("0"),
  refProductId: uuid("ref_product_id").references(() => products.id, { onDelete: "set null" }),
  refVariantName: varchar("ref_variant_name", { length: 255 }),
  refListPrice: decimal("ref_list_price", { precision: 10, scale: 2 }),
  childItemId: uuid("child_item_id").references(() => orderItems.id, { onDelete: "set null" }),
  sortOrder: integer("sort_order").notNull().default(0),
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

// Order payments (for split payments)
export const orderPayments = pgTable("order_payments", {
  id: uuid("id").defaultRandom().primaryKey(),
  orderId: uuid("order_id")
    .notNull()
    .references(() => orders.id, { onDelete: "cascade" }),
  amount: decimal("amount", { precision: 10, scale: 2 }).notNull(),
  paymentMethod: paymentMethodEnum("payment_method").notNull(),
  status: paymentStatusEnumForPayments("status").notNull().default("pending"),
  userId: uuid("user_id").references(() => userProfiles.id),
  reference: varchar("reference", { length: 255 }),
  mercadopagoPaymentIntentId: text("mercadopago_payment_intent_id"),
  mercadopagoPaymentId: text("mercadopago_payment_id"),
  tip: decimal("tip", { precision: 10, scale: 2 }).default("0"),
  tipPaymentMethod: paymentMethodEnum("tip_payment_method"),
  sequenceNumber: integer("sequence_number").default(1),
  createdAt: timestamp("created_at").defaultNow().notNull(),
  completedAt: timestamp("completed_at"),
});

// Tables (mesas del restaurante)
export const tables = pgTable("tables", {
  id: uuid("id").defaultRandom().primaryKey(),
  number: varchar("number", { length: 50 }).notNull().unique(),
  name: varchar("name", { length: 255 }),
  capacity: integer("capacity").notNull().default(4),
  guestCount: integer("guest_count").notNull().default(1),
  status: tableStatusEnum("status").notNull().default("available"),
  // Grid column/row index in Bruma POS's floor-plan map editor. NULL = not yet placed.
  positionX: integer("position_x"),
  positionY: integer("position_y"),
  // Footprint in grid cells, pre-rotation.
  widthCells: integer("width_cells").notNull().default(1),
  heightCells: integer("height_cells").notNull().default(1),
  shape: tableShapeEnum("shape").default("square"),
  rotation: integer("rotation").default(0),
  active: boolean("active").notNull().default(true),
  createdAt: timestamp("created_at").defaultNow().notNull(),
  updatedAt: timestamp("updated_at").defaultNow().notNull(),
});

// Cash registers
export const cashRegisters = pgTable("cash_registers", {
  id: uuid("id").defaultRandom().primaryKey(),
  openedBy: uuid("opened_by")
    .notNull()
    .references(() => userProfiles.id),
  openedAt: timestamp("opened_at").defaultNow().notNull(),
  closedAt: timestamp("closed_at"),
  closedBy: uuid("closed_by").references(() => userProfiles.id),
  initialCash: decimal("initial_cash", { precision: 10, scale: 2 }).notNull(),
  finalCash: decimal("final_cash", { precision: 10, scale: 2 }),
  expectedCash: decimal("expected_cash", { precision: 10, scale: 2 }),
  vouchersTotal: decimal("vouchers_total", { precision: 10, scale: 2 }),
  receiptsTotal: decimal("receipts_total", { precision: 10, scale: 2 }),
  totalSales: decimal("total_sales", { precision: 10, scale: 2 }).default("0"),
  cashSales: decimal("cash_sales", { precision: 10, scale: 2 }).default("0"),
  terminalSales: decimal("terminal_sales", { precision: 10, scale: 2 }).default("0"),
  transferSales: decimal("transfer_sales", { precision: 10, scale: 2 }).default("0"),
  withdrawals: decimal("withdrawals", { precision: 10, scale: 2 }).default("0"),
  deposits: decimal("deposits", { precision: 10, scale: 2 }).default("0"),
  totalTips: decimal("total_tips", { precision: 10, scale: 2 }).default("0"),
  cashTips: decimal("cash_tips", { precision: 10, scale: 2 }).default("0"),
  cardTips: decimal("card_tips", { precision: 10, scale: 2 }).default("0"),
  transferTips: decimal("transfer_tips", { precision: 10, scale: 2 }).default("0"),
  cardCommission: decimal("card_commission", { precision: 10, scale: 2 }).default("0"),
  netCardSales: decimal("net_card_sales", { precision: 10, scale: 2 }).default("0"),
  netCardTips: decimal("net_card_tips", { precision: 10, scale: 2 }).default("0"),
  totalOrders: integer("total_orders").default(0),
  difference: decimal("difference", { precision: 10, scale: 2 }),
  tolerance: decimal("tolerance", { precision: 10, scale: 2 }).default("10"),
  notes: text("notes"),
  closureNotes: text("closure_notes"),
  status: cashRegisterStatusEnum("status").notNull().default("open"),
  voided: boolean("voided").notNull().default(false),
  voidedBy: uuid("voided_by").references(() => userProfiles.id),
  voidedReason: text("voided_reason"),
});

// Cash register transactions
export const cashRegisterTransactions = pgTable("cash_register_transactions", {
  id: uuid("id").defaultRandom().primaryKey(),
  registerId: uuid("register_id")
    .notNull()
    .references(() => cashRegisters.id, { onDelete: "cascade" }),
  type: transactionTypeEnum("type").notNull(),
  amount: decimal("amount", { precision: 10, scale: 2 }).notNull(),
  paymentMethod: paymentMethodEnum("payment_method"),
  orderId: uuid("order_id").references(() => orders.id),
  userId: uuid("user_id").references(() => userProfiles.id),
  description: text("description"),
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

// Audit log
export const auditLog = pgTable("audit_log", {
  id: uuid("id").defaultRandom().primaryKey(),
  userId: uuid("user_id").references(() => userProfiles.id),
  action: varchar("action", { length: 255 }).notNull(),
  entityType: varchar("entity_type", { length: 100 }),
  entityId: uuid("entity_id"),
  details: text("details"),
  ipAddress: varchar("ip_address", { length: 45 }),
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

// Loyalty cards
export const loyaltyCards = pgTable("loyalty_cards", {
  id: uuid("id").defaultRandom().primaryKey(),
  customerName: varchar("customer_name", { length: 255 }).notNull(),
  customerLastName: varchar("customer_last_name", { length: 255 }).notNull(),
  customerPhone: varchar("customer_phone", { length: 20 }),
  customerEmail: varchar("customer_email", { length: 255 }).notNull(),
  birthDate: date("birth_date"),
  barcodeValue: varchar("barcode_value", { length: 100 }).notNull().unique(),
  pinHash: varchar("pin_hash", { length: 255 }),
  stamps: integer("stamps").notNull().default(0),
  totalStamps: integer("total_stamps").notNull().default(0),
  rewardsAvailable: integer("rewards_available").notNull().default(0),
  rewardsRedeemed: integer("rewards_redeemed").notNull().default(0),
  stampsPerReward: integer("stamps_per_reward").notNull().default(8),
  latestMessage: text("latest_message"),
  active: boolean("active").notNull().default(true),
  createdAt: timestamp("created_at").defaultNow().notNull(),
  updatedAt: timestamp("updated_at").defaultNow().notNull(),
});

// Loyalty transactions
export const loyaltyTransactions = pgTable("loyalty_transactions", {
  id: uuid("id").defaultRandom().primaryKey(),
  cardId: uuid("card_id")
    .notNull()
    .references(() => loyaltyCards.id, { onDelete: "cascade" }),
  orderId: uuid("order_id").references(() => orders.id),
  stampsAdded: integer("stamps_added").notNull().default(0),
  rewardRedeemed: boolean("reward_redeemed").notNull().default(false),
  createdBy: uuid("created_by").references(() => userProfiles.id),
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

// Wallet device registrations (for Apple Wallet pass updates)
export const walletDeviceRegistrations = pgTable("wallet_device_registrations", {
  id: uuid("id").defaultRandom().primaryKey(),
  deviceLibraryId: varchar("device_library_id", { length: 255 }).notNull(),
  passTypeId: varchar("pass_type_id", { length: 255 }).notNull(),
  serialNumber: uuid("serial_number")
    .notNull()
    .references(() => loyaltyCards.id, { onDelete: "cascade" }),
  pushToken: text("push_token"),
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

// Wallet promotions (messages sent to Apple Wallet passes)
export const walletPromotions = pgTable("wallet_promotions", {
  id: uuid("id").defaultRandom().primaryKey(),
  message: text("message").notNull(),
  targetType: varchar("target_type", { length: 20 }).notNull().default("all"),
  targetCardIds: text("target_card_ids"),
  sentCount: integer("sent_count").notNull().default(0),
  createdBy: uuid("created_by").references(() => userProfiles.id),
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

// Mercado Pago devices
export const mercadopagoDevices = pgTable("mercadopago_devices", {
  id: uuid("id").defaultRandom().primaryKey(),
  deviceId: text("device_id").notNull().unique(),
  deviceName: varchar("device_name", { length: 255 }).notNull(),
  posId: text("pos_id"),
  storeId: text("store_id"),
  active: boolean("active").notNull().default(true),
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

// Relations
export const categoriesRelations = relations(categories, ({ many }) => ({
  products: many(products),
  modifierSteps: many(modifierSteps),
  subcategories: many(subcategories),
}));

export const subcategoriesRelations = relations(subcategories, ({ one, many }) => ({
  category: one(categories, {
    fields: [subcategories.categoryId],
    references: [categories.id],
  }),
  products: many(products),
  modifierSteps: many(modifierSteps),
}));

export const modifierStepsRelations = relations(modifierSteps, ({ one, many }) => ({
  category: one(categories, {
    fields: [modifierSteps.categoryId],
    references: [categories.id],
  }),
  subcategory: one(subcategories, {
    fields: [modifierSteps.subcategoryId],
    references: [subcategories.id],
  }),
  options: many(modifierOptions),
}));

export const modifierOptionsRelations = relations(modifierOptions, ({ one }) => ({
  step: one(modifierSteps, {
    fields: [modifierOptions.stepId],
    references: [modifierSteps.id],
  }),
}));

export const flowDefinitionsRelations = relations(flowDefinitions, ({ many }) => ({
  nodes: many(flowNodes),
  targets: many(flowTargets),
  edges: many(flowEdges),
}));

export const flowTargetsRelations = relations(flowTargets, ({ one }) => ({
  flow: one(flowDefinitions, {
    fields: [flowTargets.flowId],
    references: [flowDefinitions.id],
  }),
  category: one(categories, {
    fields: [flowTargets.categoryId],
    references: [categories.id],
  }),
  subcategory: one(subcategories, {
    fields: [flowTargets.subcategoryId],
    references: [subcategories.id],
  }),
  product: one(products, {
    fields: [flowTargets.productId],
    references: [products.id],
  }),
}));

export const flowNodesRelations = relations(flowNodes, ({ one, many }) => ({
  flow: one(flowDefinitions, {
    fields: [flowNodes.flowId],
    references: [flowDefinitions.id],
  }),
  options: many(flowNodeOptions),
  edges: many(flowEdges, { relationName: "flowEdgesFromNode" }),
  incomingEdges: many(flowEdges, { relationName: "flowEdgesToNode" }),
}));

export const flowNodeOptionsRelations = relations(flowNodeOptions, ({ one, many }) => ({
  node: one(flowNodes, {
    fields: [flowNodeOptions.nodeId],
    references: [flowNodes.id],
  }),
  priceOverrides: many(flowOptionPriceOverrides),
  edges: many(flowEdges),
}));

export const flowOptionPriceOverridesRelations = relations(flowOptionPriceOverrides, ({ one }) => ({
  option: one(flowNodeOptions, {
    fields: [flowOptionPriceOverrides.optionId],
    references: [flowNodeOptions.id],
  }),
  category: one(categories, {
    fields: [flowOptionPriceOverrides.categoryId],
    references: [categories.id],
  }),
  subcategory: one(subcategories, {
    fields: [flowOptionPriceOverrides.subcategoryId],
    references: [subcategories.id],
  }),
  product: one(products, {
    fields: [flowOptionPriceOverrides.productId],
    references: [products.id],
  }),
}));

export const flowEdgesRelations = relations(flowEdges, ({ one }) => ({
  flow: one(flowDefinitions, {
    fields: [flowEdges.flowId],
    references: [flowDefinitions.id],
  }),
  fromNode: one(flowNodes, {
    relationName: "flowEdgesFromNode",
    fields: [flowEdges.fromNodeId],
    references: [flowNodes.id],
  }),
  fromOption: one(flowNodeOptions, {
    fields: [flowEdges.fromOptionId],
    references: [flowNodeOptions.id],
  }),
  toNode: one(flowNodes, {
    relationName: "flowEdgesToNode",
    fields: [flowEdges.toNodeId],
    references: [flowNodes.id],
  }),
}));

export const productsRelations = relations(products, ({ one, many }) => ({
  category: one(categories, {
    fields: [products.categoryId],
    references: [categories.id],
  }),
  subcategory: one(subcategories, {
    fields: [products.subcategoryId],
    references: [subcategories.id],
  }),
  ingredients: many(productIngredients),
  orderItems: many(orderItems),
}));

export const ingredientsRelations = relations(ingredients, ({ many }) => ({
  products: many(productIngredients),
}));

export const productIngredientsRelations = relations(productIngredients, ({ one }) => ({
  product: one(products, {
    fields: [productIngredients.productId],
    references: [products.id],
  }),
  ingredient: one(ingredients, {
    fields: [productIngredients.ingredientId],
    references: [ingredients.id],
  }),
}));

export const frostingsRelations = relations(frostings, ({ many }) => ({
  orderItems: many(orderItems),
}));

export const ordersRelations = relations(orders, ({ one, many }) => ({
  items: many(orderItems),
  payments: many(orderPayments),
  user: one(userProfiles, {
    fields: [orders.userId],
    references: [userProfiles.id],
  }),
  loyaltyCard: one(loyaltyCards, {
    fields: [orders.loyaltyCardId],
    references: [loyaltyCards.id],
  }),
  cashRegister: one(cashRegisters, {
    fields: [orders.cashRegisterId],
    references: [cashRegisters.id],
  }),
  table: one(tables, {
    fields: [orders.tableId],
    references: [tables.id],
  }),
}));

export const orderItemsRelations = relations(orderItems, ({ one, many }) => ({
  order: one(orders, {
    fields: [orderItems.orderId],
    references: [orders.id],
  }),
  product: one(products, {
    fields: [orderItems.productId],
    references: [products.id],
  }),
  frosting: one(frostings, {
    fields: [orderItems.frostingId],
    references: [frostings.id],
  }),
  parentItem: one(orderItems, {
    relationName: "orderItemChildren",
    fields: [orderItems.parentItemId],
    references: [orderItems.id],
  }),
  childItems: many(orderItems, { relationName: "orderItemChildren" }),
  selections: many(orderItemSelections, { relationName: "orderItemSelections" }),
  childSelections: many(orderItemSelections, { relationName: "orderItemChildSelections" }),
}));

export const orderItemSelectionsRelations = relations(orderItemSelections, ({ one }) => ({
  orderItem: one(orderItems, {
    relationName: "orderItemSelections",
    fields: [orderItemSelections.orderItemId],
    references: [orderItems.id],
  }),
  flow: one(flowDefinitions, {
    fields: [orderItemSelections.flowId],
    references: [flowDefinitions.id],
  }),
  node: one(flowNodes, {
    fields: [orderItemSelections.nodeId],
    references: [flowNodes.id],
  }),
  option: one(flowNodeOptions, {
    fields: [orderItemSelections.optionId],
    references: [flowNodeOptions.id],
  }),
  refProduct: one(products, {
    fields: [orderItemSelections.refProductId],
    references: [products.id],
  }),
  childItem: one(orderItems, {
    relationName: "orderItemChildSelections",
    fields: [orderItemSelections.childItemId],
    references: [orderItems.id],
  }),
}));

export const orderPaymentsRelations = relations(orderPayments, ({ one }) => ({
  order: one(orders, {
    fields: [orderPayments.orderId],
    references: [orders.id],
  }),
}));

export const cashRegistersRelations = relations(cashRegisters, ({ one, many }) => ({
  openedByUser: one(userProfiles, {
    fields: [cashRegisters.openedBy],
    references: [userProfiles.id],
  }),
  transactions: many(cashRegisterTransactions),
  orders: many(orders),
}));

export const cashRegisterTransactionsRelations = relations(
  cashRegisterTransactions,
  ({ one }) => ({
    register: one(cashRegisters, {
      fields: [cashRegisterTransactions.registerId],
      references: [cashRegisters.id],
    }),
    order: one(orders, {
      fields: [cashRegisterTransactions.orderId],
      references: [orders.id],
    }),
  })
);

export const loyaltyCardsRelations = relations(loyaltyCards, ({ many }) => ({
  transactions: many(loyaltyTransactions),
  orders: many(orders),
}));

// Reservations
export const reservations = pgTable("reservations", {
  id: uuid("id").defaultRandom().primaryKey(),
  tableId: uuid("table_id")
    .references(() => tables.id, { onDelete: "set null" }),
  customerName: varchar("customer_name", { length: 255 }).notNull(),
  customerPhone: varchar("customer_phone", { length: 50 }),
  customerEmail: varchar("customer_email", { length: 255 }),
  guestCount: integer("guest_count").notNull().default(1),
  reservationDate: date("reservation_date").notNull(),
  reservationTime: time("reservation_time").notNull(),
  duration: integer("duration").notNull().default(120), // Duration in minutes
  status: reservationStatusEnum("status").notNull().default("pending"),
  occasion: varchar("occasion", { length: 100 }),
  notes: text("notes"),
  createdAt: timestamp("created_at").defaultNow().notNull(),
  updatedAt: timestamp("updated_at").defaultNow().notNull(),
});

export const reservationsRelations = relations(reservations, ({ one }) => ({
  table: one(tables, {
    fields: [reservations.tableId],
    references: [tables.id],
  }),
}));

export const tablesRelationsWithReservations = relations(tables, ({ many }) => ({
  reservations: many(reservations),
}));

// Temporary table merges (e.g. joining 2 tables for a large reservation).
// A row's existence means the merge is active; it is deleted once the
// associated order is paid/deleted or the reservation is cancelled/no-show.
export const tableMerges = pgTable("table_merges", {
  id: uuid("id").defaultRandom().primaryKey(),
  primaryTableId: uuid("primary_table_id")
    .notNull()
    .references(() => tables.id, { onDelete: "cascade" }),
  mergedTableId: uuid("merged_table_id")
    .notNull()
    .references(() => tables.id, { onDelete: "cascade" }),
  orderId: uuid("order_id").references(() => orders.id, { onDelete: "cascade" }),
  reservationId: uuid("reservation_id").references(() => reservations.id, { onDelete: "cascade" }),
  // The merged table's grid position before it was slid next to the primary,
  // so it can be restored when the merge is dissolved.
  origPositionX: integer("orig_position_x"),
  origPositionY: integer("orig_position_y"),
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

export const tableMergesRelations = relations(tableMerges, ({ one }) => ({
  primaryTable: one(tables, {
    fields: [tableMerges.primaryTableId],
    references: [tables.id],
    relationName: "primaryTableMerges",
  }),
  mergedTable: one(tables, {
    fields: [tableMerges.mergedTableId],
    references: [tables.id],
    relationName: "mergedTableMerges",
  }),
  order: one(orders, {
    fields: [tableMerges.orderId],
    references: [orders.id],
  }),
  reservation: one(reservations, {
    fields: [tableMerges.reservationId],
    references: [reservations.id],
  }),
}));

// Purely decorative floor-plan elements (walls, bars, fixed furniture) — help
// the Bruma POS map read like the real room, but aren't interactive tables.
export const mapFixtures = pgTable("map_fixtures", {
  id: uuid("id").defaultRandom().primaryKey(),
  type: varchar("type", { length: 30 }).notNull().default("wall"), // wall | bar | furniture | other
  label: varchar("label", { length: 100 }),
  positionX: integer("position_x").notNull(),
  positionY: integer("position_y").notNull(),
  widthCells: integer("width_cells").notNull().default(1),
  heightCells: integer("height_cells").notNull().default(1),
  rotation: integer("rotation").notNull().default(0),
  createdAt: timestamp("created_at").defaultNow().notNull(),
  updatedAt: timestamp("updated_at").defaultNow().notNull(),
});

export const loyaltyTransactionsRelations = relations(loyaltyTransactions, ({ one }) => ({
  card: one(loyaltyCards, {
    fields: [loyaltyTransactions.cardId],
    references: [loyaltyCards.id],
  }),
  order: one(orders, {
    fields: [loyaltyTransactions.orderId],
    references: [orders.id],
  }),
  createdByUser: one(userProfiles, {
    fields: [loyaltyTransactions.createdBy],
    references: [userProfiles.id],
  }),
}));

// Promotions table
export const promotions = pgTable("promotions", {
  id: uuid("id").defaultRandom().primaryKey(),
  name: varchar("name", { length: 255 }).notNull(),
  description: text("description"),
  type: promotionTypeEnum("type").notNull(),
  buyQuantity: integer("buy_quantity"),
  getQuantity: integer("get_quantity"),
  discountPercentage: decimal("discount_percentage", { precision: 5, scale: 2 }),
  discountAmount: decimal("discount_amount", { precision: 10, scale: 2 }),
  applyTo: promotionApplyToEnum("apply_to").notNull(),
  productIds: text("product_ids"), // JSON array
  categoryId: uuid("category_id").references(() => categories.id),
  active: boolean("active").default(true),
  startDate: date("start_date"),
  endDate: date("end_date"),
  daysOfWeek: text("days_of_week"), // JSON array
  startTime: time("start_time"),
  endTime: time("end_time"),
  priority: integer("priority").default(0),
  comboRules: text("combo_rules"), // JSON array: [{productId?, categoryId?, quantity}]
  createdAt: timestamp("created_at").defaultNow(),
  updatedAt: timestamp("updated_at").defaultNow(),
});

// Discounts table
export const discounts = pgTable("discounts", {
  id: uuid("id").defaultRandom().primaryKey(),
  name: varchar("name", { length: 255 }).notNull(),
  description: text("description"),
  type: discountTypeEnum("type").notNull(),
  value: decimal("value", { precision: 10, scale: 2 }).notNull(),
  requiresAuthorization: boolean("requires_authorization").default(false),
  active: boolean("active").default(true),
  createdAt: timestamp("created_at").defaultNow(),
  updatedAt: timestamp("updated_at").defaultNow(),
});

// Promotions relations
export const promotionsRelations = relations(promotions, ({ one }) => ({
  category: one(categories, {
    fields: [promotions.categoryId],
    references: [categories.id],
  }),
}));

// Categories relations with promotions
export const categoriesRelationsWithPromotions = relations(categories, ({ many }) => ({
  promotions: many(promotions),
}));

// SALES HISTORY - Tabla de auditoría INMUTABLE para todas las ventas
// Esta tabla NUNCA se modifica ni se borra - registro permanente
export const salesHistory = pgTable("sales_history", {
  id: uuid("id").defaultRandom().primaryKey(),
  orderId: uuid("order_id").notNull(), // Referencia a la orden original
  orderNumber: integer("order_number").notNull(),
  cashRegisterId: uuid("cash_register_id").notNull().references(() => cashRegisters.id),
  tableId: uuid("table_id").references(() => tables.id),
  tableNumber: integer("table_number"), // Guardamos el número por si se borra la mesa
  customerName: varchar("customer_name", { length: 255 }),
  paymentMethod: paymentMethodEnum("payment_method").notNull(),
  subtotal: decimal("subtotal", { precision: 10, scale: 2 }).notNull(),
  tip: decimal("tip", { precision: 10, scale: 2 }).notNull().default("0"),
  total: decimal("total", { precision: 10, scale: 2 }).notNull(),
  discount: decimal("discount", { precision: 10, scale: 2 }).default("0"),
  discountName: varchar("discount_name", { length: 255 }),
  itemsJson: text("items_json").notNull(), // JSON de todos los items
  userId: uuid("user_id").references(() => userProfiles.id),
  loyaltyCardId: uuid("loyalty_card_id").references(() => loyaltyCards.id),
  splitBillData: text("split_bill_data"),
  createdAt: timestamp("created_at").notNull(), // Fecha original de la orden
  paidAt: timestamp("paid_at").defaultNow().notNull(), // Fecha en que se pagó
});

// Delivery Orders
export const deliveryOrders = pgTable("delivery_orders", {
  id: uuid("id").defaultRandom().primaryKey(),
  platform: deliveryPlatformEnum("platform").notNull(),
  externalId: varchar("external_id", { length: 255 }).notNull().unique(),
  status: deliveryOrderStatusEnum("status").notNull().default("pending"),
  
  // Customer info
  customerName: varchar("customer_name", { length: 255 }).notNull(),
  customerPhone: varchar("customer_phone", { length: 50 }),
  deliveryAddress: text("delivery_address"),
  deliveryInstructions: text("delivery_instructions"),
  
  // Order details
  subtotal: decimal("subtotal", { precision: 10, scale: 2 }).notNull(),
  deliveryFee: decimal("delivery_fee", { precision: 10, scale: 2 }).default("0"),
  platformFee: decimal("platform_fee", { precision: 10, scale: 2 }).default("0"),
  total: decimal("total", { precision: 10, scale: 2 }).notNull(),
  
  // Timing
  estimatedPickupTime: timestamp("estimated_pickup_time"),
  createdAt: timestamp("created_at").defaultNow().notNull(),
  acceptedAt: timestamp("accepted_at"),
  readyAt: timestamp("ready_at"),
  completedAt: timestamp("completed_at"),
  cancelledAt: timestamp("cancelled_at"),
  
  // Related order
  orderId: uuid("order_id").references(() => orders.id),
  
  // Raw data
  rawData: text("raw_data"), // JSON string
  
  updatedAt: timestamp("updated_at").defaultNow().notNull(),
});

// Inventory Stock Products (productos contables como refrescos, empanadas crudas, etc.)
export const inventoryProducts = pgTable("inventory_products", {
  id: uuid("id").defaultRandom().primaryKey(),
  name: varchar("name", { length: 255 }).notNull(),
  description: text("description"),
  unit: varchar("unit", { length: 50 }).notNull().default("unidad"), // unidad, caja, paquete, etc.
  currentStock: decimal("current_stock", { precision: 10, scale: 2 }).notNull().default("0"),
  minStock: decimal("min_stock", { precision: 10, scale: 2 }).notNull().default("0"),
  cost: decimal("cost", { precision: 10, scale: 2 }).notNull().default("0"), // costo unitario
  active: boolean("active").notNull().default(true),
  createdAt: timestamp("created_at").defaultNow().notNull(),
  updatedAt: timestamp("updated_at").defaultNow().notNull(),
});

// Recipes (recetas hechas de ingredientes, ej: Caldo de camarón)
export const recipes = pgTable("recipes", {
  id: uuid("id").defaultRandom().primaryKey(),
  name: varchar("name", { length: 255 }).notNull(),
  description: text("description"),
  unit: varchar("unit", { length: 50 }).notNull().default("porción"), // porción, litro, etc.
  currentStock: decimal("current_stock", { precision: 10, scale: 2 }).notNull().default("0"),
  minStock: decimal("min_stock", { precision: 10, scale: 2 }).notNull().default("0"),
  active: boolean("active").notNull().default(true),
  createdAt: timestamp("created_at").defaultNow().notNull(),
  updatedAt: timestamp("updated_at").defaultNow().notNull(),
});

// Recipe Ingredients (ingredientes que componen una receta)
export const recipeIngredients = pgTable("recipe_ingredients", {
  id: uuid("id").defaultRandom().primaryKey(),
  recipeId: uuid("recipe_id")
    .notNull()
    .references(() => recipes.id, { onDelete: "cascade" }),
  ingredientId: uuid("ingredient_id")
    .notNull()
    .references(() => ingredients.id, { onDelete: "cascade" }),
  quantity: decimal("quantity", { precision: 10, scale: 2 }).notNull(),
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

// Product Inventory Link (vincula productos del menú con inventario o recetas)
export const productInventoryLinks = pgTable("product_inventory_links", {
  id: uuid("id").defaultRandom().primaryKey(),
  productId: uuid("product_id")
    .notNull()
    .references(() => products.id, { onDelete: "cascade" }),
  // Puede ser inventario O receta (uno de los dos)
  inventoryProductId: uuid("inventory_product_id")
    .references(() => inventoryProducts.id, { onDelete: "cascade" }),
  recipeId: uuid("recipe_id")
    .references(() => recipes.id, { onDelete: "cascade" }),
  quantity: decimal("quantity", { precision: 10, scale: 2 }).notNull().default("1"), // cantidad que se descuenta por venta
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

// Product Flows (flujos de modificadores por producto - override de category flow)
export const productFlows = pgTable("product_flows", {
  id: uuid("id").defaultRandom().primaryKey(),
  productId: uuid("product_id")
    .notNull()
    .unique()
    .references(() => products.id, { onDelete: "cascade" }),
  useDefaultFlow: boolean("use_default_flow").notNull().default(true), // si true, usa el flujo de la categoría
  steps: text("steps").notNull().default("[]"), // JSON array de ModifierStep
  nodes: text("nodes"), // JSON para el editor visual (posiciones, conexiones)
  isBeverage: boolean("is_beverage").notNull().default(false), // el producto de este flujo se rutea como bebida (barra)
  createdAt: timestamp("created_at").defaultNow().notNull(),
  updatedAt: timestamp("updated_at").defaultNow().notNull(),
});

// Direcciones guardadas de clientes de BRUMA Web (cuenta de Clerk). No es FK
// a una tabla de usuarios — Clerk es el store de identidad, clerkUserId es
// solo la llave de filtrado (mismo patrón que orders.clerkUserId).
export const customerAddresses = pgTable("customer_addresses", {
  id: uuid("id").defaultRandom().primaryKey(),
  clerkUserId: varchar("clerk_user_id", { length: 255 }).notNull(),
  label: varchar("label", { length: 20 }).notNull().default("other"), // "home" | "work" | "other"
  addressText: text("address_text").notNull(),
  street: varchar("street", { length: 255 }),
  streetNumber: varchar("street_number", { length: 20 }),
  apartment: varchar("apartment", { length: 100 }),
  postalCode: varchar("postal_code", { length: 20 }),
  lat: decimal("lat", { precision: 10, scale: 7 }).notNull(),
  lng: decimal("lng", { precision: 10, scale: 7 }).notNull(),
  isDefault: boolean("is_default").notNull().default(false),
  createdAt: timestamp("created_at").defaultNow().notNull(),
  updatedAt: timestamp("updated_at").defaultNow().notNull(),
});

// Mapeo 1:1 cuenta de Clerk ↔ Stripe Customer, para poder guardar tarjetas
// (SetupIntent) y reusarlas en pedidos futuros sin volver a teclearlas.
export const customerStripeAccounts = pgTable("customer_stripe_accounts", {
  id: uuid("id").defaultRandom().primaryKey(),
  clerkUserId: varchar("clerk_user_id", { length: 255 }).notNull().unique(),
  stripeCustomerId: varchar("stripe_customer_id", { length: 255 }).notNull(),
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

// User profiles relations
export const userProfilesRelations = relations(userProfiles, ({ many }) => ({
  orders: many(orders),
  cashRegisters: many(cashRegisters),
}));

// PROVEEDORES — a quién le compramos productos que revendemos en el menú
// (ej. Punto Napa nos vende los postres). Vive solo en el dashboard Next.js.
export const suppliers = pgTable("suppliers", {
  id: uuid("id").defaultRandom().primaryKey(),
  name: varchar("name", { length: 255 }).notNull(),
  contactName: varchar("contact_name", { length: 255 }),
  phone: varchar("phone", { length: 50 }),
  email: varchar("email", { length: 255 }),
  address: text("address"),
  notes: text("notes"),
  active: boolean("active").notNull().default(true),
  createdAt: timestamp("created_at").defaultNow().notNull(),
  updatedAt: timestamp("updated_at").defaultNow().notNull(),
});

// Qué producto/variante nos vende un proveedor y a qué costo. Asignar "toda
// una categoría" desde la UI EXPANDE a una fila por producto/variante aquí
// (ver CLAUDE.md) — sourceCategoryId es solo trazabilidad para poder
// reagrupar visualmente y ofrecer "Resincronizar categoría", nunca participa
// en el cálculo de cuánto se le debe al proveedor.
export const supplierItems = pgTable("supplier_items", {
  id: uuid("id").defaultRandom().primaryKey(),
  supplierId: uuid("supplier_id")
    .notNull()
    .references(() => suppliers.id, { onDelete: "cascade" }),
  productId: uuid("product_id")
    .notNull()
    .references(() => products.id, { onDelete: "cascade" }),
  variantName: varchar("variant_name", { length: 255 }), // null = todas las variantes del producto bajo un solo costo
  // "fixed_cost": le pagamos costPrice por unidad vendida (modelo original).
  // "percentage": no hay costo fijo — el proveedor no nos vende el insumo,
  // se queda con un % de lo vendido (ej. "los cafés de Bruma: nosotros nos
  // quedamos 10%, el proveedor se lleva el 90% restante"). costPrice queda
  // en "0" y se ignora cuando pricingType es "percentage".
  pricingType: varchar("pricing_type", { length: 20 }).notNull().default("fixed_cost"),
  costPrice: decimal("cost_price", { precision: 10, scale: 2 }).notNull().default("0"),
  // % que se queda EL NEGOCIO (Bruma) — el proveedor recibe (100 - este %)
  // del total vendido. Solo aplica/se usa cuando pricingType = "percentage".
  businessCutPercent: decimal("business_cut_percent", { precision: 5, scale: 2 }),
  sourceCategoryId: uuid("source_category_id").references(() => categories.id, { onDelete: "set null" }),
  active: boolean("active").notNull().default(true),
  createdAt: timestamp("created_at").defaultNow().notNull(),
  updatedAt: timestamp("updated_at").defaultNow().notNull(),
});

export const suppliersRelations = relations(suppliers, ({ many }) => ({
  items: many(supplierItems),
}));

export const supplierItemsRelations = relations(supplierItems, ({ one }) => ({
  supplier: one(suppliers, { fields: [supplierItems.supplierId], references: [suppliers.id] }),
  product: one(products, { fields: [supplierItems.productId], references: [products.id] }),
  sourceCategory: one(categories, { fields: [supplierItems.sourceCategoryId], references: [categories.id] }),
}));

// COMPRAS Y GASTOS del restaurante. Llegan sobre todo de Hermes (lee el grupo
// de WhatsApp y hace POST /api/expenses en api-server con EXPENSES_API_KEY);
// también se capturan a mano desde /expenses en el dashboard.
// source_message_id es UNIQUE: Hermes puede reintentar el mismo mensaje sin
// duplicar el gasto (el endpoint responde 200 + duplicate:true).
export const expenses = pgTable("expenses", {
  id: uuid("id").defaultRandom().primaryKey(),
  concept: text("concept").notNull(),
  amount: decimal("amount", { precision: 12, scale: 2 }).notNull(),
  currency: varchar("currency", { length: 3 }).notNull().default("MXN"),
  category: varchar("category", { length: 30 }).notNull().default("otros"),
  source: varchar("source", { length: 20 }).notNull().default("whatsapp"), // 'whatsapp' | 'manual'
  sourceMessageId: varchar("source_message_id", { length: 255 }).unique(),
  chatId: varchar("chat_id", { length: 255 }),
  senderName: varchar("sender_name", { length: 255 }),
  notes: text("notes"),
  expenseDate: timestamp("expense_date").defaultNow().notNull(),
  deletedAt: timestamp("deleted_at"),
  createdAt: timestamp("created_at").defaultNow().notNull(),
  updatedAt: timestamp("updated_at").defaultNow().notNull(),
});

// Lista de espera del POS (tab "Espera"). status: waiting | seated | left.
// Tiempo de espera = resolvedAt - createdAt (solo seated). SQL: drizzle/manual_waitlist.sql
export const waitlistEntries = pgTable("waitlist_entries", {
  id: uuid("id").defaultRandom().primaryKey(),
  name: varchar("name", { length: 120 }).notNull(),
  partySize: integer("party_size").notNull(),
  notes: text("notes"),
  status: varchar("status", { length: 16 }).notNull().default("waiting"),
  createdBy: varchar("created_by", { length: 120 }),
  createdAt: timestamp("created_at").defaultNow().notNull(),
  resolvedAt: timestamp("resolved_at"),
  estimatedMin: integer("estimated_min"), // mínimo que se le dijo al anotarlo
});


// Encuesta de satisfacción pública (cocinabruma.com.mx/encuesta). El QR del
// ticket de cuenta trae ?o=<orderNumber>; order_id se resuelve en el servidor
// y queda null si la encuesta llega sin número o con uno que no existe.
export const surveyResponses = pgTable("survey_responses", {
  id: uuid("id").defaultRandom().primaryKey(),
  orderId: uuid("order_id").references(() => orders.id, { onDelete: "set null" }),
  orderNumber: integer("order_number"),
  overallRating: integer("overall_rating").notNull(), // 1–5
  bestAspects: jsonb("best_aspects").$type<string[]>().notNull().default([]), // comida | servicio | ambiente | rapidez | precio
  improvement: text("improvement"),
  staffRating: integer("staff_rating"), // 1–5
  orderAsExpected: varchar("order_as_expected", { length: 16 }), // si | parcialmente | no
  nps: integer("nps"), // 0–10
  wouldReturn: varchar("would_return", { length: 16 }), // si | no | tal_vez
  dish: text("dish"),
  createdAt: timestamp("created_at").defaultNow().notNull(),
});

// Aliases for backward compatibility with api-server route code
export const employees = userProfiles;
export const inventory = inventoryProducts;

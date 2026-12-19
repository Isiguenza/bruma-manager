import Foundation
import SwiftUI
import Combine
import AVFoundation

@MainActor
class POSViewModel: ObservableObject {
    // MARK: - Pedidos en línea (pantalla verde)
    @Published var incomingOnlineOrder: Order?
    /// Pedidos en línea que OTRO dispositivo está revisando: aquí no suenan ni se muestran.
    private var onlineOrdersClaimedElsewhere: Set<String> = []
    /// El pedido que ESTE dispositivo tiene abierto en aceptar/rechazar.
    private var reviewingOnlineOrderId: String?
    private var onlineOrderPresentedAt: Date?
    private var onlineOrderAudioPlayer: AVAudioPlayer?
    /// Poll de respaldo: reconstruye la pantalla verde aunque se pierda el
    /// evento de socket (reconexión, app en background, iPad dormido).
    private var onlineOrderReconcileTimer: Timer?
    
    // MARK: - WebSocket & Network
    private let socketService = SocketService.shared
    private var cancellables = Set<AnyCancellable>()
    
    // MARK: - App State
    enum AppScreen { case dashboard, tableSelection, pos, customerDisplay }
    @Published var currentScreen: AppScreen = POSConfig.load().customerDisplayEnabled ? .customerDisplay : .dashboard
    @Published var activeView: String = "pos" // "pos" or "reservations"
    @Published var selectedTab: Int = 0 // Tab selection: 0=Mesas, 1=Caja, 2=Reservas, 3=Empleados
    @Published var loading = false
    @Published var toastMessage: String?
    @Published var toastIsError = false
    
    // MARK: - Auth
    enum AuthStep: String { case idle, pin }
    @Published var authStep: AuthStep = .idle
    @Published var pin = ""
    @Published var employeeId: String?
    @Published var employeeName: String?
    @Published var employeeRole: String?
    @Published var authenticating = false
    @Published var cashRegisterOpen = false
    @Published var checkingRegister = false
    @Published var lastActivity = Date()

    // Modo Práctica (Bruma POS Mobile) — orden real (imprime, aparece en el
    // Pase) etiquetada como entrenamiento, ver handleSendToKitchen(). Se
    // resetea en handleBackToTables(). Siempre false en POS (nadie la activa
    // ahí), así que es inofensivo en ese target.
    @Published var isPracticeMode = false

    // MARK: - Config
    @Published var config = POSConfig.load()
    @Published var showSettings = false
    
    // MARK: - Tables
    @Published var tables: [Table] = []
    @Published var selectedTable: Table? {
        // Los tickets son de UNA mesa: sin esto la barra de la mesa anterior
        // seguía visible al abrir otra.
        didSet { if oldValue?.id != selectedTable?.id { clearTableTickets() } }
    }
    @Published var tablesWithReadyItems: Set<String> = []
    @Published var tableFilter: TableFilter = .all
    @Published var pendingReservationsCount: Int = 0
    @Published var showReservations: Bool = false

    // MARK: - Floor-plan map
    enum TableViewMode: String { case cards, mapa }
    @Published var tableViewMode: TableViewMode = .cards {
        didSet { UserDefaults.standard.set(tableViewMode.rawValue, forKey: "pos_tableViewMode") }
    }
    @Published var editingLayout: Bool = false
    @Published var mergeModeActive: Bool = false
    @Published var selectedForMerge: Set<String> = []
    // The first table picked (the merge "anchor") — becomes the primary that
    // keeps its position and order, unless another selected table holds the
    // active order (which must always win to avoid orphaning it).
    @Published var mergeAnchorId: String?
    @Published var showMergeConfirmation: Bool = false
    @Published var isMerging: Bool = false
    @Published var showUnplacedTablesTray: Bool = false
    @Published var mapFixtures: [MapFixture] = []
    // Kept in sync by TableMapView from its live GeometryReader size, so grid
    // math here always matches what's actually rendered on this device.
    @Published var mapMetrics = MapGridMetrics(columns: 20, rows: 14, cellSize: 50)

    var canEditLayout: Bool { employeeRole == "admin" }

    enum TableFilter: String, CaseIterable {
        case all = "Todas"
        case available = "Libres"
        case occupied = "Ocupadas"
        case reserved = "Reservadas"
    }
    
    var filteredTables: [Table] {
        var result = tables.filter { !config.disabledTableIds.contains($0.id) }
        
        // Filter by status
        switch tableFilter {
        case .all: break
        case .available: result = result.filter { $0.isAvailable }
        case .occupied: result = result.filter { $0.isOccupied }
        case .reserved: result = result.filter { $0.isReserved }
        }
        
        // Sort by number numerically (not alphabetically so "10" comes after "9")
        return result.sorted {
            (Int($0.number) ?? 0) < (Int($1.number) ?? 0)
        }
    }

    var placedTables: [Table] {
        var result = tables.filter { !config.disabledTableIds.contains($0.id) && $0.isPlaced }
        // While editing the layout, always show every placed table regardless
        // of the status filter — hiding one mid-drag would be confusing.
        if !editingLayout {
            switch tableFilter {
            case .all: break
            case .available: result = result.filter { $0.isAvailable }
            case .occupied: result = result.filter { $0.isOccupied }
            case .reserved: result = result.filter { $0.isReserved }
            }
        }
        return result
    }

    var unplacedTables: [Table] {
        tables.filter { !config.disabledTableIds.contains($0.id) && !$0.isPlaced }
    }

    // MARK: - Delivery
    @Published var deliveryOrders: [Order] = []
    @Published var platformDeliveryOrders: [Order] = []
    @Published var customerName = ""
    @Published var showCustomerNameDialog = false
    
    // MARK: - Products & Categories
    @Published var products: [Product] = []
    @Published var categories: [Category] = []
    @Published var frostings: [Frosting] = []
    @Published var toppings: [DryTopping] = []
    @Published var extras: [Extra] = []
    @Published var quickNotes: [QuickNote] = []
    @Published var selectedCategory: String?
    @Published var searchQuery = ""
    
    // MARK: - Modifier Flow
    @Published var flowGraph: FlowGraph?
    @Published var flowPath: [FlowPathVisit] = []
    @Published var selectedProduct: Product?
    @Published var productNotes = ""
    private var flowGraphCache: [String: FlowGraph] = [:]
    /// Cache negative answers too: category prefetching should mean a variant
    /// choice does not repeat a network request merely to learn there is no
    /// graph for that product.
    private var productsWithoutFlowGraph: Set<String> = []
    private var selectedFlowVariant: FlowVariant?
    private var pendingFlowItems: [CartItem] = []

    // MARK: - Variant Dialog
    @Published var showVariantDialog = false
    @Published var selectedProductForVariant: Product?
    
    // MARK: - Notes Dialog
    @Published var showNotesDialog = false
    @Published var pendingCartItem: CartItem?
    @Published var tempNotes = ""
    @Published var selectedQuickNoteIds: Set<String> = []
    @Published var showFreeTextNotes = false
    /// Qué platillo del paquete está recibiendo el comentario (0 = el padre).
    @Published private(set) var notesTargetIndex = 0
    private var notesDraftsByItem: [Int: (quickNoteIds: Set<String>, text: String)] = [:]
    
    // MARK: - Cart
    // El `didSet` persiste un borrador en UserDefaults (ver `CartDraftStore`
    // al fondo de este archivo) mientras se arma una comanda nueva — así
    // sobrevive si sales de la pantalla (Mesas) y vuelves antes de mandarla
    // a cocina, que hoy la perdía por completo.
    private var isRestoringPackageLinks = false
    @Published var cart: [CartItem] = [] {
        didSet {
            if !isRestoringPackageLinks { restorePackageLinksAfterReload() }
            persistDraftIfNeeded()
        }
    }
    /// Ids de mesa (server id) con un borrador guardado — para el badge
    /// "Borrador" en `TableCardView`. Mismo patrón que `tablesWithReadyItems`.
    @Published var tablesWithDraft: Set<String> = CartDraftStore.tableIdsWithDrafts()
    @Published var activeSeat = "C"
    @Published var activeCourse = 1
    @Published var guestCount = 1
    @Published var currentOrderId: String? {
        didSet { syncLoyaltyCardWithOrder(from: oldValue) }
    }
    // Número de orden humano (#47), para imprimir en tickets — nunca el UUID
    // interno (currentOrderId), que no significa nada para staff/clientes.
    @Published var currentOrderNumber: Int?
    @Published var currentOrderPaymentStatus: String?
    // Tickets separados de la mesa actual (de "dividir en tickets separados")
    // — cuando no es nil, la mesa tiene varias órdenes que se cobran cada
    // una por su cuenta, en vez de un solo carrito fusionado.
    @Published private(set) var tableTickets: [Order]? = nil
    /// Lo capturado y sin enviar de cada ticket, para no perderlo al cambiar entre ellos.
    private var unsentByTicket: [String: [CartItem]] = [:]
    // Datos de contacto/entrega del pedido actual (para llevar / web / delivery)
    @Published var currentOrderPhone: String?
    @Published var currentOrderAddress: String?
    @Published var currentOrderLat: String?
    @Published var currentOrderLng: String?
    @Published var currentOrderSource: String?
    @Published var currentOrderStatus: String?
    @Published var showLocationModal = false
    @Published var submitting = false
    /// Órdenes a las que ESTE dispositivo les está agregando items ahora mismo.
    /// `POST /orders/:id/items` emite `order:updated` con la orden completa y el
    /// eco nos llega a media operación: aplicarlo metía la copia del servidor de
    /// los items nuevos además de la copia local (todavía sin `orderId`), así que
    /// el carrito quedaba con platillos duplicados y el ticket/cobro salían mal
    /// hasta el siguiente refresh. Mientras una orden está aquí, el flujo que la
    /// envía es dueño del carrito y los ecos se ignoran.
    private var isSyncingCartToServer = false

    // MARK: - Guest Count Dialog
    @Published var showGuestCountDialog = false
    @Published var showInitialGuestDialog = false
    @Published var tempGuestCount = 1
    
    // MARK: - Void
    @Published var showVoidDialog = false
    @Published var voidItemIndex: Int?
    @Published var voidReason = ""
    
    // MARK: - Change Item
    @Published var showChangeItemDialog = false
    @Published var changeItemIndex: Int?
    
    // MARK: - Transfer Table
    @Published var showTransferTableDialog = false
    @Published var showingReleaseConfirmation = false
    
    // MARK: - Offline Mode
    @Published var isOffline = false
    @Published var syncQueueCount = 0
    @Published var syncing = false
    
    // MARK: - Employee Orders
    @Published var employees: [Employee] = []
    @Published var selectedEmployee: Employee?
    @Published var isEmployeeOrder = false
    @Published var employeeOrderTab = 0 // 0=Orden Actual, 1=Historial
    @Published var employeeOrderHistory: [Order] = []
    @Published var employeeIdsWithActiveOrders: Set<String> = []
    @Published var loadingEmployees = false
    
    // MARK: - Delivery
    @Published var showDeliveryDialog = false
    @Published var isCreatingPlatformDelivery = false
    @Published var isPlatformDelivery = false
    @Published var deliveryPlatform = ""
    @Published var platformOrderDigits = ""
    @Published var deliveryCustomerName = ""
    @Published var isHomeDelivery = false
    let homeDeliveryFee: Double = 25.0
    
    var isCurrentOrderRush: Bool {
        if let table = selectedTable, let priority = table.activeOrder?.priority {
            return priority == 1
        }
        if let orderId = currentOrderId,
           let order = deliveryOrders.first(where: { $0.id == orderId }) {
            return order.priority == 1
        }
        return false
    }
    
    var isCurrentOrderOnHold: Bool {
        if let table = selectedTable, let onHold = table.activeOrder?.onHold {
            return onHold == true
        }
        if let orderId = currentOrderId,
           let order = deliveryOrders.first(where: { $0.id == orderId }) {
            return order.onHold == true
        }
        return false
    }
    
    // MARK: - Payment
    @Published var showingPayment = false
    @Published var paymentStep = "payment" // payment, confirmation, done, split-bill-mode, split-assign, split-seat-assign, split-tickets-confirm
    @Published var paymentMethod: String?
    @Published var cashReceived = ""
    @Published var tipPercentage = 0
    @Published var customTip = ""
    @Published var showCustomTip = false
    @Published var tipPaymentMethod: String?
    @Published var processing = false
    @Published var paymentCompleted = false
    @Published var confirmingOrder = false
    @Published var activeNumericField: String? = nil // "cash", "tip", nil
    
    // MARK: - Cobros pendientes (parking por mesa)
    // Permite dejar un cobro en efectivo a medias (esperando propina/cambio),
    // salir a comandar otra mesa, y regresar a terminarlo sin perder nada.
    @Published var parkedPayments: [String: PendingCashPayment] = [:]

    /// Parquea el cobro en efectivo en progreso de la mesa actual (si aplica).
    func parkCurrentPaymentIfNeeded() {
        // El cobro se parquea por MESA: con tickets se reabriría sobre otro ticket.
        guard showingPayment,
              tableTickets == nil,
              paymentMethod == "cash",
              !paymentCompleted,
              let table = selectedTable,
              !cashReceived.isEmpty else { return }
        parkedPayments[table.id] = PendingCashPayment(
            cashReceived: cashReceived,
            tipPercentage: tipPercentage,
            customTip: customTip,
            showCustomTip: showCustomTip,
            tipPaymentMethod: tipPaymentMethod,
            paymentStep: paymentStep,
            totalSnapshot: totalWithTip,
            changeSnapshot: changeAmount,
            tableNumber: table.number
        )
    }

    /// Restaura un cobro parqueado para la mesa (si existe) y reabre el cobro.
    func restoreParkedPaymentIfNeeded(tableId: String) {
        guard let parked = parkedPayments[tableId], currentOrderPayingBy == nil else { return }
        paymentMethod = "cash"
        cashReceived = parked.cashReceived
        tipPercentage = parked.tipPercentage
        customTip = parked.customTip
        showCustomTip = parked.showCustomTip
        tipPaymentMethod = parked.tipPaymentMethod
        paymentStep = parked.paymentStep
        showingPayment = true
    }

    /// Reanuda el cobro parqueado de la mesa actual (para el chip flotante).
    func resumeParkedPaymentForCurrentTable() {
        guard let id = selectedTable?.id else { return }
        restoreParkedPaymentIfNeeded(tableId: id)
    }

    func clearParkedPayment(tableId: String?) {
        guard let tableId else { return }
        parkedPayments.removeValue(forKey: tableId)
    }

    /// Volver a la selección de mesa parqueando el cobro en progreso (si aplica),
    /// para no perderlo al salir a comandar otra mesa.
    func handleBackToTables() {
        cancelItemComposition()
        resetCartAdminState()
        isPracticeMode = false
        parkCurrentPaymentIfNeeded()
        showingPayment = false
        currentScreen = .tableSelection
        Task { await refreshTables() }
    }

    /// ¿La mesa actual tiene un cobro parqueado y el panel de cobro está cerrado?
    var currentTableHasParkedPayment: Bool {
        guard let id = selectedTable?.id else { return false }
        return parkedPayments[id] != nil && !showingPayment
    }

    // Reset payment state when switching tables/orders
    func resetPaymentState() {
        showingPayment = false
        paymentStep = "payment"
        paymentMethod = "cash"
        cashReceived = ""
        tipPercentage = 0
        customTip = ""
        showCustomTip = false
        tipPaymentMethod = nil
        currentOrderPaymentStatus = nil
        currentOrderPhone = nil
        currentOrderAddress = nil
        currentOrderLat = nil
        currentOrderLng = nil
        currentOrderSource = nil
        currentOrderStatus = nil
        processing = false
        paymentCompleted = false
        confirmingOrder = false
        itemAssignments = [:]
        currentPersonIndex = 0
        activeNumericField = nil
    }
    
    // MARK: - Numpad Input Handlers
    func appendToActiveField(_ key: String) {
        guard let field = activeNumericField else { return }
        switch field {
        case "cash":
            cashReceived += key
        case "tip":
            customTip += key
        default:
            break
        }
    }
    
    func backspaceActiveField() {
        guard let field = activeNumericField else { return }
        switch field {
        case "cash":
            if !cashReceived.isEmpty { cashReceived.removeLast() }
        case "tip":
            if !customTip.isEmpty { customTip.removeLast() }
        default:
            break
        }
    }
    
    func clearActiveField() {
        guard let field = activeNumericField else { return }
        switch field {
        case "cash":
            cashReceived = ""
        case "tip":
            customTip = ""
        default:
            break
        }
    }
    
    // MARK: - Split Bill (dividir en tickets separados)
    // ticket -> [splitKey del renglón: cantidad asignada] — soporta partir una
    // misma línea (cantidad > 1) entre varios tickets. La llave es el id del
    // SERVIDOR: el índice y el id local cambian con cada order:updated.
    @Published var itemAssignments: [Int: [String: Int]] = [:]
    @Published var splitTicketCount = 2
    @Published var currentPersonIndex = 0
    
    // MARK: - Promotions & Discounts
    @Published var activePromotions: [Promotion] = []
    // Cart-item ids the user opted OUT of promotions for ("no quiere la promo").
    // Persisted only for the current cart session — kept out of the promo engine
    // so a recompute doesn't silently re-apply the discount.
    @Published var excludedPromoItemIds: Set<UUID> = []
    @Published var availableDiscounts: [Discount] = []
    @Published var selectedDiscount: Discount?
    @Published var flexibleDiscountType = "percentage"
    @Published var flexibleDiscountValue: Double = 10
    @Published var customFlexibleAmount = ""
    
    // MARK: - Loyalty
    @Published var loyaltyCard: LoyaltyCard?
    @Published var qrDialogOpen = false
    @Published var qrCode = ""
    @Published var loadingCard = false
    @Published var showingLoyaltyStep = false
    @Published var manualStampDialogOpen = false
    @Published var manualBarcodeInput = ""
    @Published var loyaltyStampsToAdd: Int = 1
    @Published var loyaltyEmailInput: String = ""
    @Published var showLoyaltyEmailDialog: Bool = false
    @Published var showLoyaltyStampsDialog: Bool = false
    @Published var showLoyaltyRewardDialog: Bool = false
    @Published var loyaltyRewardMode: String = ""
    @Published var loyaltyRewardDiscountPct: String = ""
    /// Modal del pase (menú de la mesa → Pase de lealtad): cámara + datos del pase.
    /// % del premio "descuento" (se configura en /loyalty del dashboard).
    @Published var loyaltyDiscountSettingPct: Double = 6
    @Published var showLoyaltyPassSheet: Bool = false
    /// Confirmación antes de canjear el premio sobre el platillo elegido.
    @Published var showLoyaltyRewardConfirm: Bool = false
    
    // MARK: - Guest / Courtesy
    @Published var showGuestProductDialog = false
    @Published var guestProductCart: [GuestProductItem] = []
    @Published var showAdminMenu = false
    @Published var showGuestItemsDialog = false
    @Published var guestItemsSelection: [Int] = []

    // MARK: - Modo admin en el carrito (solo iPad)
    // El Menú Admin ya no edita dentro de un modal: arranca un modo y todo se
    // elige en el carrito real (y, al reemplazar, en el menú de productos, con
    // su flujo). El PIN se pide al final. La UI vive en Views/CartAdminMode.swift.
    @Published var cartAdminAction: CartAdminAction?
    /// Eliminar / invitar / modificador: id local del renglón → cantidad.
    @Published var cartAdminSelection: [UUID: Int] = [:]
    @Published var cartAdminReason = ""
    @Published var cartAdminModifierLabel = ""
    @Published var cartAdminModifierAmount = ""
    @Published var replacementTargetId: UUID?
    @Published var replacementQuantity = 1
    /// Lo que armó el flujo para el reemplazo; espera el PIN en vez de entrar al carrito.
    @Published var pendingReplacementItems: [CartItem]?
    @Published var showCartAdminPin = false
    @Published var cartAdminProcessing = false
    /// Cambio de un incluido: el flujo del paquete abierto y fijo en el paso que lo eligió.
    @Published var packageChildReplacement: PackageChildReplacement?
    /// Opción elegida en ese paso: re-apunta la selección del padre y ajusta su precio.
    var pendingReplacementHostSelection: BuiltSelection?
    
    // MARK: - Timers
    private var tablePollingTimer: Timer?
    private var inactivityTimer: Timer?
    
    // MARK: - Computed
    
    var filteredProducts: [Product] {
        let result: [Product]
        if !searchQuery.isEmpty {
            result = products.filter { $0.active && $0.name.localizedCaseInsensitiveContains(searchQuery) }
        } else if let catId = selectedCategory {
            result = products.filter { $0.active && $0.categoryId == catId }
        } else {
            return []
        }
        // Orden alfabético (case/acentos-insensible) al abrir una categoría o buscar.
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// `filteredProducts` agrupado por subcategoría (si la categoría seleccionada tiene
    /// subcategorías configuradas), para mostrar un separador con su nombre en el grid.
    /// Si la categoría no tiene subcategorías, o estamos buscando, regresa un solo grupo
    /// sin título — el grid se ve igual que antes.
    var groupedFilteredProducts: [ProductSubcategoryGroup] {
        guard searchQuery.isEmpty,
              let catId = selectedCategory,
              let subcats = categories.first(where: { $0.id == catId })?.subcategories,
              !subcats.isEmpty
        else {
            return [ProductSubcategoryGroup(id: "all", title: nil, products: filteredProducts)]
        }

        let activeSubcats = subcats.filter { $0.active }.sorted { $0.sortOrder < $1.sortOrder }
        var groups = activeSubcats.map { sub in
            ProductSubcategoryGroup(
                id: sub.id,
                title: sub.name,
                products: filteredProducts.filter { $0.subcategoryId == sub.id }
            )
        }

        let ungrouped = filteredProducts.filter { product in
            !activeSubcats.contains { $0.id == product.subcategoryId }
        }
        if !ungrouped.isEmpty {
            groups.append(ProductSubcategoryGroup(id: "other", title: "Otros", products: ungrouped))
        }

        return groups.filter { !$0.products.isEmpty }
    }

    /// Subtotal corriendo de un asiento/comensal (excluye invitados). Se muestra
    /// en el encabezado de cada asiento en el carrito para anticipar el split.
    func seatSubtotal(_ seat: String) -> Double {
        cart.filter { $0.seat == seat && !$0.isGuest }
            .reduce(0.0) { $0 + $1.netTotal }
    }

    /// ¿Ese Tiempo tiene items sin enviar a cocina? (para el disparo por tiempo)
    func hasUnsentItems(inCourse course: Int) -> Bool {
        cart.contains { $0.course == course && !$0.sentToKitchen }
    }
    
    var cartSubtotalBeforeDiscounts: Double {
        cart.filter { !$0.isGuest }.reduce(0.0) { sum, item in
            let basePrice = item.originalPrice ?? item.unitPrice
            let promoDiscount = item.promotionDiscount ?? 0
            return sum + (basePrice * Double(item.quantity) - promoDiscount)
        }
    }
    
    var cartRenderElements: [CartRenderElement] {
        let seatOrder = selectedTable != nil
            ? Array(1...guestCount).map { "A\($0)" } + ["C"]
            : ["C"]
        
        let baseSortedCart = cart.enumerated().map { (index: $0, item: $1) }
            .sorted { a, b in
                let courseA = a.item.course
                let courseB = b.item.course
                if courseA != courseB { return courseA < courseB }
                if selectedTable != nil {
                    let aIdx = seatOrder.firstIndex(of: a.item.seat) ?? 999
                    let bIdx = seatOrder.firstIndex(of: b.item.seat) ?? 999
                    return aIdx < bIdx
                }
                return false
            }

        // A DB order inserts all parents before all children, so a plain
        // course/seat sort separates a package after reopening the table.
        // Keep every child immediately below its parent in the rendered cart.
        let childrenByParent = Dictionary(grouping: baseSortedCart.compactMap { element in
            element.item.parentLocalId.map { ($0, element) }
        }, by: { $0.0 })
        var sortedCart: [(index: Int, item: CartItem)] = []
        var renderedChildIndices = Set<Int>()
        for element in baseSortedCart where element.item.parentLocalId == nil {
            sortedCart.append(element)
            for (_, child) in childrenByParent[element.item.id] ?? [] {
                sortedCart.append(child)
                renderedChildIndices.insert(child.index)
            }
        }
        // Preserve any orphaned historical child instead of hiding it.
        sortedCart.append(contentsOf: baseSortedCart.filter {
            $0.item.parentLocalId != nil && !renderedChildIndices.contains($0.index)
        })
        
        // Build promotion groups (grouped by promoId + course + seat)
        let promoItems = sortedCart.filter { $0.item.promotionId != nil }
        let promoDict = Dictionary(grouping: promoItems) { "\($0.item.promotionId!)|\($0.item.course)|\($0.item.seat)" }
        var promoGroups: [PromotionGroup] = []
        
        for (key, items) in promoDict {
            let parts = key.split(separator: "|")
            guard parts.count >= 3 else { continue }
            let promoId = String(parts[0])
            let course = Int(parts[1]) ?? 0
            let seat = String(parts[2])
            guard let promo = activePromotions.first(where: { $0.id == promoId }) else { continue }
            let totalSavings = items.reduce(0) { $0 + ($1.item.promotionDiscount ?? 0) }
            promoGroups.append(PromotionGroup(
                id: key,
                promotionId: promoId,
                name: promo.name,
                type: promo.type,
                course: course,
                seat: seat,
                items: items,
                totalSavings: totalSavings
            ))
        }
        
        let maxCourse = cart.map { $0.course }.max() ?? 1
        let showCourseHeaders = maxCourse > 1
        
        var renderElements: [CartRenderElement] = []
        var renderedPromoKeys = Set<String>()
        var lastCourse = 0
        var lastSeat = ""
        
        for (_, element) in sortedCart.enumerated() {
            let item = element.item
            let promoKey = "\(item.promotionId ?? "")|\(item.course)|\(item.seat)"
            if let promoId = item.promotionId, !renderedPromoKeys.contains(promoKey) {
                if let group = promoGroups.first(where: { $0.promotionId == promoId && $0.course == item.course && $0.seat == item.seat }) {
                    let firstItem = group.items.first?.item
                    let showCourseHeader = showCourseHeaders && (firstItem?.course ?? 0) != lastCourse
                    let showSeatHeader = selectedTable != nil && (firstItem?.seat ?? "") != lastSeat
                    if showCourseHeader { lastCourse = firstItem?.course ?? 0; lastSeat = "" }
                    if showSeatHeader { lastSeat = firstItem?.seat ?? "" }
                    renderElements.append(.promotionGroup(group, showCourseHeader: showCourseHeader, showSeatHeader: showSeatHeader))
                    renderedPromoKeys.insert(promoKey)
                }
            } else if item.promotionId == nil {
                let showCourseHeader = showCourseHeaders && item.course != lastCourse
                let showSeatHeader = selectedTable != nil && item.seat != lastSeat
                if showCourseHeader { lastCourse = item.course; lastSeat = "" }
                if showSeatHeader { lastSeat = item.seat }
                renderElements.append(.item(element.index, item, showCourseHeader: showCourseHeader, showSeatHeader: showSeatHeader))
            }
        }
        
        return renderElements
    }
    
    var totalPromotionDiscount: Double {
        cart.filter { !$0.isGuest }.reduce(0) { $0 + ($1.promotionDiscount ?? 0) }
    }
    
    var cartTotal: Double {
        cartSubtotalBeforeDiscounts
    }
    
    var flexibleDiscountAmount: Double {
        guard let discount = selectedDiscount else { return 0 }
        if discount.type == "flexible" {
            if flexibleDiscountType == "percentage" {
                return PromotionEngine.calculateDiscount(subtotal: cartTotal, discountType: "percentage", discountValue: flexibleDiscountValue)
            } else {
                return PromotionEngine.calculateDiscount(subtotal: cartTotal, discountType: "fixed_amount", discountValue: Double(customFlexibleAmount) ?? 0)
            }
        }
        return PromotionEngine.calculateDiscount(subtotal: cartTotal, discountType: discount.type, discountValue: discount.value)
    }
    
    var cartTotalWithDiscount: Double {
        cartTotal - flexibleDiscountAmount
    }
    
    var totalDiscount: Double {
        flexibleDiscountAmount
    }
    
    var deliveryFeeAmount: Double {
        isHomeDelivery ? homeDeliveryFee : 0
    }
    
    func toggleHomeDelivery() {
        isHomeDelivery.toggle()
        // Persist to backend if order already exists
        guard let orderId = currentOrderId else { return }
        let nameForBackend = isHomeDelivery
            ? "\(customerName) [ENVIO]"
            : customerName.replacingOccurrences(of: " [ENVIO]", with: "")
        Task {
            try? await APIService.shared.updateOrder(orderId: orderId, body: ["customerName": nameForBackend])
        }
    }
    
    var tipAmount: Double {
        if showCustomTip {
            return Double(customTip) ?? 0
        }
        return cartTotalWithDiscount * Double(tipPercentage) / 100
    }
    
    var tipWithDelivery: Double {
        tipAmount + deliveryFeeAmount
    }
    
    var totalWithTip: Double {
        cartTotalWithDiscount + tipAmount + deliveryFeeAmount
    }
    
    var changeAmount: Double {
        max(0, (Double(cashReceived) ?? 0) - totalWithTip)
    }
    
    var cashSufficient: Bool {
        (Double(cashReceived) ?? 0) >= totalWithTip
    }
    
    var hasUnsent: Bool {
        cart.contains { !$0.sentToKitchen }
    }
    
    var unsentCount: Int {
        cart.filter { !$0.sentToKitchen }.count
    }
    
    // MARK: - Init
    
    init() {
        restoreSession()
        setupSocketCallbacks()
        setupPresencePublishing()
        socketService.connect()
        setupSyncEngine()
        setupOnlineOrderReconciliation()
        $selectedCategory
            .dropFirst()
            .sink { [weak self] categoryId in
                guard let self, let categoryId else { return }
                Task { await self.prefetchFlowGraphs(for: self.products.filter { $0.active && $0.categoryId == categoryId }) }
            }
            .store(in: &cancellables)
        // Re-emit payment display when method or tip changes while on confirmation
        Publishers.CombineLatest3($paymentMethod, $tipPercentage, $customTip)
            .dropFirst()
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] _, _, _ in
                guard let self, self.showingPayment, self.paymentStep == "confirmation", self.selectedTable == nil else { return }
                self.emitCustomerDisplayState(mode: "payment")
            }
            .store(in: &cancellables)
        
        // Emit payment display only when reaching confirmation step
        $paymentStep
            .dropFirst()
            .sink { [weak self] step in
                guard let self, step == "confirmation", self.showingPayment, self.selectedTable == nil else { return }
                self.emitCustomerDisplayState(mode: "payment")
            }
            .store(in: &cancellables)
        
        // Restore Customer Display mode if it was active
        if config.customerDisplayEnabled {
            currentScreen = .customerDisplay
        }
    }
    
    private func setupSyncEngine() {
        // Bind offline state
        SyncEngine.shared.$isOnline
            .map { !$0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] offline in
                self?.isOffline = offline
                self?.syncQueueCount = OfflineQueueService.shared.count
            }
            .store(in: &cancellables)
        
        // Bind sync state
        SyncEngine.shared.$isSyncing
            .receive(on: RunLoop.main)
            .sink { [weak self] syncing in
                self?.syncing = syncing
            }
            .store(in: &cancellables)
        
        // Bind queue count
        OfflineQueueService.shared.$queue
            .receive(on: RunLoop.main)
            .sink { [weak self] queue in
                self?.syncQueueCount = queue.count
            }
            .store(in: &cancellables)
    }
    
    // MARK: - Presencia (quién está en qué mesa / quién cobra)

    /// Lo que los OTROS iPads tienen abierto (sin este). Llega por `presence:sync`.
    @Published private(set) var otherDevicesPresence: [DevicePresence] = []

    /// Avisa a los demás qué mesa tiene abierta este iPad y qué cuenta cobra.
    /// Solo se manda cuando cambia (SocketService compara con lo último enviado).
    private func setupPresencePublishing() {
        Publishers.CombineLatest4($currentScreen, $selectedTable.map { $0?.id }, $showingPayment, $currentOrderId)
            .combineLatest($employeeName)
            .debounce(for: .milliseconds(250), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.publishPresence() }
            .store(in: &cancellables)

        // Lo capturado sin mandar se comparte en vivo con los iPads que tienen
        // la MISMA mesa abierta (el servidor solo se lo reenvía a ellos).
        Publishers.CombineLatest3($cart, $selectedTable.map { $0?.id }, $currentScreen)
            .debounce(for: .milliseconds(350), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.publishCartDraft() }
            .store(in: &cancellables)

        // Otra mesa (o fuera del POS): lo de los demás ya no aplica.
        Publishers.CombineLatest($selectedTable.map { $0?.id }.removeDuplicates(), $currentScreen.removeDuplicates())
            .sink { [weak self] _ in
                if self?.remoteDrafts.isEmpty == false { self?.remoteDrafts = [] }
            }
            .store(in: &cancellables)
    }

    private func publishPresence(force: Bool = false) {
        let onPOS = currentScreen == .pos
        socketService.emitPresence(
            by: employeeName,
            tableId: onPOS ? selectedTable?.id : nil,
            payingOrderId: onPOS && showingPayment ? currentOrderId : nil,
            force: force
        )
    }

    private func publishCartDraft() {
        guard currentScreen == .pos, let tableId = selectedTable?.id else { return }
        let unsent = cart.filter { !$0.sentToKitchen && $0.itemId == nil }
        socketService.emitCartDraft(tableId: tableId, by: employeeName, items: unsent)
    }

    /// Lo que OTROS iPads están capturando (sin mandar) en la mesa abierta aquí.
    /// Solo se muestra; no se puede editar ni mandar desde este iPad.
    @Published private(set) var remoteDrafts: [RemoteCartDraft] = []

    private func applyRemoteDraft(_ dict: [String: Any]) {
        guard let tableId = dict["tableId"] as? String, tableId == selectedTable?.id,
              currentScreen == .pos,
              let deviceId = dict["deviceId"] as? String, deviceId != SocketService.deviceId else { return }
        var items: [CartItem] = []
        var signature = 0
        if let raw = dict["items"], let data = try? JSONSerialization.data(withJSONObject: raw, options: .sortedKeys) {
            items = (try? JSONDecoder().decode([CartItem].self, from: data)) ?? []
            signature = data.hashValue
        }
        let by = (dict["by"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        var next = remoteDrafts
        if items.isEmpty {
            next.removeAll { $0.deviceId == deviceId }
        } else {
            let draft = RemoteCartDraft(deviceId: deviceId, by: by, items: items, signature: signature)
            // En su mismo lugar: si se reacomodaran, la animación brincaría.
            if let i = next.firstIndex(where: { $0.deviceId == deviceId }) {
                next[i] = draft
            } else {
                next.append(draft)
            }
        }
        if next != remoteDrafts { remoteDrafts = next }
    }

    /// Quién (otro iPad) está cobrando la cuenta abierta en este, si alguien.
    var currentOrderPayingBy: String? {
        guard let orderId = currentOrderId else { return nil }
        return otherDevicesPresence.first { $0.payingOrderId == orderId }.map(\.displayName)
    }

    /// Etiqueta para la tarjeta/chip de una mesa: "Cobrando · Ana" o "Ana, Luis".
    func presenceBadge(for table: Table) -> TablePresenceBadge? {
        let orderId = table.activeOrder?.id
        if let payer = otherDevicesPresence.first(where: {
            $0.payingOrderId != nil && ($0.payingOrderId == orderId || $0.tableId == table.id)
        }) {
            return TablePresenceBadge(label: "Cobrando · \(payer.displayName)", isPaying: true)
        }
        let names = otherDevicesPresence.filter { $0.tableId == table.id }.map(\.displayName)
        guard !names.isEmpty else { return nil }
        return TablePresenceBadge(label: names.joined(separator: ", "), isPaying: false)
    }

    private func applyPresenceSync(_ rows: [[String: Any]]) {
        func str(_ v: Any?) -> String? {
            guard let s = v as? String, !s.isEmpty else { return nil }
            return s
        }
        let next = rows.compactMap { row -> DevicePresence? in
            guard let deviceId = str(row["deviceId"]), deviceId != SocketService.deviceId else { return nil }
            return DevicePresence(deviceId: deviceId, by: str(row["by"]),
                                  tableId: str(row["tableId"]), payingOrderId: str(row["payingOrderId"]))
        }
        if next != otherDevicesPresence { otherDevicesPresence = next }
    }

    /// `table:updated` ya armado por el servidor (cuenta activa + unión): se
    /// aplica directo, sin pedir nada. Antes cada iPad hacía ~3 GET por evento.
    private func applyTableSnapshot(_ dict: [String: Any]) -> Bool {
        guard dict["enriched"] as? Bool == true,
              let data = try? JSONSerialization.data(withJSONObject: dict) else { return false }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let table = try? decoder.decode(Table.self, from: data) else { return false }
        if let index = tables.firstIndex(where: { $0.id == table.id }) {
            if table.active {
                tables[index] = table
            } else {
                tables.remove(at: index)
            }
        } else if table.active {
            tables.append(table)
        }
        if table.activeOrder?.status == "ready" {
            tablesWithReadyItems.insert(table.id)
        } else {
            tablesWithReadyItems.remove(table.id)
        }
        // Otro iPad abrió la cuenta de la mesa que ESTE tiene abierta (primera
        // ronda: `POST /orders` no manda `order:updated`). Sin esto el carrito no
        // mostraba lo comandado y, al mandar desde aquí, se creaba una SEGUNDA
        // cuenta en la misma mesa. Solo el iPad que tiene la mesa abierta pide red.
        if currentScreen == .pos, selectedTable?.id == table.id, tableTickets == nil,
           let activeId = table.activeOrder?.id, activeId != currentOrderId,
           !isSyncingCartToServer {
            Task { await refreshOrderFromSocket() }
        }
        return true
    }

    private func setupSocketCallbacks() {
        socketService.onPresenceSync = { [weak self] rows in
            Task { @MainActor in self?.applyPresenceSync(rows) }
        }
        socketService.onCartDraft = { [weak self] dict in
            Task { @MainActor in self?.applyRemoteDraft(dict) }
        }
        socketService.onTableReleased = { [weak self] tableId, by in
            Task { @MainActor in self?.handleTableReleasedElsewhere(tableId: tableId, by: by) }
        }

        socketService.onTableUpdated = { [weak self] dict in
            Task { @MainActor in
                guard let self, let tableId = dict["id"] as? String else { return }
                if self.applyTableSnapshot(dict) { return }
                // Servidor viejo (fila cruda): como antes, pero sin delivery
                // (una mesa no cambia pedidos para llevar).
                await self.refreshTable(tableId: tableId)
                if let readyIds = try? await APIService.shared.fetchTablesWithReadyItems() {
                    self.tablesWithReadyItems = readyIds
                }
            }
        }

        socketService.onTableLayoutUpdated = { [weak self] arr in
            Task { @MainActor in self?.applyLayoutDeltaFromSocket(arr) }
        }

        socketService.onTableMerged = { [weak self] dict in
            Task { @MainActor in self?.applyMergedFromSocket(dict) }
        }

        socketService.onTableUnmerged = { [weak self] dict in
            Task { @MainActor in self?.applyUnmergedFromSocket(dict) }
        }

        socketService.onOrderUpdated = { [weak self] dict in
            Task { @MainActor in
                guard let orderId = dict["id"] as? String else { return }
                print("📦 [Socket] order:updated received for \(orderId)")

                // Update table's activeOrder status if tableId is present
                if let tableId = dict["tableId"] as? String,
                   let status = dict["status"] as? String,
                   let self = self {
                    print("📦 [Socket] tableId=\(tableId), status=\(status)")
                    if let index = self.tables.firstIndex(where: { $0.id == tableId }) {
                        var table = self.tables[index]
                        print("📦 [Socket] Found table #\(table.number) at index \(index)")
                        if var activeOrder = table.activeOrder {
                            print("📦 [Socket] Old activeOrder.status=\(activeOrder.status)")
                            let priority = dict["priority"] as? Int ?? activeOrder.priority
                            let onHold = dict["onHold"] as? Bool ?? activeOrder.onHold
                            activeOrder = ActiveOrder(
                                id: activeOrder.id,
                                orderNumber: activeOrder.orderNumber,
                                status: status,
                                total: activeOrder.total,
                                itemCount: activeOrder.itemCount,
                                items: activeOrder.items,
                                createdAt: activeOrder.createdAt,
                                priority: priority,
                                onHold: onHold
                            )
                            table = Table(
                                id: table.id,
                                number: table.number,
                                name: table.name,
                                capacity: table.capacity,
                                status: table.status,
                                active: table.active,
                                activeOrder: activeOrder,
                                guestCount: table.guestCount,
                                nextReservation: table.nextReservation,
                                positionX: table.positionX,
                                positionY: table.positionY,
                                widthCells: table.widthCells,
                                heightCells: table.heightCells,
                                shape: table.shape,
                                rotation: table.rotation,
                                mergeGroupId: table.mergeGroupId,
                                isMergePrimary: table.isMergePrimary
                            )
                            self.tables[index] = table
                            print("🪑 [Socket] Updated table #\(table.number) activeOrder.status to \(status)")
                        } else {
                            // La mesa se ve libre localmente (activeOrder nil)
                            // pero acaba de llegar una orden para ella — pasa
                            // sobre todo con órdenes NUEVAS creadas desde otro
                            // dispositivo (p.ej. Waitress). Sin este refetch,
                            // la mesa se queda viendose libre en el plano
                            // hasta el siguiente poll de respaldo (60s) y el
                            // staff termina recapturando todo a mano.
                            print("⚠️ [Socket] table.activeOrder era nil — refrescando mesa \(tableId) del servidor")
                            await self.refreshTable(tableId: tableId)
                        }
                    } else {
                        print("⚠️ [Socket] Table not found for tableId=\(tableId)")
                    }
                } else {
                    print("⚠️ [Socket] Missing tableId or status in dict")
                }

                // Antes: refreshOrderFromSocket() + refreshReadyItemsAndDelivery()
                // sin condición, en CADA order:updated — con 2 iPads suscritos a
                // room:pos/room:tables, cualquier acción en cualquiera de los dos
                // disparaba varios GET en ambos dispositivos, encima de los polls
                // de 60s/25s ya existentes. Ahora se aplica el payload que ya
                // llegó directo al estado local; solo cae a red cuando de plano
                // falta lo necesario (mismo criterio que el fallback de arriba).
                self?.applyOrderUpdatedPayload(dict, orderId: orderId)
            }
        }
        
        socketService.onOrderRush = { [weak self] dict in
            Task { @MainActor in
                guard let self = self,
                      let orderId = dict["id"] as? String else { return }
                print("🔥 [Socket] order:rush received for \(orderId)")
                let priority = dict["priority"] as? Int
                let onHold = dict["onHold"] as? Bool
                if let tableId = dict["tableId"] as? String {
                    self.updateTableOrderFlags(tableId: tableId, priority: priority, onHold: onHold)
                }
                // Also update delivery orders
                self.updateDeliveryOrderFlags(orderId: orderId, priority: priority, onHold: onHold)
            }
        }
        
        socketService.onOrderHold = { [weak self] dict in
            Task { @MainActor in
                guard let self = self,
                      let orderId = dict["id"] as? String else { return }
                print("⏸️ [Socket] order:hold received for \(orderId)")
                let priority = dict["priority"] as? Int
                let onHold = dict["onHold"] as? Bool
                if let tableId = dict["tableId"] as? String {
                    self.updateTableOrderFlags(tableId: tableId, priority: priority, onHold: onHold)
                }
                // Also update delivery orders
                self.updateDeliveryOrderFlags(orderId: orderId, priority: priority, onHold: onHold)
            }
        }
        
        socketService.onOrderPaid = { [weak self] orderId, tableId in
            Task { @MainActor in
                guard let self else { return }
                self.emitCustomerDisplayState(mode: "idle", force: true)
                self.showToast("Orden cobrada")
                // Solo lo que de verdad cambió: la mesa llega aparte por
                // `table:updated`; aquí, la cuenta abierta (si es esta) y los
                // pedidos para llevar (si fue uno de esos).
                if self.currentOrderId == orderId || (tableId != nil && tableId == self.selectedTable?.id) {
                    await self.refreshOrderFromSocket()
                }
                if tableId == nil {
                    await self.refreshReadyItemsAndDelivery()
                }
            }
        }

        socketService.onOnlineOrder = { [weak self] dict in
            Task { @MainActor in
                self?.handleIncomingOnlineOrder(dict)
            }
        }

        socketService.onOnlineOrderClaimedElsewhere = { [weak self] orderId, by in
            Task { @MainActor in self?.handleOnlineOrderClaimedElsewhere(orderId, by: by) }
        }
        socketService.onOnlineOrderReleased = { [weak self] orderId in
            Task { @MainActor in self?.handleOnlineOrderReleased(orderId) }
        }
        socketService.onOnlineOrderResolved = { [weak self] orderId in
            Task { @MainActor in self?.handleOnlineOrderResolved(orderId) }
        }

        socketService.onReconnect = { [weak self] in
            Task { @MainActor in
                // Mientras estuvo caído pudo perderse un "liberado". El servidor
                // reenvía los apartados vigentes al reentrar a room:pos, y el
                // nuestro se soltó al desconectarnos: se vuelve a pedir.
                self?.onlineOrdersClaimedElsewhere.removeAll()
                if let orderId = self?.reviewingOnlineOrderId {
                    SocketService.shared.emitOnlineOrderClaim(orderId: orderId, by: self?.employeeName)
                }
                self?.flowGraphCache.removeAll()
                self?.productsWithoutFlowGraph.removeAll()
                await self?.reconcilePendingOnlineOrders()
                await self?.refreshReadyItemsAndDelivery()
                await self?.resyncAfterGap()
                await self?.refreshTables()
            }
        }
        
        socketService.onCashRegisterOpened = { [weak self] in
            Task { @MainActor in
                self?.cashRegisterOpen = true
                self?.showToast("Caja abierta")
            }
        }
        
        socketService.onCashRegisterClosed = { [weak self] in
            Task { @MainActor in
                self?.cashRegisterOpen = false
                self?.showToast("Caja cerrada", isError: true)
            }
        }

        socketService.onReservationNew = { [weak self] in
            Task { @MainActor in
                self?.pendingReservationsCount += 1
            }
        }

        socketService.onPromotionsUpdated = { [weak self] in
            Task { @MainActor in
                if let pr = try? await APIService.shared.fetchActivePromotions() {
                    self?.activePromotions = pr
                    self?.applyPromotions()
                }
            }
        }

        socketService.onFlowsUpdated = { [weak self] in
            Task { @MainActor in
                self?.flowGraphCache.removeAll()
                // Negative entries must go too, or a newly created flow never appears until relaunch.
                self?.productsWithoutFlowGraph.removeAll()
            }
        }
    }
    
    private func refreshTable(tableId: String) async {
        guard let index = tables.firstIndex(where: { $0.id == tableId }) else { return }
        do {
            let updated = try await APIService.shared.fetchTableDetail(tableId: tableId)
            tables[index] = updated
        } catch {
            print("Error refreshing table: \(error)")
        }
    }
    
    // MARK: - Floor-plan map actions

    /// Applies a layout change immediately (optimistic, no network round trip)
    /// so dragging/resizing never visibly "snaps back" before the server
    /// confirms, then persists it in the background.
    func saveLayout(_ updates: [TableLayoutUpdate]) {
        for u in updates {
            guard let idx = tables.firstIndex(where: { $0.id == u.id }) else { continue }
            tables[idx].positionX = u.positionX
            tables[idx].positionY = u.positionY
            tables[idx].widthCells = u.widthCells
            tables[idx].heightCells = u.heightCells
            tables[idx].rotation = u.rotation
            tables[idx].shape = u.shape
        }
        Task {
            do {
                let updated = try await APIService.shared.saveTableLayout(updates)
                // Apply ONLY the layout fields from the server response — the
                // /layout endpoint returns raw rows without merge/order
                // enrichment, so replacing the whole table would wipe
                // mergeGroupId/activeOrder that were set separately.
                for u in updated {
                    if let idx = tables.firstIndex(where: { $0.id == u.id }) {
                        tables[idx].positionX = u.positionX
                        tables[idx].positionY = u.positionY
                        tables[idx].widthCells = u.widthCells
                        tables[idx].heightCells = u.heightCells
                        tables[idx].rotation = u.rotation
                        tables[idx].shape = u.shape
                    }
                }
            } catch {
                showToast("Error guardando el mapa", isError: true)
            }
        }
    }

    func updateTableCapacity(_ table: Table, capacity: Int) {
        guard capacity > 0 else { return }
        if let idx = tables.firstIndex(where: { $0.id == table.id }) {
            tables[idx].capacity = capacity
        }
        Task {
            if let updated = try? await APIService.shared.updateTable(tableId: table.id, body: ["capacity": capacity]),
               let idx = tables.firstIndex(where: { $0.id == updated.id }) {
                tables[idx] = updated
            }
        }
    }

    private func firstFreeGridCell() -> (x: Int, y: Int) {
        var occupied = Set<Int>()
        for t in placedTables {
            let x0 = t.positionX ?? 0
            let y0 = t.positionY ?? 0
            let (w, h) = t.footprintCells
            for dx in 0..<w {
                for dy in 0..<h {
                    occupied.insert((x0 + dx) * 1000 + (y0 + dy))
                }
            }
        }
        for y in 0..<mapMetrics.rows {
            for x in 0..<mapMetrics.columns {
                if !occupied.contains(x * 1000 + y) {
                    return (x, y)
                }
            }
        }
        return (0, 0)
    }

    func placeTableOnMap(_ table: Table) {
        let cell = firstFreeGridCell()
        let update = TableLayoutUpdate(
            id: table.id,
            positionX: cell.x,
            positionY: cell.y,
            widthCells: table.effectiveWidthCells,
            heightCells: table.effectiveHeightCells,
            rotation: table.rotation ?? 0,
            shape: table.shape ?? "square"
        )
        saveLayout([update])
    }

    // MARK: - Floor-plan map fixtures (walls/bars/furniture)

    func addFixture(type: String) {
        let cell = firstFreeGridCell()
        Task {
            do {
                let fixture = try await APIService.shared.createMapFixture(
                    type: type, positionX: cell.x, positionY: cell.y, widthCells: 2, heightCells: 1
                )
                mapFixtures.append(fixture)
            } catch {
                showToast("Error agregando elemento", isError: true)
            }
        }
    }

    func saveFixtureLayout(_ update: MapFixtureLayoutUpdate) {
        if let idx = mapFixtures.firstIndex(where: { $0.id == update.id }) {
            mapFixtures[idx].positionX = update.positionX
            mapFixtures[idx].positionY = update.positionY
            mapFixtures[idx].widthCells = update.widthCells
            mapFixtures[idx].heightCells = update.heightCells
            mapFixtures[idx].rotation = update.rotation
        }
        Task {
            do {
                let updated = try await APIService.shared.updateMapFixture(id: update.id, body: [
                    "positionX": update.positionX,
                    "positionY": update.positionY,
                    "widthCells": update.widthCells,
                    "heightCells": update.heightCells,
                    "rotation": update.rotation,
                ])
                if let idx = mapFixtures.firstIndex(where: { $0.id == updated.id }) {
                    mapFixtures[idx] = updated
                }
            } catch {
                showToast("Error guardando elemento", isError: true)
            }
        }
    }

    func deleteFixture(_ fixture: MapFixture) {
        Task {
            do {
                try await APIService.shared.deleteMapFixture(id: fixture.id)
                mapFixtures.removeAll { $0.id == fixture.id }
            } catch {
                showToast("Error eliminando elemento", isError: true)
            }
        }
    }

    // MARK: - Floor-plan map merge

    func startMergeMode(preselecting table: Table? = nil) {
        mergeModeActive = true
        if let table {
            selectedForMerge = [table.id]
            mergeAnchorId = table.id
        } else {
            selectedForMerge = []
            mergeAnchorId = nil
        }
    }

    func cancelMergeMode() {
        mergeModeActive = false
        selectedForMerge = []
        mergeAnchorId = nil
        showMergeConfirmation = false
    }

    func toggleMergeSelection(_ table: Table) {
        guard mergeModeActive else { return }
        if selectedForMerge.contains(table.id) {
            selectedForMerge.remove(table.id)
            if mergeAnchorId == table.id { mergeAnchorId = nil }
            return
        }
        // Never combine two tables that both already carry an active order —
        // the second order would get orphaned inside the merged group.
        if table.activeOrder != nil,
           tables.contains(where: { selectedForMerge.contains($0.id) && $0.activeOrder != nil }) {
            showToast("No puedes unir 2 mesas con orden activa", isError: true)
            return
        }
        // Any number of tables (2+) can be combined into one group.
        selectedForMerge.insert(table.id)
        if mergeAnchorId == nil { mergeAnchorId = table.id }
    }

    /// Confirms the merge of every currently-selected table into one group.
    /// Primary priority: the table holding the active order (so it's kept),
    /// else the first-selected anchor, else the lowest table number. Only the
    /// non-primary members slide next to it — the primary (and its order) stays.
    func confirmMerge() async {
        defer {
            isMerging = false
            mergeModeActive = false
            selectedForMerge = []
            mergeAnchorId = nil
            showMergeConfirmation = false
        }
        let selected = tables.filter { selectedForMerge.contains($0.id) }
        guard selected.count >= 2 else { return }
        isMerging = true

        let primary = selected.first { $0.activeOrder != nil }
            ?? selected.first { $0.id == mergeAnchorId }
            ?? selected.min { (Int($0.number) ?? 0) < (Int($1.number) ?? 0) }!
        let members = selected
            .filter { $0.id != primary.id }
            .sorted { (Int($0.number) ?? 0) < (Int($1.number) ?? 0) }

        // Lay the members out in a row starting right after the primary.
        let baseY = primary.positionY ?? 0
        var nextX = (primary.positionX ?? 0) + primary.footprintCells.w
        var memberPayloads: [[String: Any]] = []
        var slides: [TableLayoutUpdate] = []
        for member in members {
            let newX = min(mapMetrics.columns - member.effectiveWidthCells, nextX)
            memberPayloads.append([
                "id": member.id,
                "origPositionX": member.positionX as Any,
                "origPositionY": member.positionY as Any,
                "newPositionX": newX,
                "newPositionY": baseY,
            ])
            slides.append(TableLayoutUpdate(
                id: member.id,
                positionX: newX,
                positionY: baseY,
                widthCells: member.effectiveWidthCells,
                heightCells: member.effectiveHeightCells,
                rotation: member.rotation ?? 0,
                shape: member.shape ?? "square"
            ))
            nextX = newX + member.footprintCells.w
        }

        do {
            try await APIService.shared.mergeTables(
                primaryTableId: primary.id,
                members: memberPayloads,
                orderId: primary.activeOrder?.id
            )
            // Optimistic local merge state.
            applyMergeGroup(primaryId: primary.id, memberIds: members.map { $0.id })
            if !slides.isEmpty { saveLayout(slides) }
            let numbers = ([primary] + members).map { $0.number }.joined(separator: "-")
            showToast("Mesas \(numbers) unidas")
        } catch {
            showToast("Error al unir mesas", isError: true)
        }
    }

    func unmergeTable(_ table: Table) async {
        guard let groupId = table.mergeGroupId else { return }
        // Snapshot the group before the server call so we can clear it locally.
        let memberIds = tables.filter { $0.mergeGroupId == groupId }.map { $0.id }
        do {
            try await APIService.shared.unmergeTable(tableId: table.id)
            for id in memberIds {
                if let idx = tables.firstIndex(where: { $0.id == id }) {
                    tables[idx].mergeGroupId = nil
                    tables[idx].isMergePrimary = nil
                }
            }
            showToast("Mesas separadas")
        } catch {
            showToast("Error al separar mesas", isError: true)
        }
    }

    private func applyMergeGroup(primaryId: String, memberIds: [String]) {
        if let idx = tables.firstIndex(where: { $0.id == primaryId }) {
            tables[idx].mergeGroupId = primaryId
            tables[idx].isMergePrimary = true
        }
        for id in memberIds {
            if let idx = tables.firstIndex(where: { $0.id == id }) {
                tables[idx].mergeGroupId = primaryId
                tables[idx].isMergePrimary = false
            }
        }
    }

    // MARK: - Floor-plan map socket deltas

    @MainActor
    private func applyLayoutDeltaFromSocket(_ arr: [[String: Any]]) {
        for dict in arr {
            guard let id = dict["id"] as? String,
                  let index = tables.firstIndex(where: { $0.id == id }) else { continue }
            let table = tables[index]
            tables[index] = Table(
                id: table.id,
                number: table.number,
                name: table.name,
                capacity: table.capacity,
                status: table.status,
                active: table.active,
                activeOrder: table.activeOrder,
                guestCount: table.guestCount,
                nextReservation: table.nextReservation,
                positionX: dict["positionX"] as? Int ?? table.positionX,
                positionY: dict["positionY"] as? Int ?? table.positionY,
                widthCells: dict["widthCells"] as? Int ?? table.widthCells,
                heightCells: dict["heightCells"] as? Int ?? table.heightCells,
                shape: dict["shape"] as? String ?? table.shape,
                rotation: dict["rotation"] as? Int ?? table.rotation,
                mergeGroupId: table.mergeGroupId,
                isMergePrimary: table.isMergePrimary
            )
        }
    }

    @MainActor
    private func applyMergedFromSocket(_ dict: [String: Any]) {
        guard let primaryId = dict["primaryTableId"] as? String,
              let mergedIds = dict["mergedTableIds"] as? [String] else { return }
        applyMergeGroup(primaryId: primaryId, memberIds: mergedIds)
    }

    @MainActor
    private func applyUnmergedFromSocket(_ dict: [String: Any]) {
        // Server sends one table:unmerged per dissolved pair; clear both sides.
        guard let primaryId = dict["primaryTableId"] as? String,
              let mergedId = dict["mergedTableId"] as? String else { return }
        for id in [primaryId, mergedId] {
            if let idx = tables.firstIndex(where: { $0.id == id }) {
                tables[idx].mergeGroupId = nil
                tables[idx].isMergePrimary = nil
            }
        }
    }

    // MARK: - Real-time Rush/Hold helpers
    
    @MainActor
    private func updateTableOrderFlags(tableId: String, priority: Int?, onHold: Bool?) {
        guard let index = tables.firstIndex(where: { $0.id == tableId }) else {
            print("⚠️ [Socket] Table not found for tableId=\(tableId)")
            return
        }
        var table = tables[index]
        guard var activeOrder = table.activeOrder else {
            print("⚠️ [Socket] table.activeOrder is nil for #\(table.number)")
            return
        }
        print("🔥⏸️ [Socket] Updating table #\(table.number) — priority=\(priority ?? activeOrder.priority ?? -1), onHold=\(onHold ?? activeOrder.onHold ?? false)")
        activeOrder = ActiveOrder(
            id: activeOrder.id,
            orderNumber: activeOrder.orderNumber,
            status: activeOrder.status,
            total: activeOrder.total,
            itemCount: activeOrder.itemCount,
            items: activeOrder.items,
            createdAt: activeOrder.createdAt,
            priority: priority ?? activeOrder.priority,
            onHold: onHold ?? activeOrder.onHold
        )
        table = Table(
            id: table.id,
            number: table.number,
            name: table.name,
            capacity: table.capacity,
            status: table.status,
            active: table.active,
            activeOrder: activeOrder,
            guestCount: table.guestCount,
            nextReservation: table.nextReservation,
            positionX: table.positionX,
            positionY: table.positionY,
            widthCells: table.widthCells,
            heightCells: table.heightCells,
            shape: table.shape,
            rotation: table.rotation,
            mergeGroupId: table.mergeGroupId,
            isMergePrimary: table.isMergePrimary
        )
        tables[index] = table
    }

    @MainActor
    private func updateDeliveryOrderFlags(orderId: String, priority: Int?, onHold: Bool?) {
        // El payload de order:rush/order:hold ya trae priority/onHold directo —
        // se aplica en el arreglo local, sin refetch (antes disparaba
        // refreshReadyItemsAndDelivery(), 2 GETs más, en cada evento).
        if let idx = deliveryOrders.firstIndex(where: { $0.id == orderId }) {
            deliveryOrders[idx] = deliveryOrders[idx].withPriorityAndHold(priority: priority, onHold: onHold)
        }
        if let idx = platformDeliveryOrders.firstIndex(where: { $0.id == orderId }) {
            platformDeliveryOrders[idx] = platformDeliveryOrders[idx].withPriorityAndHold(priority: priority, onHold: onHold)
        }
    }
    
    private func refreshOrderFromSocket() async {
        guard let table = selectedTable, !isSyncingCartToServer else { return }
        do {
            let orders = try await APIService.shared.fetchOrdersByTable(tableId: table.id)
            let activeOrders = orders.filter { $0.paymentStatus != "paid" && $0.status != "completed" }
            // Un envío pudo arrancar mientras esperábamos la respuesta: lo que
            // trajimos ya no refleja lo que hay en el carrito.
            guard !isSyncingCartToServer, selectedTable?.id == table.id else { return }

            // Con tickets separados nunca se fusiona la mesa en un solo carrito.
            if tableTickets != nil || Self.hasSplitTickets(activeOrders) {
                syncTableTickets(activeOrders)
                return
            }

            if let mainOrder = activeOrders.first {
                currentOrderId = mainOrder.id
                currentOrderNumber = mainOrder.orderNumber
                var allItems: [CartItem] = []
                for order in activeOrders {
                    if let items = order.items {
                        for item in Self.cartOrdered(items) where !(item.voided ?? false) {
                            var cartItem = CartItem.fromOrderItem(item, orderId: order.id)
                            cartItem.orderStatus = order.status
                            allItems.append(cartItem)
                        }
                    }
                }
                // Lo que el mesero capturó y no ha mandado no existe en el
                // servidor: reemplazar el carrito completo lo borraba en silencio.
                cart = allItems + cart.filter { !$0.sentToKitchen && $0.itemId == nil }
                applyPromotions()
            } else if let closedId = currentOrderId, !APIService.shared.wasOrderClosedHere(closedId) {
                // La mesa ya no tiene cuenta abierta y la que teníamos no la
                // cerramos nosotros: la cobró o canceló otro iPad.
                handleOrderClosedElsewhere(message: nil)
            }
        } catch {
            print("Error refreshing order from socket: \(error)")
        }
    }

    /// Otro iPad tocó "Liberar mesa" en la mesa que este tiene abierta. Hace falta
    /// además del aviso de cuenta cancelada: una mesa con platillos capturados y
    /// sin mandar no tiene cuenta en el servidor, así que nada más avisaba.
    /// Lo que ESTE iPad tenía sin mandar no se tira: queda como borrador de la mesa.
    @MainActor
    func handleTableReleasedElsewhere(tableId: String, by: String?) {
        remoteDrafts = []
        Task { await refreshTables() }
        guard currentScreen == .pos, selectedTable?.id == tableId else { return }
        let who = by.flatMap { $0.split(separator: " ").first.map(String.init) } ?? "Otro iPad"
        let tableLabel = selectedTable.map { "Mesa \($0.number)" } ?? "la mesa"
        let unsent = cart.filter { !$0.sentToKitchen && $0.itemId == nil }
        resetPaymentState()
        currentOrderId = nil
        currentOrderNumber = nil
        parkedPayments[tableId] = nil
        cart = unsent // currentOrderId = nil → si queda algo, se guarda como borrador
        showToast(unsent.isEmpty
                  ? "\(who) liberó \(tableLabel)"
                  : "\(who) liberó \(tableLabel). Lo que tenías sin mandar quedó como borrador.",
                  isError: true)
        handleBackToTables()
    }

    /// La cuenta abierta en este iPad se cobró o canceló en otro. Antes el carrito
    /// se quedaba con la cuenta muerta: si el mesero seguía comandando, los
    /// platillos caían en una cuenta cobrada (salían a cocina y nunca se
    /// cobraban) y la mesa quedaba "ocupada" sin cuenta. Ahora: lo no enviado se
    /// conserva como cuenta nueva; si no hay nada, se regresa a Mesas.
    @MainActor
    func handleOrderClosedElsewhere(message: String?) {
        let tableLabel = selectedTable.map { "Mesa \($0.number)" } ?? "La cuenta"
        let unsent = cart.filter { !$0.sentToKitchen && $0.itemId == nil }
        // Si ya se había salido de esa mesa, solo se limpia en silencio.
        guard currentScreen == .pos else {
            currentOrderId = nil
            currentOrderNumber = nil
            cart = unsent // queda como borrador de la mesa (o se limpia si no hay)
            Task { await refreshTables() }
            return
        }
        resetPaymentState()
        currentOrderId = nil
        currentOrderNumber = nil
        if let tableId = selectedTable?.id { parkedPayments[tableId] = nil }
        if unsent.isEmpty {
            cart = []
            showToast(message ?? "La cuenta de \(tableLabel) se cerró en otro iPad", isError: true)
            if currentScreen == .pos { handleBackToTables() }
        } else {
            // currentOrderId = nil → el didSet de `cart` lo guarda como borrador.
            cart = unsent
            applyPromotions()
            showToast(message ?? "\(tableLabel) se cerró en otro iPad. Lo que no habías mandado quedó como cuenta nueva.", isError: true)
        }
        Task { await refreshTables() }
    }

    /// Aplica un payload de `order:updated` directo al estado local — evita el
    /// refetch en bloque que antes corría en cada evento (ver setupSocketCallbacks).
    /// Solo cae a red cuando la pieza de estado en cuestión de plano no puede
    /// derivarse del payload (mismo criterio que el fallback de activeOrder nil).
    @MainActor
    private func applyOrderUpdatedPayload(_ dict: [String: Any], orderId: String) {
        let tableId = dict["tableId"] as? String
        let status = dict["status"] as? String
        let paymentStatus = dict["paymentStatus"] as? String

        // 1) Carrito de la mesa actualmente abierta (si es la que cambió).
        // Si este dispositivo está mandando items de la mesa abierta, el payload
        // es nuestro propio eco a medio camino — ver `isSyncingCartToServer`.
        if let selected = selectedTable, selected.id == tableId, !isSyncingCartToServer {
            let decoded = decodeOrderPayload(dict)
            let belongsToSplit = tableTickets != nil || decoded?.splitGroupId != nil || status == "cancelled"
            if let decoded, decoded.items != nil, !belongsToSplit,
               (currentOrderId == nil || currentOrderId == decoded.id) {
                applyDecodedOrderToCart(decoded)
            } else {
                // El payload no traía `items` (algunos endpoints solo regresan
                // la fila cruda de `orders`) o pertenece a otra orden activa de
                // la misma mesa (cuentas divididas) — único caso que sigue
                // pidiendo red, y dirigido nada más a la mesa abierta.
                Task { await refreshOrderFromSocket() }
            }
        }

        // 2) Mesas con items listos — se deriva del status/paymentStatus de
        // ESTA orden, igual que fetchTablesWithReadyItems() lo calcula server-side.
        if let tableId {
            if status == "ready" && paymentStatus == "pending" {
                tablesWithReadyItems.insert(tableId)
            } else {
                tablesWithReadyItems.remove(tableId)
            }
        }

        // 3) Delivery/pickup (sin mesa): reemplaza/inserta la orden en los
        // arreglos locales y vuelve a agrupar en memoria — separateDeliveryOrders
        // ya sabe agrupar por customerName, así que no hace falta refetch aquí.
        if tableId == nil, let decoded = decodeOrderPayload(dict) {
            let stillActive = ["preparing", "ready", "pending"].contains(decoded.status)
                && decoded.paymentStatus == "pending"
                && decoded.source != "employee"
            var combined = deliveryOrders + platformDeliveryOrders
            combined.removeAll { $0.id == decoded.id }
            if stillActive {
                combined.append(decoded)
            }
            separateDeliveryOrders(combined)
        }
    }

    private func decodeOrderPayload(_ dict: [String: Any]) -> Order? {
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(Order.self, from: data)
    }

    /// Orden del carrito para items que vienen del servidor: como se agregaron
    /// (`createdAt`, que el api-server escalona por renglón dentro de un mismo
    /// envío y que un reemplazo hereda del original), con cada incluido justo
    /// debajo de su paquete. `GET /orders` no ordena y Postgres regresa las filas
    /// en otro orden cada vez que se actualiza una: sin esto el carrito "brincaba"
    /// tras eliminar o reemplazar (mismo gotcha que el Pase).
    static func cartOrdered(_ items: [OrderItem]) -> [OrderItem] {
        func key(_ item: OrderItem) -> (String, String) { (item.createdAt ?? "", item.id) }
        let sorted = items.sorted { key($0) < key($1) }
        let ids = Set(items.map(\.id))
        let childrenByParent = Dictionary(grouping: sorted.filter { item in
            item.parentItemId.map { ids.contains($0) } ?? false
        }, by: { $0.parentItemId! })
        var result: [OrderItem] = []
        for item in sorted where !(item.parentItemId.map { ids.contains($0) } ?? false) {
            result.append(item)
            result.append(contentsOf: childrenByParent[item.id] ?? [])
        }
        return result
    }

    /// Reemplaza en `cart` solo los items de ESTA orden (por orderId), sin
    /// tocar los de otras órdenes activas de la misma mesa.
    @MainActor
    private func applyDecodedOrderToCart(_ order: Order) {
        currentOrderId = order.id
        currentOrderNumber = order.orderNumber
        var items: [CartItem] = []
        for item in Self.cartOrdered(order.items ?? []) where !(item.voided ?? false) {
            var cartItem = CartItem.fromOrderItem(item, orderId: order.id)
            cartItem.orderStatus = order.status
            items.append(cartItem)
        }
        // En el mismo lugar donde estaban (antes de lo que aún no se envía), no
        // al final: si no, cada order:updated movía los renglones.
        let insertAt = cart.firstIndex { $0.orderId == order.id }
            ?? cart.firstIndex { $0.orderId == nil }
            ?? cart.count
        let before = cart[..<insertAt].filter { $0.orderId != order.id }
        let after = cart[insertAt...].filter { $0.orderId != order.id }
        // Llega de otro iPad (lo que mandó a cocina): entra animado, igual que
        // su borrador sale animado de "está capturando".
        withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
            cart = Array(before) + items + Array(after)
        }
        applyPromotions()
    }

    deinit {
        tablePollingTimer?.invalidate()
        inactivityTimer?.invalidate()
    }
    
    // MARK: - Format
    
    func formatCurrency(_ amount: Double) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.locale = Locale(identifier: "es_MX")
        formatter.currencyCode = "MXN"
        return formatter.string(from: NSNumber(value: amount)) ?? "$\(amount)"
    }
    
    // MARK: - Toast
    
    func showToast(_ message: String, isError: Bool = false) {
        toastMessage = message
        toastIsError = isError
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.toastMessage = nil
        }
    }
    
    // MARK: - Session
    
    func restoreSession() {
        if let empId = UserDefaults.standard.string(forKey: "pos_employeeId"),
           let empName = UserDefaults.standard.string(forKey: "pos_employeeName") {
            employeeId = empId
            employeeName = empName
            employeeRole = UserDefaults.standard.string(forKey: "pos_employeeRole")
            if let savedMode = UserDefaults.standard.string(forKey: "pos_tableViewMode"),
               let mode = TableViewMode(rawValue: savedMode) {
                tableViewMode = mode
            }
            currentScreen = .tableSelection
            lastActivity = Date()
            // A restored session bypasses handlePinSuccess(), which is normally
            // where this backup timer starts. Without it, an already logged-in
            // terminal never reconciles promotions (or tables) after launch.
            startPolling()
            Task {
                await fetchData()
                // cashRegisterOpen solo se seedea en handleOpenComanda() (login
                // manual) o vía eventos de socket — una sesión restaurada al
                // relanzar la app se saltea ambos, así que sin esto quedaría
                // atorado en `false` y handleSendToKitchen bloquearía aunque la
                // caja sí esté abierta.
                await refreshCashRegisterSilently()
                // Sessions saved before the role was tracked (or restored from
                // an older app version) won't have pos_employeeRole yet — back
                // it off the employees list so "Editar mapa" isn't stuck hidden.
                if employeeRole == nil {
                    await backfillEmployeeRole()
                }
            }
        }
    }

    private func backfillEmployeeRole() async {
        guard let empId = employeeId,
              let employees = try? await APIService.shared.fetchEmployees(),
              let match = employees.first(where: { $0.id == empId }) else { return }
        employeeRole = match.role
        UserDefaults.standard.set(match.role, forKey: "pos_employeeRole")
    }

    func saveSession() {
        UserDefaults.standard.set(employeeId, forKey: "pos_employeeId")
        UserDefaults.standard.set(employeeName, forKey: "pos_employeeName")
        UserDefaults.standard.set(employeeRole, forKey: "pos_employeeRole")
    }

    func clearSession() {
        UserDefaults.standard.removeObject(forKey: "pos_employeeId")
        UserDefaults.standard.removeObject(forKey: "pos_employeeName")
        UserDefaults.standard.removeObject(forKey: "pos_employeeRole")
        employeeId = nil
        employeeName = nil
        employeeRole = nil
        currentScreen = .dashboard
        authStep = .idle
        pin = ""
    }
    
    // MARK: - Auth Actions
    
    /// Refresco silencioso de `cashRegisterOpen` para la pantalla de login —
    /// sin esto, `cashRegisterOpen` arranca en `false` por default y el
    /// banner de "Caja cerrada" se mostraría de entrada aunque la caja SÍ
    /// esté abierta, simplemente porque todavía no se ha consultado nada.
    func refreshCashRegisterStatus() {
        checkingRegister = true
        Task {
            await refreshCashRegisterSilently()
            checkingRegister = false
        }
    }

    /// Pregunta al servidor si hay caja abierta. Una falla de RED no cambia nada:
    /// antes `try? … ?? false` dejaba la caja "cerrada" con cualquier timeout y
    /// solo un evento de socket `cash_register:opened` la reabría — si ese evento
    /// se perdía, el iPad decía "Caja cerrada" hasta reiniciar la app (y se perdía
    /// la comanda a medio armar). Regresa el valor nuevo, o `nil` si no se supo.
    @discardableResult
    func refreshCashRegisterSilently() async -> Bool? {
        guard let isOpen = try? await APIService.shared.checkCashRegister() else { return nil }
        cashRegisterOpen = isOpen
        return isOpen
    }

    /// Volvió la conexión / la app al frente / poll de respaldo: re-sincroniza lo
    /// que un evento de socket perdido pudo dejar viejo (caja y mesa abierta).
    func resyncAfterGap() async {
        // Latido: el servidor suelta la presencia a los 10 min sin noticias.
        publishPresence(force: true)
        await refreshCashRegisterSilently()
        if currentScreen == .pos { await refreshOrderFromSocket() }
    }

    func handleOpenComanda() {
        checkingRegister = true
        Task {
            let isOpen = await refreshCashRegisterSilently() ?? cashRegisterOpen
            checkingRegister = false
            // Ya no bloquea el login si la caja está cerrada — solo informa
            // (banner en idleView). El bloqueo real pasa a handleSendToKitchen,
            // para permitir iniciar sesión pero no comandar sin caja abierta.
            if !isOpen {
                showToast("Caja cerrada. Podrás iniciar sesión, pero no comandar hasta abrirla.", isError: true)
            }
            authStep = .pin
        }
    }
    
    func handleNumberClick(_ key: String) {
        lastActivity = Date()
        if authStep == .pin {
            guard pin.count < 4 else { return }
            pin += key
            if pin.count == 4 { handlePinSubmit() }
        }
    }
    
    func handleBackspace() {
        if authStep == .pin && !pin.isEmpty {
            pin.removeLast()
        }
    }
    
    func handleClear() {
        if authStep == .pin { pin = "" }
    }
    
    func handlePinSubmit() {
        guard pin.count == 4 else { return }
        authenticating = true
        Task {
            do {
                let emp = try await APIService.shared.verifyPin(pin: pin)
                handlePinSuccess(empId: emp.id, empName: emp.name, empRole: emp.role)
            } catch {
                showToast(error.localizedDescription, isError: true)
                pin = ""
            }
            authenticating = false
        }
    }
    
    func handlePinSuccess(empId: String, empName: String, empRole: String? = nil) {
        employeeId = empId
        employeeName = empName
        employeeRole = empRole
        currentScreen = .tableSelection
        authStep = .idle
        pin = ""
        lastActivity = Date()
        saveSession()
        showToast("Bienvenido, \(empName)")
        Task { await fetchData() }
        startPolling()
    }
    
    func handleCancel() {
        authStep = .idle
        pin = ""
    }

    /// Desbloqueo del re-lock por inactividad (`SessionLockMonitor`) — a
    /// diferencia de `handlePinSuccess`, NO navega ni toca `currentScreen`/
    /// `pin`/`authStep`/carrito: la pantalla y la mesa/orden en progreso
    /// siguen exactamente donde estaban. Cualquier empleado válido puede
    /// desbloquear (no tiene que ser el mismo que estaba activo) y queda
    /// como operador actual, para que las acciones siguientes (comandar,
    /// cobrar) se atribuyan correctamente en los reportes de auditoría.
    func handleRelockPinSuccess(empId: String, empName: String, empRole: String? = nil) {
        employeeId = empId
        employeeName = empName
        employeeRole = empRole
        lastActivity = Date()
        saveSession()
        showToast("Sesión reanudada por \(empName)")
    }
    
    // MARK: - Polling (backup only, WebSocket is primary)
    
    func startPolling() {
        tablePollingTimer?.invalidate()
        tablePollingTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                print("🔄 Backup poll (WebSocket handles real-time)")
                await self?.refreshTables()
                await self?.resyncAfterGap()
            }
        }
    }
    
    func refreshTables() async {
        if let t = try? await APIService.shared.fetchTables() {
            tables = t.filter { $0.active }
            for table in tables.prefix(3) {
                print("[Tables] #\(table.number) status=\(table.status) activeOrder=\(table.activeOrder?.status ?? "nil")")
            }
        } else {
            print("[Tables] fetchTables failed or returned nil")
        }
        if let readyIds = try? await APIService.shared.fetchTablesWithReadyItems() {
            tablesWithReadyItems = readyIds
        }
        if let orders = try? await APIService.shared.fetchDeliveryOrders() {
            separateDeliveryOrders(orders)
        }
        // Promotions created/edited in the dashboard while a terminal's PIN
        // session stays open (the normal case for a POS) were previously only
        // picked up on next login or app relaunch — refresh them on the same
        // 60s backup poll as tables so they show up without either.
        if let pr = try? await APIService.shared.fetchActivePromotions() {
            activePromotions = pr
            applyPromotions()
        }
    }

    private func refreshReadyItemsAndDelivery() async {
        print("🔄 [refreshReadyItemsAndDelivery] Checking for ready items...")
        // Independientes entre sí — en paralelo en vez de uno tras otro.
        async let readyIdsResult = try? APIService.shared.fetchTablesWithReadyItems()
        async let ordersResult = try? APIService.shared.fetchDeliveryOrders()
        let (readyIds, orders) = await (readyIdsResult, ordersResult)

        if let readyIds {
            print("✅ [refreshReadyItemsAndDelivery] Tables with ready items: \(readyIds)")
            tablesWithReadyItems = readyIds
        } else {
            print("❌ [refreshReadyItemsAndDelivery] Failed to fetch ready items")
        }
        if let orders {
            separateDeliveryOrders(orders)
        }
    }
    
    // MARK: - Data Fetch
    
    func fetchPendingReservationsCount() async {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let today = formatter.string(from: Date())
        if let all = try? await APIService.shared.fetchReservations(date: today, status: "pending") {
            pendingReservationsCount = all.count
        }
    }

    func fetchData() async {
        loading = true

        // Fetch each independently so one failure doesn't block the rest
        // On success: save to offline cache. On failure: load from offline cache.

        if let t = try? await APIService.shared.fetchTables() {
            tables = t.filter { $0.active }
        } else {
            print("[POS] Error fetching tables")
        }

        if let fixtures = try? await APIService.shared.fetchMapFixtures() {
            mapFixtures = fixtures
        } else {
            print("[POS] Error fetching map fixtures")
        }

        // Load initial pending count once on startup; updates come via socket after that
        if pendingReservationsCount == 0 {
            await fetchPendingReservationsCount()
        }
        
        if let c = try? await APIService.shared.fetchCategories() {
            categories = c.filter { $0.active }.sorted { $0.sortOrder < $1.sortOrder }
            OfflineDataStore.shared.saveCategories(c)
        } else {
            categories = OfflineDataStore.shared.loadCategories()
            print("[POS] Loaded \(categories.count) categories from offline cache")
        }
        
        if let p = try? await APIService.shared.fetchProducts() {
            products = p
            OfflineDataStore.shared.saveProducts(p)
        } else {
            products = OfflineDataStore.shared.loadProducts()
            print("[POS] Loaded \(products.count) products from offline cache")
        }
        
        if let f = try? await APIService.shared.fetchFrostings() {
            frostings = f.filter { $0.active }
        } else {
            print("[POS] Error fetching frostings")
        }
        
        if let tp = try? await APIService.shared.fetchToppings() {
            toppings = tp.filter { $0.active }
        } else {
            print("[POS] Error fetching toppings")
        }
        
        if let e = try? await APIService.shared.fetchExtras() {
            extras = e.filter { $0.active }
        } else {
            print("[POS] Error fetching extras")
        }

        if let qn = try? await APIService.shared.fetchQuickNotes() {
            quickNotes = qn.filter { $0.active }.sorted { $0.sortOrder < $1.sortOrder }
        } else {
            print("[POS] Error fetching quick notes")
        }

        if let pr = try? await APIService.shared.fetchActivePromotions() {
            activePromotions = pr
            applyPromotions()
        } else {
            print("[POS] Error fetching promotions")
        }

        if let d = try? await APIService.shared.fetchAvailableDiscounts() {
            availableDiscounts = d
        } else {
            print("[POS] Error fetching discounts")
        }
        
        if let del = try? await APIService.shared.fetchDeliveryOrders() {
            separateDeliveryOrders(del)
        } else {
            print("[POS] Error fetching delivery orders")
        }
        
        if let ready = try? await APIService.shared.fetchTablesWithReadyItems() {
            tablesWithReadyItems = ready
        } else {
            print("[POS] Error fetching ready items")
        }
        
        // Fetch employees
        if let emp = try? await APIService.shared.fetchEmployees() {
            employees = emp.filter { $0.active != false }
        } else {
            print("[POS] Error fetching employees")
        }
        
        // Fetch active employee order IDs for indicator badges
        if let empOrders = try? await APIService.shared.fetchAllEmployeeOrders() {
            employeeIdsWithActiveOrders = Set(empOrders.compactMap { $0.userId })
        }

        // Reapply in case a table was selected mid-fetch (handleSelectTable runs
        // concurrently) and priced its cart before activePromotions was populated.
        applyPromotions()

        loading = false
    }
    
    private func separateDeliveryOrders(_ orders: [Order]) {
        var regular: [Order] = []
        var platform: [Order] = []
        
        // Exclude employee orders from delivery list. Orden FIJO por llegada
        // (orderNumber sale de una secuencia; el id desempata): el API no ordena
        // y antes se recorría un Dictionary, cuyo orden cambia en cada refresh —
        // las tarjetas de "Órdenes" brincaban de lugar justo cuando el mesero
        // iba a tocar una. La más vieja queda a la izquierda, las nuevas al final.
        let filtered = orders
            .filter { $0.source != "employee" }
            .sorted { ($0.orderNumber, $0.id) < ($1.orderNumber, $1.id) }
        
        // Group by customerName to merge related orders (conservando el orden
        // de la primera aparición de cada grupo).
        var grouped: [String: [Order]] = [:]
        var groupOrder: [String] = []
        for order in filtered {
            let key = order.customerName ?? "Delivery_\(order.id)"
            if grouped[key] == nil { groupOrder.append(key) }
            grouped[key, default: []].append(order)
        }
        
        for orders in groupOrder.compactMap({ grouped[$0] }) {
            guard let first = orders.first else { continue }
            if first.isPlatformDelivery {
                // Merge items from multiple platform orders into one
                if orders.count > 1 {
                    var mergedItems: [OrderItem] = []
                    for o in orders {
                        mergedItems.append(contentsOf: o.items ?? [])
                    }
                    // Use first order as base
                    platform.append(first)
                } else {
                    platform.append(first)
                }
            } else {
                if orders.count > 1 {
                    regular.append(first)
                } else {
                    regular.append(first)
                }
            }
        }
        
        deliveryOrders = regular
        platformDeliveryOrders = platform
    }
    
    // MARK: - Table Selection
    
    func handleSelectTable(_ tappedTable: Table) {
        lastActivity = Date()
        cancelItemComposition()

        // If a merged member (non-primary) was tapped, operate on the group's
        // primary table instead so the whole group funnels into one order.
        var table = tappedTable
        if let groupId = table.mergeGroupId, table.isMergePrimary != true,
           let primary = tables.first(where: { $0.id == groupId }) {
            table = primary
        }

        print("🏠 handleTableSelect: table=\(table.id) (\(table.number)), status=\(table.status)")
        // Parquea el cobro en progreso de la mesa que estamos dejando (si aplica)
        parkCurrentPaymentIfNeeded()
        // Reset payment state for new table/order
        resetPaymentState()
        clearTableTickets()
        selectedEmployee = nil
        isEmployeeOrder = false
        isHomeDelivery = false
        customerName = ""
        
        if table.isOccupied {
            // Load existing order for this table
            // Se lee ANTES de vaciar el carrito: `cart = []` con esta mesa ya
            // seleccionada borraría su borrador.
            let pendingDraft = CartDraftStore.load(CartDraftStore.tableKey(table.id))
            Task {
                loading = true
                selectedTable = table
                cart = [] // Clear cart to avoid stale data from previous table
                currentOrderId = nil
                currentOrderNumber = nil
                currentOrderPaymentStatus = nil
                guestCount = table.guestCount ?? 1
                activeSeat = guestCount > 0 ? "A1" : "C"
                
                do {
                    print("✅ Cargando órdenes para mesa: \(table.id) (\(table.number))")
                    let orders = try await APIService.shared.fetchOrdersByTable(tableId: table.id)
                    print("📊 Total órdenes recibidas: \(orders.count)")
                    
                    // Log all orders with their tableId
                    for (idx, order) in orders.enumerated() {
                        print("  Orden[\(idx)]: id=\(order.id), tableId=\(order.tableId ?? "nil"), customerName=\(order.customerName ?? "nil"), items=\(order.items?.count ?? 0)")
                    }
                    
                    // Filter only active orders (not paid/completed)
                    let activeOrders = orders.filter { $0.paymentStatus != "paid" && $0.status != "completed" }
                    print("✅ Órdenes activas filtradas: \(activeOrders.count)")

                    // Mesa con tickets divididos ("dividir en tickets separados") —
                    // se muestran por separado, no se fusionan en un solo carrito.
                    if Self.hasSplitTickets(activeOrders) {
                        syncTableTickets(activeOrders)
                        print("🎟️ Mesa con \(activeOrders.count) tickets separados")
                    } else if let mainOrder = activeOrders.first {
                        currentOrderId = mainOrder.id
                        currentOrderNumber = mainOrder.orderNumber
                        print("🎯 currentOrderId establecido: \(mainOrder.id)")

                        // Merge items from all active orders
                        var allItems: [CartItem] = []
                        for order in activeOrders {
                            if let items = order.items {
                                print("  ➕ Agregando \(items.count) items de orden \(order.id)")
                                for item in Self.cartOrdered(items) where !(item.voided ?? false) {
                                    var cartItem = CartItem.fromOrderItem(item, orderId: order.id)
                                    cartItem.orderStatus = order.status
                                    if let cm = item.customModifiers {
                                        print("    📎 Item \(item.productName) customModifiers: \(cm)")
                                    } else {
                                        print("    ⚠️ Item \(item.productName) customModifiers: nil")
                                    }
                                    allItems.append(cartItem)
                                }
                            }
                        }
                        // + lo que se capturó y no se mandó antes de cerrar la app.
                        let restored = Self.unsentDraftItems(pendingDraft)
                        cart = allItems + restored
                        applyPromotions()
                        guestCount = mainOrder.guestCount ?? 1
                        if !restored.isEmpty { showToast("Mesa \(table.number) · \(restored.count) platillo\(restored.count == 1 ? "" : "s") sin mandar recuperado\(restored.count == 1 ? "" : "s")") }
                        print("🛒 Cart final: \(cart.count) items, guestCount: \(guestCount)")
                    } else {
                        print("⚠️ No hay órdenes activas para esta mesa")
                        let restored = Self.unsentDraftItems(pendingDraft)
                        if !restored.isEmpty {
                            cart = restored
                            applyPromotions()
                            showToast("Borrador restaurado")
                        }
                    }
                } catch {
                    print("❌ Error loading table orders: \(error)")
                    // No se pudo cargar la cuenta: el borrador no se pierde.
                    if let pendingDraft {
                        CartDraftStore.save(pendingDraft, key: CartDraftStore.tableKey(table.id))
                        tablesWithDraft = CartDraftStore.tableIdsWithDrafts()
                    }
                }

                currentScreen = .pos
                loading = false
                // Si esta mesa tenía un cobro parqueado, reábrelo donde se dejó.
                restoreParkedPaymentIfNeeded(tableId: table.id)
            }
        } else if table.isReserved {
            print("🏠 Mesa RESERVADA - estableciendo selectedTable")
            selectedTable = table
            guestCount = table.guestCount ?? 1
            tempGuestCount = guestCount
            
            // Clear cart and reset state for reserved table
            cart = []
            currentOrderId = nil
            currentOrderNumber = nil
            activeCourse = 1
            activeSeat = guestCount > 0 ? "A1" : "C"
            
            print("✅ selectedTable ahora es: \(selectedTable?.id ?? "nil")")
            currentScreen = .pos
        } else if otherDevicesPresence.contains(where: { $0.tableId == table.id }),
                  let guests = table.guestCount, guests > 0 {
            // Otro iPad ya abrió esta mesa (y ya dijo cuántas personas): no se
            // vuelve a preguntar, se entra directo con su número.
            selectedTable = table
            tempGuestCount = guests
            confirmInitialGuestCount()
        } else {
            // Available table — ask for guest count
            print("🏠 Mesa DISPONIBLE - estableciendo selectedTable y mostrando diálogo")
            selectedTable = table
            tempGuestCount = table.guestCount ?? 2
            print("✅ selectedTable ahora es: \(selectedTable?.id ?? "nil")")
            showInitialGuestDialog = true
        }
    }

    // MARK: - Tickets separados de la mesa

    /// Platillos de un borrador que todavía no existen en el servidor (un
    /// borrador viejo pudo guardarse con items ya enviados).
    static func unsentDraftItems(_ draft: CartDraft?) -> [CartItem] {
        (draft?.items ?? []).filter { !$0.sentToKitchen && $0.itemId == nil }
    }

    static func hasSplitTickets(_ orders: [Order]) -> Bool {
        orders.count > 1 && orders.contains { $0.splitGroupId != nil }
    }

    private func clearTableTickets() {
        if tableTickets != nil { tableTickets = nil }
        unsentByTicket = [:]
    }

    /// Cambiar de ticket a media operación mandaría o cobraría lo del otro.
    var canSwitchTicket: Bool {
        !submitting && !isSyncingCartToServer && !confirmingOrder && (!processing || paymentCompleted)
    }

    /// Elige un ticket de `tableTickets` para verlo/cobrarlo — cada ticket se
    /// cobra con el flujo normal de pago de una sola orden.
    func selectSplitTicket(_ order: Order) {
        guard canSwitchTicket, order.id != currentOrderId else { return }
        if paymentCompleted {
            // Tocó otro ticket desde "Pago completado": el cobrado ya salió.
            removePaidTicket()
        } else if let current = currentOrderId {
            unsentByTicket[current] = cart.filter { !$0.sentToKitchen && $0.itemId == nil }
        }
        openTicket(order)
        Task { await refreshOrderFromSocket() }
    }

    private func removePaidTicket() {
        guard let paidId = currentOrderId else { return }
        tableTickets?.removeAll { $0.id == paidId }
        unsentByTicket[paidId] = nil
    }

    private func openTicket(_ order: Order) {
        cancelItemComposition()
        resetCartAdminState()
        resetPaymentState()
        selectedDiscount = nil
        loyaltyCard = nil
        guestItemsSelection = []
        currentOrderId = order.id
        loadTicketCart(order, unsent: unsentByTicket.removeValue(forKey: order.id) ?? [])
        // Lo que se agregue va al asiento del ticket, no al del ticket anterior.
        activeSeat = cart.first { $0.seat != "C" }?.seat ?? "C"
    }

    private func loadTicketCart(_ order: Order, unsent: [CartItem]) {
        currentOrderNumber = order.orderNumber
        currentOrderPaymentStatus = order.paymentStatus
        let items = Self.cartOrdered(order.items ?? [])
            .filter { !($0.voided ?? false) }
            .map { item -> CartItem in
                var cartItem = CartItem.fromOrderItem(item, orderId: order.id)
                cartItem.orderStatus = order.status
                return cartItem
            }
        cart = items + unsent
        // Un ticket nace con guestCount 1, pero sus platillos conservan su asiento.
        let highestSeat = cart.compactMap { Int($0.seat.dropFirst()) }.max() ?? 1
        guestCount = max(order.guestCount ?? 1, selectedTable?.guestCount ?? 1, highestSeat)
        applyPromotions()
    }

    /// Pone al día la barra de tickets y el ticket abierto con lo que dice el
    /// servidor, conservando lo que aún no se envía.
    private func syncTableTickets(_ activeOrders: [Order]) {
        // Mientras se cobra (o en "Pago completado") el carrito es el del cobro.
        guard !processing, !paymentCompleted else { return }
        let tickets = activeOrders.sorted { $0.orderNumber < $1.orderNumber }
        guard let first = tickets.first else {
            // Otro dispositivo cobró el último ticket.
            leaveTableAfterPayment()
            return
        }
        // Con uno solo ya es una cuenta normal.
        tableTickets = tickets.count > 1 ? tickets : nil
        if let open = tickets.first(where: { $0.id == currentOrderId }) {
            loadTicketCart(open, unsent: cart.filter { !$0.sentToKitchen && $0.itemId == nil })
        } else {
            openTicket(first)
        }
    }

    func confirmInitialGuestCount() {
        print("✅ confirmInitialGuestCount: guestCount=\(tempGuestCount), selectedTable=\(selectedTable?.id ?? "nil")")
        guestCount = tempGuestCount
        activeSeat = "A1"
        showInitialGuestDialog = false

        // Si hay un borrador guardado para esta mesa (se salió sin mandar a
        // cocina y volvió), lo restauramos en vez de empezar de cero.
        currentOrderId = nil
        currentOrderNumber = nil
        activeCourse = 1
        var restoredDraft = false
        if let table = selectedTable, let draft = CartDraftStore.load(CartDraftStore.tableKey(table.id)) {
            cart = draft.items
            restoredDraft = true
        } else {
            cart = []
        }

        print("✅ Navegando a POS con selectedTable=\(selectedTable?.id ?? "nil")")
        currentScreen = .pos

        if let table = selectedTable {
            Task {
                let _ = try? await APIService.shared.updateTable(tableId: table.id, body: ["guestCount": tempGuestCount])
            }
        }
        let base = "Mesa \(selectedTable?.number ?? "") — \(tempGuestCount) persona\(tempGuestCount > 1 ? "s" : "")"
        showToast(restoredDraft ? "\(base) · borrador restaurado" : base)
    }
    
    func confirmGuestCount() {
        guestCount = tempGuestCount
        let validSeats = (1...max(1, tempGuestCount)).map { "A\($0)" } + ["C"]
        if !validSeats.contains(activeSeat) {
            activeSeat = "A\(min(tempGuestCount, 1))"
        }
        showGuestCountDialog = false
        showToast("Número de personas actualizado: \(tempGuestCount)")
        
        if let table = selectedTable {
            Task {
                if let updated = try? await APIService.shared.updateTable(tableId: table.id, body: ["guestCount": tempGuestCount]) {
                    selectedTable = updated
                }
                // Also update active order if exists
                if let orderId = currentOrderId {
                    try? await APIService.shared.updateOrder(orderId: orderId, body: ["guestCount": tempGuestCount])
                }
            }
        }
    }
    
    // MARK: - Employee Orders
    
    func fetchEmployees() async {
        if let emp = try? await APIService.shared.fetchEmployees() {
            employees = emp.filter { $0.active != false }
        }
    }
    
    func refreshEmployeeActiveOrders() async {
        if let empOrders = try? await APIService.shared.fetchAllEmployeeOrders() {
            employeeIdsWithActiveOrders = Set(empOrders.compactMap { $0.userId })
        }
    }
    
    func handleSelectEmployee(_ employee: Employee) {
        lastActivity = Date()
        resetPaymentState()
        isHomeDelivery = false
        
        selectedEmployee = employee
        selectedTable = nil
        isEmployeeOrder = true
        employeeOrderTab = 0
        customerName = "Empleado: \(employee.name)"
        guestCount = 1
        activeSeat = "C"
        activeCourse = 1
        
        Task {
            loading = true
            do {
                let activeOrders = try await APIService.shared.fetchActiveEmployeeOrder(userId: employee.id)
                
                if let existingOrder = activeOrders.first {
                    print("📦 [handleSelectEmployee] Loaded order: \(existingOrder.id), items: \(existingOrder.items?.count ?? 0)")
                    currentOrderId = existingOrder.id
                    currentOrderNumber = existingOrder.orderNumber
                    var items: [CartItem] = []
                    if let orderItems = existingOrder.items {
                        for item in Self.cartOrdered(orderItems) where !(item.voided ?? false) {
                            var cartItem = CartItem.fromOrderItem(item, orderId: existingOrder.id)
                            cartItem.orderStatus = existingOrder.status
                            items.append(cartItem)
                        }
                    }
                    cart = items
                    applyPromotions()
                    guestCount = existingOrder.guestCount ?? 1
                } else {
                    print("📦 [handleSelectEmployee] No active order found for employee: \(employee.id)")
                    currentOrderId = nil
                    currentOrderNumber = nil
                    cart = []
                }
            } catch {
                print("❌ [handleSelectEmployee] Error loading employee order: \(error)")
                currentOrderId = nil
                currentOrderNumber = nil
                cart = []
            }
            currentScreen = .pos
            loading = false
        }
    }
    
    func fetchEmployeeOrderHistory() async {
        guard let employee = selectedEmployee else { return }
        do {
            employeeOrderHistory = try await APIService.shared.fetchEmployeeOrders(userId: employee.id)
        } catch {
            print("Error fetching employee order history: \(error)")
        }
    }
    
    // MARK: - Delivery Orders
    
    func handleNewDeliveryOrder() {
        resetPaymentState()
        // Si hay un borrador de "para llevar" sin mandar a cocina, lo
        // retomamos directo (saltando el diálogo de cliente, ya lo teníamos).
        if let draft = CartDraftStore.load(CartDraftStore.takeoutKey) {
            restoreTakeoutDraft(draft)
            return
        }
        isCreatingPlatformDelivery = false
        isPlatformDelivery = false
        isHomeDelivery = false
        deliveryPlatform = ""
        platformOrderDigits = ""
        deliveryCustomerName = ""
        customerName = ""
        selectedTable = nil
        selectedEmployee = nil
        isEmployeeOrder = false
        cart = []
        currentOrderId = nil
        currentOrderNumber = nil
        activeCourse = 1
        activeSeat = "C"
        guestCount = 1
        showCustomerNameDialog = true
    }

    func handleNewPlatformDeliveryOrder() {
        resetPaymentState()
        if let draft = CartDraftStore.load(CartDraftStore.takeoutKey) {
            restoreTakeoutDraft(draft)
            return
        }
        isCreatingPlatformDelivery = true
        isPlatformDelivery = true
        deliveryPlatform = ""
        platformOrderDigits = ""
        deliveryCustomerName = ""
        customerName = ""
        selectedTable = nil
        cart = []
        currentOrderId = nil
        currentOrderNumber = nil
        activeCourse = 1
        activeSeat = "C"
        guestCount = 1
        showCustomerNameDialog = true
    }

    func handleConfirmCustomerName() {
        if isPlatformDelivery {
            guard !deliveryPlatform.isEmpty, !platformOrderDigits.isEmpty else {
                showToast("Completa plataforma y dígitos de orden", isError: true)
                return
            }
            let fullName = "\(deliveryPlatform) \(platformOrderDigits)\(customerName.isEmpty ? "" : " - \(customerName)")"
            customerName = fullName
        } else {
            guard !customerName.trimmingCharacters(in: .whitespaces).isEmpty else {
                showToast("Ingresa el nombre del cliente", isError: true)
                return
            }
        }
        
        showCustomerNameDialog = false
        selectedTable = nil
        cart = []
        currentOrderId = nil
        currentOrderNumber = nil
        activeSeat = "C"
        activeCourse = 1
        currentScreen = .pos
    }

    /// Retoma un borrador de "para llevar" guardado — salta el diálogo de
    /// cliente porque esos datos ya los teníamos.
    private func restoreTakeoutDraft(_ draft: CartDraft) {
        selectedTable = nil
        selectedEmployee = nil
        isEmployeeOrder = false
        customerName = draft.customerName ?? ""
        isHomeDelivery = draft.isHomeDelivery ?? false
        isPlatformDelivery = draft.isPlatformDelivery ?? false
        isCreatingPlatformDelivery = draft.isCreatingPlatformDelivery ?? false
        deliveryPlatform = draft.deliveryPlatform ?? ""
        platformOrderDigits = draft.platformOrderDigits ?? ""
        deliveryCustomerName = draft.deliveryCustomerName ?? ""
        guestCount = draft.guestCount
        currentOrderId = nil
        currentOrderNumber = nil
        activeCourse = 1
        activeSeat = "C"
        showCustomerNameDialog = false
        currentScreen = .pos
        cart = draft.items
        showToast("Continuando borrador de \(customerName.isEmpty ? "para llevar" : customerName)")
    }

    // MARK: - Borradores de comanda (UserDefaults)
    //
    // Solo para órdenes que TODAVÍA no existen en el backend
    // (`currentOrderId == nil`) — una vez que se manda a cocina ya queda la
    // orden real creada ahí, y `handleSelectTable`/`selectSplitTicket` la
    // recargan de por sí, así que el borrador ya no hace falta.

    /// Key del borrador activo según en qué se está comandando ahora mismo,
    /// o `nil` si no aplica (ya hay una orden real, o no hay mesa/"para
    /// llevar" en curso — p.ej. modo práctica o consumo de empleado, que no
    /// necesitan recuperación).
    private var activeDraftKey: String? {
        guard !isPracticeMode, !isEmployeeOrder else { return nil }
        // Mesa: también con cuenta ya abierta (se guarda solo lo NO enviado,
        // ver `pendingDraftItems`). Con tickets separados no: cada ticket lleva
        // lo suyo en `unsentByTicket`.
        if let table = selectedTable {
            return tableTickets == nil ? CartDraftStore.tableKey(table.id) : nil
        }
        if currentOrderId == nil, currentScreen == .pos, !customerName.isEmpty { return CartDraftStore.takeoutKey }
        return nil
    }

    /// Lo que se perdería si se cierra la app: comanda nueva = todo el carrito;
    /// cuenta abierta = solo lo capturado y no mandado (lo demás ya está en el
    /// servidor y se recarga solo).
    private var pendingDraftItems: [CartItem] {
        currentOrderId == nil ? cart : cart.filter { !$0.sentToKitchen && $0.itemId == nil }
    }

    private func persistDraftIfNeeded() {
        guard let key = activeDraftKey else { return }
        let pending = pendingDraftItems
        if pending.isEmpty {
            CartDraftStore.clear(key)
        } else {
            let isTakeout = selectedTable == nil
            let draft = CartDraft(
                items: pending,
                guestCount: guestCount,
                savedAt: Date(),
                customerName: isTakeout ? customerName : nil,
                isHomeDelivery: isTakeout ? isHomeDelivery : nil,
                isPlatformDelivery: isTakeout ? isPlatformDelivery : nil,
                isCreatingPlatformDelivery: isTakeout ? isCreatingPlatformDelivery : nil,
                deliveryPlatform: isTakeout ? deliveryPlatform : nil,
                platformOrderDigits: isTakeout ? platformOrderDigits : nil,
                deliveryCustomerName: isTakeout ? deliveryCustomerName : nil
            )
            CartDraftStore.save(draft, key: key)
        }
        tablesWithDraft = CartDraftStore.tableIdsWithDrafts()
    }

    /// Se llama justo después de mandar a cocina exitosamente (o de que el
    /// item quede en cola offline, que localmente también se trata como
    /// "enviado") — ya queda la orden real, así que el borrador sobra.
    private func clearActiveDraft() {
        let key = selectedTable.map { CartDraftStore.tableKey($0.id) } ?? CartDraftStore.takeoutKey
        CartDraftStore.clear(key)
        tablesWithDraft = CartDraftStore.tableIdsWithDrafts()
    }

    /// Se llama desde `SessionAutoLockModifier` justo cuando la sesión se
    /// bloquea por inactividad — cualquier borrador sin mandar a cocina para
    /// ese momento se considera abandonado (no sobrevive al re-lock, aunque
    /// el carrito EN MEMORIA de la pantalla actual sí sigue ahí por diseño
    /// de `SessionLockMonitor`; esto solo afecta la recuperación al navegar).
    func purgeDraftsOnLock() {
        // Antes borraba TODOS los borradores al bloquear — y la app se bloquea
        // también al irse al fondo, así que cerrarla/abrirla perdía la comanda
        // que justo se quería recuperar. Ahora solo caducan los viejos.
        CartDraftStore.pruneExpired()
        tablesWithDraft = CartDraftStore.tableIdsWithDrafts()
    }

    func handleSelectDeliveryOrder(_ order: Order) {
        lastActivity = Date()
        
        // Reset payment state for new order
        resetPaymentState()
        
        let rawName = order.customerName ?? "Delivery"
        // Restore home delivery flag from persisted tag
        if rawName.contains("[ENVIO]") {
            isHomeDelivery = true
            customerName = rawName.replacingOccurrences(of: " [ENVIO]", with: "")
        } else {
            isHomeDelivery = false
            customerName = rawName
        }
        selectedTable = nil
        currentOrderId = order.id
        currentOrderNumber = order.orderNumber
        currentOrderPaymentStatus = order.paymentStatus
        currentOrderPhone = order.customerPhone
        currentOrderAddress = order.deliveryAddress
        currentOrderLat = order.deliveryLat
        currentOrderLng = order.deliveryLng
        currentOrderSource = order.source
        currentOrderStatus = order.status

        // Load items
        var items: [CartItem] = []
        if let orderItems = order.items {
            for item in Self.cartOrdered(orderItems) where !(item.voided ?? false) {
                var cartItem = CartItem.fromOrderItem(item, orderId: order.id)
                cartItem.orderStatus = order.status
                items.append(cartItem)
            }
        }
        cart = items
        applyPromotions()
        guestCount = order.guestCount ?? 1
        currentScreen = .pos
    }
    
    // MARK: - Product Selection
    
    func handleProductClick(_ product: Product) {
        lastActivity = Date()
        if let action = cartAdminAction {
            guard action == .replace else {
                showToast("Termina o cancela \"\(action.title)\" en el carrito", isError: true)
                return
            }
            guard let target = replacementTarget else {
                showToast("Primero toca en el carrito el platillo a reemplazar", isError: true)
                return
            }
            guard target.parentLocalId == nil else {
                showToast("Un incluido se cambia en el paso de su paquete", isError: true)
                return
            }
        }
        
        if product.hasVariants && product.variants != nil {
            selectedProductForVariant = product
            showVariantDialog = true
            // While the server is reading the variants, resolve the graph in
            // the background. `handleAddVariant` will normally hit this cache;
            // if it does not, it deliberately leaves this step visible until
            // the request completes.
            Task { _ = await self.graphForProduct(product) }
            return
        }
        
        Task {
            if let graph = await graphForProduct(product) {
                startFlow(graph, product: product)
            } else {
                addProductDirectly(product)
            }
        }
    }
    
    private func addProductDirectly(_ product: Product) {
        let isPlatform = customerName.hasPrefix("Uber") || customerName.hasPrefix("Rappi") || customerName.hasPrefix("Didi")
        let price = isPlatform ? product.numericPlatformPrice : product.numericPrice
        let isBev = product.category?.isBeverage ?? false
        
        let newItem = CartItem(
            productId: product.id,
            productName: product.name,
            unitPrice: price,
            quantity: 1,
            notes: "",
            seat: activeSeat,
            course: activeCourse,
            sentToKitchen: false,
            isBeverage: isBev,
            deliveredToTable: false,
            variantName: nil,
            isGuest: false
        )
        
        pendingCartItem = newItem
        tempNotes = ""
        showNotesDialog = true
    }

    func handleAddVariant(_ variantName: String, price: String, platformPrice: String?) {
        guard let product = selectedProductForVariant else { return }
        // No cerramos `showVariantDialog` todavía: si lo hacemos aquí, el
        // bottom sheet se cierra de golpe y vuelve a abrirse cuando
        // `showNotesDialog` se prende más abajo (después del await) — un
        // parpadeo cierra/abre en vez del efecto "tray" (mismo contenedor,
        // solo cambia el contenido). Se cierra más abajo, en el mismo tick
        // que se decide el siguiente paso.

        let isPlatform = customerName.hasPrefix("Uber") || customerName.hasPrefix("Rappi") || customerName.hasPrefix("Didi")
        let variantPrice: Double
        if isPlatform, let pp = platformPrice, let ppVal = Double(pp) {
            variantPrice = ppVal
        } else {
            variantPrice = Double(price) ?? 0
        }
        
        let isBev = product.category?.isBeverage ?? false
        let displayName = "\(product.name) - \(variantName)"
        
        Task {
            if let graph = await graphForProduct(product) {
                showVariantDialog = false
                startFlow(graph, product: product, variant: FlowVariant(name: variantName, price: variantPrice))
                return
            }
            
            let newItem = CartItem(
                productId: product.id,
                productName: displayName,
                unitPrice: variantPrice,
                quantity: 1,
                notes: "",
                seat: activeSeat,
                course: activeCourse,
                sentToKitchen: false,
                isBeverage: isBev,
                deliveredToTable: false,
                variantName: variantName,
                isGuest: false
            )
            pendingCartItem = newItem
            tempNotes = ""
            // Mismo tick: el contenedor inline cambia directamente de
            // variantes a notas, sin una fase vacía intermedia.
            showVariantDialog = false
            showNotesDialog = true
        }
    }

    // MARK: - Modifier Flow

    var activeFlowNode: FlowNode? {
        guard let graph = flowGraph, let nodeId = flowPath.last?.nodeId else { return nil }
        return graph.nodes.first { $0.id == nodeId }
    }

    var activeFlowSelectedOptionIds: [String] { flowPath.last?.selectedOptionIds ?? [] }

    func flowLiveTotal() -> Double {
        guard let product = selectedProduct else { return 0 }
        let base = selectedFlowVariant?.price ?? (customerName.hasPrefix("Uber") || customerName.hasPrefix("Rappi") || customerName.hasPrefix("Didi") ? product.numericPlatformPrice : product.numericPrice)
        return (try? FlowEngine.computeTotal(in: flowGraph ?? FlowGraph(productId: product.id, format: "graph", source: "", flows: [], entryNodeId: "", nodes: [], edges: []), path: flowPath, basePrice: base)) ?? base
    }

    func flowSummaryItems() -> [CartItem] { buildFlowCartItems() ?? [] }

    private var currentFlowContext: FlowContext? {
        guard let product = selectedProduct else { return nil }
        return FlowContext(
            productId: product.id,
            categoryId: product.categoryId,
            subcategoryId: product.subcategoryId,
            variantName: selectedFlowVariant?.name,
            flowTags: product.flowTags,
            pathOptionIds: flowPath.flatMap(\.selectedOptionIds)
        )
    }

    /// El socket es la vía rápida, pero un dispositivo en segundo plano se
    /// pierde `flows:updated` y se quedaba con precios viejos hasta relanzar.
    /// No toca `flowGraph`: un flujo a medio armar termina con su grafo.
    func invalidateFlowGraphCache() {
        flowGraphCache.removeAll()
        productsWithoutFlowGraph.removeAll()
    }

    private func graphForProduct(_ product: Product) async -> FlowGraph? {
        if let cached = flowGraphCache[product.id] { return cached }
        if productsWithoutFlowGraph.contains(product.id) { return nil }
        guard let graph = try? await APIService.shared.fetchProductFlowGraph(productId: product.id), !graph.nodes.isEmpty else {
            productsWithoutFlowGraph.insert(product.id)
            return nil
        }
        flowGraphCache[product.id] = graph
        return graph
    }

    private func prefetchFlowGraphs(for products: [Product]) async {
        for product in products where flowGraphCache[product.id] == nil && !productsWithoutFlowGraph.contains(product.id) {
            _ = await graphForProduct(product)
        }
    }

    private func startFlow(_ graph: FlowGraph, product: Product, variant: FlowVariant? = nil) {
        selectedProduct = product
        selectedFlowVariant = variant
        flowGraph = graph
        let initialId: String?
        if let entry = graph.nodes.first(where: { $0.id == graph.entryNodeId }), !entry.options.isEmpty {
            initialId = entry.id
        } else {
            initialId = try? FlowEngine.nextNode(
                in: graph,
                currentNodeId: graph.entryNodeId,
                selectedOptionIds: [],
                context: currentFlowContext ?? FlowContext(productId: product.id, categoryId: product.categoryId, subcategoryId: product.subcategoryId, variantName: variant?.name, flowTags: product.flowTags, pathOptionIds: [])
            )
        }
        guard let initialId else {
            prepareFlowItemAndShowNotes()
            return
        }
        flowPath = [FlowPathVisit(nodeId: initialId, selectedOptionIds: [])]
    }

    func handleStepSelection(_ option: FlowNodeOption?) {
        guard let node = activeFlowNode, !flowPath.isEmpty else { return }
        if isLockedReplacementStep(node) {
            // Se cambia UN incluido: una opción que genere platillo, aunque el
            // paso sea múltiple o permita "Sin …".
            guard let option, option.emitsChildItem else {
                showToast("Elige el platillo que va en lugar de este", isError: true)
                return
            }
            flowPath[flowPath.count - 1] = FlowPathVisit(nodeId: node.id, selectedOptionIds: [option.id])
            advanceToNextStep()
            return
        }
        let selectedIds = option.map {
            node.selectMode == "multi"
                ? toggled($0.id, in: flowPath[flowPath.count - 1].selectedOptionIds)
                : [$0.id]
        } ?? []
        flowPath[flowPath.count - 1] = FlowPathVisit(nodeId: node.id, selectedOptionIds: selectedIds)
        if node.selectMode == "single" && FlowEngine.canAdvance(node: node, selectedOptionIds: selectedIds) {
            advanceToNextStep()
        }
    }

    private func toggled(_ id: String, in ids: [String]) -> [String] {
        ids.contains(id) ? ids.filter { $0 != id } : ids + [id]
    }

    func advanceToNextStep() {
        guard let graph = flowGraph, let node = activeFlowNode, let context = currentFlowContext,
              let visit = flowPath.last else { return }
        let canAdvance = isLockedReplacementStep(node)
            ? !visit.selectedOptionIds.isEmpty
            : FlowEngine.canAdvance(node: node, selectedOptionIds: visit.selectedOptionIds)
        guard canAdvance else { return }
        do {
            let next = try FlowEngine.nextNode(in: graph, currentNodeId: node.id, selectedOptionIds: visit.selectedOptionIds, context: context)
            if packageChildReplacement != nil {
                // Solo se recorre lo que pertenece al incluido nuevo (su variante y
                // su subflujo); el resto del paquete no se vuelve a preguntar.
                let hostOptionId = flowPath.first?.selectedOptionIds.first
                if let next, hostOptionId != nil,
                   graph.nodes.first(where: { $0.id == next })?.childOwnerOptionId == hostOptionId {
                    flowPath.append(FlowPathVisit(nodeId: next, selectedOptionIds: []))
                } else {
                    finishPackageChildReplacement()
                }
            } else if let next {
                flowPath.append(FlowPathVisit(nodeId: next, selectedOptionIds: []))
            } else {
                prepareFlowItemAndShowNotes()
            }
        } catch {
            showToast("El flujo tiene una ruta inválida", isError: true)
            resetFlow()
        }
    }

    func handleBackInFlow() {
        guard !flowPath.isEmpty else { return }
        if flowPath.count == 1 {
            // Al cambiar un incluido no se sale del paso del paquete (se cancela
            // desde el carrito).
            guard packageChildReplacement == nil else { return }
            resetFlow()
        } else {
            flowPath.removeLast()
        }
    }

    func resetFlow() {
        flowGraph = nil
        flowPath = []
        packageChildReplacement = nil
        selectedProduct = nil
        selectedFlowVariant = nil
        pendingFlowItems = []
        notesTargetIndex = 0
        notesDraftsByItem = [:]
        productNotes = ""
    }

    /// Descarta únicamente la composición de un item que aún no llegó al
    /// carrito. A diferencia de `handleCancelNotes()`, no conserva el padre
    /// del flujo porque cambiar de categoría o mesa abandona ese contexto.
    func cancelItemComposition() {
        resetFlow()
        dismissVariantDialog()
        selectedProductForVariant = nil
        showNotesDialog = false
        pendingCartItem = nil
        tempNotes = ""
        selectedQuickNoteIds = []
        showFreeTextNotes = false
    }

    private func buildFlowCartItems() -> [CartItem]? {
        guard let graph = flowGraph, let product = selectedProduct, let context = currentFlowContext else { return nil }
        let isPlatform = customerName.hasPrefix("Uber") || customerName.hasPrefix("Rappi") || customerName.hasPrefix("Didi")
        let basePrice = isPlatform ? product.numericPlatformPrice : product.numericPrice
        let variant = selectedFlowVariant.map { FlowVariant(name: $0.name, price: isPlatform ? $0.price : $0.price) }
        let flowProduct = FlowProduct(id: product.id, name: product.name, price: variant == nil ? basePrice : nil, seat: activeSeat, course: activeCourse)
        guard let built = try? FlowEngine.buildItems(in: graph, path: flowPath, product: flowProduct, variant: variant, context: context) else { return nil }
        var parent = CartItem(productId: built.parent.productId, productName: built.parent.productName, unitPrice: built.parent.unitPrice, quantity: 1, notes: productNotes, seat: built.parent.seat ?? activeSeat, course: built.parent.course ?? activeCourse, sentToKitchen: false, isBeverage: product.category?.isBeverage ?? false, deliveredToTable: false, variantName: selectedFlowVariant?.name, isGuest: false)
        parent.packageLabel = built.parent.packageLabel
        let parentSelections = built.selections.filter { $0.ownerChildItemIndex == nil }
        parent.flowSelections = parentSelections
        parent.customModifiers = customModifiersForFlowSelections(parentSelections, in: graph)
        let children = built.children.enumerated().map { childIndex, child in
            var cartChild = CartItem(productId: child.productId, productName: child.productName, unitPrice: 0, quantity: 1, notes: "", seat: child.seat ?? parent.seat, course: child.course ?? parent.course, sentToKitchen: false, isBeverage: child.isBeverage, deliveredToTable: false, variantName: child.refVariantName, isGuest: false, parentLocalId: parent.id)
            let childSelections = built.selections.filter { $0.ownerChildItemIndex == childIndex }
            cartChild.flowSelections = childSelections.isEmpty ? nil : childSelections
            cartChild.customModifiers = customModifiersForFlowSelections(childSelections, in: graph)
            return cartChild
        }
        return [parent] + children
    }

    /// Graph selections live in their own normalized table on the API. Mirror
    /// the visible, non-child choices into the existing modifier snapshot too,
    /// so the cart, Pase and account ticket can all render `Preparado +$5`.
    private func customModifiersForFlowSelections(_ selections: [BuiltSelection], in graph: FlowGraph) -> String? {
        let childItemFlowIds = Set(graph.nodes.compactMap { node in
            node.options.contains(where: { $0.emitsChildItem }) ? node.flowId : nil
        })
        let entryFlowId = graph.nodes.first(where: { $0.id == graph.entryNodeId })?.flowId
        let packageGateNodeIds = Set(graph.nodes.compactMap { node -> String? in
            let isEntry = node.isEntry ?? (node.flowId == entryFlowId && node.id == graph.entryNodeId)
            return isEntry && childItemFlowIds.contains(node.flowId) ? (node.sourceNodeId ?? node.id) : nil
        })
        var steps: [String: [String: Any]] = [:]
        for selection in selections {
            guard selection.childItemIndex == nil,
                  !packageGateNodeIds.contains(selection.nodeId) else { continue }
            let key = "flow-\(selection.nodeId)"
            var step = steps[key] ?? ["stepName": selection.nodeTitle, "options": [[String: Any]]()]
            var options = step["options"] as? [[String: Any]] ?? []
            options.append([
                "name": selection.optionLabel,
                "price": String(format: "%.2f", selection.priceDelta),
            ])
            step["options"] = options
            steps[key] = step
        }
        guard !steps.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: steps),
              let value = String(data: data, encoding: .utf8) else { return nil }
        return value
    }

    func prepareFlowItemAndShowNotes() {
        guard let items = buildFlowCartItems(), let parent = items.first else { return }
        pendingFlowItems = items
        pendingCartItem = parent
        notesTargetIndex = 0
        notesDraftsByItem = [:]
        tempNotes = productNotes
        showNotesDialog = true
    }

    // MARK: - Comentarios por platillo

    /// Platillos del paquete en armado; cada uno lleva su propio comentario.
    /// `tempNotes`/`selectedQuickNoteIds` siempre son el borrador del platillo
    /// activo, así las vistas siguen enlazadas a lo mismo de siempre.
    var notesTargets: [NotesTarget] {
        pendingFlowItems.enumerated().map { index, item in
            let draft = index == notesTargetIndex ? currentNotesDraft : notesDraftsByItem[index]
            let hasNote = !(draft?.quickNoteIds.isEmpty ?? true) || !(draft?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            return NotesTarget(id: index, name: item.productName, isChild: index > 0, hasNote: hasNote)
        }
    }

    private var currentNotesDraft: (quickNoteIds: Set<String>, text: String) {
        (selectedQuickNoteIds, tempNotes)
    }

    func selectNotesTarget(_ index: Int) {
        guard pendingFlowItems.indices.contains(index), index != notesTargetIndex else { return }
        notesDraftsByItem[notesTargetIndex] = currentNotesDraft
        let draft = notesDraftsByItem[index] ?? ([], "")
        notesTargetIndex = index
        selectedQuickNoteIds = draft.quickNoteIds
        tempNotes = draft.text
        showFreeTextNotes = !draft.text.isEmpty
        // Las vistas filtran las notas rápidas por `pendingCartItem`: al apuntar
        // a la bebida salen "sin hielos", no las notas del platillo fuerte.
        pendingCartItem = pendingFlowItems[index]
    }

    private func noteText(for draft: (quickNoteIds: Set<String>, text: String)?) -> String {
        guard let draft else { return "" }
        let labels = quickNotes.filter { draft.quickNoteIds.contains($0.id) }.map { $0.label }
        let freeText = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (labels + (freeText.isEmpty ? [] : [freeText])).joined(separator: ", ")
    }

    func finishFlowAndAddToCart() {
        guard let items = buildFlowCartItems() else { return }
        addToCart(items)
        resetFlow()
    }

    // MARK: - Notes

    func handleConfirmNotes() {
        guard var item = pendingCartItem else { return }
        let labels = quickNotes.filter { selectedQuickNoteIds.contains($0.id) }.map { $0.label }
        let freeText = tempNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        item.notes = (labels + (freeText.isEmpty ? [] : [freeText])).joined(separator: ", ")
        if !pendingFlowItems.isEmpty {
            notesDraftsByItem[notesTargetIndex] = currentNotesDraft
            var items = pendingFlowItems
            for index in items.indices {
                items[index].notes = noteText(for: notesDraftsByItem[index])
            }
            addToCart(items)
        } else {
            addToCart(item)
        }
        showNotesDialog = false
        pendingCartItem = nil
        tempNotes = ""
        selectedQuickNoteIds = []
        showFreeTextNotes = false
        // If this came from a custom flow, reset it
        if flowGraph != nil {
            resetFlow()
        }
    }

    func handleCancelNotes() {
        // "Editar selección" conserva el borrador: que sea el del padre, no el del
        // hijo que estuviera activo, o su nota se le pegaría al platillo principal.
        selectNotesTarget(0)
        showNotesDialog = false
        // Only clear pending item if not in a custom flow (so user can go back)
        if flowGraph == nil {
            pendingCartItem = nil
            tempNotes = ""
            selectedQuickNoteIds = []
            showFreeTextNotes = false
        }
    }

    /// Cierra el diálogo de variantes — usar en vez de asignar
    /// `showVariantDialog = false` directo, por claridad de intención.
    func dismissVariantDialog() {
        showVariantDialog = false
    }

    // MARK: - Cart Operations
    
    private func addToCart(_ item: CartItem) {
        if captureReplacement([item]) { return }
        // Try to combine with existing identical item
        if let idx = cart.firstIndex(where: {
            !$0.sentToKitchen &&
            $0.productId == item.productId &&
            $0.productName == item.productName &&
            $0.unitPrice == item.unitPrice &&
            $0.frostingId == item.frostingId &&
            $0.dryToppingId == item.dryToppingId &&
            $0.extraId == item.extraId &&
            $0.customModifiers == item.customModifiers &&
            $0.seat == item.seat &&
            $0.course == item.course &&
            $0.notes == item.notes &&
            $0.isGuest == item.isGuest
        }) {
            cart[idx].quantity += item.quantity
        } else {
            cart.append(item)
        }
        applyPromotions()
        emitCustomerDisplayState()
    }

    /// The API persists package relationships with DB UUIDs, while the cart
    /// uses local UUIDs. Reconnect them whenever an order is loaded so $0
    /// components stay visibly attached to their package parent.
    private func restorePackageLinksAfterReload() {
        // `uniqueKeysWithValues:` revienta la app si dos items comparten itemId.
        // Eso ya pasó en servicio (crash reports del 3 y 4 de octubre): se queda
        // el primero y la app sigue viva aunque los datos vengan sucios.
        let localParentIds = Dictionary(
            cart.compactMap { item in item.itemId.map { ($0, item.id) } },
            uniquingKeysWith: { first, _ in first }
        )
        let liveIds = Set(cart.map(\.id))
        var restored = cart
        var changed = false
        // También repara un enlace que apunta a un padre que ya no existe con ese
        // id (no solo el que falta): un hijo colgado de un id muerto no se borra
        // con su padre.
        for index in restored.indices where restored[index].parentLocalId.map({ !liveIds.contains($0) }) ?? true {
            guard let parentOrderItemId = restored[index].parentOrderItemId,
                  let parentLocalId = localParentIds[parentOrderItemId],
                  restored[index].parentLocalId != parentLocalId else { continue }
            restored[index].parentLocalId = parentLocalId
            changed = true
        }
        guard changed else { return }
        isRestoringPackageLinks = true
        cart = restored
        isRestoringPackageLinks = false
    }

    func packageParentName(for item: CartItem) -> String? {
        guard let parentLocalId = item.parentLocalId else { return nil }
        return cart.first(where: { $0.id == parentLocalId })?.productName
    }

    /// Appends a package parent and all of its children as one unmergeable cart group.
    private func addToCart(_ items: [CartItem]) {
        guard !items.isEmpty else { return }
        if captureReplacement(items) { return }
        cart.append(contentsOf: items)
        applyPromotions()
        emitCustomerDisplayState()
    }
    
    func updateQuantity(at index: Int, delta: Int) {
        guard index < cart.count else { return }
        guard cart[index].parentLocalId == nil else {
            showToast("Los componentes de un paquete se eliminan junto con el platillo", isError: true)
            return
        }
        if cart[index].sentToKitchen {
            showToast("No se puede modificar un item ya enviado a cocina", isError: true)
            return
        }
        let newQty = cart[index].quantity + delta
        if newQty <= 0 {
            removeFromCart(at: index)
        } else {
            var item = cart[index]
            let oldQty = item.quantity
            item.quantity = newQty
            cart[index] = item
            scalePackageChildren(parentId: item.id, from: oldQty, to: newQty)
            applyPromotions()
            emitCustomerDisplayState()
        }
    }

    /// Los incluidos de un paquete van por UNIDAD: 2x paquete = 2 entradas y 2
    /// bebidas. Antes el "+" solo subía al padre y cocina recibía 2x Camarón con
    /// 1x entrada y 1x bebida. Llamar en todo lugar que cambie la cantidad de un padre.
    private func scalePackageChildren(parentId: UUID, from oldQty: Int, to newQty: Int) {
        guard oldQty != newQty else { return }
        for i in cart.indices where cart[i].parentLocalId == parentId {
            let perUnit = max(1, cart[i].quantity / max(oldQty, 1))
            cart[i].quantity = perUnit * newQty
        }
    }
    
    func removeFromCart(at index: Int) {
        guard index < cart.count else { return }
        if cart[index].parentLocalId != nil {
            showToast("Los componentes de un paquete se eliminan junto con el platillo", isError: true)
            return
        }
        if cart[index].sentToKitchen {
            voidItemIndex = index
            voidReason = ""
            showVoidDialog = true
            return
        }
        _ = removeCartGroup(at: index)
    }

    /// The cart has two historical quantity entry points; keep this public
    /// spelling for existing callers, but route both through the same group-safe path.
    func updateCartQuantity(at index: Int, delta: Int) {
        updateQuantity(at: index, delta: delta)
    }

    /// Removes a package parent together with all local component rows.
    /// Returns false for a child so every removal surface can preserve the same rule.
    @discardableResult
    func removeCartGroup(at index: Int) -> Bool {
        guard index < cart.count else { return false }
        let item = cart[index]
        guard item.parentLocalId == nil else {
            showToast("Los componentes de un paquete se eliminan junto con el platillo", isError: true)
            return false
        }
        removeCartGroup(parentId: item.id)
        return true
    }

    private func removeCartGroup(parentId: UUID) {
        cart.removeAll { $0.id == parentId || $0.parentLocalId == parentId }
        applyPromotions()
        emitCustomerDisplayState()
    }
    
    func handleVoidItem() {
        guard let index = voidItemIndex, index < cart.count else { return }
        let item = cart[index]
        
        Task {
            if let itemId = item.itemId, let orderId = item.orderId {
                // El servidor anula al padre y a sus hijos en el mismo batch. Si la
                // anulación falla no se quita nada del carrito: antes desaparecía el
                // paquete en pantalla y seguía vivo (y cobrable) en la orden.
                do {
                    try await APIService.shared.voidItem(orderId: orderId, itemId: itemId, reason: voidReason.isEmpty ? "Sin razón" : voidReason, voidedBy: employeeId)
                } catch {
                    showToast("No se pudo eliminar \(item.productName). Intenta de nuevo.", isError: true)
                    return
                }
            }
            removeCartGroup(parentId: item.id)
            showToast("Item eliminado: \(item.productName)")
            showVoidDialog = false
            voidItemIndex = nil
            voidReason = ""
        }
    }
    
    func handleMarkAsDelivered(at index: Int) {
        guard index < cart.count else { return }
        let item = cart[index]
        guard let orderId = item.orderId, let itemId = item.itemId else { return }
        
        Task {
            try? await APIService.shared.markItemDelivered(orderId: orderId, itemId: itemId)
            cart[index].deliveredToTable = true
            showToast("Marcado como entregado")
        }
    }
    
    // MARK: - Change Item (swap product globally in DB)
    
    func openChangeItemDialog(at index: Int) {
        changeItemIndex = index
        showChangeItemDialog = true
    }
    
    func confirmChangeItem(newProduct: Product, quantityToChange: Int = 1) {
        guard let index = changeItemIndex, index < cart.count else {
            showChangeItemDialog = false
            return
        }
        let item = cart[index]
        guard let itemId = item.itemId, let orderId = item.orderId else {
            showChangeItemDialog = false
            showToast("Solo items ya enviados pueden cambiarse en BD", isError: true)
            return
        }
        
        let isPlatform = customerName.hasPrefix("Uber") || customerName.hasPrefix("Rappi") || customerName.hasPrefix("Didi")
        let newPrice = isPlatform ? newProduct.numericPlatformPrice : newProduct.numericPrice
        let clampedQty = min(max(quantityToChange, 1), item.quantity)
        let remainingQty = item.quantity - clampedQty
        let changeNote = "Cambio de \(item.productName) a \(newProduct.name)"
        print("🔄 [confirmChangeItem] item=\"\(item.productName)\" qty=\(item.quantity) newProduct=\"\(newProduct.name)\" newPrice=\(newPrice) clampedQty=\(clampedQty) remainingQty=\(remainingQty) isPlatform=\(isPlatform) product.price=\(newProduct.price) product.platformPrice=\(newProduct.platformPrice ?? "nil")")
        
        Task {
            do {
                if remainingQty == 0 {
                    // Replace entire item
                    try await APIService.shared.updateOrderItem(
                        itemId: itemId,
                        productId: newProduct.id,
                        productName: newProduct.name,
                        unitPrice: newPrice,
                        notes: changeNote
                    )
                    let updatedItem = CartItem(
                        productId: newProduct.id,
                        productName: newProduct.name,
                        unitPrice: newPrice,
                        quantity: clampedQty,
                        notes: changeNote,
                        frostingId: nil, frostingName: nil,
                        dryToppingId: nil, dryToppingName: nil,
                        extraId: nil, extraName: nil,
                        customModifiers: nil,
                        seat: item.seat,
                        course: item.course,
                        sentToKitchen: item.sentToKitchen,
                        orderId: item.orderId,
                        itemId: item.itemId,
                        isBeverage: newProduct.category?.isBeverage ?? false,
                        orderStatus: item.orderStatus,
                        deliveredToTable: item.deliveredToTable,
                        variantName: nil,
                        isGuest: item.isGuest
                    )
                    cart[index] = updatedItem
                } else {
                    // Split: reduce original quantity, create new item with new product
                    try await APIService.shared.updateOrderItemQuantity(itemId: itemId, quantity: remainingQty, unitPrice: item.unitPrice)
                    
                    let newOrder: Order = try await APIService.shared.addItemsToOrder(orderId: orderId, items: [[
                        "productId": newProduct.id,
                        "productName": newProduct.name,
                        "quantity": clampedQty,
                        "unitPrice": newPrice,
                        "notes": changeNote,
                        "seat": item.seat,
                        "course": item.course,
                        "isGuest": item.isGuest
                    ]])
                    
                    // Update original in cart with reduced quantity
                    var reduced = item
                    cart[index] = CartItem(
                        productId: item.productId,
                        productName: item.productName,
                        unitPrice: item.unitPrice,
                        quantity: remainingQty,
                        notes: item.notes,
                        frostingId: item.frostingId, frostingName: item.frostingName,
                        dryToppingId: item.dryToppingId, dryToppingName: item.dryToppingName,
                        extraId: item.extraId, extraName: item.extraName,
                        customModifiers: item.customModifiers,
                        seat: item.seat,
                        course: item.course,
                        sentToKitchen: item.sentToKitchen,
                        orderId: item.orderId,
                        itemId: item.itemId,
                        isBeverage: item.isBeverage,
                        orderStatus: item.orderStatus,
                        deliveredToTable: item.deliveredToTable,
                        variantName: nil,
                        isGuest: item.isGuest
                    )
                    
                    // Add new item to cart (get itemId from returned order)
                    if let newOrderItem = newOrder.items?.last(where: { $0.productId == newProduct.id }) {
                        let newCartItem = CartItem(
                            productId: newProduct.id,
                            productName: newProduct.name,
                            unitPrice: newPrice,
                            quantity: clampedQty,
                            notes: changeNote,
                            frostingId: nil, frostingName: nil,
                            dryToppingId: nil, dryToppingName: nil,
                            extraId: nil, extraName: nil,
                            customModifiers: nil,
                            seat: item.seat,
                            course: item.course,
                            sentToKitchen: true,
                            orderId: orderId,
                            itemId: newOrderItem.id,
                            isBeverage: newProduct.category?.isBeverage ?? false,
                            orderStatus: item.orderStatus,
                            deliveredToTable: false,
                            variantName: nil,
                            isGuest: item.isGuest
                        )
                        cart.append(newCartItem)
                    }
                    _ = reduced
                }
                showToast("\(clampedQty)× cambiado a \(newProduct.name)")
            } catch {
                showToast("Error al cambiar item", isError: true)
            }
            showChangeItemDialog = false
            changeItemIndex = nil
        }
    }
    
    func cancelChangeItem() {
        showChangeItemDialog = false
        changeItemIndex = nil
    }
    
    // MARK: - Change Seat/Course
    
    func changeSeat(at index: Int, to newSeat: String) {
        guard index < cart.count else { return }
        cart[index].seat = newSeat
        showToast("Asiento cambiado a \(newSeat)")
    }
    
    func changeCourse(at index: Int, to newCourse: Int) {
        guard index < cart.count else { return }
        cart[index].course = newCourse
        showToast("Tiempo cambiado a T\(newCourse)")
    }
    
    // MARK: - Promotions
    
    func applyPromotions() {
        // Reset promotions first
        for i in cart.indices {
            if let origPrice = cart[i].originalPrice {
                cart[i].unitPrice = origPrice
            }
            cart[i].promotionId = nil
            cart[i].promotionName = nil
            cart[i].originalPrice = nil
            cart[i].promotionDiscount = nil
        }
        // A dashboard update can remove or deactivate the last promotion.
        // The reset above must still run so an already-open cart returns to
        // its regular prices before there is nothing left to apply.
        guard !activePromotions.isEmpty else { return }
        // Catálogo que viene de red: un id repetido no puede tumbar la app en
        // pleno servicio (mismo trap que ya costó crashes en restorePackageLinks).
        let productCategoryMap = Dictionary(products.map { ($0.id, $0.categoryId) }, uniquingKeysWith: { first, _ in first })
        // Fuera del motor: lo que el mesero quitó de la promo, invitados e
        // incluidos de paquete ($0 — si no, un refresco incluido "llenaba" el
        // grupo del refresco gratis de un combo y el descuento salía en $0).
        let lines = cart.map { item in
            PromoLine(
                productId: item.productId,
                variantName: item.variantName,
                categoryId: productCategoryMap[item.productId] ?? nil,
                unitPrice: item.unitPrice,
                quantity: item.quantity,
                eligible: !excludedPromoItemIds.contains(item.id) && !item.isGuest && item.parentLocalId == nil
            )
        }
        let results = PromotionEngine.evaluate(lines: lines, promotions: activePromotions)
        for (i, result) in results.enumerated() where result.promotionId != nil {
            cart[i].promotionId = result.promotionId
            cart[i].promotionName = result.promotionName
            // Un platillo que solo "completa" el combo (las empanadas de
            // "2 empanadas + refresco gratis") va dentro de la tarjeta del
            // combo pero sin descuento propio.
            guard result.discount > 0 else { continue }
            cart[i].originalPrice = cart[i].unitPrice
            cart[i].promotionDiscount = result.discount
            if let newPrice = result.newUnitPrice { cart[i].unitPrice = newPrice }
        }
    }

    /// Toggles whether the given cart item participates in promotions. Used by
    /// the cart's promo context menu ("Quitar promoción" / "Aplicar promoción").
    func togglePromoExclusion(for item: CartItem) {
        if excludedPromoItemIds.contains(item.id) {
            excludedPromoItemIds.remove(item.id)
            showToast("Promoción aplicada")
        } else {
            excludedPromoItemIds.insert(item.id)
            showToast("Promoción quitada")
        }
        applyPromotions()
    }

    func isPromoExcluded(_ item: CartItem) -> Bool {
        excludedPromoItemIds.contains(item.id)
    }

    /// Opts every item of a promo group out of promotions (whole card).
    func excludePromoGroup(_ itemIds: [UUID]) {
        for id in itemIds { excludedPromoItemIds.insert(id) }
        applyPromotions()
        showToast("Promoción quitada")
    }
    
    // MARK: - Remove Promotion from Group
    
    func removePromotionFromGroup(promotionId: String) {
        // Find all items with this promotion and restore their original price
        for i in cart.indices {
            if cart[i].promotionId == promotionId {
                if let origPrice = cart[i].originalPrice {
                    cart[i].unitPrice = origPrice
                }
                cart[i].promotionId = nil
                cart[i].promotionName = nil
                cart[i].originalPrice = nil
                cart[i].promotionDiscount = nil
            }
        }
        showToast("Promoción removida")
    }
    
    // MARK: - Remove Item from Promotion
    
    func removeItemFromPromotion(at index: Int) {
        guard index < cart.count else { return }
        if cart[index].sentToKitchen {
            showToast("No se puede modificar un item ya enviado a cocina", isError: true)
            return
        }
        
        // Restore original price
        if let origPrice = cart[index].originalPrice {
            cart[index].unitPrice = origPrice
        }
        cart[index].promotionId = nil
        cart[index].promotionName = nil
        cart[index].originalPrice = nil
        cart[index].promotionDiscount = nil
        
        // Re-apply promotions to the rest of the cart
        applyPromotions()
        showToast("Item removido de la promoción")
    }
    
    // MARK: - Refresh Order (remove paid items)
    
    func refreshCurrentOrder() async {
        guard let table = selectedTable else { return }
        
        do {
            let orders = try await APIService.shared.fetchOrdersByTable(tableId: table.id)
            // Filter only active orders (not paid/completed)
            let activeOrders = orders.filter { $0.paymentStatus != "paid" && $0.status != "completed" }
            
            if let mainOrder = activeOrders.first {
                currentOrderId = mainOrder.id
                currentOrderNumber = mainOrder.orderNumber
                // Merge items from all active orders
                var allItems: [CartItem] = []
                for order in activeOrders {
                    if let items = order.items {
                        for item in Self.cartOrdered(items) where !(item.voided ?? false) {
                            var cartItem = CartItem.fromOrderItem(item, orderId: order.id)
                            cartItem.orderStatus = order.status
                            allItems.append(cartItem)
                        }
                    }
                }
                cart = allItems
                applyPromotions()
                guestCount = mainOrder.guestCount ?? 1
            } else {
                // No active orders: queda solo lo no enviado (si hay).
                cart = cart.filter { !$0.sentToKitchen && $0.itemId == nil }
                currentOrderId = nil
                currentOrderNumber = nil
            }
        } catch {
            print("Error refreshing order: \(error)")
        }
    }
    
    // MARK: - Send to Kitchen
    
    // MARK: - Pedidos en línea (pantalla verde)

    /// Decodifica el pedido online recibido por socket, lo muestra y arranca el sonido.
    func handleIncomingOnlineOrder(_ dict: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let order = try? JSONDecoder().decode(Order.self, from: data) else {
            print("⚠️ No se pudo decodificar el pedido online")
            return
        }
        presentOnlineOrder(order)
    }

    /// Muestra la pantalla verde para `order` (desde socket o desde el poll de
    /// reconciliación). Si ya se está mostrando ese mismo pedido, no reinicia
    /// el sonido; si es otro, lo cambia. Agenda además el aviso local por si el
    /// iPad está con la app en segundo plano.
    func presentOnlineOrder(_ order: Order) {
        // Otro dispositivo ya lo está revisando: aquí ni suena ni aparece. Cubre
        // también los recordatorios del servidor y el poll de respaldo.
        guard !onlineOrdersClaimedElsewhere.contains(order.id) else { return }
        let alreadyShowing = incomingOnlineOrder?.id == order.id
        incomingOnlineOrder = order
        if !alreadyShowing {
            onlineOrderPresentedAt = Date()
            startOnlineOrderSound()
        }
        LocalNotificationManager.shared.schedulePendingOnlineOrder(
            orderNumber: order.orderNumber,
            customerName: order.customerName
        )
    }

    // MARK: Reconciliación de pedidos en línea (red de seguridad)

    private func setupOnlineOrderReconciliation() {
        // Poll de respaldo cada 25s.
        onlineOrderReconcileTimer = Timer.scheduledTimer(withTimeInterval: 25, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.reconcilePendingOnlineOrders() }
        }
        // Tap en la notificación local / vuelta del background.
        NotificationCenter.default.addObserver(
            forName: .reconcilePendingOnlineOrders, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.reconcilePendingOnlineOrders() }
        }
        Task { await reconcilePendingOnlineOrders() }
    }

    /// Consulta al backend si hay un pedido en línea con pago confirmado que
    /// nadie aceptó ni rechazó. Si lo hay y no se está mostrando, lo trae a la
    /// pantalla verde. Si no hay ninguno y tampoco se está mostrando uno,
    /// limpia el aviso local. Esto garantiza que ningún pedido quede "en el
    /// aire" pase lo que pase con el socket.
    func reconcilePendingOnlineOrders() async {
        guard employeeId != nil else { return } // sin sesión iniciada, nada que hacer
        guard let pending = try? await APIService.shared.fetchPendingOnlineOrders() else { return }

        let pendingIds = Set(pending.map(\.id))
        // Un apartado de un pedido que ya no está pendiente es basura.
        onlineOrdersClaimedElsewhere.formIntersection(pendingIds)
        // Se estaba mostrando uno que ya atendieron en otro lado y el aviso por
        // socket se perdió: antes seguía sonando hasta que alguien lo tocaba. Los
        // 10s evitan cerrar uno que acaba de caer y aún no sale en esta consulta.
        if let shown = incomingOnlineOrder, !pendingIds.contains(shown.id),
           Date().timeIntervalSince(onlineOrderPresentedAt ?? .distantPast) > 10 {
            dismissOnlineOrder()
        }

        if let first = pending.first(where: { !onlineOrdersClaimedElsewhere.contains($0.id) }) {
            if incomingOnlineOrder == nil {
                print("🟢 [reconcile] pedido en línea sin atender #\(first.orderNumber) — mostrando pantalla verde")
                presentOnlineOrder(first)
            }
        } else if incomingOnlineOrder == nil {
            LocalNotificationManager.shared.clearPendingOnlineOrder()
        }
    }

    /// Reproduce `delivery_sound.wav` EN LOOP mientras la pantalla verde esté visible.
    func startOnlineOrderSound() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            try? session.overrideOutputAudioPort(.speaker)
            if let url = Bundle.main.url(forResource: "delivery_sound", withExtension: "wav") {
                onlineOrderAudioPlayer = try AVAudioPlayer(contentsOf: url)
                onlineOrderAudioPlayer?.numberOfLoops = -1 // loop infinito
                onlineOrderAudioPlayer?.volume = 1.0
                onlineOrderAudioPlayer?.prepareToPlay()
                onlineOrderAudioPlayer?.play()
            }
        } catch {
            print("❌ Error reproduciendo sonido de pedido online:", error)
        }
    }

    func stopOnlineOrderSound() {
        onlineOrderAudioPlayer?.stop()
        onlineOrderAudioPlayer = nil
    }

    // MARK: Pedido en línea apartado entre dispositivos

    /// Este dispositivo entra a la pantalla de aceptar/rechazar: deja de sonar
    /// aquí y avisa a los demás POS para que se callen y quiten la pantalla verde.
    func beginReviewingOnlineOrder(_ order: Order) {
        reviewingOnlineOrderId = order.id
        stopOnlineOrderSound()
        SocketService.shared.emitOnlineOrderClaim(orderId: order.id, by: employeeName)
    }

    /// Se salió de la revisión sin decidir (venció el tiempo): vuelve a sonar
    /// aquí y el servidor libera el pedido para que suene en todos.
    func endReviewingOnlineOrder(_ order: Order) {
        guard reviewingOnlineOrderId == order.id else { return }
        reviewingOnlineOrderId = nil
        SocketService.shared.emitOnlineOrderRelease(orderId: order.id)
        startOnlineOrderSound()
    }

    private func handleOnlineOrderClaimedElsewhere(_ orderId: String, by: String?) {
        onlineOrdersClaimedElsewhere.insert(orderId)
        guard incomingOnlineOrder?.id == orderId else { return }
        // Incluye el empate: si aquí también se estaba revisando, ganó el otro.
        reviewingOnlineOrderId = nil
        stopOnlineOrderSound()
        incomingOnlineOrder = nil
        LocalNotificationManager.shared.clearPendingOnlineOrder()
        let who = by.flatMap { $0.isEmpty ? nil : $0 } ?? "Otro dispositivo"
        showToast("\(who) ya está revisando el pedido en línea")
    }

    private func handleOnlineOrderReleased(_ orderId: String) {
        onlineOrdersClaimedElsewhere.remove(orderId)
        // Si sigue pendiente, la consulta lo trae de vuelta con sonido.
        Task { await reconcilePendingOnlineOrders() }
    }

    private func handleOnlineOrderResolved(_ orderId: String) {
        onlineOrdersClaimedElsewhere.remove(orderId)
        if incomingOnlineOrder?.id == orderId { dismissOnlineOrder() }
    }

    /// Cierra la pantalla verde y detiene el sonido.
    func dismissOnlineOrder() {
        if let orderId = reviewingOnlineOrderId {
            // Por si se cerró sin que el pedido quedara resuelto (falló el aceptar):
            // soltarlo deja que los demás vuelvan a sonar. Si ya se resolvió, no hace nada.
            reviewingOnlineOrderId = nil
            SocketService.shared.emitOnlineOrderRelease(orderId: orderId)
        }
        stopOnlineOrderSound()
        incomingOnlineOrder = nil
        LocalNotificationManager.shared.clearPendingOnlineOrder()
    }

    func acceptOnlineOrder(estimatedReadyMinutes: Int? = nil) {
        guard let order = incomingOnlineOrder else { return }
        Task {
            do {
                // La comanda la imprime el api-server al aceptar (printKitchenComanda).
                // El iPad ya NO imprime su propia copia: salía doble, y la suya no
                // sabe qué incluidos son bebida (las metía en el ticket de cocina).
                try await APIService.shared.acceptOnlineOrder(orderId: order.id, estimatedReadyMinutes: estimatedReadyMinutes)
                showToast("Pedido aceptado — enviado a cocina")
            } catch {
                showToast("Error al aceptar el pedido", isError: true)
            }
            dismissOnlineOrder()
            await refreshOrderFromSocket()
        }
    }


    func rejectOnlineOrder(reason: String) {
        guard let order = incomingOnlineOrder else { return }
        Task {
            do {
                // El backend distingue "no se cobró nada" (caso normal, cuando
                // se rechaza antes de capturar el pago) de "se reembolsó" (si
                // ya se había cobrado) — mostramos exactamente lo que dice.
                let message = try await APIService.shared.rejectOnlineOrder(orderId: order.id, reason: reason)
                showToast(message)
            } catch {
                let message = (error as? APIError)?.errorDescription ?? "Error al rechazar el pedido"
                showToast(message, isError: true)
            }
            dismissOnlineOrder()
        }
    }

    /// Envía a cocina los items no enviados. Si se pasa `course` (coursing),
    /// solo dispara ese Tiempo; los demás tiempos quedan pendientes.
    /// Marca como enviados los items del carrito que cumplen `shouldClaim` y les
    /// asigna el id del servidor. Cada id se reparte UNA sola vez: emparejar solo
    /// por productId hacía que dos líneas del mismo producto (p. ej. Americano
    /// Frío y Americano Caliente) se quedaran con el MISMO itemId — y de ahí en
    /// adelante anular, marcar entregado o cambiar cantidad apuntaba al item
    /// equivocado. El nombre ya trae la variante, así que se prefiere como desempate.
    private func claimServerItems(_ serverItems: [OrderItem], orderId: String, where shouldClaim: (CartItem) -> Bool) {
        var claimedItemIds = Set(cart.compactMap { $0.itemId })
        for i in cart.indices {
            guard shouldClaim(cart[i]) else { continue }
            cart[i].sentToKitchen = true
            cart[i].orderId = orderId
            guard cart[i].itemId == nil else { continue }
            let unclaimed = serverItems.filter { !claimedItemIds.contains($0.id) && $0.productId == cart[i].productId }
            if let match = unclaimed.first(where: { $0.productName == cart[i].productName }) ?? unclaimed.first {
                cart[i].itemId = match.id
                claimedItemIds.insert(match.id)
            }
        }
    }

    func handleSendToKitchen(course: Int? = nil) {
        guard !submitting else {
            print("⚠️ handleSendToKitchen: already submitting, ignoring")
            return
        }
        // Otro iPad está cobrando esta cuenta: lo que se mande ahora no entraría
        // en ese cobro (saldría a cocina sin cobrarse).
        if let payer = currentOrderPayingBy {
            showToast("\(payer) está cobrando esta cuenta. Espera a que termine para mandar más.", isError: true)
            return
        }

        // Modo Práctica es la única excepción: por diseño nunca toca caja
        // (no se cobra, no aparece en corte), así que no tiene sentido
        // bloquearlo por esto.
        // El estado local de la caja puede estar viejo (evento de socket
        // perdido, timeout): antes de negar, se pregunta al servidor. Si no hay
        // red para saberlo, se manda igual — el servidor también exige caja
        // abierta (409) y ese error sí se muestra.
        if !cashRegisterOpen && !isPracticeMode {
            submitting = true
            Task {
                let live = await refreshCashRegisterSilently()
                submitting = false
                if live == false {
                    showToast("Caja cerrada. Abre la caja para poder comandar.", isError: true)
                } else {
                    performSendToKitchen(course: course)
                }
            }
            return
        }
        performSendToKitchen(course: course)
    }

    private func performSendToKitchen(course: Int?) {

        let unsentItems = cart.filter { !$0.sentToKitchen && (course == nil || $0.course == course) }
        guard !unsentItems.isEmpty else { return }
        
        print("🔥 handleSendToKitchen: currentOrderId=\(currentOrderId ?? "nil"), selectedTable=\(selectedTable?.id ?? "nil"), items=\(unsentItems.count)")
        
        submitting = true
        isSyncingCartToServer = true
        Task {
            defer { isSyncingCartToServer = false }
            do {
                // Primera ronda desde aquí, pero otro iPad pudo abrir la cuenta de
                // esta mesa mientras tanto (aviso de socket perdido/tardío): se
                // suma a esa cuenta en vez de crear una SEGUNDA en la misma mesa.
                // Una consulta solo en la primera ronda; práctica no (la mesa
                // PRACTICA la comparten todos a propósito).
                var joinedExistingOrder = false
                if currentOrderId == nil, !isPracticeMode, !isEmployeeOrder, tableTickets == nil,
                   let table = selectedTable,
                   let live = try? await APIService.shared.fetchOrdersByTable(tableId: table.id),
                   let existing = live.first(where: {
                       $0.paymentStatus != "paid" && !["completed", "cancelled"].contains($0.status) && $0.splitGroupId == nil
                   }) {
                    currentOrderId = existing.id
                    currentOrderNumber = existing.orderNumber
                    joinedExistingOrder = true
                }

                if let orderId = currentOrderId {
                    // Add items to existing order
                    let itemDicts = itemDicts(for: unsentItems)
                    let updated = try await APIService.shared.addItemsToOrder(orderId: orderId, items: itemDicts)
                    
                    // Send to kitchen (mark as preparing)
                    try await APIService.shared.sendToKitchen(
                        orderId: orderId,
                        employeeId: employeeId,
                        itemNames: unsentItems.map { $0.productName },
                        itemCount: unsentItems.count,
                        course: course
                    )
                    
                    // Mark only the items just sent (respeta el filtro de tiempo).
                    claimServerItems(updated.items ?? [], orderId: orderId) { item in
                        !item.sentToKitchen && (course == nil || item.course == course)
                    }
                    
                    if let index = tableTickets?.firstIndex(where: { $0.id == orderId }) {
                        tableTickets?[index] = updated
                    }

                    // Comanda: la imprime el api-server en POST /orders/:id/items.
                } else {
                    // Create new order
                    print("🔥 Creating NEW order - tableId=\(selectedTable?.id ?? "nil")")
                    print("🔥 selectedTable object: \(String(describing: selectedTable))")
                    print("🔥 isEmployeeOrder: \(isEmployeeOrder), isHomeDelivery: \(isHomeDelivery)")
                    let itemDicts = itemDicts(for: unsentItems)
                    var body: [String: Any] = [
                        "items": itemDicts,
                        "status": "preparing",
                        "employeeId": employeeId ?? "",
                        "orderType": "dine_in"
                    ]
                    if let table = selectedTable {
                        body["tableId"] = table.id
                        print("✅ tableId agregado al body: \(table.id)")
                    } else {
                        print("❌❌❌ selectedTable is nil - order will be takeaway!")
                    }
                    if !customerName.isEmpty {
                        let nameToSend = isHomeDelivery ? "\(customerName) [ENVIO]" : customerName
                        body["customerName"] = nameToSend
                    }
                    if let loyaltyId = loyaltyCard?.id { body["loyaltyCardId"] = loyaltyId }
                    body["guestCount"] = guestCount
                    if isEmployeeOrder { body["source"] = "employee" }
                    if isEmployeeOrder, let empId = selectedEmployee?.id { body["userId"] = empId }
                    if isPracticeMode { body["isPractice"] = true }

                    let order = try await APIService.shared.createOrder(body: body)
                    currentOrderId = order.id
                    currentOrderNumber = order.orderNumber

                    if let table = selectedTable {
                        try? await APIService.shared.updateTableStatus(tableId: table.id, status: "occupied")
                    }
                    
                    claimServerItems(order.items ?? [], orderId: order.id) { item in
                        !item.sentToKitchen && (course == nil || item.course == course)
                    }

                    // Comanda: la imprime el api-server en POST /api/orders.
                }

                let scopeLabel = course.map { "Tiempo \($0)" } ?? "cocina"
                showToast("Enviado a \(scopeLabel) (\(unsentItems.count) items)")
                clearActiveDraft()
                if joinedExistingOrder {
                    // Trae lo que el otro iPad ya había mandado a esta cuenta.
                    Task {
                        try? await Task.sleep(nanoseconds: 300_000_000)
                        await self.refreshOrderFromSocket()
                    }
                }
            } catch let error as APIError where error == .offlineQueued {
                // Offline: items are queued for sync, mark local state (respeta tiempo)
                for i in cart.indices {
                    if !cart[i].sentToKitchen && (course == nil || cart[i].course == course) {
                        cart[i].sentToKitchen = true
                    }
                }
                showToast("📴 Guardado offline — se enviará a cocina automáticamente")
                clearActiveDraft()
            } catch APIError.orderClosed {
                // Otro iPad cobró/canceló la cuenta mientras esta la tenía abierta.
                handleOrderClosedElsewhere(
                    message: "Esa cuenta ya se cerró en otro iPad. Lo que no habías mandado sigue aquí: mándalo de nuevo para abrir cuenta nueva."
                )
            } catch APIError.badRequest(let message) where message.hasPrefix("Caja cerrada") {
                cashRegisterOpen = false
                showToast(message, isError: true)
            } catch {
                print("❌ [handleSendToKitchen] ERROR: \(error)")
                print("❌ [handleSendToKitchen] ERROR localized: \(error.localizedDescription)")
                showToast("Error enviando a cocina", isError: true)
            }
            submitting = false
        }
    }
    
    // MARK: - Customer Display Emit
    
    func emitCustomerDisplayState(mode: String = "active", force: Bool = false) {
        guard force || selectedTable == nil else { return } // Only for takeout/delivery
        let items: [[String: Any]] = cart.map { item in
            [
                "name": item.productName,
                "qty": item.quantity,
                "unitPrice": item.unitPrice,
                "total": item.total,
                "modifiers": item.modifierSummary
            ]
        }
       
        let orderTypeLabel = selectedTable.map { "Mesa \($0.number)" } ?? (isHomeDelivery ? "Domicilio" : "Para llevar")
        var payload: [String: Any] = [
            "mode": mode,
            "customerName": customerName,
            "orderNumber": currentOrderNumber.map { String($0) } ?? "",
            "orderType": orderTypeLabel,
            "items": items,
            "subtotal": cartTotalWithDiscount,
            "total": mode == "payment" ? totalWithTip : cartTotalWithDiscount
        ]
        if mode == "payment" {
            let method = paymentMethod ?? "cash"
            payload["paymentMethod"] = method
            payload["tipAmount"] = tipAmount
            payload["tipPercentage"] = tipPercentage
            payload["showCustomTip"] = showCustomTip
            if method == "transfer" {
                let freshConfig = POSConfig.load()
                payload["bankCLABE"] = freshConfig.bankCLABE
                payload["bankName"] = freshConfig.bankName
                payload["bankBank"] = freshConfig.bankBank
                print("📤 [CD Emit] self.config - bank: '\(self.config.bankBank)', name: '\(self.config.bankName)', clabe: '\(self.config.bankCLABE)'")
                print("📤 [CD Emit] POSConfig.load() - bank: '\(freshConfig.bankBank)', name: '\(freshConfig.bankName)', clabe: '\(freshConfig.bankCLABE)'")
            } else {
                print("📤 [CD Emit] payment method: \(method) - no bank data")
            }
        }
        print("📤 [CD Emit] payload mode=\(mode), paymentStep=\(paymentStep)")
        socketService.emitCustomerDisplayUpdate(payload)
    }
    
    private func itemToDict(_ item: CartItem) -> [String: Any] {
        var dict: [String: Any] = [
            "productId": item.productId,
            "productName": item.productName,
            "quantity": item.quantity,
            "unitPrice": item.unitPrice,
            "seat": item.seat,
            "course": item.course
        ]
        if !item.notes.isEmpty { dict["notes"] = item.notes }
        if let v = item.frostingId { dict["frostingId"] = v }
        if let v = item.frostingName { dict["frostingName"] = v }
        if let v = item.dryToppingId { dict["dryToppingId"] = v }
        if let v = item.dryToppingName { dict["dryToppingName"] = v }
        if let v = item.extraId { dict["extraId"] = v }
        if let v = item.extraName { dict["extraName"] = v }
        if let v = item.customModifiers { dict["customModifiers"] = v }
        if item.isGuest { dict["isGuest"] = true }
        if item.isGuest && item.isLoyaltyReward { dict["loyaltyReward"] = true }
        if item.deliveredToTable { dict["deliveredToTable"] = true }
        // Persist promo state so a promo that spans items across kitchen sends
        // (e.g. 2x1 where one unit was already sent) survives reload and can be
        // re-evaluated over the full cart.
        if let v = item.promotionId { dict["promotionId"] = v }
        if let v = item.promotionName { dict["promotionName"] = v }
        if let v = item.originalPrice { dict["originalPrice"] = v }
        if let v = item.promotionDiscount { dict["promotionDiscount"] = v }
        return dict
    }

    private func itemDicts(for items: [CartItem]) -> [[String: Any]] {
        let parentIndices = Dictionary(items.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        var childIndicesByParentId: [UUID: [Int]] = [:]
        for (index, item) in items.enumerated() {
            if let parentId = item.parentLocalId {
                childIndicesByParentId[parentId, default: []].append(index)
            }
        }
        var result = items.map(itemToDict)

        for (itemIndex, item) in items.enumerated() {
            var dict = result[itemIndex]
            if let parentId = item.parentLocalId, let parentIndex = parentIndices[parentId] {
                dict["parentIndex"] = parentIndex
            }
            if let selections = item.flowSelections {
                let childIndices = childIndicesByParentId[item.id] ?? []
                for selection in selections {
                    var payload: [String: Any] = [
                        "flowId": selection.flowId,
                        "nodeId": selection.nodeId,
                        "optionId": selection.optionId,
                        "nodeTitle": selection.nodeTitle,
                        "optionLabel": selection.optionLabel,
                        "priceDelta": selection.priceDelta,
                        "sortOrder": selection.sortOrder
                    ]
                    if let productId = selection.refProductId { payload["refProductId"] = productId }
                    if let variant = selection.refVariantName { payload["refVariantName"] = variant }
                    if let price = selection.refListPrice { payload["refListPrice"] = price }
                    if selection.ownerChildItemIndex == nil,
                       let offset = selection.childItemIndex,
                       childIndices.indices.contains(offset) {
                        // The engine indexes only its children; this adapter owns
                        // the full request array and knows each child's absolute index.
                        payload["childIndex"] = childIndices[offset]
                    }

                    if let childOffset = selection.ownerChildItemIndex,
                       childIndices.indices.contains(childOffset) {
                        // A materialized child subflow belongs to the child itself.
                        // Its persisted selection must not carry childIndex, because
                        // it is no longer a selection record on the parent.
                        let targetIndex = childIndices[childOffset]
                        var targetSelections = result[targetIndex]["selections"] as? [[String: Any]] ?? []
                        targetSelections.append(payload)
                        result[targetIndex]["selections"] = targetSelections
                    } else {
                        var itemSelections = dict["selections"] as? [[String: Any]] ?? []
                        itemSelections.append(payload)
                        dict["selections"] = itemSelections
                    }
                }
            }
            result[itemIndex] = dict
        }
        return result
    }
    
    /// Parses an item's `customModifiers` JSON into `{name, price}` entries for display on
    /// customer-facing tickets (only priced modifiers — frosting/topping have no price and
    /// aren't stored in this JSON to begin with).
    private func parseModifiersForTicket(_ customModifiers: String?) -> [[String: Any]] {
        guard let cm = customModifiers,
              let data = cm.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        var mods: [[String: Any]] = []
        for (_, value) in json {
            if let stepData = value as? [String: Any],
               let options = stepData["options"] as? [[String: Any]] {
                for opt in options {
                    guard let name = opt["name"] as? String else { continue }
                    let price = (opt["price"] as? String).flatMap { Double($0) } ?? (opt["price"] as? Double) ?? 0
                    if price > 0 {
                        mods.append(["name": name, "price": String(format: "%.2f", price)])
                    }
                }
            }
        }
        return mods
    }

    
    // MARK: - Checkout / Payment
    
    func handleCheckout() {
        if let payer = currentOrderPayingBy {
            showToast("\(payer) ya está cobrando esta cuenta en otro iPad.", isError: true)
            return
        }
        guard !cart.isEmpty else {
            showToast("El carrito está vacío", isError: true)
            return
        }
        guard employeeId != nil else {
            showToast("No hay empleado autenticado", isError: true)
            return
        }
        guard selectedTable != nil || !customerName.isEmpty else {
            showToast("No hay mesa ni cliente seleccionado", isError: true)
            return
        }
        
        if let orderId = currentOrderId {
            // Existing order — add unsent items then go to payment
            let unsentItems = cart.filter { !$0.sentToKitchen && $0.itemId == nil }
            if !unsentItems.isEmpty {
                isSyncingCartToServer = true
                Task {
                    defer { isSyncingCartToServer = false }
                    let itemDicts = itemDicts(for: unsentItems)
                    let updated = try? await APIService.shared.addItemsToOrder(orderId: orderId, items: itemDicts)
                    claimServerItems(updated?.items ?? [], orderId: orderId) { item in
                        !item.sentToKitchen && item.itemId == nil
                    }
                    
                    paymentStep = "payment"
                    showingPayment = true
                }
            } else {
                paymentStep = "payment"
                showingPayment = true
            }
            return
        }
        
        // No order exists — create one
        submitting = true
        Task {
            do {
                let itemDicts = itemDicts(for: cart)
                var body: [String: Any] = [
                    "items": itemDicts,
                    "employeeId": employeeId ?? "",
                    "paymentStatus": "pending"
                ]
                if let table = selectedTable { body["tableId"] = table.id }
                if !customerName.isEmpty { body["customerName"] = customerName }
                if let loyaltyId = loyaltyCard?.id { body["loyaltyCardId"] = loyaltyId }
                
                let order = try await APIService.shared.createOrder(body: body)
                currentOrderId = order.id
                currentOrderNumber = order.orderNumber

                if let table = selectedTable {
                    try? await APIService.shared.updateTableStatus(tableId: table.id, status: "occupied")
                }
                
                for i in cart.indices {
                    cart[i].orderId = order.id
                    cart[i].sentToKitchen = true
                }
                
                paymentStep = "payment"
                showingPayment = true
            } catch let error as APIError where error == .offlineQueued {
                // Offline: order queued for sync
                paymentStep = "payment"
                showingPayment = true
                showToast("📴 Orden guardada offline — se sincronizará automáticamente")
            } catch {
                showToast("Error creando orden", isError: true)
            }
            submitting = false
        }
    }
    
    // MARK: - Payment Methods
    
    func handlePayCash() {
        guard let orderId = currentOrderId else { return }
        processing = true
        Task {
            do {
                try await APIService.shared.payOrder(orderId: orderId, body: [
                    "paymentMethod": "cash",
                    "loyaltyCardId": loyaltyCard?.id ?? "",
                    "loyaltyStamps": 1,
                    "employeeId": employeeId ?? "",
                    "tip": tipWithDelivery,
                    "tipPaymentMethod": tipPaymentMethod ?? "cash",
                    "subtotal": cartTotalWithDiscount,
                    "discount": totalDiscount,
                    "discountName": selectedDiscount?.name ?? "Descuento",
                    "discountId": selectedDiscount?.id ?? ""
                ])
                paymentCompleted = true
                await handlePrint(paymentMethod: "cash", openDrawer: true)
                showToast("Pago en efectivo registrado")
            } catch {
                showToast("Error procesando pago", isError: true)
            }
            processing = false
        }
    }
    
    func handlePayTransfer() {
        guard let orderId = currentOrderId else { return }
        processing = true
        Task {
            do {
                try await APIService.shared.payOrder(orderId: orderId, body: [
                    "paymentMethod": "transfer",
                    "loyaltyCardId": loyaltyCard?.id ?? "",
                    "loyaltyStamps": 1,
                    "employeeId": employeeId ?? "",
                    "tip": tipWithDelivery,
                    "tipPaymentMethod": tipPaymentMethod ?? "transfer",
                    "subtotal": cartTotalWithDiscount,
                    "discount": totalDiscount,
                    "discountName": selectedDiscount?.name ?? "Descuento",
                    "discountId": selectedDiscount?.id ?? ""
                ])
                paymentCompleted = true
                await handlePrint(paymentMethod: "transfer")
                showToast("Pago por transferencia registrado")
            } catch {
                showToast("Error procesando pago", isError: true)
            }
            processing = false
        }
    }
    
    func handlePayTerminal() {
        guard let orderId = currentOrderId else { return }
        processing = true
        Task {
            do {
                try await APIService.shared.payOrder(orderId: orderId, body: [
                    "paymentMethod": "terminal_mercadopago",
                    "loyaltyCardId": loyaltyCard?.id ?? "",
                    "loyaltyStamps": 1,
                    "employeeId": employeeId ?? "",
                    "tip": tipWithDelivery,
                    "tipPaymentMethod": tipPaymentMethod ?? "terminal_mercadopago",
                    "subtotal": cartTotalWithDiscount,
                    "discount": totalDiscount,
                    "discountName": selectedDiscount?.name ?? "Descuento",
                    "discountId": selectedDiscount?.id ?? ""
                ])
                paymentCompleted = true
                await handlePrint(paymentMethod: "card")
                showToast("Pago con tarjeta registrado")
            } catch {
                showToast("Error procesando pago", isError: true)
            }
            processing = false
        }
    }
    
    func handleDeliverToDriver() {
        guard let orderId = currentOrderId else { return }
        processing = true
        Task {
            do {
                let subtotal = cart.reduce(0.0) { sum, item in
                    let basePrice = item.originalPrice ?? item.unitPrice
                    let promoDiscount = item.promotionDiscount ?? 0
                    return sum + (basePrice * Double(item.quantity) - promoDiscount)
                }
                try await APIService.shared.payOrder(orderId: orderId, body: [
                    "paymentMethod": "platform_delivery",
                    "subtotal": cartTotalWithDiscount,
                    "tip": 0,
                    "employeeId": employeeId ?? "",
                    "discount": totalDiscount,
                    "discountName": selectedDiscount?.name ?? "Descuento",
                    "discountId": selectedDiscount?.id ?? ""
                ])
                await handlePrint()
                showToast("Orden entregada a repartidor")
                paymentCompleted = true
                handleConfirmOrder()
            } catch {
                showToast("Error entregando orden", isError: true)
            }
            processing = false
        }
    }
    
    // MARK: - Dividir la cuenta en tickets

    /// Lo que se puede asignar: los incluidos de un paquete van con su platillo.
    var splittableItems: [CartItem] {
        let ids = Set(cart.map(\.id))
        return cart.filter { item in !(item.parentLocalId.map { ids.contains($0) } ?? false) }
    }

    func packageChildren(of item: CartItem) -> [CartItem] {
        cart.filter { $0.parentLocalId == item.id }
    }

    func splitKey(_ item: CartItem) -> String { item.itemId ?? item.id.uuidString }

    func splitUnitTotal(_ item: CartItem) -> Double {
        guard item.quantity > 0, !item.isGuest else { return 0 }
        return item.netTotal / Double(item.quantity)
    }

    func splitAssigned(_ item: CartItem, to ticket: Int) -> Int {
        itemAssignments[ticket]?[splitKey(item)] ?? 0
    }

    func splitRemaining(_ item: CartItem) -> Int {
        max(0, item.quantity - itemAssignments.values.reduce(0) { $0 + ($1[splitKey(item)] ?? 0) })
    }

    func splitTicketTotal(_ ticket: Int) -> Double {
        splittableItems.reduce(0) { $0 + splitUnitTotal($1) * Double(splitAssigned($1, to: ticket)) }
    }

    func splitTicketUnits(_ ticket: Int) -> Int {
        splittableItems.reduce(0) { $0 + splitAssigned($1, to: ticket) }
    }

    var splitUnassignedUnits: Int { splittableItems.reduce(0) { $0 + splitRemaining($1) } }
    var splitUnassignedTotal: Double {
        splittableItems.reduce(0) { $0 + splitUnitTotal($1) * Double(splitRemaining($1)) }
    }

    /// Tickets con algo asignado.
    var splitFilledTickets: [Int] { (0..<splitTicketCount).filter { splitTicketUnits($0) > 0 } }

    /// En cuántas cuentas queda la mesa, contando lo que no se asignó.
    var splitResultCount: Int { splitFilledTickets.count + (splitUnassignedUnits > 0 ? 1 : 0) }

    var canSplitBill: Bool {
        selectedTable != nil && splittableItems.reduce(0) { $0 + $1.quantity } > 1
    }

    /// Entra a dividir con lo que ya está marcado por asiento.
    func beginSplitBill() {
        splitTicketCount = min(max(2, guestCount), 12)
        currentPersonIndex = 0
        splitBySeat()
        paymentStep = "split-assign"
    }

    func splitBySeat() {
        var assignments: [Int: [String: Int]] = [:]
        for item in splittableItems where item.seat.hasPrefix("A") {
            guard let seat = Int(item.seat.dropFirst()), seat >= 1 else { continue }
            splitTicketCount = max(splitTicketCount, seat)
            assignments[seat - 1, default: [:]][splitKey(item)] = item.quantity
        }
        itemAssignments = assignments
    }

    func setSplitAssigned(_ item: CartItem, to ticket: Int, quantity: Int) {
        let limit = splitAssigned(item, to: ticket) + splitRemaining(item)
        let value = min(max(0, quantity), limit)
        itemAssignments[ticket, default: [:]][splitKey(item)] = value > 0 ? value : nil
    }

    /// Completo en otro(s) ticket(s): bloqueado aquí hasta confirmar el cambio.
    func isSplitItemLocked(_ item: CartItem, in ticket: Int) -> Bool {
        splitRemaining(item) == 0 && splitAssigned(item, to: ticket) == 0
    }

    /// "Ticket 1" / "Ticket 1 y Ticket 2": dónde está asignado, fuera de `ticket`.
    func splitLocationLabel(_ item: CartItem, excluding ticket: Int) -> String {
        (0..<splitTicketCount)
            .filter { $0 != ticket && splitAssigned(item, to: $0) > 0 }
            .map { "Ticket \($0 + 1)" }
            .formatted(.list(type: .and).locale(Locale(identifier: "es_MX")))
    }

    /// Pasa el renglón completo a `ticket`, quitándolo de donde estuviera.
    func moveSplitItem(_ item: CartItem, to ticket: Int) {
        for other in itemAssignments.keys { itemAssignments[other]?[splitKey(item)] = nil }
        setSplitAssigned(item, to: ticket, quantity: item.quantity)
    }

    /// Quita un ticket aún no creado; lo que tenía vuelve a "sin asignar".
    func removeSplitTicket(_ ticket: Int) {
        guard splitTicketCount > 2, ticket < splitTicketCount else { return }
        var assignments: [Int: [String: Int]] = [:]
        for (index, items) in itemAssignments where index != ticket {
            assignments[index > ticket ? index - 1 : index] = items
        }
        itemAssignments = assignments
        splitTicketCount -= 1
        if currentPersonIndex > ticket || currentPersonIndex >= splitTicketCount { currentPersonIndex -= 1 }
    }

    /// Un toque: lo libre va al ticket activo; si ya está aquí, se quita. Lo que
    /// está en otro ticket no se mueve con un toque (`moveSplitItem`, con aviso).
    func toggleSplitItem(_ item: CartItem) {
        let ticket = currentPersonIndex
        let remaining = splitRemaining(item)
        if remaining > 0 {
            setSplitAssigned(item, to: ticket, quantity: splitAssigned(item, to: ticket) + remaining)
        } else if splitAssigned(item, to: ticket) > 0 {
            setSplitAssigned(item, to: ticket, quantity: 0)
        }
    }

    /// Convierte las asignaciones en tickets/órdenes, que se cobran después con
    /// el flujo normal de pago. Si no sobra nada, el primer ticket se queda en la
    /// orden original (conserva número, pase de lealtad e historial) en vez de
    /// vaciarla y cancelarla.
    func handleCreateSplitTickets() {
        guard let orderId = currentOrderId, let table = selectedTable, !confirmingOrder else { return }

        let items = splittableItems
        guard items.allSatisfy({ $0.itemId != nil }) else {
            showToast("Hay platillos sin guardar. Sal de la mesa, vuelve a entrar e inténtalo de nuevo.", isError: true)
            return
        }
        let resultCount = splitResultCount
        guard resultCount > 1 else {
            showToast("Reparte los platillos en al menos dos tickets", isError: true)
            return
        }
        var groups: [[(orderItemId: String, quantity: Int)]] = splitFilledTickets.map { ticket in
            items.compactMap { item in
                let quantity = splitAssigned(item, to: ticket)
                guard quantity > 0, let itemId = item.itemId else { return nil }
                return (orderItemId: itemId, quantity: quantity)
            }
        }
        if splitUnassignedUnits == 0 { groups.removeFirst() }

        confirmingOrder = true
        isSyncingCartToServer = true
        Task {
            do {
                try await APIService.shared.createSplitTickets(orderId: orderId, groups: groups)
                let orders = try? await APIService.shared.fetchOrdersByTable(tableId: table.id)
                isSyncingCartToServer = false
                confirmingOrder = false
                guard selectedTable?.id == table.id else { return }
                resetPaymentState()
                clearTableTickets()
                showToast("Cuenta dividida en \(resultCount) tickets")
                if let orders {
                    syncTableTickets(orders.filter { $0.paymentStatus != "paid" && $0.status != "completed" })
                } else {
                    // Ya se dividió, pero no pudimos leerla: no dejar la cuenta vieja para cobrar.
                    cart = []
                    currentOrderId = nil
                    currentScreen = .tableSelection
                }
            } catch {
                isSyncingCartToServer = false
                confirmingOrder = false
                let message = (error as? APIError)?.errorDescription ?? "Error al dividir la cuenta en tickets"
                showToast(message, isError: true)
            }
        }
    }

    // MARK: - Web order status (listo / en camino) — dispara WhatsApp al cliente

    /// Marca el pedido web actual como "ready" o "delivered" (en camino). El
    /// api-server manda el WhatsApp correspondiente al recibir el cambio.
    ///
    /// Con captura manual de Stripe, "ready" es el momento en que el backend
    /// cobra la tarjeta de verdad (recoger: ya está listo; domicilio: antes
    /// de "en camino") — justo ahí se imprime el mismo ticket de pago que se
    /// imprime al completar el pago de una orden normal. Si el backend
    /// rechaza la captura (tarjeta declinada, autorización expirada, etc.)
    /// responde con error y el pedido NO se marca listo — no hay que tratar
    /// eso como éxito.
    func handleMarkWebOrderStatus(_ status: String) {
        guard let orderId = currentOrderId else { return }
        Task {
            do {
                try await APIService.shared.updateOrderStatus(orderId: orderId, status: status)
                currentOrderStatus = status
                if status == "ready" {
                    currentOrderPaymentStatus = "paid"
                    await handlePrint(paymentMethod: "online")
                    showToast("Pedido marcado como listo — cobro capturado")
                } else {
                    showToast("Pedido marcado en camino")
                }
            } catch {
                let message = (error as? APIError)?.errorDescription ?? "Error al actualizar el pedido"
                showToast(message, isError: true)
            }
        }
    }

    // MARK: - Confirmar / Rechazar pedido en línea desde el cart

    /// Cuando un pedido en línea `pending` se abrió en el cart (p.ej. porque la
    /// pantalla verde nunca salió), el botón grande deja de ser "Marcar listo"
    /// y ofrece Confirmar / Rechazar — misma acción que la pantalla verde pero
    /// operando sobre `currentOrderId`.
    func confirmOnlineOrderFromCart() {
        guard let orderId = currentOrderId else { return }
        processing = true
        Task {
            do {
                let minutes = try? await APIService.shared.fetchOnlineOrderEtaSuggestion(
                    deliveryType: currentOrderAddress != nil ? "delivery" : "pickup"
                )
                try await APIService.shared.acceptOnlineOrder(orderId: orderId, estimatedReadyMinutes: minutes)
                // Si la pantalla verde estaba mostrando este mismo pedido, ciérrala.
                if incomingOnlineOrder?.id == orderId { dismissOnlineOrder() }
                LocalNotificationManager.shared.clearPendingOnlineOrder()
                showToast("Pedido confirmado — enviado a cocina")
                cart = []
                currentOrderId = nil
                currentOrderNumber = nil
                resetPaymentState()
                selectedTable = nil
                currentScreen = .tableSelection
                await refreshReadyItemsAndDelivery()
            } catch {
                let message = (error as? APIError)?.errorDescription ?? "Error al confirmar el pedido"
                showToast(message, isError: true)
            }
            processing = false
        }
    }

    func rejectOnlineOrderFromCart(reason: String) {
        guard let orderId = currentOrderId else { return }
        processing = true
        Task {
            do {
                let message = try await APIService.shared.rejectOnlineOrder(orderId: orderId, reason: reason)
                if incomingOnlineOrder?.id == orderId { dismissOnlineOrder() }
                LocalNotificationManager.shared.clearPendingOnlineOrder()
                showToast(message)
                cart = []
                currentOrderId = nil
                currentOrderNumber = nil
                resetPaymentState()
                selectedTable = nil
                currentScreen = .tableSelection
                await refreshReadyItemsAndDelivery()
            } catch {
                let message = (error as? APIError)?.errorDescription ?? "Error al rechazar el pedido"
                showToast(message, isError: true)
            }
            processing = false
        }
    }

    // MARK: - Finalize Takeout Order

    func handleFinalizeOrder() {
        guard let orderId = currentOrderId else { return }
        processing = true
        Task {
            do {
                try await APIService.shared.completeOrder(orderId: orderId)
                showToast("Orden finalizada")
                cart = []
                currentOrderId = nil
                currentOrderNumber = nil
                currentOrderPaymentStatus = nil
                selectedTable = nil
                currentScreen = .tableSelection
                emitCustomerDisplayState(mode: "idle")
            } catch {
                showToast("Error finalizando orden", isError: true)
            }
            processing = false
        }
    }
    
    // MARK: - Print Ticket
    
    /// Renglones del ticket de cuenta en el orden del carrito, con cada incluido
    /// justo debajo de su paquete (`isPackageChild` + `parentName`: el
    /// print-server lo dibuja con "»"). Junta iguales (3x 7up), pero un paquete
    /// y sus incluidos nunca se juntan con otro: cada paquete es su bloque.
    private func ticketLines(for items: [CartItem]) -> (lines: [[String: Any]], subtotal: Double, promotionDiscount: Double) {
        let ids = Set(items.map(\.id))
        let isChild: (CartItem) -> Bool = { item in item.parentLocalId.map { ids.contains($0) } ?? false }
        var ordered: [(item: CartItem, parent: CartItem?)] = []
        for item in items where !isChild(item) {
            ordered.append((item, nil))
            for child in items where child.parentLocalId == item.id {
                ordered.append((child, item))
            }
        }

        var keys: [String] = []
        var lines: [String: TicketItem] = [:]
        var parentNames: [String: String] = [:]
        for (item, parent) in ordered {
            let hasChildren = items.contains { $0.parentLocalId == item.id }
            // productName va en la llave porque trae la variante: sin él, dos
            // variantes con el mismo precio se juntaban en una línea.
            let key = parent != nil || hasChildren
                ? item.id.uuidString
                : "\(item.productId)-\(item.productName)-\(item.unitPrice)-\(item.promotionId ?? "none")-\(item.customModifiers ?? "")-\(item.isGuest)"
            if var existing = lines[key] {
                existing.qty += item.quantity
                existing.total = Double(existing.qty) * (existing.originalPrice ?? existing.price)
                if let pd = item.promotionDiscount {
                    existing.promotionDiscount = (existing.promotionDiscount ?? 0) + pd
                }
                lines[key] = existing
            } else {
                keys.append(key)
                if let parent { parentNames[key] = parent.productName }
                lines[key] = TicketItem(
                    name: item.productName,
                    qty: item.quantity,
                    price: item.unitPrice,
                    total: Double(item.quantity) * (item.originalPrice ?? item.unitPrice),
                    promotionName: item.promotionName,
                    promotionDiscount: item.promotionDiscount,
                    originalPrice: item.originalPrice,
                    isGuest: item.isGuest,
                    customModifiers: item.customModifiers
                )
            }
        }

        let billable = lines.values.filter { !($0.isGuest ?? false) }
        let subtotal = billable.reduce(0.0) { $0 + ($1.originalPrice ?? $1.price) * Double($1.qty) }
        let promotionDiscount = billable.reduce(0.0) { $0 + ($1.promotionDiscount ?? 0) }

        let dicts: [[String: Any]] = keys.compactMap { key in
            guard let item = lines[key] else { return nil }
            let isGuestItem = item.isGuest ?? false
            let originalTotal = isGuestItem ? 0 : Int((item.originalPrice ?? item.price) * Double(item.qty))
            let mods = parseModifiersForTicket(item.customModifiers)
            let modsUnitTotal = mods.reduce(0.0) { $0 + (Double($1["price"] as? String ?? "0") ?? 0) }
            let baseTotal = isGuestItem ? 0 : originalTotal - Int(modsUnitTotal * Double(item.qty))
            var dict: [String: Any] = [
                "name": item.name,
                "qty": item.qty,
                "total": baseTotal
            ]
            if let pn = item.promotionName { dict["promotionName"] = pn }
            if let pd = item.promotionDiscount, pd > 0 {
                dict["promotionDiscount"] = pd
                // El print-server marca el renglón "GRATIS" en vez de "-$35".
                if !isGuestItem, pd + 0.005 >= (item.originalPrice ?? item.price) * Double(item.qty) {
                    dict["promotionFree"] = true
                }
            }
            if isGuestItem { dict["isGuest"] = true }
            if !mods.isEmpty { dict["modifiers"] = mods }
            if let parentName = parentNames[key] {
                dict["isPackageChild"] = true
                dict["parentName"] = parentName
            }
            return dict
        }
        return (dicts, subtotal, promotionDiscount)
    }

    /// Encuesta de satisfacción pública (web, repo bruma-nextjs). El QR lleva el
    /// número de orden para ligar la respuesta; abajo se imprime la dirección limpia.
    static let surveyURL = "https://cocinabruma.com.mx/encuesta"

    /// `includeSurvey`: solo el botón de imprimir cuenta (iPad y Mobile). El
    /// ticket que sale al cobrar, el pre-ticket y el PDF no llevan el QR.
    func handlePrint(paymentMethod: String? = nil, openDrawer: Bool = false, includeSurvey: Bool = false) async {
        let sentItems = cart.filter { $0.sentToKitchen }
        let itemsToPrint = sentItems.isEmpty ? cart : sentItems
        print("🖨️ handlePrint called — sentItems=\(sentItems.count) totalCart=\(cart.count) itemsToPrint=\(itemsToPrint.count)")
        guard !itemsToPrint.isEmpty else { return }
        
        let ticket = ticketLines(for: itemsToPrint)
        let subtotal = ticket.subtotal
        let totalPromoDiscount = ticket.promotionDiscount
        
        let manualDiscountAmt = selectedDiscount != nil ? Int(flexibleDiscountAmount) : 0
        let discountData: [String: Any]? = manualDiscountAmt > 0 ? ["name": selectedDiscount?.name ?? "Descuento", "amount": manualDiscountAmt] : nil
        
        let subWithDiscount = subtotal - totalPromoDiscount - Double(manualDiscountAmt)
        let tip = showCustomTip ? (Double(customTip) ?? 0) : subWithDiscount * Double(tipPercentage) / 100
        let tipPlusDelivery = tip + deliveryFeeAmount
        let total = subWithDiscount + tipPlusDelivery
        
        await PrintService.shared.printTicket(
            customerName: customerName,
            orderNumber: currentOrderNumber.map { String($0) } ?? "?",
            // Una sola lista: el print-server imprime todo junto, y las llaves de
            // un diccionario por asiento llegaban en desorden.
            items: ["C": ticket.lines],
            subtotal: Int(subtotal),
            tip: Int(tipPlusDelivery),
            total: Int(total),
            tableNumber: selectedTable?.number ?? "",
            isDelivery: selectedTable == nil,
            discount: discountData,
            paymentMethod: paymentMethod,
            tipPaymentMethod: tipPaymentMethod,
            splitPayments: nil,
            deliveryFee: Int(deliveryFeeAmount),
            openDrawer: openDrawer,
            customerPhone: currentOrderPhone,
            deliveryAddress: currentOrderAddress,
            survey: includeSurvey ? [
                "url": currentOrderNumber.map { "\(Self.surveyURL)?o=\($0)" } ?? Self.surveyURL,
                "displayUrl": Self.surveyURL
            ] : nil,
            waiterName: employeeName,
            guestCount: selectedTable == nil ? nil : guestCount
        )
    }

    func handlePrintPreTicket() async {
        // Imprimir todos los items del carrito (incluso los no enviados a cocina)
        guard !cart.isEmpty else { return }
        
        let ticket = ticketLines(for: cart)
        let subtotal = ticket.subtotal
        let totalDiscount = ticket.promotionDiscount
        let preTicketTotal = subtotal - totalDiscount + deliveryFeeAmount
        
        await PrintService.shared.printTicket(
            customerName: customerName,
            orderNumber: "PRE-TICKET",
            items: ["C": ticket.lines],
            subtotal: Int(subtotal),
            tip: Int(deliveryFeeAmount),
            total: Int(preTicketTotal),
            tableNumber: selectedTable?.number ?? "",
            isDelivery: selectedTable == nil,
            discount: nil,
            paymentMethod: nil,
            deliveryFee: Int(deliveryFeeAmount),
            customerPhone: currentOrderPhone,
            deliveryAddress: currentOrderAddress,
            waiterName: employeeName,
            guestCount: selectedTable == nil ? nil : guestCount
        )
    }

    func handlePrintPreTicketPDF() async {
        // Generar PDF y compartir
        guard !cart.isEmpty else { return }
        
        let pdfData = generatePreTicketPDF()
        
        // Guardar PDF temporalmente
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("pre-ticket-\(Date().timeIntervalSince1970).pdf")
        
        do {
            try pdfData.write(to: tempURL)
            
            // Mostrar share sheet en el main thread
            await MainActor.run {
                let activityVC = UIActivityViewController(activityItems: [tempURL], applicationActivities: nil)
                
                // Para iPad - necesita popover
                if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
                   let window = windowScene.windows.first,
                   let rootVC = window.rootViewController {
                    
                    if let popover = activityVC.popoverPresentationController {
                        popover.sourceView = window
                        popover.sourceRect = CGRect(x: window.bounds.midX, y: window.bounds.midY, width: 0, height: 0)
                        popover.permittedArrowDirections = []
                    }
                    
                    rootVC.present(activityVC, animated: true)
                }
            }
        } catch {
            showToast("Error generando PDF", isError: true)
        }
    }
    
    private func generatePreTicketPDF() -> Data {
        let pdfMetaData = [
            kCGPDFContextCreator: "Bruma POS",
            kCGPDFContextTitle: "Pre-Ticket"
        ]
        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = pdfMetaData as [String: Any]
        
        // Tamaño de ticket térmico (80mm = ~227 puntos)
        let pageWidth: CGFloat = 227
        let pageHeight: CGFloat = 800  // Altura variable
        let pageRect = CGRect(x: 0, y: 0, width: pageWidth, height: pageHeight)
        
        let renderer = UIGraphicsPDFRenderer(bounds: pageRect, format: format)
        
        let data = renderer.pdfData { (context) in
            context.beginPage()
            
            let titleFont = UIFont.boldSystemFont(ofSize: 18)
            let largeFont = UIFont.boldSystemFont(ofSize: 14)
            let bodyFont = UIFont.systemFont(ofSize: 9)  // Más pequeño (era 10)
            let smallFont = UIFont.systemFont(ofSize: 7)  // Más pequeño (era 8)
            
            let margin: CGFloat = 10
            var yPosition: CGFloat = 10
            
            // Logo (si existe en el bundle)
            if let logoImage = UIImage(named: "logo") {
                let logoHeight: CGFloat = 120  // Doble de grande (era 60)
                let logoWidth = logoImage.size.width * (logoHeight / logoImage.size.height)
                let logoX = (pageWidth - logoWidth) / 2
                logoImage.draw(in: CGRect(x: logoX, y: yPosition, width: logoWidth, height: logoHeight))
                yPosition += logoHeight + 5
            } else {
                // Fallback: texto BRUMA
                let titleAttributes: [NSAttributedString.Key: Any] = [.font: titleFont]
                let title = "BRUMA"
                let titleSize = title.size(withAttributes: titleAttributes)
                title.draw(at: CGPoint(x: (pageWidth - titleSize.width) / 2, y: yPosition), withAttributes: titleAttributes)
                yPosition += titleSize.height + 5
            }
            
            // Dirección centrada
            let addressAttributes: [NSAttributedString.Key: Any] = [.font: smallFont]
            let address1 = "Av. Panamericana Casa B14"
            let address2 = "Col. Pedregal de Carrasco, CDMX"
            let addr1Size = address1.size(withAttributes: addressAttributes)
            let addr2Size = address2.size(withAttributes: addressAttributes)
            address1.draw(at: CGPoint(x: (pageWidth - addr1Size.width) / 2, y: yPosition), withAttributes: addressAttributes)
            yPosition += addr1Size.height + 2
            address2.draw(at: CGPoint(x: (pageWidth - addr2Size.width) / 2, y: yPosition), withAttributes: addressAttributes)
            yPosition += addr2Size.height + 10
            
            // Fecha y hora centrada
            let dateFormatter = DateFormatter()
            dateFormatter.dateFormat = "dd/MM/yyyy HH:mm"
            let dateStr = dateFormatter.string(from: Date())
            let dateSize = dateStr.size(withAttributes: addressAttributes)
            dateStr.draw(at: CGPoint(x: (pageWidth - dateSize.width) / 2, y: yPosition), withAttributes: addressAttributes)
            yPosition += dateSize.height + 10
            
            // Mesa/Para Llevar y # de Orden
            let labelAttributes: [NSAttributedString.Key: Any] = [.font: largeFont]
            let label = selectedTable != nil ? "MESA \(selectedTable!.number)" : "PARA LLEVAR"
            let orderNum = "#PRE"
            label.draw(at: CGPoint(x: margin, y: yPosition), withAttributes: labelAttributes)
            let orderSize = orderNum.size(withAttributes: labelAttributes)
            orderNum.draw(at: CGPoint(x: pageWidth - margin - orderSize.width, y: yPosition), withAttributes: labelAttributes)
            yPosition += 20
            
            // Línea separadora
            let linePath = UIBezierPath()
            linePath.move(to: CGPoint(x: margin, y: yPosition))
            linePath.addLine(to: CGPoint(x: pageWidth - margin, y: yPosition))
            UIColor.black.setStroke()
            linePath.lineWidth = 0.5
            linePath.stroke()
            yPosition += 8
            
            // Items grouped by promotion
            let itemAttributes: [NSAttributedString.Key: Any] = [.font: bodyFont]
            let promoAttributes: [NSAttributedString.Key: Any] = [.font: smallFont, .foregroundColor: UIColor.gray]
            let discountAttributes: [NSAttributedString.Key: Any] = [.font: smallFont, .foregroundColor: UIColor.red]
            var subtotal: Double = 0
            var totalDiscount: Double = 0
            
            for item in cart {
                let originalTotal = Double(item.quantity) * (item.originalPrice ?? item.unitPrice)
                let itemDiscount = item.promotionDiscount ?? 0
                
                subtotal += originalTotal
                totalDiscount += itemDiscount
                
                // Show item line with original price
                let qtyName = "\(item.quantity)x \(item.productName)"
                let price = formatCurrency(originalTotal)
                qtyName.draw(at: CGPoint(x: margin, y: yPosition), withAttributes: itemAttributes)
                let priceSize = price.size(withAttributes: itemAttributes)
                price.draw(at: CGPoint(x: pageWidth - margin - priceSize.width, y: yPosition), withAttributes: itemAttributes)
                yPosition += 15
                
                // Show promo name if applicable
                if item.promotionId != nil && item.promotionName != nil {
                    let promoLine = "  > \(item.promotionName!)"
                    promoLine.draw(at: CGPoint(x: margin, y: yPosition), withAttributes: promoAttributes)
                    yPosition += 12
                }
                
                // Notas
                if !item.notes.isEmpty {
                    let noteAttributes: [NSAttributedString.Key: Any] = [.font: smallFont, .foregroundColor: UIColor.gray]
                    let note = "  ↳ \(item.notes)"
                    note.draw(at: CGPoint(x: margin + 5, y: yPosition), withAttributes: noteAttributes)
                    yPosition += 10
                }
            }
            
            yPosition += 5
            
            // Línea separadora
            let linePath2 = UIBezierPath()
            linePath2.move(to: CGPoint(x: margin, y: yPosition))
            linePath2.addLine(to: CGPoint(x: pageWidth - margin, y: yPosition))
            UIColor.black.setStroke()
            linePath2.lineWidth = 0.5
            linePath2.stroke()
            yPosition += 8
            
            // Subtotal (original price before discounts)
            let totalAttributes: [NSAttributedString.Key: Any] = [.font: largeFont]
            let subtotalLabel = "SUBTOTAL:"
            let subtotalPrice = formatCurrency(subtotal)
            subtotalLabel.draw(at: CGPoint(x: margin, y: yPosition), withAttributes: totalAttributes)
            let subtotalPriceSize = subtotalPrice.size(withAttributes: totalAttributes)
            subtotalPrice.draw(at: CGPoint(x: pageWidth - margin - subtotalPriceSize.width, y: yPosition), withAttributes: totalAttributes)
            yPosition += 18
            
            // Promotion discount line
            if totalDiscount > 0 {
                let discountLabelAttributes: [NSAttributedString.Key: Any] = [.font: bodyFont, .foregroundColor: UIColor.red]
                let discountLabel = "Desc. Promos:"
                let discountPrice = "-\(formatCurrency(totalDiscount))"
                discountLabel.draw(at: CGPoint(x: margin, y: yPosition), withAttributes: discountLabelAttributes)
                let discountPriceSize = discountPrice.size(withAttributes: discountLabelAttributes)
                discountPrice.draw(at: CGPoint(x: pageWidth - margin - discountPriceSize.width, y: yPosition), withAttributes: discountLabelAttributes)
                yPosition += 16
            }
            
            let finalSubtotal = subtotal - totalDiscount
            
            // Envío a domicilio
            if isHomeDelivery {
                let deliveryAttributes: [NSAttributedString.Key: Any] = [.font: bodyFont]
                let deliveryLabel = "Envío a domicilio:"
                let deliveryPrice = formatCurrency(homeDeliveryFee)
                deliveryLabel.draw(at: CGPoint(x: margin, y: yPosition), withAttributes: deliveryAttributes)
                let deliveryPriceSize = deliveryPrice.size(withAttributes: deliveryAttributes)
                deliveryPrice.draw(at: CGPoint(x: pageWidth - margin - deliveryPriceSize.width, y: yPosition), withAttributes: deliveryAttributes)
                yPosition += 18
                
                // Total con envío y descuentos
                let grandTotalLabel = "TOTAL:"
                let grandTotalPrice = formatCurrency(finalSubtotal + homeDeliveryFee)
                grandTotalLabel.draw(at: CGPoint(x: margin, y: yPosition), withAttributes: totalAttributes)
                let grandTotalPriceSize = grandTotalPrice.size(withAttributes: totalAttributes)
                grandTotalPrice.draw(at: CGPoint(x: pageWidth - margin - grandTotalPriceSize.width, y: yPosition), withAttributes: totalAttributes)
                yPosition += 18
            } else {
                // Total con descuentos (sin envío)
                let grandTotalLabel = "TOTAL:"
                let grandTotalPrice = formatCurrency(finalSubtotal)
                grandTotalLabel.draw(at: CGPoint(x: margin, y: yPosition), withAttributes: totalAttributes)
                let grandTotalPriceSize = grandTotalPrice.size(withAttributes: totalAttributes)
                grandTotalPrice.draw(at: CGPoint(x: pageWidth - margin - grandTotalPriceSize.width, y: yPosition), withAttributes: totalAttributes)
                yPosition += 18
            }
            yPosition += 7

            // Datos de contacto (pedidos en línea) — nombre, teléfono y, si es
            // a domicilio, la dirección de entrega, hasta el fondo del ticket.
            if currentOrderPhone != nil || currentOrderAddress != nil {
                let contactAttributes: [NSAttributedString.Key: Any] = [.font: bodyFont]
                if !customerName.isEmpty {
                    "Cliente: \(customerName)".draw(at: CGPoint(x: margin, y: yPosition), withAttributes: contactAttributes)
                    yPosition += 16
                }
                if let phone = currentOrderPhone {
                    "Tel: \(phone)".draw(at: CGPoint(x: margin, y: yPosition), withAttributes: contactAttributes)
                    yPosition += 16
                }
                if let address = currentOrderAddress {
                    let addressText = "Dirección: \(address)"
                    let addressRect = CGRect(x: margin, y: yPosition, width: pageWidth - margin * 2, height: 40)
                    addressText.draw(in: addressRect, withAttributes: contactAttributes)
                    yPosition += 32
                }
                yPosition += 6
            }

            // Footer
            let footerAttributes: [NSAttributedString.Key: Any] = [.font: smallFont, .foregroundColor: UIColor.gray]
            let footer = "Este es un pre-ticket."
            let footer2 = "No es válido como comprobante de pago."
            let footerSize = footer.size(withAttributes: footerAttributes)
            let footer2Size = footer2.size(withAttributes: footerAttributes)
            footer.draw(at: CGPoint(x: (pageWidth - footerSize.width) / 2, y: yPosition), withAttributes: footerAttributes)
            yPosition += footerSize.height + 2
            footer2.draw(at: CGPoint(x: (pageWidth - footer2Size.width) / 2, y: yPosition), withAttributes: footerAttributes)
        }
        
        return data
    }
    
    func printSplitPreAccount(ticket: Int) async {
        // Mismos renglones que el ticket de cuenta: cada paquete con sus incluidos.
        var items: [CartItem] = []
        for item in splittableItems {
            let quantity = splitAssigned(item, to: ticket)
            guard quantity > 0 else { continue }
            var part = item
            part.quantity = quantity
            part.promotionDiscount = item.promotionDiscount.map { $0 * Double(quantity) / Double(item.quantity) }
            items.append(part)
            items += packageChildren(of: item).map { child in
                var included = child
                if child.quantity % item.quantity == 0 {
                    included.quantity = child.quantity / item.quantity * quantity
                }
                return included
            }
        }
        guard !items.isEmpty else { return }
        let lines = ticketLines(for: items)
        let total = lines.subtotal - lines.promotionDiscount

        await PrintService.shared.printSeatBill(
            tableNumber: selectedTable?.number,
            orderNumber: currentOrderNumber.map { String($0) } ?? "",
            seatLabel: "Ticket \(ticket + 1)",
            items: lines.lines,
            subtotal: total,
            tip: 0,
            discount: nil,
            total: total,
            paymentMethod: nil
        )
    }
    
    // MARK: - Confirm / Reset Order
    
    func handleConfirmOrder() {
        emitCustomerDisplayState(mode: "idle", force: true)

        // Quedan tickets por cobrar en esta mesa: pasa al siguiente sin salir.
        if selectedTable != nil, let next = tableTickets?.first(where: { $0.id != currentOrderId }) {
            let pending = (tableTickets?.count ?? 1) - 1
            showToast("Ticket cobrado · \(pending == 1 ? "queda 1" : "quedan \(pending)") por cobrar")
            clearParkedPayment(tableId: selectedTable?.id)
            removePaidTicket()
            openTicket(next)
            Task { await refreshOrderFromSocket() }
            return
        }

        showToast("Orden completada")
        leaveTableAfterPayment()
    }

    private func leaveTableAfterPayment() {
        // El cobro se finalizó: quita cualquier cobro parqueado de esta mesa.
        clearParkedPayment(tableId: selectedTable?.id)

        cart = []
        activeCourse = 1
        loyaltyCard = nil
        showingPayment = false
        showingLoyaltyStep = false
        paymentStep = "payment"
        paymentMethod = "cash"
        cashReceived = ""
        currentOrderId = nil
        currentOrderNumber = nil
        currentOrderPaymentStatus = nil
        paymentCompleted = false
        selectedTable = nil
        customerName = ""
        tipPercentage = 0
        customTip = ""
        showCustomTip = false
        tipPaymentMethod = nil
        itemAssignments = [:]
        selectedDiscount = nil
        guestItemsSelection = []
        
        currentScreen = .tableSelection
        Task { await refreshTables() }
    }
    
    func handleChangeTable() {
        showTransferTableDialog = true
    }
    
    func toggleRush() {
        guard let orderId = currentOrderId else { return }
        Task {
            do {
                let order = try await APIService.shared.fetchOrder(orderId: orderId)
                let isRush = order.priority == 1
                if isRush {
                    try await APIService.shared.unrushOrder(orderId: orderId)
                    showToast("Rush desactivado")
                } else {
                    try await APIService.shared.rushOrder(orderId: orderId)
                    showToast("🔥 Rush activado")
                }
            } catch {
                showToast("Error al cambiar rush", isError: true)
            }
        }
    }
    
    @Published var showingHoldConfirmation = false
    
    func toggleHold() {
        guard let orderId = currentOrderId else { return }
        let isOnHold = isCurrentOrderOnHold
        if !isOnHold {
            showingHoldConfirmation = true
            return
        }
        Task {
            do {
                try await APIService.shared.unholdOrder(orderId: orderId)
                showToast("Orden reanudada")
            } catch {
                showToast("Error al reanudar orden", isError: true)
            }
        }
    }
    
    func executeHold() {
        guard let orderId = currentOrderId else { return }
        Task {
            do {
                try await APIService.shared.holdOrder(orderId: orderId)
                showToast("⏸️ Orden pausada en cocina")
            } catch {
                showToast("Error al pausar orden", isError: true)
            }
        }
    }
    
    func transferToTable(_ targetTable: Table) async {
        guard let currentTable = selectedTable else { return }
        guard let orderId = currentOrderId else { return }
        
        // Check if target table is occupied
        if targetTable.status == "occupied" {
            showToast("La mesa \(targetTable.number) ya está ocupada", isError: true)
            return
        }
        
        // Transfer order to new table
        do {
            try await APIService.shared.transferOrder(orderId: orderId, newTableId: targetTable.id)
            
            // Update local state
            selectedTable = targetTable
            showTransferTableDialog = false
            
            // Refresh tables
            await refreshTables()
            
            showToast("Orden transferida a Mesa \(targetTable.number)")
        } catch {
            showToast("Error al transferir orden", isError: true)
        }
    }
    
    func handleReleaseTable() {
        print("🔥 handleReleaseTable() called - cart.count=\(cart.count), currentOrderId=\(currentOrderId ?? "nil")")
        let orderType = selectedTable != nil ? "Mesa \(selectedTable!.number)" : "Orden Para Llevar"
        
        // Confirmar si hay items en el carrito
        if !cart.isEmpty {
            print("🛒 Cart not empty (\(cart.count) items), showing confirmation dialog")
            showingReleaseConfirmation = true
            return
        }
        
        print("🛒 Cart empty, calling executeReleaseTable directly")
        // Si no hay items, liberar directamente
        executeReleaseTable()
    }
    
    func executeReleaseTable() {
        print("🔥 executeReleaseTable() started")
        Task {
            do {
                // 1. Eliminar TODAS las órdenes activas de la mesa para que no queden huérfanas
                if let table = selectedTable {
                    if let allActiveOrders = try? await APIService.shared.fetchOrdersByTable(tableId: table.id) {
                        print("🗑️ Eliminando \(allActiveOrders.count) órdenes activas de la mesa \(table.number)")
                        for order in allActiveOrders {
                            try? await APIService.shared.deleteOrder(orderId: order.id)
                            print("✅ Orden \(order.id) eliminada")
                        }
                    }
                } else if let orderId = currentOrderId {
                    // Para llevar / web. Si es un pedido WEB pagado, "Liberar Orden"
                    // debe cancelarlo Y reembolsar por Stripe (no solo borrarlo).
                    let existing = try? await APIService.shared.fetchOrder(orderId: orderId)
                    if existing?.source == "web", existing?.paymentStatus == "paid" {
                        print("💸 Pedido web pagado — cancelar + reembolsar por Stripe")
                        try? await APIService.shared.rejectOnlineOrder(orderId: orderId, reason: "Liberado desde POS")
                    } else {
                        print("🗑️ Cancelando orden \(orderId)")
                        try await APIService.shared.deleteOrder(orderId: orderId)
                    }
                } else {
                    print("⚠️ No currentOrderId to delete")
                }
                
                // 2. Si hay mesa, actualizar estado a "available"
                if let table = selectedTable {
                    try await APIService.shared.updateTableStatus(
                        tableId: table.id,
                        status: "available"
                    )
                }
                
                let orderType = selectedTable != nil ? "Mesa \(selectedTable!.number)" : "Orden"
                showToast("\(orderType) liberada")
                // Los demás iPads que tengan esta mesa abierta salen de ella.
                if let table = selectedTable {
                    socketService.emitTableRelease(tableId: table.id, by: employeeName)
                }

                // Limpia cualquier cobro parqueado de esta mesa (ya se liberó).
                clearParkedPayment(tableId: selectedTable?.id)

                // Libera también el borrador guardado (si había uno) — antes
                // de resetear `selectedTable`, que es lo que decide si es el
                // de una mesa o el de "para llevar".
                clearActiveDraft()

                // 3. Resetear estado
                selectedTable = nil
                cart = []
                activeCourse = 1
                activeSeat = "C"
                customerName = ""
                currentOrderId = nil
                currentOrderNumber = nil
                guestCount = 1
                
                // 4. Recargar mesas
                await refreshTables()
                
                // 5. Enviar customer display a idle (fotos)
                emitCustomerDisplayState(mode: "idle", force: true)
                
                // 6. Navegar de regreso al selector de mesas
                await MainActor.run {
                    currentScreen = .tableSelection
                    selectedTab = 0 // Tab 0 = Mesas
                }
                
            } catch {
                print("❌ Error liberando mesa/orden:", error)
                showToast("Error liberando mesa/orden", isError: true)
            }
        }
    }
    
    // MARK: - Loyalty
    
    func handleQRCodeDetected(_ code: String) {
        guard !code.trimmingCharacters(in: .whitespaces).isEmpty else {
            showToast("Código QR inválido", isError: true)
            return
        }
        loadingCard = true
        Task {
            do {
                let card = try await APIService.shared.searchLoyaltyCard(barcode: code)
                linkLoyaltyCard(card)
                qrDialogOpen = false
                qrCode = ""
                showToast("Cliente: \(card.displayName)")
            } catch {
                showToast("Tarjeta no encontrada", isError: true)
                qrCode = ""
            }
            loadingCard = false
        }
    }
    
    func searchLoyaltyByEmail() {
        let email = loyaltyEmailInput.trimmingCharacters(in: .whitespaces)
        guard !email.isEmpty else {
            showToast("Ingresa un correo", isError: true)
            return
        }
        loadingCard = true
        Task {
            do {
                let card = try await APIService.shared.searchLoyaltyCardByEmail(email)
                linkLoyaltyCard(card)
                showLoyaltyEmailDialog = false
                loyaltyEmailInput = ""
                showToast("Cliente: \(card.displayName)")
            } catch {
                showToast("Tarjeta no encontrada", isError: true)
            }
            loadingCard = false
        }
    }
    
    func addLoyaltyStamps() {
        guard let card = loyaltyCard, !loadingCard else { return }
        loadingCard = true
        Task {
            do {
                let updated = try await APIService.shared.addStamps(cardId: card.id, count: loyaltyStampsToAdd)
                loyaltyCard = updated
                showToast("\(loyaltyStampsToAdd == 1 ? "1 sello agregado" : "\(loyaltyStampsToAdd) sellos agregados") a \(updated.displayName)")
                loyaltyStampsToAdd = 1
            } catch {
                showToast("Error agregando sellos", isError: true)
            }
            loadingCard = false
        }
    }
    
    func redeemLoyaltyRewardProduct(at index: Int) {
        guard let card = loyaltyCard else { return }
        guard index < cart.count else { return }
        cart[index].isGuest = true
        applyPromotions()
        emitCustomerDisplayState(mode: "payment")
        
        Task {
            do {
                try await APIService.shared.post("\(APIService.shared.baseURL)/api/loyalty-cards/\(card.id)/redeem")
                let refreshed = try await APIService.shared.searchLoyaltyCard(barcode: card.barcodeValue)
                loyaltyCard = refreshed
                showToast("Premio canjeado: \(cart[index].productName) gratis")
            } catch {
                showToast("Error canjeando premio", isError: true)
            }
        }
    }
    
    func redeemLoyaltyRewardDiscount() {
        guard let card = loyaltyCard else { return }
        let pct = Double(loyaltyRewardDiscountPct) ?? 0
        guard pct > 0 && pct <= 100 else {
            showToast("Ingresa un porcentaje válido (1-100)", isError: true)
            return
        }
        
        let discount = Discount(id: "loyalty-reward", name: "Premio Lealtad \(Int(pct))%", description: nil, type: "percentage", value: pct, requiresAuthorization: false, active: true)
        selectedDiscount = discount
        applyPromotions()
        emitCustomerDisplayState(mode: "payment")
        showLoyaltyRewardDialog = false
        loyaltyRewardDiscountPct = ""
        
        Task {
            do {
                try await APIService.shared.post("\(APIService.shared.baseURL)/api/loyalty-cards/\(card.id)/redeem")
                let refreshed = try await APIService.shared.searchLoyaltyCard(barcode: card.barcodeValue)
                loyaltyCard = refreshed
                showToast("Descuento de \(Int(pct))% aplicado")
            } catch {
                showToast("Error canjeando premio", isError: true)
            }
        }
    }
    
    func handleManualStampSubmit() {
        guard !manualBarcodeInput.trimmingCharacters(in: .whitespaces).isEmpty else {
            showToast("Ingresa el código de barras", isError: true)
            return
        }
        loadingCard = true
        Task {
            do {
                let card = try await APIService.shared.fetchLoyaltyCardByBarcode(manualBarcodeInput)
                let _ = try await APIService.shared.addStamps(cardId: card.id, count: 1)
                showToast("Sello agregado a \(card.displayName)")
                manualStampDialogOpen = false
                manualBarcodeInput = ""
            } catch {
                showToast("Error al procesar sello", isError: true)
            }
            loadingCard = false
        }
    }
    
    // MARK: - Guest / Courtesy
    
    func handleGuestProductSubmit() {
        guard !guestProductCart.isEmpty else { return }
        Task {
            do {
                let items: [[String: Any]] = guestProductCart.map { item in
                    [
                        "productId": item.productId,
                        "productName": item.name,
                        "quantity": item.qty,
                        "unitPrice": item.price,
                        "notes": "Cortesía",
                        "isGuest": true,
                        "seat": "C",
                        "course": 1
                    ]
                }
                
                let order = try await APIService.shared.createOrder(body: [
                    "items": items,
                    "status": "preparing",
                    "customerName": "Cortesía Casa"
                ])
                
                try? await APIService.shared.payOrder(orderId: order.id, body: [
                    "paymentMethod": "cash",
                    "cashReceived": 0,
                    "tip": 0,
                    "discount": 0
                ])
                
                await PrintService.shared.printGuestTicket(
                    items: guestProductCart.map { ["name": $0.name, "qty": $0.qty] },
                    orderNumber: String(order.orderNumber)
                )
                
                showToast("Cortesía registrada (\(guestProductCart.count) productos)")
                guestProductCart = []
                showGuestProductDialog = false
            } catch {
                showToast("Error registrando cortesía", isError: true)
            }
        }
    }
    
    func markItemsAsGuest() {
        for index in guestItemsSelection {
            guard index < cart.count else { continue }
            cart[index].isGuest = true
            // Sync with backend if item already exists in DB
            if let itemId = cart[index].itemId {
                Task {
                    do {
                        _ = try await APIService.shared.updateOrderItemGuest(itemId: itemId, isGuest: true)
                    } catch {
                        print("❌ Error marking item as guest:", error)
                    }
                }
            }
        }
        showToast("\(guestItemsSelection.count) producto(s) marcado(s) como invitado")
        guestItemsSelection = []
    }
    
    func unmarkItemAsGuest(at index: Int) {
        guard index < cart.count else { return }
        cart[index].isGuest = false
        // Sync with backend if item already exists in DB
        if let itemId = cart[index].itemId {
            Task {
                do {
                    _ = try await APIService.shared.updateOrderItemGuest(itemId: itemId, isGuest: false)
                } catch {
                    print("❌ Error unmarking item as guest:", error)
                }
            }
        }
        showToast("Producto desinvitado")
    }

    // MARK: - Custom Modifier (ad-hoc, out-of-menu charge)

    /// Applies an ad-hoc priced modifier to a specific cart item, merging it into that
    /// item's `customModifiers` JSON (same shape used by the flow builder) and bumping
    /// its `unitPrice`. Syncs to the backend if the item was already sent to kitchen.
    func applyCustomModifierToItem(at index: Int, label: String, amount: Double) {
        guard index < cart.count else { return }

        var customModsDict: [String: Any] = [:]
        if let existing = cart[index].customModifiers,
           let data = existing.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            customModsDict = parsed
        }

        let stepId = "adhoc-\(UUID().uuidString)"
        customModsDict[stepId] = [
            "stepName": "Modificador Personalizado",
            "stepType": "adhoc",
            "options": [["id": stepId, "name": label, "price": String(amount)]]
        ]

        if let data = try? JSONSerialization.data(withJSONObject: customModsDict),
           let str = String(data: data, encoding: .utf8) {
            cart[index].customModifiers = str
        }
        cart[index].unitPrice += amount

        if let itemId = cart[index].itemId {
            let quantity = cart[index].quantity
            let unitPrice = cart[index].unitPrice
            let customModifiers = cart[index].customModifiers
            Task {
                do {
                    _ = try await APIService.shared.updateOrderItemCustomModifier(
                        itemId: itemId,
                        quantity: quantity,
                        unitPrice: unitPrice,
                        customModifiers: customModifiers
                    )
                } catch {
                    print("❌ Error syncing custom modifier:", error)
                }
            }
        }

        applyPromotions()
        emitCustomerDisplayState()
        showToast("Modificador agregado a \(cart[index].productName)")
    }

    /// Adds an ad-hoc priced charge as its own line item on the account (not tied to a
    /// specific product). Uses the fixed "custom modifier" placeholder product as FK anchor;
    /// `productName` carries the cashier-typed label as a free snapshot. Marked as already
    /// delivered so it never shows up as pending in KDS/Dispatch.
    func addStandaloneCharge(label: String, amount: Double) {
        let item = CartItem(
            productId: POSConstants.customModifierProductId,
            productName: label,
            unitPrice: amount,
            quantity: 1,
            notes: "",
            seat: activeSeat,
            course: activeCourse,
            sentToKitchen: false,
            isBeverage: false,
            deliveredToTable: true,
            isGuest: false
        )
        cart.append(item)
        applyPromotions()
        emitCustomerDisplayState()
        showToast("Cargo \"\(label)\" agregado a la cuenta")
    }
}

// MARK: - Supporting Types

/// Un grupo de productos dentro del grid, opcionalmente encabezado por el
/// nombre de una subcategoría (`title == nil` cuando la categoría no tiene
/// subcategorías, para no mostrar ningún separador).
struct ProductSubcategoryGroup: Identifiable {
    let id: String
    let title: String?
    let products: [Product]
}

struct GuestProductItem: Identifiable {
    let id = UUID()
    let productId: String
    let name: String
    let price: Double
    var qty: Int
}

struct TicketItem {
    let name: String
    var qty: Int
    let price: Double
    var total: Double
    var promotionName: String?
    var promotionDiscount: Double?
    var originalPrice: Double?
    var isGuest: Bool?
    var customModifiers: String?
}

// MARK: - Borrador de comanda (UserDefaults)
//
// Definidos aquí (no en un archivo propio de `Services/`) a propósito: este
// archivo ya compila en los dos targets (POS y Mobile) sin necesitar tocar
// `membershipExceptions` en el .pbxproj — un archivo nuevo en `Services/`
// sí lo necesitaría (ver gotcha de "dos copias de schema"/target compartido
// en CLAUDE.md).

struct CartDraft: Codable {
    let items: [CartItem]
    let guestCount: Int
    let savedAt: Date

    // Solo aplican al borrador de "para llevar" (`selectedTable == nil`).
    let customerName: String?
    let isHomeDelivery: Bool?
    let isPlatformDelivery: Bool?
    let isCreatingPlatformDelivery: Bool?
    let deliveryPlatform: String?
    let platformOrderDigits: String?
    let deliveryCustomerName: String?
}

enum CartDraftStore {
    private static let storageKey = "com.brumapos.cartDrafts"
    private static let tableKeyPrefix = "table_"
    static let takeoutKey = "takeout"

    static func tableKey(_ tableId: String) -> String { tableKeyPrefix + tableId }

    private static func loadAll() -> [String: CartDraft] {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([String: CartDraft].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private static func saveAll(_ drafts: [String: CartDraft]) {
        guard let data = try? JSONEncoder().encode(drafts) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
    }

    static func load(_ key: String) -> CartDraft? {
        guard let draft = loadAll()[key], Date().timeIntervalSince(draft.savedAt) < maxAge else { return nil }
        return draft
    }

    static func save(_ draft: CartDraft, key: String) {
        var all = loadAll()
        all[key] = draft
        saveAll(all)
    }

    static func clear(_ key: String) {
        var all = loadAll()
        guard all.removeValue(forKey: key) != nil else { return }
        saveAll(all)
    }

    static func clearAll() {
        UserDefaults.standard.removeObject(forKey: storageKey)
    }

    /// Un borrador de más de 8 h es de otro turno: se descarta.
    static let maxAge: TimeInterval = 8 * 3600

    static func pruneExpired() {
        let all = loadAll()
        let fresh = all.filter { Date().timeIntervalSince($0.value.savedAt) < maxAge }
        if fresh.count != all.count { saveAll(fresh) }
    }

    /// Ids de mesa (server id) con borrador guardado — para el badge
    /// "Borrador" en `TableCardView`, sin decodificar todo el diccionario
    /// desde la vista.
    static func tableIdsWithDrafts() -> Set<String> {
        Set(loadAll().keys.compactMap { key in
            key.hasPrefix(tableKeyPrefix) ? String(key.dropFirst(tableKeyPrefix.count)) : nil
        })
    }
}


// MARK: - Modo admin en el carrito

enum CartAdminAction: Equatable {
    case delete, guest, replace, customModifier, reward

    var title: String {
        switch self {
        case .delete: return "Eliminar items"
        case .guest: return "Invitar productos"
        case .replace: return "Reemplazar item"
        case .customModifier: return "Modificador personalizado"
        case .reward: return "Canjear premio"
        }
    }
}

extension POSViewModel {
    func beginCartAdmin(_ action: CartAdminAction) {
        cancelItemComposition()
        resetCartAdminState()
        cartAdminAction = action
        showAdminMenu = false
    }

    func exitCartAdmin() {
        cancelItemComposition()
        resetCartAdminState()
    }

    func resetCartAdminState() {
        cartAdminAction = nil
        cartAdminSelection = [:]
        cartAdminReason = ""
        cartAdminModifierLabel = ""
        cartAdminModifierAmount = ""
        replacementTargetId = nil
        replacementQuantity = 1
        pendingReplacementItems = nil
        pendingReplacementHostSelection = nil
        showCartAdminPin = false
    }

    var replacementTarget: CartItem? {
        guard let id = replacementTargetId else { return nil }
        return cart.first { $0.id == id }
    }

    func isCartAdminSelected(_ item: CartItem) -> Bool {
        cartAdminAction == .replace ? replacementTargetId == item.id : cartAdminSelection[item.id] != nil
    }

    /// Un toque sobre un renglón del carrito (o sobre un incluido de un paquete).
    func cartAdminTap(_ item: CartItem) {
        guard let action = cartAdminAction, !cartAdminProcessing else { return }
        let isChild = item.parentLocalId != nil
        switch action {
        case .replace:
            guard pendingReplacementItems == nil else { return }
            // Si ya se estaba armando el platillo nuevo para otro renglón, se descarta.
            cancelItemComposition()
            if replacementTargetId == item.id {
                replacementTargetId = nil
            } else {
                replacementTargetId = item.id
                replacementQuantity = 1
                if isChild {
                    Task { await startPackageChildReplacement(item) }
                }
            }
        case .delete:
            guard !isChild else {
                showToast("Los componentes de un paquete se eliminan junto con el platillo", isError: true)
                return
            }
            toggleCartAdminSelection(item)
        case .guest:
            guard !isChild else {
                showToast("Los incluidos de un paquete ya van sin costo", isError: true)
                return
            }
            toggleCartAdminSelection(item)
        case .reward:
            guard !isChild else {
                showToast("Los incluidos de un paquete ya van sin costo", isError: true)
                return
            }
            guard !item.isGuest else {
                showToast("Ese platillo ya va sin costo", isError: true)
                return
            }
            guard isLoyaltyEligible(item) else {
                showToast("\(item.productName) no aplica como premio", isError: true)
                return
            }
            // Un solo premio por canje.
            cartAdminSelection = cartAdminSelection[item.id] != nil ? [:] : [item.id: 1]
        case .customModifier:
            guard !isChild else {
                showToast("Aplica el modificador al platillo del paquete", isError: true)
                return
            }
            // Uno solo: sin selección se cobra como cargo aparte en la cuenta.
            cartAdminSelection = cartAdminSelection[item.id] != nil ? [:] : [item.id: 1]
        }
    }

    private func toggleCartAdminSelection(_ item: CartItem) {
        if cartAdminSelection[item.id] != nil {
            cartAdminSelection.removeValue(forKey: item.id)
        } else {
            cartAdminSelection[item.id] = 1
        }
    }

    func setCartAdminQuantity(for item: CartItem, to quantity: Int) {
        guard cartAdminSelection[item.id] != nil else { return }
        cartAdminSelection[item.id] = min(max(quantity, 1), item.quantity)
    }

    /// ¿Hay renglones ya mandados a cocina en la selección? (piden razón al eliminar)
    var cartAdminSelectionHasSentItems: Bool {
        cart.contains { cartAdminSelection[$0.id] != nil && $0.sentToKitchen }
    }

    var canConfirmCartAdmin: Bool {
        switch cartAdminAction {
        case .delete, .guest:
            return !cartAdminSelection.isEmpty
        case .customModifier:
            return !cartAdminModifierLabel.trimmingCharacters(in: .whitespaces).isEmpty
                && cartAdminModifierAmountValue > 0
        case .replace:
            return pendingReplacementItems != nil && replacementTarget != nil
        case .reward:
            return cartAdminSelection.count == 1 && (loyaltyCard?.rewardsAvailable ?? 0) > 0
        case nil:
            return false
        }
    }

    var cartAdminModifierAmountValue: Double {
        Double(cartAdminModifierAmount.replacingOccurrences(of: ",", with: ".")) ?? 0
    }

    /// Lo que todavía no se manda a cocina se cambia sin PIN (igual que el bote
    /// de basura del carrito); invitar y cobrar extra siempre lo piden.
    var cartAdminNeedsPin: Bool {
        switch cartAdminAction {
        case .delete: return cartAdminSelectionHasSentItems
        case .replace: return replacementTarget?.itemId != nil
        case .reward: return false
        case .guest, .customModifier, nil: return true
        }
    }

    func requestCartAdminConfirm() {
        guard canConfirmCartAdmin else { return }
        if cartAdminAction == .reward {
            showLoyaltyRewardConfirm = true
            return
        }
        if cartAdminNeedsPin {
            showCartAdminPin = true
        } else {
            Task { await confirmCartAdminAction() }
        }
    }

    func cancelCartAdminPin() {
        showCartAdminPin = false
        // El platillo armado se descarta; el renglón a reemplazar sigue elegido.
        if cartAdminAction == .replace { pendingReplacementItems = nil }
    }

    /// addToCart lo consulta antes de agregar: en modo reemplazo, lo que armó el
    /// menú (con variante, flujo y paquete) no entra al carrito, espera el PIN.
    fileprivate func captureReplacement(_ items: [CartItem]) -> Bool {
        guard cartAdminAction == .replace, replacementTargetId != nil, !items.isEmpty else { return false }
        pendingReplacementItems = items
        requestCartAdminConfirm()
        return true
    }

    /// Lo llama el diálogo de PIN ya validado como admin/manager.
    func confirmCartAdminAction() async {
        showCartAdminPin = false
        cartAdminProcessing = true
        switch cartAdminAction {
        case .delete: await performCartAdminDelete()
        case .guest: performCartAdminGuest()
        case .customModifier: performCartAdminModifier()
        case .replace: await performReplacement()
        case .reward: await performCartAdminReward()
        case nil: break
        }
        cartAdminProcessing = false
        resetCartAdminState()
    }

    private func performCartAdminDelete() async {
        let typedReason = cartAdminReason.trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = typedReason.isEmpty ? "Eliminado desde admin" : typedReason
        var anyFailed = false

        for (id, qtyToRemove) in cartAdminSelection {
            guard let item = cart.first(where: { $0.id == id }) else { continue }
            if item.sentToKitchen, let itemId = item.itemId, let orderId = item.orderId {
                do {
                    if qtyToRemove >= item.quantity {
                        try await APIService.shared.voidItem(orderId: orderId, itemId: itemId, reason: reason, voidedBy: employeeId)
                        if let index = cart.firstIndex(where: { $0.id == id }) { _ = removeCartGroup(at: index) }
                    } else {
                        let newQty = item.quantity - qtyToRemove
                        // El servidor escala los incluidos del paquete en el mismo PATCH.
                        _ = try await APIService.shared.updateOrderItemQuantity(itemId: itemId, quantity: newQty, unitPrice: item.unitPrice)
                        if let index = cart.firstIndex(where: { $0.id == id }) {
                            cart[index].quantity = newQty
                            scalePackageChildren(parentId: id, from: item.quantity, to: newQty)
                        }
                    }
                } catch {
                    showToast("Error al eliminar \"\(item.productName)\": \(error.localizedDescription)", isError: true)
                    anyFailed = true
                }
            } else if let index = cart.firstIndex(where: { $0.id == id }) {
                if qtyToRemove >= item.quantity {
                    _ = removeCartGroup(at: index)
                } else {
                    cart[index].quantity -= qtyToRemove
                    scalePackageChildren(parentId: id, from: item.quantity, to: cart[index].quantity)
                }
            }
        }

        applyPromotions()
        emitCustomerDisplayState()
        if !anyFailed { showToast("Items eliminados") }
    }

    private func performCartAdminGuest() {
        guestItemsSelection = cart.indices.filter { cartAdminSelection[cart[$0].id] != nil }
        markItemsAsGuest()
    }

    private func performCartAdminModifier() {
        let label = cartAdminModifierLabel.trimmingCharacters(in: .whitespaces)
        let amount = cartAdminModifierAmountValue
        if let id = cartAdminSelection.keys.first, let index = cart.firstIndex(where: { $0.id == id }) {
            applyCustomModifierToItem(at: index, label: label, amount: amount)
        } else {
            addStandaloneCharge(label: label, amount: amount)
        }
    }

    /// Cambia el renglón elegido por lo que armó el menú. Sin enviar: es solo el
    /// carrito local. Ya guardado: un solo POST que anula y agrega sin imprimir.
    private func performReplacement() async {
        guard let target = replacementTarget, var newItems = pendingReplacementItems, !newItems.isEmpty else { return }
        let isChildTarget = target.parentLocalId != nil
        if isChildTarget && newItems.count > 1 {
            showToast("Un incluido del paquete solo se cambia por un platillo sin paquete", isError: true)
            return
        }
        let targetIsPackage = !isChildTarget && cart.contains { $0.parentLocalId == target.id }
        let quantity = (isChildTarget || targetIsPackage)
            ? target.quantity
            : min(max(replacementQuantity, 1), target.quantity)

        // El nuevo ocupa el lugar del viejo: mismo asiento, tiempo y estado.
        for index in newItems.indices {
            newItems[index].seat = target.seat
            newItems[index].course = target.course
            newItems[index].isGuest = target.isGuest
            newItems[index].deliveredToTable = target.deliveredToTable
        }
        if isChildTarget {
            newItems[0].parentLocalId = target.parentLocalId
            newItems[0].unitPrice = 0
            newItems[0].quantity = target.quantity
            newItems[0].packageLabel = nil
        } else {
            newItems[0].quantity = quantity
        }
        let summary = "\(target.productName) → \(newItems[0].productName)"
        let hostSelection = isChildTarget ? pendingReplacementHostSelection : nil

        guard let itemId = target.itemId, let orderId = target.orderId else {
            guard let index = cart.firstIndex(where: { $0.id == target.id }) else { return }
            if isChildTarget {
                cart.replaceSubrange(index...index, with: newItems)
                applyLocalHostSelection(hostSelection, replacing: target, with: newItems[0])
            } else if quantity < target.quantity {
                cart[index].quantity -= quantity
                cart.insert(contentsOf: newItems, at: index + 1)
            } else {
                cart.removeAll { $0.id == target.id || $0.parentLocalId == target.id }
                cart.insert(contentsOf: newItems, at: min(index, cart.count))
            }
            applyPromotions()
            emitCustomerDisplayState()
            showToast(summary)
            return
        }

        // Nuestro propio order:updated llega antes que la respuesta; la respuesta manda.
        isSyncingCartToServer = true
        defer { isSyncingCartToServer = false }
        do {
            let order = try await APIService.shared.replaceOrderItem(
                orderId: orderId,
                itemId: itemId,
                items: itemDicts(for: newItems),
                quantity: quantity,
                reason: "Reemplazado por \(newItems[0].productName)",
                employeeId: employeeId,
                hostSelection: hostSelection.map(selectionPayload)
            )
            applyDecodedOrderToCart(order)
            emitCustomerDisplayState()
            showToast(summary)
        } catch {
            showToast("No se pudo reemplazar \(target.productName): \(error.localizedDescription)", isError: true)
        }
    }

    // MARK: Cambiar un incluido de paquete

    var isReplacingPackageChild: Bool { packageChildReplacement != nil }

    func isLockedReplacementStep(_ node: FlowNode) -> Bool {
        packageChildReplacement?.hostNodeId == node.id
    }

    /// En el paso fijo del paquete no hay "Atrás"; dentro del subflujo del incluido sí.
    var canGoBackInFlow: Bool {
        !(packageChildReplacement != nil && flowPath.count <= 1)
    }

    /// Abre el flujo del paquete directo en el paso donde se eligió este incluido,
    /// así solo se puede escoger entre lo que el paquete permite.
    func startPackageChildReplacement(_ child: CartItem) async {
        guard let parentId = child.parentLocalId,
              let parent = cart.first(where: { $0.id == parentId }) else { return }
        guard let product = products.first(where: { $0.id == parent.productId }),
              let graph = await graphForProduct(product) else {
            showToast("No se pudo abrir el flujo del paquete", isError: true)
            replacementTargetId = nil
            return
        }
        // Mientras llegaba el grafo pudieron elegir otro renglón o cancelar.
        guard cartAdminAction == .replace, replacementTargetId == child.id else { return }

        let position = cart.filter { $0.parentLocalId == parentId }.firstIndex { $0.id == child.id } ?? 0
        let savedSelection = parent.flowSelections?.first { $0.childItemIndex == position }
        guard let host = packageHostNode(in: graph, for: child, savedSelection: savedSelection) else {
            showToast("No encontré en el flujo del paquete el paso de \(child.productName)", isError: true)
            replacementTargetId = nil
            return
        }

        selectedProduct = product
        selectedFlowVariant = parent.variantName.map { FlowVariant(name: $0, price: parent.unitPrice) }
        flowGraph = graph
        flowPath = [FlowPathVisit(nodeId: host.id, selectedOptionIds: [])]
        packageChildReplacement = PackageChildReplacement(hostNodeId: host.id, childPosition: position)
    }

    /// El paso que generó al incluido: el de su selección guardada si el carrito la
    /// tiene (recién comandado), si no el que ofrece ese mismo producto (cargado
    /// del servidor, que no trae selecciones).
    private func packageHostNode(in graph: FlowGraph, for child: CartItem, savedSelection: BuiltSelection?) -> FlowNode? {
        let hosts = graph.nodes.filter { node in
            node.childOwnerOptionId == nil && node.options.contains { $0.emitsChildItem }
        }
        if let saved = savedSelection,
           let node = hosts.first(where: { ($0.sourceNodeId ?? $0.id) == saved.nodeId }) {
            return node
        }
        if let node = hosts.first(where: { node in
            node.options.contains { $0.emitsChildItem && $0.refProductId == child.productId }
        }) {
            return node
        }
        return hosts.count == 1 ? hosts.first : nil
    }

    /// Arma el incluido nuevo con el camino parcial (paso del paquete + lo suyo)
    /// y lo manda a confirmar como cualquier reemplazo.
    private func finishPackageChildReplacement() {
        guard let lock = packageChildReplacement, let graph = flowGraph, let product = selectedProduct,
              let context = currentFlowContext, let target = replacementTarget else { return }
        let flowProduct = FlowProduct(id: product.id, name: product.name, price: 0, seat: target.seat, course: target.course)
        guard let built = try? FlowEngine.buildItems(in: graph, path: flowPath, product: flowProduct, variant: nil, context: context),
              let builtChild = built.children.first else {
            showToast("No se pudo armar el incluido", isError: true)
            resetFlow()
            return
        }
        let position = lock.childPosition
        let childSelections = built.selections
            .filter { $0.ownerChildItemIndex == 0 }
            .map { $0.reindexed(childItemIndex: nil, ownerChildItemIndex: position) }
        var child = CartItem(
            productId: builtChild.productId,
            productName: builtChild.productName,
            unitPrice: 0,
            quantity: target.quantity,
            notes: "",
            seat: target.seat,
            course: target.course,
            sentToKitchen: false,
            isBeverage: builtChild.isBeverage,
            deliveredToTable: target.deliveredToTable,
            variantName: builtChild.refVariantName,
            isGuest: target.isGuest,
            parentLocalId: target.parentLocalId
        )
        child.flowSelections = childSelections.isEmpty ? nil : childSelections
        child.customModifiers = customModifiersForFlowSelections(childSelections, in: graph)
        pendingReplacementHostSelection = built.selections
            .first { $0.childItemIndex == 0 }
            .map { $0.reindexed(childItemIndex: position, ownerChildItemIndex: nil) }
        resetFlow()
        _ = captureReplacement([child])
    }

    /// Sin enviar: el padre lleva sus selecciones en el carrito. La del paso
    /// cambia a la opción nueva y la diferencia de precio va al padre, igual que
    /// si se hubiera elegido así al comandar.
    private func applyLocalHostSelection(_ hostSelection: BuiltSelection?, replacing oldChild: CartItem, with newChild: CartItem) {
        guard let parentId = oldChild.parentLocalId,
              let parentIndex = cart.firstIndex(where: { $0.id == parentId }) else { return }
        var parent = cart[parentIndex]
        var selections = parent.flowSelections ?? []
        let position = hostSelection?.childItemIndex
        let oldHost = position.flatMap { index in selections.firstIndex { $0.childItemIndex == index } }
        let oldDelta = (oldHost.map { selections[$0].priceDelta } ?? 0)
            + (oldChild.flowSelections ?? []).reduce(0) { $0 + $1.priceDelta }
        let newDelta = (hostSelection?.priceDelta ?? 0)
            + (newChild.flowSelections ?? []).reduce(0) { $0 + $1.priceDelta }
        if let hostSelection {
            if let oldHost {
                selections[oldHost] = hostSelection
            } else {
                selections.append(hostSelection)
            }
            parent.flowSelections = selections
        }
        parent.unitPrice = max(0, parent.unitPrice + newDelta - oldDelta)
        cart[parentIndex] = parent
    }

    private func selectionPayload(_ selection: BuiltSelection) -> [String: Any] {
        var payload: [String: Any] = [
            "flowId": selection.flowId,
            "nodeId": selection.nodeId,
            "optionId": selection.optionId,
            "nodeTitle": selection.nodeTitle,
            "optionLabel": selection.optionLabel,
            "priceDelta": selection.priceDelta,
        ]
        if let productId = selection.refProductId { payload["refProductId"] = productId }
        if let variant = selection.refVariantName { payload["refVariantName"] = variant }
        if let price = selection.refListPrice { payload["refListPrice"] = price }
        return payload
    }
}

struct PackageChildReplacement: Equatable {
    /// Paso del paquete donde se eligió el incluido; el flujo no sale de ahí.
    let hostNodeId: String
    /// Lugar del incluido entre los hijos de su paquete (= `childItemIndex`).
    let childPosition: Int
}

private extension BuiltSelection {
    func reindexed(childItemIndex: Int?, ownerChildItemIndex: Int?) -> BuiltSelection {
        BuiltSelection(
            flowId: flowId,
            nodeId: nodeId,
            optionId: optionId,
            nodeTitle: nodeTitle,
            optionLabel: optionLabel,
            priceDelta: priceDelta,
            refProductId: refProductId,
            refVariantName: refVariantName,
            refListPrice: refListPrice,
            childItemIndex: childItemIndex,
            ownerChildItemIndex: ownerChildItemIndex,
            sortOrder: sortOrder
        )
    }
}


// MARK: - Pase de lealtad ligado a la orden + canje de premio sobre un platillo
//
// El pase se lee en menú de la mesa → Pase de lealtad (`LoyaltyPassSheet`) y queda
// ligado a la orden en el servidor (`orders.loyalty_card_id`), así sobrevive a
// salir de la mesa y suma los sellos al cobrar. El premio se canjea eligiendo
// un platillo del carrito (`CartAdminAction.reward`): solo los marcados como
// "Premio de lealtad" en el dashboard (`Product.loyaltyEligible`). Queda a $0
// con `isGuest` + `loyaltyReward` y el carrito lo pinta dorado.
extension POSViewModel {
    func isLoyaltyEligible(_ item: CartItem) -> Bool {
        products.first { $0.id == item.productId }?.loyaltyEligible == true
    }

    /// Platillos del carrito que hoy se podrían canjear como premio.
    var loyaltyRedeemableCartItems: [CartItem] {
        cart.filter { $0.parentLocalId == nil && !$0.isGuest && isLoyaltyEligible($0) }
    }

    func linkLoyaltyCard(_ card: LoyaltyCard) {
        loyaltyCard = card
        guard let orderId = currentOrderId else { return }
        Task {
            do {
                try await APIService.shared.setOrderLoyaltyCard(orderId: orderId, cardId: card.id)
            } catch {
                showToast("El pase se leyó, pero no se pudo ligar a la orden", isError: true)
            }
        }
    }

    func unlinkLoyaltyCard() {
        loyaltyCard = nil
        guard let orderId = currentOrderId else { return }
        Task { try? await APIService.shared.setOrderLoyaltyCard(orderId: orderId, cardId: nil) }
    }

    /// Al cambiar de orden: el pase de la anterior se suelta y se trae el que
    /// tenga ligado la nueva. De nil a un id (la orden se acaba de crear con el
    /// pase ya leído) no se suelta.
    func syncLoyaltyCardWithOrder(from oldValue: String?) {
        guard currentOrderId != oldValue else { return }
        if oldValue != nil {
            loyaltyCard = nil
            if hasLoyaltyDiscount { selectedDiscount = nil }
        }
        guard let orderId = currentOrderId else { return }
        Task {
            guard let order = try? await APIService.shared.fetchOrder(orderId: orderId),
                  currentOrderId == orderId else { return }
            applyLoyaltyDiscount(from: order)
            guard loyaltyCard == nil, let cardId = order.loyaltyCardId,
                  let card = try? await APIService.shared.fetchLoyaltyCard(id: cardId) else { return }
            if currentOrderId == orderId && loyaltyCard == nil { loyaltyCard = card }
        }
    }

    // MARK: Premio como % de descuento

    static let loyaltyDiscountId = "loyalty-reward"

    /// El descuento de lealtad vive en `selectedDiscount` (así lo cobran todos
    /// los métodos de pago); el % canjeado se guarda en la orden del servidor.
    var hasLoyaltyDiscount: Bool { selectedDiscount?.id == Self.loyaltyDiscountId }

    static func formatPct(_ pct: Double) -> String {
        pct.rounded() == pct ? "\(Int(pct))%" : String(format: "%.1f%%", pct)
    }

    func applyLoyaltyDiscount(from order: Order) {
        if let pct = order.loyaltyDiscountPct.flatMap(Double.init), pct > 0 {
            selectedDiscount = Discount(
                id: Self.loyaltyDiscountId, name: "Premio lealtad \(Self.formatPct(pct))", description: nil,
                type: "percentage", value: pct, requiresAuthorization: false, active: true
            )
        } else if hasLoyaltyDiscount {
            selectedDiscount = nil
        }
        applyPromotions()
        emitCustomerDisplayState()
    }

    func refreshLoyaltyDiscountSetting() async {
        if let pct = try? await APIService.shared.fetchLoyaltyDiscountPct() {
            loyaltyDiscountSettingPct = pct
        }
    }

    func redeemLoyaltyDiscount() async {
        guard let card = loyaltyCard else { return }
        guard let orderId = currentOrderId else {
            showToast("Manda primero la comanda para canjear el descuento", isError: true)
            return
        }
        do {
            let result = try await APIService.shared.redeemLoyaltyDiscount(orderId: orderId, cardId: card.id)
            if let updated = result.card { loyaltyCard = updated }
            applyLoyaltyDiscount(from: result.order)
            showToast("Premio canjeado: \(selectedDiscount?.name ?? "descuento") en esta cuenta")
        } catch {
            showToast(error.localizedDescription, isError: true)
        }
    }

    func undoLoyaltyDiscount() async {
        guard let orderId = currentOrderId else { return }
        do {
            let result = try await APIService.shared.undoLoyaltyDiscount(orderId: orderId, cardId: loyaltyCard?.id)
            if let updated = result.card { loyaltyCard = updated }
            applyLoyaltyDiscount(from: result.order)
            showToast("Canje eliminado · el premio regresó al pase")
        } catch {
            showToast(error.localizedDescription, isError: true)
        }
    }

    /// Del modal del pase al carrito: elegir el platillo que es el premio.
    func beginLoyaltyRewardSelection() {
        showLoyaltyPassSheet = false
        beginCartAdmin(.reward)
    }

    /// Mantener presionada la tarjeta dorada → "Eliminar canje": el platillo
    /// vuelve a cobrarse y el premio regresa al pase (se puede volver a canjear).
    func undoLoyaltyReward(_ item: CartItem) async {
        guard item.isLoyaltyReward else { return }

        if let itemId = item.itemId {
            isSyncingCartToServer = true
            defer { isSyncingCartToServer = false }
            do {
                let result = try await APIService.shared.undoLoyaltyReward(itemId: itemId, cardId: loyaltyCard?.id)
                if let card = result.card { loyaltyCard = card }
                applyDecodedOrderToCart(result.order)
                applyPromotions()
                emitCustomerDisplayState()
                showToast("Canje eliminado · el premio regresó al pase")
            } catch {
                showToast(error.localizedDescription, isError: true)
            }
            return
        }

        guard let index = cart.firstIndex(where: { $0.id == item.id }) else { return }
        cart[index].isGuest = false
        cart[index].loyaltyReward = nil
        applyPromotions()
        emitCustomerDisplayState()
        guard let card = loyaltyCard else {
            showToast("Canje eliminado")
            return
        }
        do {
            loyaltyCard = try await APIService.shared.restoreLoyaltyReward(cardId: card.id)
            showToast("Canje eliminado · el premio regresó al pase")
        } catch {
            showToast("Se quitó el canje, pero no se pudo devolver el premio al pase", isError: true)
        }
    }

    func performCartAdminReward() async {
        guard let card = loyaltyCard,
              let id = cartAdminSelection.keys.first,
              let item = cart.first(where: { $0.id == id }) else { return }

        if let itemId = item.itemId {
            // Ya guardado: un solo POST que canjea, deja el platillo a $0 y recalcula.
            isSyncingCartToServer = true
            defer { isSyncingCartToServer = false }
            do {
                let result = try await APIService.shared.redeemLoyaltyReward(itemId: itemId, cardId: card.id)
                loyaltyCard = result.card
                applyDecodedOrderToCart(result.order)
                applyPromotions()
                emitCustomerDisplayState()
                Haptics.success()
                showToast("Premio canjeado: \(item.productName)")
            } catch {
                showToast(error.localizedDescription, isError: true)
            }
            return
        }

        // Sin enviar: se canjea en la tarjeta y el renglón se marca local; al
        // mandarlo a cocina viaja con `loyaltyReward` (ver itemToDict).
        guard let index = cart.firstIndex(where: { $0.id == id }) else { return }
        let hasChildren = cart.contains { $0.parentLocalId == id }
        if cart[index].quantity > 1 && hasChildren {
            showToast("Para canjear un paquete, primero deja la cantidad en 1", isError: true)
            return
        }
        do {
            loyaltyCard = try await APIService.shared.redeemLoyaltyCard(cardId: card.id)
        } catch {
            showToast(error.localizedDescription, isError: true)
            return
        }
        guard let current = cart.firstIndex(where: { $0.id == id }) else { return }
        if cart[current].quantity > 1 {
            cart[current].quantity -= 1
            var reward = cart[current].duplicated()
            reward.quantity = 1
            reward.isGuest = true
            reward.loyaltyReward = true
            cart.insert(reward, at: current + 1)
        } else {
            cart[current].isGuest = true
            cart[current].loyaltyReward = true
        }
        applyPromotions()
        emitCustomerDisplayState()
        Haptics.success()
        showToast("Premio canjeado: \(item.productName)")
    }
}


// MARK: - Presencia entre iPads

struct DevicePresence: Equatable {
    let deviceId: String
    let by: String?
    let tableId: String?
    let payingOrderId: String?

    /// Primer nombre (las tarjetas son chicas).
    var displayName: String {
        guard let by, let first = by.split(separator: " ").first else { return "Otro iPad" }
        return String(first)
    }
}

struct TablePresenceBadge: Equatable {
    let label: String
    let isPaying: Bool
}


struct RemoteCartDraft: Equatable {
    let deviceId: String
    let by: String?
    let items: [CartItem]
    /// Hash del JSON recibido: cualquier cambio (cantidad, nota, modificador)
    /// cuenta como cambio y anima; uno idéntico no redibuja nada.
    let signature: Int

    static func == (a: RemoteCartDraft, b: RemoteCartDraft) -> Bool {
        a.deviceId == b.deviceId && a.signature == b.signature
    }

    var displayName: String {
        guard let by, let first = by.split(separator: " ").first else { return "Otro iPad" }
        return String(first)
    }
}

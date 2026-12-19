import SwiftUI
import Combine

// Clean, minimal design inspired by Bruma_waitress
struct TableSelectionView: View {
    @ObservedObject var vm: POSViewModel
    @State private var currentTime = Date()
    let timer = Timer.publish(every: 30, on: .main, in: .common).autoconnect()
    
    var body: some View {
        ZStack {
            Color(red: 0.04, green: 0.04, blue: 0.05).ignoresSafeArea()

            VStack(spacing: 0) {
                // Single consolidated header row: title, view toggle, filter,
                // nueva orden/delivery, and the profile cluster — everything
                // else gets pushed down to give the content more height.
                header

                // Cobros en efectivo pendientes (parqueados). Tocar → ir a la
                // mesa y reanudar el cobro donde se dejó.
                if !vm.parkedPayments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(Array(vm.parkedPayments.keys), id: \.self) { tid in
                                if let p = vm.parkedPayments[tid] {
                                    Button {
                                        if let table = vm.tables.first(where: { $0.id == tid }), table.isOccupied {
                                            vm.handleSelectTable(table)
                                        } else {
                                            // Mesa ya liberada/pagada: quita el chip obsoleto.
                                            vm.clearParkedPayment(tableId: tid)
                                        }
                                    } label: {
                                        HStack(spacing: 8) {
                                            Image(systemName: "banknote.fill")
                                            VStack(alignment: .leading, spacing: 1) {
                                                Text("Mesa \(p.tableNumber)")
                                                    .font(.caption.weight(.bold))
                                                Text("Cambio \(vm.formatCurrency(p.changeSnapshot))")
                                                    .font(.caption2)
                                                    .foregroundColor(.white.opacity(0.85))
                                            }
                                        }
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .background(Color.green.opacity(0.9))
                                        .clipShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                    }
                }

                if vm.tableViewMode == .cards {
                    // Scroll content
                    ScrollView {
                        VStack(spacing: 0) {
                            deliveryRow
                                .padding(.top, 16)

                            if !vm.filteredTables.isEmpty {
                                Rectangle()
                                    .fill(Color.white.opacity(0.1))
                                    .frame(height: 1)
                                    .padding(.vertical, 20)
                                    .padding(.horizontal, 16)
                            }

                            if !vm.filteredTables.isEmpty {
                                VStack(alignment: .leading, spacing: 12) {
                                    HStack {
                                        Text("MESAS")
                                            .font(.caption.weight(.bold))
                                            .foregroundColor(.gray)
                                        Spacer()
                                        Text("\(cardTables.count) mesas")
                                            .font(.caption2)
                                            .foregroundColor(.gray)
                                    }
                                    .padding(.horizontal, 16)

                                    LazyVGrid(columns: [
                                        GridItem(.flexible(), spacing: 10),
                                        GridItem(.flexible(), spacing: 10),
                                        GridItem(.flexible(), spacing: 10),
                                        GridItem(.flexible(), spacing: 10)
                                    ], spacing: 10) {
                                        ForEach(cardTables) { table in
                                            TableCardView(
                                                table: table,
                                                mergedMembers: mergedMembers(of: table),
                                                hasReadyItems: vm.tablesWithReadyItems.contains(table.id),
                                                hasDraft: vm.tablesWithDraft.contains(table.id),
                                                presence: vm.presenceBadge(for: table),
                                                currentTime: currentTime,
                                                mergeMode: vm.mergeModeActive,
                                                isSelectedForMerge: vm.selectedForMerge.contains(table.id),
                                                action: {
                                                    if vm.mergeModeActive {
                                                        vm.toggleMergeSelection(table)
                                                    } else {
                                                        vm.handleSelectTable(table)
                                                    }
                                                },
                                                onStartMerge: { vm.startMergeMode(preselecting: table) },
                                                onUnmerge: { Task { await vm.unmergeTable(table) } },
                                                onRush: rushHandler(orderId: table.activeOrder?.id),
                                                onHold: holdHandler(orderId: table.activeOrder?.id)
                                            )
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                }
                            }
                        }
                        .padding(.bottom, 50)
                    }
                    .refreshable {
                        await vm.fetchData()
                    }
                } else {
                    // MAPA DE MESAS — fills the remaining screen; no outer ScrollView
                    // so the map gets as much of the iPad's height as possible.
                    TableMapView(vm: vm)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .animation(.snappy, value: vm.mergeModeActive)

            // New Order Dialog overlay
            if vm.showCustomerNameDialog {
                Color.black.opacity(0.6)
                    .ignoresSafeArea()
                    .onTapGesture { vm.showCustomerNameDialog = false }

                CustomerNameDialog(vm: vm)
                    .frame(maxWidth: 440)
                    .contentShape(Rectangle())
                    .onTapGesture {}
            }
        }
        .overlay(alignment: .bottom) {
            if vm.mergeModeActive {
                mergeModeBanner
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: vm.mergeModeActive)
        .alert("¿Unir estas mesas?", isPresented: $vm.showMergeConfirmation) {
            Button("Unir mesas") { Task { await vm.confirmMerge() } }
            Button("Cancelar", role: .cancel) { }
        } message: {
            Text("Se combinarán en una sola mesa temporalmente; se separan solas al cerrar la cuenta o cancelar la reservación.")
        }
        .sheet(isPresented: $vm.showInitialGuestDialog) {
            InitialGuestCountDialog(vm: vm)
                // Más alto si hay gente en la lista de espera (sale la pregunta).
                .presentationDetents([.height(400 + WaitlistGuestPicker.extraSheetHeight)])
                .presentationDragIndicator(.visible)
        }
        .onReceive(timer) { _ in
            currentTime = Date()
        }
        .sheet(isPresented: $vm.showReservations, onDismiss: {
            vm.pendingReservationsCount = 0
        }) {
            UpcomingReservationsView()
        }
        .fullScreenCover(isPresented: $vm.showSettings) {
            SettingsView(vm: vm)
                .presentationBackground(.clear)
        }
    }

    private func rushHandler(orderId: String?) -> () -> Void {
        {
            guard let orderId else { return }
            Task {
                do {
                    let order = try await APIService.shared.fetchOrder(orderId: orderId)
                    if order.priority == 1 {
                        try await APIService.shared.unrushOrder(orderId: orderId)
                    } else {
                        try await APIService.shared.rushOrder(orderId: orderId)
                    }
                } catch {
                    print("❌ Error toggling rush: \(error)")
                }
            }
        }
    }

    private func holdHandler(orderId: String?) -> () -> Void {
        {
            guard let orderId else { return }
            Task {
                do {
                    let order = try await APIService.shared.fetchOrder(orderId: orderId)
                    if order.onHold == true {
                        try await APIService.shared.unholdOrder(orderId: orderId)
                    } else {
                        try await APIService.shared.holdOrder(orderId: orderId)
                    }
                } catch {
                    print("❌ Error toggling hold: \(error)")
                }
            }
        }
    }
    
    // MARK: - Initial Guest Count Dialog
    
    struct InitialGuestCountDialog: View {
        @ObservedObject var vm: POSViewModel
        /// Grupo de la lista de espera elegido aquí; al Confirmar se marca "Pasó".
        @State private var waitlistEntryId: String?

        /// Mesas que se están abriendo (unidas = varias).
        private var openingTableCount: Int {
            guard let gid = vm.selectedTable?.mergeGroupId else { return 1 }
            return max(1, vm.tables.filter { $0.mergeGroupId == gid }.count)
        }
        
        private var pickedEntry: WaitlistEntry? { WaitlistGuestPicker.entry(waitlistEntryId) }

        /// "Mesas 1+6" si se abre un grupo unido, si no el nombre de la mesa.
        private func tableLabel(_ table: Table) -> String {
            guard let gid = table.mergeGroupId else { return table.displayName }
            let numbers = vm.tables.filter { $0.mergeGroupId == gid }.map(\.number)
                .sorted { (Int($0) ?? 0) < (Int($1) ?? 0) }
            return numbers.count > 1 ? "Mesas " + numbers.joined(separator: "+") : table.displayName
        }

        var body: some View {
            VStack(spacing: 22) {
                VStack(spacing: 8) {
                    Text("¿Cuántas personas?")
                        .font(.title2.bold())
                        .foregroundColor(.white)
                    
                    if let table = vm.selectedTable {
                        Text(tableLabel(table))
                            .font(.subheadline)
                            .foregroundColor(Color(white: 0.6))
                    }
                }
                
                HStack(spacing: 16) {
                    Button {
                        if vm.tempGuestCount > 1 {
                            vm.tempGuestCount -= 1
                        }
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .font(.system(size: 44))
                            .foregroundColor(vm.tempGuestCount > 1 ? .blue : Color(white: 0.3))
                    }
                    .disabled(vm.tempGuestCount <= 1)
                    
                    Text("\(vm.tempGuestCount)")
                        .font(.system(size: 56, weight: .bold))
                        .foregroundColor(.white)
                        .frame(minWidth: 100)
                    
                    Button {
                        if vm.tempGuestCount < 25 {
                            vm.tempGuestCount += 1
                        }
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 44))
                            .foregroundColor(.blue)
                    }
                }

                WaitlistGuestPicker(tableCount: openingTableCount, selectedEntryId: $waitlistEntryId) { size in
                    vm.tempGuestCount = size
                }

                Button {
                    WaitlistGuestPicker.confirm(waitlistEntryId)
                    vm.confirmInitialGuestCount()
                } label: {
                    // Con un grupo de la lista elegido, el botón dice con quién se sigue.
                    // No "Sentar": este diálogo sale cuando ya se sentaron y leyeron la carta.
                    Text(pickedEntry.map { "Continuar con \($0.name)" } ?? "Confirmar")
                        .lineLimit(1)
                        .font(.headline.bold())
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(
                            LinearGradient(colors: [Color.blue, Color.blue.opacity(0.8)], startPoint: .top, endPoint: .bottom)
                        )
                        .clipShape(Capsule())
                        .shadow(color: Color.blue.opacity(0.3), radius: 8, y: 4)
                }
                // Con la lista de espera abajo, el botón va del mismo ancho que
                // sus renglones; sin ella, conserva su margen de siempre.
                .padding(.horizontal, WaitlistViewModel.shared.waiting.isEmpty ? 32 : 0)
            }
            .padding(32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
    
    
    
    // MARK: - Header (clean style)
    
    private var header: some View {
        HStack(spacing: 16) {
            HStack(spacing: 6) {
                Image(systemName: "fork.knife.circle.fill")
                    .font(.system(size: 20))
                    .foregroundColor(.white.opacity(0.85))
                Text("Mesas")
                    .font(.headline.weight(.bold))
                    .foregroundColor(.white)
            }

            viewControlsGroup

            Spacer(minLength: 12)

            if vm.config.takeoutEnabled || vm.config.deliveryEnabled {
                nuevaOrdenMenu
            }

            profileMenu
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    // MARK: - Perfil (reservas + ajustes + logout, un solo chip con menú)

    private var profileMenu: some View {
        Menu {
            Section(vm.employeeName ?? "Usuario") {
                Button {
                    vm.showReservations = true
                } label: {
                    if vm.pendingReservationsCount > 0 {
                        Label("Reservas (\(vm.pendingReservationsCount))", systemImage: "calendar")
                    } else {
                        Label("Reservas", systemImage: "calendar")
                    }
                }

                Button {
                    vm.showSettings = true
                } label: {
                    Label("Ajustes", systemImage: "gearshape.fill")
                }
            }

            Divider()

            Button(role: .destructive) {
                vm.clearSession()
            } label: {
                Label("Cerrar sesión", systemImage: "rectangle.portrait.and.arrow.right")
            }
        } label: {
            HStack(spacing: 8) {
                ZStack(alignment: .topTrailing) {
                    Circle()
                        .fill(Color.white.opacity(0.1))
                        .overlay(Circle().stroke(Color.white.opacity(0.14), lineWidth: 1))
                        .frame(width: 32, height: 32)
                        .overlay {
                            Image(systemName: "person.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.white.opacity(0.75))
                        }

                    if vm.pendingReservationsCount > 0 {
                        Text("\(vm.pendingReservationsCount)")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.purple)
                            .clipShape(Capsule())
                            .offset(x: 5, y: -3)
                    }
                }

                Text(vm.employeeName ?? "Usuario")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)

                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.white.opacity(0.5))
            }
            .padding(.leading, 5)
            .padding(.trailing, 14)
            .frame(height: 46)
            .background {
                Capsule()
                    .fill(Color.white.opacity(0.08))
                    .overlay(Capsule().stroke(Color.white.opacity(0.1), lineWidth: 1))
            }
        }
    }

    // MARK: - Mesas unidas en Cards
    // Igual que el mapa (`MergedTableChip`): un grupo unido es UNA sola tarjeta,
    // la de la mesa principal. Las demás del grupo no se dibujan.

    /// `filteredTables` sin los miembros no-principales de un grupo unido.
    private var cardTables: [Table] {
        vm.filteredTables.filter { table in
            guard let gid = table.mergeGroupId, table.isMergePrimary != true else { return true }
            return !vm.tables.contains { $0.id == gid }
        }
    }

    /// Mesas del grupo de una principal (ella primero, luego por número). Vacío si no está unida.
    private func mergedMembers(of table: Table) -> [Table] {
        guard table.isMerged, table.isMergePrimary == true else { return [] }
        let others = vm.tables
            .filter { $0.mergeGroupId == table.id && $0.id != table.id }
            .sorted { (Int($0.number) ?? 0) < (Int($1.number) ?? 0) }
        return others.isEmpty ? [] : [table] + others
    }

    // MARK: - Merge mode banner (shown in both Cards and Mapa while combining tables)

    @ViewBuilder
    private var mergeModeBanner: some View {
        let count = vm.selectedForMerge.count
        HStack(spacing: 14) {
            if vm.isMerging {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                Text("Combinando mesas…")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.white)
            } else {
                Image(systemName: "link.circle.fill")
                    .font(.system(size: 18))
                    .foregroundColor(.blue)
                Text(
                    count == 0
                        ? "Toca las mesas que quieras combinar"
                        : "\(count) mesa\(count == 1 ? "" : "s") seleccionada\(count == 1 ? "" : "s")"
                )
                .font(.subheadline.weight(.medium))
                .foregroundColor(.white)

                Button("Cancelar") { vm.cancelMergeMode() }
                    .buttonStyle(HeaderPillButtonStyle(tint: .red))

                Button("Unir") { vm.showMergeConfirmation = true }
                    .buttonStyle(HeaderPillButtonStyle(tint: .blue))
                    .disabled(count < 2)
                    .opacity(count < 2 ? 0.4 : 1)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular.interactive(), in: Capsule())
        .animation(.snappy, value: vm.isMerging)
    }

    // MARK: - Cards / Mapa toggle + filtro (una sola cápsula agrupada)

    private var viewControlsGroup: some View {
        HStack(spacing: 2) {
            viewModeButton(mode: .cards, systemImage: "square.grid.2x2.fill")
            viewModeButton(mode: .mapa, systemImage: "map.fill")

            Rectangle()
                .fill(Color.white.opacity(0.1))
                .frame(width: 1, height: 18)
                .padding(.horizontal, 4)

            filterMenu
        }
        .padding(4)
        .background {
            Capsule().fill(Color.white.opacity(0.08))
        }
    }

    private func viewModeButton(mode: POSViewModel.TableViewMode, systemImage: String) -> some View {
        let isActive = vm.tableViewMode == mode
        return Button {
            withAnimation(.snappy) {
                vm.tableViewMode = mode
            }
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(isActive ? .white : Color(white: 0.5))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background {
                    if isActive {
                        Capsule().fill(Color.blue.opacity(0.7))
                    }
                }
        }
        .buttonStyle(.plain)
    }

    private var filterMenu: some View {
        Menu {
            ForEach(POSViewModel.TableFilter.allCases, id: \.self) { filter in
                let count: Int = {
                    switch filter {
                    case .all: return vm.tables.count
                    case .available: return vm.tables.filter { $0.isAvailable }.count
                    case .occupied: return vm.tables.filter { $0.isOccupied }.count
                    case .reserved: return vm.tables.filter { $0.isReserved }.count
                    }
                }()
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.75)) {
                        vm.tableFilter = filter
                    }
                } label: {
                    Label("\(filter.rawValue) (\(count))", systemImage: vm.tableFilter == filter ? "checkmark" : "")
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                Text(vm.tableFilter.rawValue)
                    .font(.caption.weight(.semibold))
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .bold))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
    }

    @ViewBuilder
    private var nuevaOrdenMenu: some View {
        let menuContent = Menu {
            if vm.config.takeoutEnabled {
                Button {
                    vm.handleNewDeliveryOrder()
                } label: {
                    Label("Para llevar", systemImage: "bag")
                }
            }
            if vm.config.deliveryEnabled {
                Button {
                    vm.handleNewPlatformDeliveryOrder()
                } label: {
                    Label("Delivery", systemImage: "bicycle")
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "plus")
                    .font(.subheadline.weight(.bold))
                Text("Nueva Orden")
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .frame(height: 46)
            .background {
                Capsule().fill(Color.blue)
            }
        }

        // Fondo armado a mano (en vez de .buttonStyle(.glassProminent), que
        // agrega su propio padding interno encima del frame(height:) de
        // arriba) para que mida exactamente los mismos 46pt que profileMenu.
        menuContent
    }
    
    // MARK: - Delivery Row (horizontal scroll)
    
    private var deliveryRow: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("ÓRDENES")
                    .font(.caption.weight(.bold))
                    .foregroundColor(.gray)
                Spacer()
                let totalOrders = vm.deliveryOrders.count + vm.platformDeliveryOrders.count
                if totalOrders > 0 {
                    Text("\(totalOrders) activas")
                        .font(.caption2)
                        .foregroundColor(.gray)
                }
            }
            .padding(.horizontal, 16)
            
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    deliveryCards
                }
                .padding(.horizontal, 16)
            }
        }
    }

    @ViewBuilder
    private var deliveryCards: some View {
        ForEach(vm.deliveryOrders) { order in
            DeliveryCompactCard(
                order: order,
                source: "Para Llevar",
                action: { vm.handleSelectDeliveryOrder(order) },
                onRush: rushHandler(orderId: order.id),
                onHold: holdHandler(orderId: order.id)
            )
        }

        ForEach(vm.platformDeliveryOrders) { order in
            DeliveryCompactCard(
                order: order,
                source: order.detectedPlatform ?? "Delivery",
                action: { vm.handleSelectDeliveryOrder(order) },
                onRush: rushHandler(orderId: order.id),
                onHold: holdHandler(orderId: order.id)
            )
        }
    }

    // MARK: - Compact Delivery Cards
}

// MARK: - Delivery Orders Sheet (Mapa mode)

struct DeliveryOrdersSheet: View {
    @ObservedObject var vm: POSViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 10)], spacing: 10) {
                    ForEach(vm.deliveryOrders) { order in
                        DeliveryCompactCard(
                            order: order,
                            source: "Para Llevar",
                            action: {
                                dismiss()
                                vm.handleSelectDeliveryOrder(order)
                            },
                            onRush: rushHandler(orderId: order.id),
                            onHold: holdHandler(orderId: order.id)
                        )
                    }
                    ForEach(vm.platformDeliveryOrders) { order in
                        DeliveryCompactCard(
                            order: order,
                            source: order.detectedPlatform ?? "Delivery",
                            action: {
                                dismiss()
                                vm.handleSelectDeliveryOrder(order)
                            },
                            onRush: rushHandler(orderId: order.id),
                            onHold: holdHandler(orderId: order.id)
                        )
                    }
                }
                .padding(16)
            }
            .navigationTitle("Órdenes activas")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Cerrar") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func rushHandler(orderId: String) -> () -> Void {
        {
            Task {
                do {
                    let fetched = try await APIService.shared.fetchOrder(orderId: orderId)
                    if fetched.priority == 1 {
                        try await APIService.shared.unrushOrder(orderId: orderId)
                    } else {
                        try await APIService.shared.rushOrder(orderId: orderId)
                    }
                } catch {
                    print("❌ Error toggling rush: \(error)")
                }
            }
        }
    }

    private func holdHandler(orderId: String) -> () -> Void {
        {
            Task {
                do {
                    let fetched = try await APIService.shared.fetchOrder(orderId: orderId)
                    if fetched.onHold == true {
                        try await APIService.shared.unholdOrder(orderId: orderId)
                    } else {
                        try await APIService.shared.holdOrder(orderId: orderId)
                    }
                } catch {
                    print("❌ Error toggling hold: \(error)")
                }
            }
        }
    }
}

// MARK: - Minimalist Order Card

struct DeliveryCompactCard: View {
    let order: Order
    let source: String
    let action: () -> Void
    var onRush: (() -> Void)?
    var onHold: (() -> Void)?
    
    private var statusColor: Color {
        switch order.status {
        case "pending": return .orange
        case "preparing": return .blue
        case "ready": return .green
        case "delivered": return Color(.systemBlue)
        case "cancelled": return .red
        default: return .gray
        }
    }
    
    private var statusLabel: String {
        switch order.status {
        case "pending": return "Pendiente"
        case "preparing": return "Preparando"
        case "ready": return "Listo"
        case "delivered": return "Entregado"
        case "cancelled": return "Cancelado"
        default: return order.status
        }
    }
    
    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                // Top row: Name + Order # + badges
                HStack(alignment: .top) {
                    Text(order.displayName.replacingOccurrences(of: " [ENVIO]", with: ""))
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    
                    Spacer()
                    
                    HStack(spacing: 4) {
                        if order.onHold == true {
                            HStack(spacing: 2) {
                                Image(systemName: "pause.fill")
                                    .font(.system(size: 8))
                                Text("EN ESPERA")
                                    .font(.system(size: 8, weight: .black))
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.red.opacity(0.85))
                            .clipShape(Capsule())
                        }
                        if order.priority == 1 {
                            HStack(spacing: 2) {
                                Image(systemName: "flame.fill")
                                    .font(.system(size: 8))
                                Text("RUSH")
                                    .font(.system(size: 8, weight: .black))
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.85))
                            .clipShape(Capsule())
                        }
                        Text("#\(order.orderNumber)")
                            .font(.caption.weight(.medium))
                            .foregroundColor(.gray)
                    }
                }
                
                // Middle row: items + source
                HStack(spacing: 4) {
                    Text("\(order.items?.count ?? 0) items")
                        .font(.caption)
                        .foregroundColor(.gray)
                    
                    Text("•")
                        .font(.caption)
                        .foregroundColor(Color(white: 0.35))
                    
                    Text(source)
                        .font(.caption.weight(.medium))
                        .foregroundColor(Color(white: 0.6))
                }
                
                // Status pill
                HStack {
                    Text(statusLabel)
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(statusColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(statusColor.opacity(0.12))
                        )
                    
                    Spacer()
                }
            }
            .frame(width: 200, alignment: .leading)
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(order.onHold == true ? Color.red.opacity(0.08) : Color.white.opacity(0.05))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(
                                order.onHold == true ? Color.red.opacity(0.4) :
                                order.priority == 1 ? Color.orange.opacity(0.4) :
                                Color.white.opacity(0.08),
                                lineWidth: 1
                            )
                    )
            )
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                onRush?()
            } label: {
                Label(order.priority == 1 ? "Quitar Rush" : "Rush Orden", systemImage: "flame.fill")
            }
            Button {
                onHold?()
            } label: {
                Label(order.onHold == true ? "Reanudar Orden" : "Pausar Orden", systemImage: "pause.fill")
            }
        }
    }
}

// MARK: - Table Card (clean style like Bruma_waitress)

struct TableCardView: View {
    let table: Table
    /// Si es la principal de un grupo unido: todas las mesas del grupo (ella primero).
    /// La tarjeta se dibuja como una sola mesa "3+4", igual que en el mapa.
    var mergedMembers: [Table] = []
    let hasReadyItems: Bool
    let hasDraft: Bool
    /// Otro iPad en esta mesa / cobrándola (ver `POSViewModel.presenceBadge`).
    var presence: TablePresenceBadge? = nil
    let currentTime: Date
    var mergeMode: Bool = false
    var isSelectedForMerge: Bool = false
    let action: () -> Void
    var onStartMerge: (() -> Void)?
    var onUnmerge: (() -> Void)?
    var onRush: (() -> Void)?
    var onHold: (() -> Void)?

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                VStack(spacing: 6) {
                    HStack(spacing: 6) {
                        Text(isMergedCard ? mergedMembers.map(\.number).joined(separator: "+") : table.number)
                            .font(.system(size: isMergedCard ? 24 : 28, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                        Spacer()
                        
                        // Hold badge
                        if table.activeOrder?.onHold == true {
                            HStack(spacing: 3) {
                                Image(systemName: "pause.fill")
                                    .font(.system(size: 9))
                                Text("EN ESPERA")
                                    .font(.system(size: 9, weight: .black))
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.red.opacity(0.85))
                            .clipShape(Capsule())
                        }
                        
                        // Rush badge
                        if table.activeOrder?.priority == 1 {
                            HStack(spacing: 3) {
                                Image(systemName: "flame.fill")
                                    .font(.system(size: 9))
                                Text("RUSH")
                                    .font(.system(size: 9, weight: .black))
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.orange.opacity(0.85))
                            .clipShape(Capsule())
                        }
                        
                        if hasReadyItems {
                            HStack(spacing: 3) {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 10))
                                Text("Listo")
                                    .font(.system(size: 9, weight: .bold))
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(.green)
                            .clipShape(Capsule())
                        }

                        // Se estaba comandando esta mesa (o se creó "para
                        // llevar" desde aquí) y se salió sin mandar a
                        // cocina — el borrador quedó guardado, ver
                        // `POSViewModel.persistDraftIfNeeded`.
                        if hasDraft {
                            HStack(spacing: 3) {
                                Image(systemName: "square.and.pencil")
                                    .font(.system(size: 9))
                                Text("Borrador")
                                    .font(.system(size: 9, weight: .black))
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.blue.opacity(0.85))
                            .clipShape(Capsule())
                        }
                        if table.isAvailable {
                            Image(systemName: "chair.fill")
                                .font(.system(size: 14))
                                .foregroundColor(.green.opacity(0.6))
                        } else if table.isOccupied, let guestCount = table.guestCount, guestCount > 0 {
                            HStack(spacing: 2) {
                                Image(systemName: "person.fill")
                                    .font(.system(size: 10))
                                Text("\(guestCount)")
                                    .font(.system(size: 12, weight: .bold))
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.white.opacity(0.12))
                            .clipShape(Capsule())
                        }
                    }
                    
                    if let presence {
                        HStack(spacing: 3) {
                            Image(systemName: presence.isPaying ? "creditcard.fill" : "person.fill")
                                .font(.system(size: 9))
                            Text(presence.label)
                                .font(.system(size: 10, weight: .bold))
                                .lineLimit(1)
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background((presence.isPaying ? Color.purple : Color.blue).opacity(0.85))
                        .clipShape(Capsule())
                    }

                    if table.isOccupied, let activeOrder = table.activeOrder {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Table.kitchenStatusColor(activeOrder.status))
                                .frame(width: 5, height: 5)
                            Text(kitchenStatusLabel(activeOrder.status))
                                .font(.caption2.weight(.medium))
                                .foregroundColor(Table.kitchenStatusColor(activeOrder.status))
                        }
                    } else if isMergedCard {
                        Label("Combinadas · \(mergedMembers.reduce(0) { $0 + $1.capacity })p", systemImage: "link")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.blue)
                    } else {
                        Text(table.name ?? "Mesa")
                            .font(.caption2)
                            .foregroundColor(.gray)
                    }

                    HStack(spacing: 4) {
                        Circle()
                            .fill(table.statusColor)
                            .frame(width: 6, height: 6)
                        Text(table.statusLabel)
                            .font(.caption2.weight(.medium))
                            .foregroundColor(table.statusColor)
                        if table.isOccupied, let elapsed = occupancyTime(table) {
                            Text("· \(elapsed)")
                                .font(.caption2)
                                .foregroundColor(.gray)
                        }
                    }
                    
                    if let reservation = table.nextReservation {
                        HStack(spacing: 4) {
                            Image(systemName: "calendar")
                                .font(.caption2)
                                .foregroundColor(.purple)
                            Text("Reservada - \(reservation.reservationTime)")
                                .font(.caption2.weight(.medium))
                                .foregroundColor(.purple)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(10)

                if mergeMode {
                    Image(systemName: isSelectedForMerge ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 22))
                        .foregroundColor(isSelectedForMerge ? .blue : .white.opacity(0.7))
                        .background(Circle().fill(Color.black.opacity(0.5)).padding(-3))
                        .padding(6)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 115)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(table.backgroundColor)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(isSelectedForMerge || isMergedCard ? Color.blue : table.borderColor, lineWidth: isSelectedForMerge ? 3 : (hasReadyItems || isMergedCard ? 2 : 1))
                    )
            )
        }
        .buttonStyle(.plain)
        .contextMenu {
            if table.isOccupied, let activeOrder = table.activeOrder {
                Button {
                    onRush?()
                } label: {
                    Label(activeOrder.priority == 1 ? "Quitar Rush" : "Rush Orden", systemImage: "flame.fill")
                }
                Button {
                    onHold?()
                } label: {
                    Label(activeOrder.onHold == true ? "Reanudar Orden" : "Pausar Orden", systemImage: "pause.fill")
                }
            }
            if !mergeMode {
                if table.isMerged {
                    Button(role: .destructive) {
                        onUnmerge?()
                    } label: {
                        Label("Separar mesas", systemImage: "link.badge.plus")
                    }
                } else {
                    Button {
                        onStartMerge?()
                    } label: {
                        Label("Combinar mesas", systemImage: "link")
                    }
                }
            }
        }
    }
    
    private var isMergedCard: Bool { mergedMembers.count > 1 }

    private func kitchenStatusLabel(_ status: String) -> String {
        switch status {
        case "pending": return "Sin enviar"
        case "preparing": return "En cocina"
        case "ready": return "Listo"
        case "delivered": return "Entregado"
        case "completed": return "Completado"
        default: return status
        }
    }
    
    private func occupancyTime(_ table: Table) -> String? {
        guard let createdAt = table.activeOrder?.createdAt else { return nil }
        
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = isoFormatter.date(from: createdAt) else {
            isoFormatter.formatOptions = [.withInternetDateTime]
            guard let date = isoFormatter.date(from: createdAt) else { return nil }
            let elapsed = currentTime.timeIntervalSince(date)
            return formatElapsedTime(elapsed)
        }
        let elapsed = currentTime.timeIntervalSince(date)
        return formatElapsedTime(elapsed)
    }
    
    private func formatElapsedTime(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds) / 60
        let hours = minutes / 60
        let days = hours / 24
        let remainingHours = hours % 24
        let remainingMinutes = minutes % 60
        
        if days > 0 {
            if remainingHours > 0 {
                return "\(days)d \(remainingHours)h"
            } else {
                return "\(days)d"
            }
        } else if hours > 0 {
            return "\(hours)h \(remainingMinutes)m"
        } else {
            return "\(minutes)m"
        }
    }
}

// MARK: - Header Pill Button Style

struct HeaderPillButtonStyle: ButtonStyle {
    var tint: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundColor(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(tint.opacity(0.8))
            .clipShape(Capsule())
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

// MARK: - Scale Button Style (hover:scale-[1.02] equivalent)

struct ScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 1.02 : 1.0)
            .animation(.easeInOut(duration: 0.15), value: configuration.isPressed)
    }
}

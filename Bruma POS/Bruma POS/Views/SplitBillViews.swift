import SwiftUI

/// Dividir la cuenta en tickets, todo en una pantalla: arriba los tickets con su
/// total, abajo la cuenta completa con precios. Se elige un ticket y se toca lo
/// que va en él. Los incluidos de un paquete van dentro de su tarjeta, como en
/// el carrito, y siempre siguen a su platillo.
struct SplitBillView: View {
    @ObservedObject var vm: POSViewModel

    /// Platillo de otro ticket que se quiere pasar al activo, en espera de confirmar.
    @State private var pendingMove: CartItem?

    private static let palette: [Color] = [.blue, .purple, .orange, .teal, .pink, .green, .indigo, .red]
    static func color(_ ticket: Int) -> Color { palette[ticket % palette.count] }

    private var activeTicket: Int { vm.currentPersonIndex }

    var body: some View {
        VStack(spacing: 0) {
            header
            ticketStrip
            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 8) {
                    ForEach(vm.splittableItems, id: \.splitRowId) { item in
                        SplitItemCard(vm: vm, item: item, ticket: activeTicket) { pendingMove = item }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
            }
            footer
        }
        .alert(
            "¿Cambiar de ticket?",
            isPresented: Binding(get: { pendingMove != nil }, set: { if !$0 { pendingMove = nil } }),
            presenting: pendingMove
        ) { item in
            Button("Cancelar", role: .cancel) {}
            Button("Pasar a Ticket \(activeTicket + 1)") {
                withAnimation(.snappy) { vm.moveSplitItem(item, to: activeTicket) }
            }
        } message: { item in
            Text("\(item.quantity)× \(item.productName) ya está en \(vm.splitLocationLabel(item, excluding: activeTicket)). Se va a quitar de ahí y pasará a Ticket \(activeTicket + 1).")
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Dividir cuenta")
                    .font(.title2.weight(.bold))
                    .foregroundColor(.white)
                Text("Elige un ticket y toca lo que va en él")
                    .font(.subheadline)
                    .foregroundColor(.gray)
            }
            Spacer(minLength: 12)
            headerPill("Por asiento") { vm.splitBySeat() }
            headerPill("Limpiar") { vm.itemAssignments = [:] }
                .disabled(vm.splitFilledTickets.isEmpty)
            Button {
                withAnimation(.spring(response: 0.4, dampingFraction: 0.82)) {
                    vm.paymentStep = "payment"
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .bold))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.flatCircleNeutral)
            .accessibilityLabel("Regresar al cobro")
        }
        .disabled(vm.confirmingOrder)
        .padding(.horizontal, 24)
        .padding(.top, 16)
        .padding(.bottom, 12)
    }

    private func headerPill(_ title: String, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap()
            withAnimation(.snappy, action)
        } label: {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 16)
                .frame(height: 44)
        }
        .buttonStyle(.flatCapsuleNeutral)
    }

    private var ticketStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(0..<vm.splitTicketCount, id: \.self) { ticketCard($0) }
                if vm.splitTicketCount < 12 {
                    Button {
                        Haptics.tap()
                        withAnimation(.snappy) {
                            vm.splitTicketCount += 1
                            vm.currentPersonIndex = vm.splitTicketCount - 1
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundColor(.gray)
                            .frame(width: 60, height: 92)
                            .background(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.18), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Agregar ticket")
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 2)
        }
        .disabled(vm.confirmingOrder)
    }

    private func ticketCard(_ ticket: Int) -> some View {
        let isActive = ticket == activeTicket
        let units = vm.splitTicketUnits(ticket)
        let color = Self.color(ticket)
        return Button {
            Haptics.tap()
            withAnimation(.snappy) { vm.currentPersonIndex = ticket }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text("Ticket \(ticket + 1)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(isActive ? .white : color)
                Text(vm.formatCurrency(vm.splitTicketTotal(ticket)))
                    .font(.title3.weight(.bold))
                    .monospacedDigit()
                    .foregroundColor(.white)
                    .contentTransition(.numericText())
                Text(units == 0 ? "Vacío" : units == 1 ? "1 platillo" : "\(units) platillos")
                    .font(.caption)
                    .foregroundColor(.white.opacity(isActive ? 0.8 : 0.5))
            }
            .padding(.horizontal, 14)
            .frame(width: 148, height: 92, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(isActive ? color : Color.white.opacity(0.05))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .contextMenu {
            Button(role: .destructive) {
                withAnimation(.snappy) { vm.removeSplitTicket(ticket) }
            } label: {
                Label("Eliminar ticket \(ticket + 1)", systemImage: "trash")
            }
            .disabled(vm.splitTicketCount <= 2)
            if vm.splitTicketCount <= 2 {
                Text("Se necesitan al menos 2 tickets")
            } else if units > 0 {
                Text("Sus platillos quedan sin asignar")
            }
        }
    }

    private var footer: some View {
        let unassigned = vm.splitUnassignedUnits
        let canCreate = vm.splitResultCount > 1
        return VStack(spacing: 12) {
            HStack(spacing: 8) {
                if unassigned > 0 {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sin asignar: \(unassigned == 1 ? "1 platillo" : "\(unassigned) platillos") · \(vm.formatCurrency(vm.splitUnassignedTotal))")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.orange)
                        Text("Se queda en su propio ticket")
                            .font(.caption)
                            .foregroundColor(.gray)
                    }
                } else {
                    Label("Todo asignado", systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.green)
                }
                Spacer()
                Button {
                    Task { await vm.printSplitPreAccount(ticket: activeTicket) }
                } label: {
                    Label("Imprimir ticket \(activeTicket + 1)", systemImage: "printer.fill")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16)
                        .frame(height: 44)
                }
                .buttonStyle(.flatCapsuleNeutral)
                .disabled(vm.splitTicketUnits(activeTicket) == 0)
            }

            Button {
                Haptics.tap()
                vm.handleCreateSplitTickets()
            } label: {
                Group {
                    if vm.confirmingOrder {
                        ProgressView().tint(.white)
                    } else {
                        Text(canCreate ? "Crear \(vm.splitResultCount) tickets" : "Reparte en al menos 2 tickets")
                            .font(.headline.weight(.bold))
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 56)
            }
            .buttonStyle(.flatCapsule(.blue))
            .disabled(!canCreate || vm.confirmingOrder)
        }
        .padding(.horizontal, 24)
        .padding(.top, 14)
        .padding(.bottom, 20)
        .overlay(alignment: .top) { Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1) }
    }
}

private extension CartItem {
    /// Estable entre recargas del carrito (el id local se regenera).
    var splitRowId: String { itemId ?? id.uuidString }
}

// MARK: - Renglón

private struct SplitItemCard: View {
    @ObservedObject var vm: POSViewModel
    let item: CartItem
    let ticket: Int
    let requestMove: () -> Void

    private var color: Color { SplitBillView.color(ticket) }
    private var assignedHere: Int { vm.splitAssigned(item, to: ticket) }

    var body: some View {
        let children = vm.packageChildren(of: item)
        let isPackage = item.packageLabel != nil || !children.isEmpty
        let isHere = assignedHere > 0
        let isLocked = vm.isSplitItemLocked(item, in: ticket)

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: isLocked ? "lock.fill" : isHere ? "checkmark.circle.fill" : "circle")
                    .font(isLocked ? .body : .title2)
                    .frame(width: 28, height: 28)
                    .foregroundColor(isHere ? color : Color(white: 0.4))

                VStack(alignment: .leading, spacing: 5) {
                    if isPackage {
                        Label(item.packageLabel ?? "Paquete", systemImage: "shippingbox.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.blue)
                    }
                    Text("\(item.quantity)× \(item.productName)")
                        .font(.body.weight(.semibold))
                        .foregroundColor(.white)
                        .fixedSize(horizontal: false, vertical: true)
                    detail(item)
                    HStack(spacing: 6) {
                        chip(item.seat == "C" ? "Centro" : "Asiento \(item.seat)", color: .gray)
                        ForEach(0..<vm.splitTicketCount, id: \.self) { other in
                            let quantity = vm.splitAssigned(item, to: other)
                            if quantity > 0 {
                                chip(item.quantity > 1 ? "Ticket \(other + 1) · \(quantity)" : "Ticket \(other + 1)", color: SplitBillView.color(other))
                            }
                        }
                    }
                }
                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 2) {
                    Text(vm.formatCurrency(item.isGuest ? 0 : item.netTotal))
                        .font(.body.weight(.bold))
                        .monospacedDigit()
                        .foregroundColor(.white)
                    if item.isGuest {
                        Text(item.isLoyaltyReward ? "Premio" : "Invitado")
                            .font(.caption)
                            .foregroundColor(.gray)
                    } else if item.quantity > 1 {
                        Text("\(vm.formatCurrency(vm.splitUnitTotal(item))) c/u")
                            .font(.caption)
                            .foregroundColor(.gray)
                    }
                }
            }
            .padding(14)
            .opacity(isLocked ? 0.55 : 1)

            if !children.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(children.enumerated()), id: \.element.id) { position, child in
                        if position > 0 { Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1) }
                        HStack(alignment: .top, spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(child.quantity > 1 ? "\(child.quantity)× \(child.productName)" : child.productName)
                                    .font(.subheadline)
                                    .foregroundColor(.white)
                                detail(child)
                            }
                            Spacer()
                            Text("Incluido")
                                .font(.caption)
                                .foregroundColor(Color(white: 0.5))
                        }
                        .padding(.vertical, 9)
                    }
                }
                .padding(.horizontal, 12)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.black.opacity(0.3)))
                .padding(.leading, 48)
                .padding(.trailing, 14)
                .padding(.bottom, 14)
                .opacity(isLocked ? 0.55 : 1)
            }

            if isLocked {
                lockedRow
            } else if item.quantity > 1 {
                quantityRow
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(isHere ? color.opacity(0.14) : Color.white.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(isHere ? color : Color.white.opacity(0.1), lineWidth: isHere ? 1.5 : 1)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            guard !isLocked else { return }
            Haptics.tap()
            withAnimation(.snappy) { vm.toggleSplitItem(item) }
        }
        .disabled(vm.confirmingOrder)
        .accessibilityAddTraits(isHere ? [.isButton, .isSelected] : .isButton)
    }

    /// Ya está en otro ticket: se dice en cuál, y moverlo pide confirmación.
    private var lockedRow: some View {
        HStack(spacing: 10) {
            Text("Ya está en \(vm.splitLocationLabel(item, excluding: ticket))")
                .font(.subheadline.weight(.medium))
                .foregroundColor(Color(white: 0.75))
            Spacer(minLength: 8)
            Button {
                Haptics.tap()
                requestMove()
            } label: {
                Text("Asignar a este ticket")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16)
                    .frame(height: 44)
            }
            .buttonStyle(.flatCapsuleNeutral)
        }
        .padding(.leading, 54)
        .padding(.trailing, 14)
        .padding(.bottom, 12)
    }

    /// Varias unidades: cuántas van en el ticket activo.
    private var quantityRow: some View {
        HStack(spacing: 10) {
            Text("En ticket \(ticket + 1)")
                .font(.subheadline)
                .foregroundColor(.gray)
            Spacer()
            stepButton("minus", enabled: assignedHere > 0) { assignedHere - 1 }
            Text("\(assignedHere) de \(item.quantity)")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .foregroundColor(.white)
                .frame(minWidth: 54)
            stepButton("plus", enabled: vm.splitRemaining(item) > 0) { assignedHere + 1 }
        }
        .padding(.leading, 48)
        .padding(.trailing, 14)
        .padding(.bottom, 12)
    }

    private func stepButton(_ icon: String, enabled: Bool, value: @escaping () -> Int) -> some View {
        Button {
            Haptics.tap()
            withAnimation(.snappy) { vm.setSplitAssigned(item, to: ticket, quantity: value()) }
        } label: {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .bold))
                .frame(width: 40, height: 40)
        }
        .buttonStyle(.flatCircleNeutral)
        .disabled(!enabled)
        .accessibilityLabel(icon == "plus" ? "Agregar uno al ticket" : "Quitar uno del ticket")
    }

    @ViewBuilder
    private func detail(_ item: CartItem) -> some View {
        let text = [item.modifierSummary, item.notes].filter { !$0.isEmpty }.joined(separator: " · ")
        if !text.isEmpty {
            Text(text)
                .font(.caption)
                .foregroundColor(Color(white: 0.6))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func chip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundColor(color == .gray ? Color(white: 0.65) : .white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(color == .gray ? Color.white.opacity(0.07) : color.opacity(0.55)))
    }
}

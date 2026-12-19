//
//  ContentView.swift
//  BRUMA_Dispatch
//
//  Pase: riel horizontal de rondas, la más antigua a la izquierda.
//

import SwiftUI

struct ContentView: View {
    @StateObject private var viewModel = OrdersViewModel()
    @ObservedObject private var socket = SocketService.shared
    @AppStorage("kdsViewMode") private var kdsViewMode: String = "all"
    @Environment(\.scenePhase) private var scenePhase
    @State private var showSettings = false

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            statsBar
            if viewModel.isOffline {
                offlineBanner
            } else {
                PassTheme.line.frame(height: 1)
            }

            if viewModel.tickets.isEmpty {
                emptyState
            } else {
                PassRail(
                    tickets: viewModel.tickets,
                    leavingIds: viewModel.leavingIds,
                    reprintingTicketId: viewModel.reprintingTicketId,
                    canReprint: !viewModel.isOffline,
                    onToggleItem: { viewModel.toggleItem($0) },
                    onMarkAll: { viewModel.markRemaining($0) },
                    onHold: { viewModel.toggleHold($0) },
                    onReprint: { viewModel.reprint($0) }
                )
            }

            PassTheme.line.frame(height: 1)
            bottomBar
        }
        .underFloatingTabBar()
        .background(PassTheme.ground.ignoresSafeArea())
        .foregroundColor(PassTheme.text)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showSettings) {
            SettingsSheet(kdsViewMode: $kdsViewMode, isConnected: socket.isConnected,
                          usingLocalServer: viewModel.usingLocalServer, isOffline: viewModel.isOffline)
        }
        .onAppear {
            viewModel.viewMode = kdsViewMode
            // iPad fijo en la ventana: la pantalla no debe apagarse sola.
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onChange(of: kdsViewMode) { _, newValue in
            viewModel.viewMode = newValue
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { viewModel.refresh() }
        }
    }

    // MARK: — Barra superior

    /// Fila 1: PASE a la izquierda, reloj y botones a la derecha. El centro se
    /// deja libre a propósito: ahí flota la tab bar nativa (Comandas · Cocina).
    private var headerBar: some View {
        HStack(spacing: 16) {
            HStack(spacing: 10) {
                Text("PASE")
                    .font(.system(size: 24, weight: .black))
                    .kerning(2)
                    .fixedSize()
                Circle()
                    .fill(statusColor)
                    .frame(width: 9, height: 9)
                    .accessibilityLabel(statusLabel)
            }

            Spacer(minLength: 0)

            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(PassDate.hour(context.date))
                    .font(.system(size: 22, weight: .heavy))
                    .monospacedDigit()
                    .fixedSize()
            }

            HStack(spacing: 8) {
                headerButton(icon: "arrow.clockwise", label: "Forzar actualización") {
                    viewModel.refresh()
                }
                headerButton(icon: "slider.horizontal.3", label: "Ajustes") {
                    showSettings = true
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 60)
    }

    private var statusColor: Color {
        if viewModel.isOffline { return PassTheme.late }
        if viewModel.usingLocalServer { return PassTheme.accent }
        return socket.isConnected ? PassTheme.done : PassTheme.warning
    }

    private var statusLabel: String {
        if viewModel.isOffline { return "Sin conexión" }
        if viewModel.usingLocalServer { return "Conectado al servidor del restaurante" }
        return socket.isConnected ? "En línea" : "Sin conexión en tiempo real"
    }

    /// Fila 2: cifras a la izquierda, filtro a la derecha.
    private var statsBar: some View {
        HStack(spacing: 18) {
            // En vertical no caben las tres cifras: se van soltando las menos
            // urgentes antes que apachurrar el filtro.
            ViewThatFits(in: .horizontal) {
                stats(showHold: true, showOldest: true)
                stats(showHold: false, showOldest: true)
                stats(showHold: false, showOldest: false)
                Color.clear.frame(width: 0, height: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if viewModel.usingLocalServer && !viewModel.isOffline {
                Text("SERVIDOR DEL RESTAURANTE")
                    .font(.system(size: 11, weight: .heavy))
                    .kerning(1.2)
                    .foregroundColor(PassTheme.accent)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(PassTheme.accent.opacity(0.6), lineWidth: 1))
                    .fixedSize()
            }

            filterControl
        }
        .padding(.horizontal, 16)
        .frame(height: 50)
    }

    /// Sin respuesta de ningún servidor: el tablero sigue y las marcas esperan.
    private var offlineBanner: some View {
        let queued = viewModel.queuedItemIds.count
        return HStack(spacing: 12) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 17, weight: .bold))
                .foregroundColor(PassTheme.warning)
            Text(queued > 0 ? "SIN CONEXIÓN · \(queued) \(queued == 1 ? "MARCA" : "MARCAS") EN COLA" : "SIN CONEXIÓN")
                .font(.system(size: 15, weight: .black))
                .kerning(1)
                .foregroundColor(PassTheme.warning)
                .fixedSize()
            Text("Lo que marques se manda solo al volver. Las comandas nuevas no llegan hasta reconectar.")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Color(hex: 0xE6C7B5))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            Text("Reintentando…")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(PassTheme.muted)
                .fixedSize()
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
        .background(Color(hex: 0x2A1A12))
        .overlay(alignment: .top) { Color(hex: 0x5A2E1C).frame(height: 1) }
        .overlay(alignment: .bottom) { Color(hex: 0x5A2E1C).frame(height: 1) }
        .accessibilityElement(children: .combine)
    }

    private func stats(showHold: Bool, showOldest: Bool) -> some View {
        let onHold = viewModel.tickets.filter(\.isOnHold).count
        return HStack(alignment: .firstTextBaseline, spacing: 18) {
            stat("ACTIVAS", value: "\(viewModel.tickets.count - onHold)", color: PassTheme.text)
            if showHold {
                stat("EN PAUSA", value: "\(onHold)", color: PassTheme.text)
            }
            if showOldest {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let oldest = viewModel.tickets
                        .filter { !$0.isOnHold }
                        .max { $0.elapsedSeconds(at: context.date) < $1.elapsedSeconds(at: context.date) }
                    let elapsed = oldest?.elapsedSeconds(at: context.date) ?? 0
                    stat("MÁS ANTIGUA", value: PassDate.clock(elapsed),
                         color: oldest.map { PassTheme.timerColor(elapsed: elapsed, onHold: false, alert: $0.alert) } ?? PassTheme.text)
                }
            }
        }
    }

    private func stat(_ label: String, value: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .font(.system(size: 13, weight: .bold))
                .kerning(1.3)
                .foregroundColor(PassTheme.muted)
            Text(value)
                .font(.system(size: 17, weight: .heavy))
                .monospacedDigit()
                .foregroundColor(color)
        }
        .lineLimit(1)
        .fixedSize()
    }

    private var filterControl: some View {
        HStack(spacing: 2) {
            filterButton("TODO", mode: "all")
            filterButton("ALIMENTOS", mode: "food")
            filterButton("BEBIDAS", mode: "beverages")
        }
        .padding(3)
        .background(PassTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(PassTheme.line, lineWidth: 1))
    }

    private func filterButton(_ title: String, mode: String) -> some View {
        let selected = kdsViewMode == mode
        return Button { kdsViewMode = mode } label: {
            Text(title)
                .font(.system(size: 13, weight: .heavy))
                .kerning(1)
                .foregroundColor(selected ? PassTheme.ground : PassTheme.muted)
                .fixedSize()
                .padding(.horizontal, 14)
                .frame(height: 38)
                .background(selected ? PassTheme.text : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func headerButton(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(PassTheme.soft)
                .frame(width: 44, height: 44)
                .background(PassTheme.card)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(PassTheme.line, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: — Vacío

    private var emptyState: some View {
        VStack(spacing: 8) {
            if viewModel.hasLoaded {
                Text("PASE LIMPIO")
                    .font(.system(size: 26, weight: .heavy))
                    .kerning(1.5)
                Text("No hay comandas pendientes de entregar")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(PassTheme.muted)
            } else {
                ProgressView().tint(PassTheme.text)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: — Barra inferior: recién entregadas (Deshacer 60s) + avisos

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Text("RECIÉN ENTREGADAS")
                .font(.system(size: 12, weight: .heavy))
                .kerning(1.6)
                .foregroundColor(PassTheme.muted)
                .fixedSize()

            if viewModel.recentlyCompleted.isEmpty {
                Text("Ninguna en el último minuto")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(PassTheme.muted)
                    .lineLimit(1)
                Spacer(minLength: 0)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(viewModel.recentlyCompleted) { completed in
                            completedChip(completed)
                        }
                    }
                }
            }

            Group {
                if let toast = viewModel.toast {
                    Text(toast.message)
                        .foregroundColor(toast.isError ? PassTheme.late : PassTheme.text)
                } else {
                    Text("Toca un platillo para marcarlo entregado")
                        .foregroundColor(PassTheme.muted)
                }
            }
            .font(.system(size: 13, weight: .bold))
            .lineLimit(1)
            .layoutPriority(1)
        }
        .padding(.horizontal, 16)
        .frame(height: 56)
        .animation(.snappy(duration: 0.3), value: viewModel.recentlyCompleted)
    }

    private func completedChip(_ completed: CompletedOrder) -> some View {
        let closed = completed.closedReason
        return HStack(spacing: 10) {
            Image(systemName: closed == nil ? "checkmark" : "xmark.circle.fill")
                .font(.system(size: 14, weight: .black))
                .foregroundColor(closed == nil ? PassTheme.done : PassTheme.late)
            Text(completed.label)
                .font(.system(size: 14, weight: .heavy))
                .kerning(0.5)
                .lineLimit(1)
            if let closed {
                // Cobrada/cancelada en caja: no hay nada que deshacer aquí.
                Text(closed)
                    .font(.system(size: 12, weight: .black))
                    .kerning(1)
                    .foregroundColor(PassTheme.late)
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(PassTheme.late, lineWidth: 1.5))
            } else {
            Button { viewModel.undoCompleted(completed) } label: {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let left = max(0, Int(OrdersViewModel.completedTTL - context.date.timeIntervalSince(completed.completedAt)))
                    Text("DESHACER \(left)s")
                        .font(.system(size: 13, weight: .black))
                        .kerning(0.8)
                        .monospacedDigit()
                        .foregroundColor(PassTheme.ground)
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .background(PassTheme.text)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                }
            }
            .buttonStyle(.plain)
            }
            Button { viewModel.dismissCompleted(completed) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(PassTheme.muted)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Quitar de la franja")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(height: 44)
        .background(closed == nil ? Color(hex: 0x14201A) : Color(hex: 0x241612))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(closed == nil ? Color(hex: 0x2F5A3F) : Color(hex: 0x5A2F25), lineWidth: 1))
        .transition(.opacity.combined(with: .move(edge: .leading)))
    }
}

// MARK: — Riel

/// Riel horizontal. Se desliza con el dedo; los botones "+N" de las orillas
/// brincan una pantalla completa de rondas.
private struct PassRail: View {
    let tickets: [PassTicket]
    let leavingIds: Set<String>
    let reprintingTicketId: String?
    let canReprint: Bool
    let onToggleItem: (String) -> Void
    let onMarkAll: (PassTicket) -> Void
    let onHold: (PassTicket) -> Void
    let onReprint: (PassTicket) -> Void

    private enum Side { case left, visible, right }

    /// De qué lado queda cada tarjeta respecto a la pantalla. Solo cambia
    /// cuando una tarjeta cruza una orilla, no en cada cuadro del scroll.
    @State private var sides: [String: Side] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Franja de la ronda anterior que se deja asomar al paginar, para que el
    /// botón de regreso no tape platillos.
    private static let peek: CGFloat = 64
    private static let space = "pass-rail"

    private var insertion: AnyTransition {
        reduceMotion
            ? .opacity
            : .modifier(active: Unroll(progress: 0), identity: Unroll(progress: 1))
    }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: PassTheme.cardSpacing) {
                        ForEach(tickets) { ticket in
                            let leaving = leavingIds.contains(ticket.id)
                            TicketCardView(
                                ticket: ticket,
                                isReprinting: reprintingTicketId == ticket.id,
                                canReprint: canReprint,
                                onToggleItem: onToggleItem,
                                onMarkAll: { onMarkAll(ticket) },
                                onHold: { onHold(ticket) },
                                onReprint: { onReprint(ticket) }
                            )
                            .equatable()
                            .frame(width: PassTheme.cardWidth)
                            .frame(maxHeight: .infinity)
                            .modifier(Unroll(progress: leaving && !reduceMotion ? 0 : 1))
                            .opacity(leaving && reduceMotion ? 0 : 1)
                            .allowsHitTesting(!leaving)
                            .background(sideReader(id: ticket.id, railWidth: width))
                            .id(ticket.id)
                            .transition(.asymmetric(insertion: insertion, removal: .opacity))
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                }
                .coordinateSpace(name: Self.space)
                .overlay(alignment: .leading) { leftEdge(proxy: proxy, railWidth: width) }
                .overlay(alignment: .trailing) { rightEdge(proxy: proxy, railWidth: width) }
            }
        }
        .onChange(of: tickets.map(\.id)) { _, ids in
            let live = Set(ids)
            sides = sides.filter { live.contains($0.key) }
        }
    }

    private func sideReader(id: String, railWidth: CGFloat) -> some View {
        GeometryReader { geo in
            let frame = geo.frame(in: .named(Self.space))
            let side: Side = frame.minX < -1 ? .left : (frame.maxX > railWidth + 1 ? .right : .visible)
            Color.clear
                .onChange(of: side, initial: true) { _, new in
                    if sides[id] != new { sides[id] = new }
                }
        }
    }

    private func count(_ side: Side) -> Int {
        tickets.reduce(0) { $0 + (sides[$1.id] == side ? 1 : 0) }
    }

    /// Fracción de ancla que deja la tarjeta a `peek` puntos de la orilla izquierda.
    private func pageAnchor(railWidth: CGFloat) -> UnitPoint {
        let room = railWidth - PassTheme.cardWidth
        return UnitPoint(x: room > 0 ? Self.peek / room : 0, y: 0.5)
    }

    private func scroll(_ proxy: ScrollViewProxy, toIndex index: Int, railWidth: CGFloat) {
        guard tickets.indices.contains(index) else { return }
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.45)) {
            proxy.scrollTo(tickets[index].id, anchor: index == 0 ? .leading : pageAnchor(railWidth: railWidth))
        }
    }

    @ViewBuilder
    private func rightEdge(proxy: ScrollViewProxy, railWidth: CGFloat) -> some View {
        let hidden = count(.right)
        if hidden > 0 {
            ZStack(alignment: .trailing) {
                LinearGradient(colors: [PassTheme.ground.opacity(0), PassTheme.ground.opacity(0.94)],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: 120)
                    .allowsHitTesting(false)
                Button {
                    // La primera ronda que no cabe completa pasa a la izquierda.
                    if let index = tickets.firstIndex(where: { sides[$0.id] == .right }) {
                        scroll(proxy, toIndex: index, railWidth: railWidth)
                    }
                } label: {
                    HStack(spacing: 8) {
                        Text("+\(hidden)").monospacedDigit()
                        Image(systemName: "arrow.right")
                    }
                    .edgeButtonStyle()
                }
                .buttonStyle(.plain)
                .padding(.trailing, 12)
                .accessibilityLabel("Ver las siguientes \(hidden) comandas")
            }
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private func leftEdge(proxy: ScrollViewProxy, railWidth: CGFloat) -> some View {
        let hidden = count(.left)
        if hidden > 0 {
            ZStack(alignment: .leading) {
                LinearGradient(colors: [PassTheme.ground.opacity(0.94), PassTheme.ground.opacity(0)],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: Self.peek + 24)
                    .allowsHitTesting(false)
                Button {
                    let perPage = max(1, Int((railWidth - Self.peek) / (PassTheme.cardWidth + PassTheme.cardSpacing)))
                    let firstVisible = tickets.firstIndex(where: { sides[$0.id] != .left }) ?? 0
                    scroll(proxy, toIndex: max(0, firstVisible - perPage), railWidth: railWidth)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.left")
                        Text("\(hidden)").monospacedDigit()
                    }
                    .edgeButtonStyle()
                }
                .buttonStyle(.plain)
                .padding(.leading, 6)
                .accessibilityLabel("Ver las \(hidden) comandas anteriores")
            }
            .transition(.opacity)
        }
    }
}

private extension View {
    func edgeButtonStyle() -> some View {
        self
            .font(.system(size: 18, weight: .black))
            .foregroundColor(PassTheme.ground)
            .padding(.horizontal, 12)
            .frame(height: 52)
            .background(PassTheme.text)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .shadow(color: .black.opacity(0.6), radius: 12, y: 6)
    }
}

// MARK: — Ajustes

struct SettingsSheet: View {
    @Binding var kdsViewMode: String
    let isConnected: Bool
    let usingLocalServer: Bool
    let isOffline: Bool
    @ObservedObject private var settings = PassSettingsStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Mostrar", selection: $kdsViewMode) {
                        Text("Toda la comanda").tag("all")
                        Text("Solo alimentos").tag("food")
                        Text("Solo bebidas").tag("beverages")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                } header: {
                    Text("Filtro de comanda")
                } footer: {
                    Text("Con filtro, \"Entregar todo\" y el aviso de ronda completa solo cuentan lo que esta estación ve.")
                }

                Section {
                    ThresholdHeaderRow()
                    ThresholdRow(title: "Alimentos", value: binding(\.food))
                    ThresholdRow(title: "Bebidas", value: binding(\.beverage))
                } header: {
                    Text("Tiempos de alerta")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Una ronda con algún alimento usa los tiempos de alimentos. Se guardan en el servidor: aplican a todos los iPads del Pase y a las métricas de \"a tiempo\".")
                        if let error = settings.saveError {
                            Text(error).foregroundStyle(.red)
                        }
                    }
                }

                Section {
                    LabeledContent("Tiempo real", value: isOffline ? "Sin conexión" : (isConnected ? "Conectado" : "Reconectando…"))
                    LabeledContent("Servidor", value: APIService.shared.primaryURL.replacingOccurrences(of: "https://", with: ""))
                    if let local = APIService.shared.localURL {
                        LabeledContent("Respaldo en el restaurante",
                                       value: local.replacingOccurrences(of: "http://", with: "") + (usingLocalServer ? " · en uso" : ""))
                    }
                } header: {
                    Text("Conexión")
                } footer: {
                    Text("Si el servidor principal no responde, el Pase cambia solo al del restaurante.")
                }
            }
            .navigationTitle("Ajustes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Listo") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func binding(_ keyPath: WritableKeyPath<PassThresholds, StationThresholds>) -> Binding<StationThresholds> {
        Binding(
            get: { settings.thresholds[keyPath: keyPath] },
            set: { new in
                var all = settings.thresholds
                all[keyPath: keyPath] = new
                settings.update(all)
            }
        )
    }
}

private struct ThresholdHeaderRow: View {
    var body: some View {
        HStack(spacing: 12) {
            Color.clear.frame(width: 96, height: 1)
            column("Atención", PassTheme.accent)
            column("Retraso", PassTheme.warning)
            column("Fuera de tiempo", PassTheme.late)
        }
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(.secondary)
    }

    private func column(_ title: String, _ color: Color) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 10, height: 10)
            Text(title).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Tres pasos en minutos. Cada uno queda entre el anterior y el siguiente, así
/// nunca se puede guardar un orden inválido (el servidor también lo valida).
private struct ThresholdRow: View {
    let title: String
    @Binding var value: StationThresholds

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .fontWeight(.semibold)
                .frame(width: 96, alignment: .leading)
            MinuteStepper(seconds: $value.attention, range: Self.safe(1, value.warning / 60 - 1))
            MinuteStepper(seconds: $value.warning, range: Self.safe(value.attention / 60 + 1, value.late / 60 - 1))
            MinuteStepper(seconds: $value.late, range: Self.safe(value.warning / 60 + 1, 60))
        }
        .padding(.vertical, 6)
    }

    /// Un `ClosedRange` al revés truena la app: si los segundos del servidor no
    /// caen en minutos exactos, el rango se colapsa en vez de invertirse.
    static func safe(_ lower: Int, _ upper: Int) -> ClosedRange<Int> {
        let lo = max(1, lower)
        return lo...max(lo, upper)
    }
}

private struct MinuteStepper: View {
    @Binding var seconds: Int
    let range: ClosedRange<Int>

    var body: some View {
        let minutes = seconds / 60
        HStack(spacing: 0) {
            step("minus", enabled: minutes > range.lowerBound) { seconds = (minutes - 1) * 60 }
            Text("\(minutes) min")
                .font(.system(size: 16, weight: .semibold))
                .monospacedDigit()
                .frame(maxWidth: .infinity)
            step("plus", enabled: minutes < range.upperBound) { seconds = (minutes + 1) * 60 }
        }
        .frame(height: 40)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(.tertiarySystemFill)))
        .frame(maxWidth: .infinity)
    }

    private func step(_ icon: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .bold))
                .frame(width: 42, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.3)
        .accessibilityLabel(icon == "plus" ? "Más" : "Menos")
    }
}

#Preview {
    ContentView()
}

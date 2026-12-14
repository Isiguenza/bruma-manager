import SwiftUI
import Combine

/// Lista de espera — visible para cualquier empleado. Pensada para anotar en
/// 2 toques: número de personas (abre el teclado solo) → nombre → Enter.
/// Cada grupo lleva un cronómetro desde que se anotó; al marcar "Pasó" queda
/// registrado cuánto esperó (métrica de espera con mesas llenas).
struct WaitlistView: View {
    /// Quién está usando el iPad; se guarda como `createdBy`.
    let employeeName: String?

    @ObservedObject private var vm = WaitlistViewModel.shared

    @State private var partySize: Int?
    @State private var name = ""
    @State private var selectedTags: Set<String> = []
    @State private var showLargeParty = false
    @FocusState private var nameFocused: Bool
    /// Hay teclado EN PANTALLA (el que tapa el campo). Con teclado físico iPadOS
    /// solo muestra la barrita de atajos (~60 pt) y el campo se ve: ahí no hace
    /// falta la barra con el nombre. Se decide por el alto real del teclado.
    @State private var onScreenKeyboard = false
    /// Borde de arriba del teclado y borde de abajo de esta vista, los dos en
    /// coordenadas de pantalla: la barra flota 12 pt arriba del teclado sin
    /// depender de safe areas ni de que el sistema recorra la página.
    @State private var keyboardTopY: CGFloat = .infinity
    @State private var containerBottomY: CGFloat = 0

    private let pollTimer = Timer.publish(every: 30, on: .main, in: .common).autoconnect()
    private static let quickTags = ["Terraza", "Adentro", "Silla bebé", "Barra ok"]
    private static let background = Color(red: 0.04, green: 0.04, blue: 0.05)

    var body: some View {
        ZStack(alignment: .bottom) {
            Self.background.ignoresSafeArea()

            VStack(alignment: .leading, spacing: 18) {
                header
                statsRow
                HStack(alignment: .top, spacing: 18) {
                    addPanel.frame(width: 380)
                    listColumn
                }
                .frame(maxHeight: .infinity, alignment: .top)
            }
            .padding(20)

            if let toast = vm.toast {
                toastView(toast)
                    .padding(.bottom, 28)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        // Barra propia (no `.toolbar(.keyboard)`: esa la pega el sistema a las
        // teclas y no deja separarla). Flota 12 pt arriba del teclado. Es overlay
        // a propósito: así no cambia el tamaño de la página ni la recorre.
        .overlay(alignment: .bottom) {
            if onScreenKeyboard && nameFocused {
                keyboardBar
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.horizontal, 14)
                    .padding(.bottom, max(0, containerBottomY - keyboardTopY) + 12)
                    .transition(.opacity.combined(with: .offset(y: 12)))
            }
        }
        .background(GeometryReader { proxy in
            let bottom = proxy.frame(in: .global).maxY
            Color.clear
                .onAppear { containerBottomY = bottom }
                .onChange(of: bottom) { _, v in containerBottomY = v }
        })
        .ignoresSafeArea(.keyboard)
        .task { await vm.load() }
        .onReceive(pollTimer) { _ in Task { await vm.load() } }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect) ?? .zero
            let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
            withAnimation(.easeOut(duration: duration)) {
                onScreenKeyboard = frame.height > 200
                keyboardTopY = frame.minY
            }
        }
        // Si bajan el teclado (tecla de ocultar del iPad), se suelta el foco:
        // así la barra de arriba del teclado no se queda flotando sola abajo.
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            withAnimation(.easeOut(duration: 0.2)) {
                onScreenKeyboard = false
                keyboardTopY = .infinity
            }
            nameFocused = false
        }
    }

    // MARK: - Header + stats

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("Lista de espera")
                .font(.system(size: 28, weight: .heavy))
                .foregroundStyle(.white)
            if !vm.waiting.isEmpty {
                Text("\(vm.waiting.count) \(vm.waiting.count == 1 ? "grupo" : "grupos") · \(vm.waitingPeople) \(vm.waitingPeople == 1 ? "persona" : "personas")")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.5))
            }
            Spacer()
            Button {
                Task { await vm.load() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.flatCircleNeutral)
        }
    }

    private var statsRow: some View {
        HStack(spacing: 12) {
            statTile(icon: "person.3.fill", color: .blue,
                     value: "\(vm.waiting.count)",
                     label: "Grupos esperando")
            statTile(icon: "timer", color: .orange,
                     value: vm.averageWait.map { Self.shortMinutes($0) } ?? "—",
                     label: "Promedio hoy")
            statTile(icon: "hourglass.bottomhalf.filled", color: .red,
                     value: vm.longestWait.map { Self.shortMinutes($0) } ?? "—",
                     label: "Más larga hoy")
            statTile(icon: "checkmark.circle.fill", color: .green,
                     value: "\(vm.seatedCount)",
                     label: "Pasaron hoy")
        }
        .frame(height: 96)
    }

    private func statTile(icon: String, color: Color, value: String, label: String) -> some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous).fill(color.opacity(0.16))
                Image(systemName: icon).font(.system(size: 16, weight: .semibold)).foregroundStyle(color)
            }
            .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(value)
                    .font(.system(size: 26, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .contentTransition(.numericText())
                Text(label)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.45))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(FlatCard(cornerRadius: 20))
        .animation(.snappy, value: value)
    }

    // MARK: - Anotar

    private var addPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
          // Si no cabe (iPad chico / vertical), lo de arriba se desliza y
          // "Anotar" se queda fijo abajo.
          ScrollView(showsIndicators: false) {
           VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Anotar grupo")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)
                Text("Toca cuántas personas y luego el nombre")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.white.opacity(0.4))
            }

            // 1. ¿Cuántos?
            VStack(alignment: .leading, spacing: 10) {
                sectionLabel("¿Cuántas personas?")
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 5), spacing: 10) {
                    ForEach(1...10, id: \.self) { n in
                        sizeButton(n)
                    }
                }
                largePartyRow
                estimateBox
            }

            // 2. Nombre
            VStack(alignment: .leading, spacing: 10) {
                sectionLabel("Nombre")
                HStack(spacing: 10) {
                    Image(systemName: "person.fill")
                        .foregroundStyle(Color.white.opacity(0.35))
                    TextField("", text: $name, prompt: Text("Opcional").foregroundStyle(Color.white.opacity(0.3)))
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white)
                        .textFieldStyle(.plain)
                        .textInputAutocapitalization(.words)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .focused($nameFocused)
                        .onSubmit(submit)
                        // El teclado tapa este campo (la página ignora el teclado
                        // para no brincar): `keyboardBar` flota arriba del teclado
                        // con lo que se escribe y deja anotar desde ahí.
                    if !name.isEmpty {
                        Button { name = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(Color.white.opacity(0.35))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .frame(height: 56)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .stroke(nameFocused ? Color.blue : Color.white.opacity(0.1), lineWidth: nameFocused ? 2 : 1)
                        )
                )
                .contentShape(Rectangle())
                .onTapGesture { nameFocused = true }
            }

            // 3. Notas rápidas (opcionales)
            FlowTagRow(tags: Self.quickTags, selected: $selectedTags)
           }
          }
          .scrollBounceBehavior(.basedOnSize)

            Button(action: submit) {
                HStack(spacing: 10) {
                    Image(systemName: "plus.circle.fill").font(.system(size: 20, weight: .bold))
                    Text(partySize.map { "Anotar · \($0) \($0 == 1 ? "persona" : "personas")" } ?? "Elige cuántas personas")
                        .font(.system(size: 18, weight: .bold))
                }
                .frame(maxWidth: .infinity)
                .frame(height: 62)
            }
            .buttonStyle(.flatCapsule(partySize == nil ? Color.white.opacity(0.08) : .blue))
            .disabled(partySize == nil)
        }
        .padding(20)
        .frame(maxHeight: .infinity, alignment: .top)
        .modifier(FlatCard(cornerRadius: 24))
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 11.5, weight: .heavy))
            .tracking(1)
            .foregroundStyle(Color.white.opacity(0.5))
    }

    private func sizeButton(_ n: Int) -> some View {
        let selected = partySize == n
        return Button {
            Haptics.tap()
            partySize = n
            showLargeParty = false
            // Siguiente paso natural: el nombre. Teclado arriba sin otro toque.
            nameFocused = true
        } label: {
            Text("\(n)")
                .font(.system(size: 24, weight: .bold))
                .monospacedDigit()
                .frame(maxWidth: .infinity)
                .frame(height: 56)
                .foregroundStyle(selected ? .white : Color.white.opacity(0.85))
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(selected ? Color.blue : Color.white.opacity(0.06))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .stroke(selected ? Color.clear : Color.white.opacity(0.1), lineWidth: 1)
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
    }

    @ViewBuilder
    private var largePartyRow: some View {
        if showLargeParty || (partySize ?? 0) > 10 {
            HStack(spacing: 14) {
                Text("Grupo grande")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.6))
                Spacer()
                Button {
                    partySize = max(11, (partySize ?? 11) - 1)
                } label: {
                    Image(systemName: "minus").font(.system(size: 15, weight: .bold)).frame(width: 44, height: 44)
                }
                .buttonStyle(.flatCircleNeutral)
                Text("\(max(partySize ?? 11, 11))")
                    .font(.system(size: 24, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .frame(minWidth: 40)
                Button {
                    partySize = min(WaitlistViewModel.maxPartySize, max(partySize ?? 10, 10) + 1)
                } label: {
                    Image(systemName: "plus").font(.system(size: 15, weight: .bold)).frame(width: 44, height: 44)
                }
                .buttonStyle(.flatCircleNeutral)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .modifier(FlatCardTinted(color: .blue, cornerRadius: 16))
        } else {
            Button {
                Haptics.tap()
                showLargeParty = true
                partySize = 11
            } label: {
                Label("Más de 10", systemImage: "plus")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.6))
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
            }
            .buttonStyle(.flatCapsuleNeutral)
        }
    }

    /// Lo que se le dice al cliente antes de anotarlo. Mínimo aproximado, nunca exacto.
    @ViewBuilder
    private var estimateBox: some View {
        if let size = partySize, let tables = WaitlistViewModel.tablesNeeded(size) {
            let minutes = vm.minutesForNew(partySize: size)
            let free = (minutes ?? 1) <= 0
            HStack(spacing: 12) {
                Image(systemName: free ? "checkmark.seal.fill" : "clock.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(free ? .green : .cyan)
                VStack(alignment: .leading, spacing: 2) {
                    Text(minutes.map(WaitlistViewModel.minimumLabel) ?? "Sin estimado")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.white)
                    Text(tables == 1 ? "1 mesa · aproximado" : "\(tables) mesas juntas · aproximado")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.45))
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .modifier(FlatCardTinted(color: free ? .green : .cyan, cornerRadius: 16))
        }
    }

    /// Barra arriba del teclado: personas · nombre en vivo · mínimo · Anotar.
    private var keyboardBar: some View {
        HStack(spacing: 12) {
            if let size = partySize {
                // En la barra del teclado los Label salen solo-ícono por default.
                Label("\(size)", systemImage: "person.2.fill")
                    .labelStyle(.titleAndIcon)
                    .fixedSize()
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .frame(height: 48)
                    .background(Capsule().fill(Color.blue.opacity(0.35)))
            }
            Text(name.isEmpty ? (partySize.map { "Grupo de \($0)" } ?? "Nombre") : name)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(name.isEmpty ? Color.white.opacity(0.4) : .white)
                .lineLimit(1)
            Spacer(minLength: 8)
            if let size = partySize, let m = vm.minutesForNew(partySize: size) {
                Text(WaitlistViewModel.minimumLabel(m))
                    .fixedSize()
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(m <= 0 ? .green : .cyan)
            }
            Button(action: submit) {
                Label("Anotar", systemImage: "plus.circle.fill")
                    .labelStyle(.titleAndIcon)
                    .fixedSize()
                    .font(.system(size: 18, weight: .bold))
                    .padding(.horizontal, 24)
                    .frame(height: 48)
            }
            .buttonStyle(.flatCapsule(partySize == nil ? Color.white.opacity(0.08) : .blue))
            .disabled(partySize == nil)
        }
        .padding(.leading, 2)
    }

    private func submit() {
        guard let size = partySize else {
            nameFocused = false
            return
        }
        let notes = Self.quickTags.filter { selectedTags.contains($0) }.joined(separator: " · ")
        vm.add(name: name, partySize: size, notes: notes.isEmpty ? nil : notes, createdBy: employeeName)
        name = ""
        partySize = nil
        selectedTags = []
        showLargeParty = false
        nameFocused = false
    }

    // MARK: - Lista

    private var listColumn: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if vm.waiting.isEmpty {
                    emptyState
                } else {
                    ForEach(Array(vm.waiting.enumerated()), id: \.element.id) { index, entry in
                        WaitingRow(
                            entry: entry,
                            position: index + 1,
                            estimateMinutes: vm.minutes(for: entry),
                            onSeat: { vm.setStatus(entry, to: "seated") },
                            onLeft: { vm.setStatus(entry, to: "left") },
                            onResize: { vm.updatePartySize(entry, to: $0) },
                            onDelete: { vm.delete(entry) }
                        )
                        // Prefijo de identidad: el mismo id pasa de esta lista a
                        // la de atendidos, y en un LazyVStack sin prefijo SwiftUI
                        // reusaba la tarjeta de espera (con reloj) en el historial.
                        .id("waiting-\(entry.id)")
                        .transition(.asymmetric(
                            insertion: .move(edge: .top).combined(with: .opacity),
                            removal: .scale(scale: 0.96).combined(with: .opacity)
                        ))
                    }
                }

                if !vm.resolvedToday.isEmpty {
                    sectionLabel(historyTitle)
                        .padding(.top, 14)
                        .padding(.leading, 4)
                    ForEach(vm.resolvedToday) { entry in
                        ResolvedRow(entry: entry, onRestore: { vm.setStatus(entry, to: "waiting", offerUndo: false) })
                            .id("resolved-\(entry.id)")
                    }
                }
            }
            .padding(.bottom, 100)
        }
        .scrollIndicators(.hidden)
        .overlay {
            if vm.loading && vm.entries.isEmpty {
                ProgressView().tint(.white)
            }
        }
    }

    private var historyTitle: String {
        var parts = ["Hoy · ya atendidos"]
        if vm.leftCount > 0 { parts.append("\(vm.leftCount) se \(vm.leftCount == 1 ? "fue" : "fueron")") }
        if let rate = vm.hitRate { parts.append("mínimo cumplido \(Int((rate * 100).rounded()))%") }
        if vm.unreliableSeatedCount > 0 { parts.append("\(vm.unreliableSeatedCount) marcados tarde, no cuentan") }
        return parts.joined(separator: " · ")
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "figure.wave")
                .font(.system(size: 44))
                .foregroundStyle(Color.white.opacity(0.3))
            Text("Nadie esperando")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(.white)
            Text("Cuando se llenen las mesas, anota aquí a cada grupo que llegue.\nEl cronómetro arranca solo.")
                .font(.system(size: 14))
                .multilineTextAlignment(.center)
                .foregroundStyle(Color.white.opacity(0.45))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 56)
        .modifier(FlatCard(cornerRadius: 24))
    }

    // MARK: - Toast

    private func toastView(_ toast: WaitlistViewModel.WaitlistToast) -> some View {
        HStack(spacing: 14) {
            Image(systemName: toast.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(toast.isError ? .red : .green)
            Text(toast.message)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
            if toast.undoEntryId != nil {
                Button("Deshacer") { vm.undo(toast) }
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.yellow)
                    .padding(.leading, 6)
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 52)
        .background(Capsule().fill(Color(white: 0.16)))
        .overlay(Capsule().stroke(Color.white.opacity(0.1), lineWidth: 1))
        .shadow(color: .black.opacity(0.4), radius: 16, y: 6)
    }

    // MARK: - Formato

    /// "12 min" / "1 h 05" — para tarjetas de métricas.
    static func shortMinutes(_ seconds: TimeInterval) -> String {
        let m = Int((seconds / 60).rounded())
        if m < 60 { return "\(m) min" }
        return String(format: "%d h %02d", m / 60, m % 60)
    }
}

// MARK: - Renglón de alguien esperando

/// Recibe solo la entrada + callbacks (no el VM): el cronómetro es un
/// `TimelineView` local, así que el tic de cada segundo solo redibuja su reloj.
private struct WaitingRow: View {
    let entry: WaitlistEntry
    let position: Int
    /// Mínimo aproximado (sin redondear) para que le toque mesa; nil = sin estimado.
    let estimateMinutes: Int?
    let onSeat: () -> Void
    let onLeft: () -> Void
    let onResize: (Int) -> Void
    let onDelete: () -> Void

    @State private var confirmDelete = false

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "es_MX")
        f.dateFormat = "h:mm a"
        return f
    }()

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let elapsed = max(0, context.date.timeIntervalSince(entry.createdDate))
            let tone = Self.tone(for: elapsed)

            // Ancho (iPad horizontal): todo en una línea. Angosto (vertical):
            // nombre + reloj arriba y botones grandes abajo.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    positionBadge(tone)
                    nameBlock.frame(minWidth: 200, alignment: .leading)
                    Spacer(minLength: 8)
                    timerBlock(elapsed, tone).frame(minWidth: 110, alignment: .trailing)
                    leftButton.frame(width: 76, height: 60)
                    seatButton.frame(width: 128, height: 60)
                }
                VStack(spacing: 12) {
                    HStack(spacing: 14) {
                        positionBadge(tone)
                        nameBlock
                        Spacer(minLength: 8)
                        timerBlock(elapsed, tone)
                    }
                    HStack(spacing: 10) {
                        leftButton.frame(maxWidth: .infinity).frame(height: 54)
                        seatButton.frame(maxWidth: .infinity).frame(height: 54)
                    }
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 12)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color.white.opacity(0.045))
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .stroke(tone.opacity(elapsed >= Self.lateAfter ? 0.45 : 0.12), lineWidth: 1)
                    )
            )
        }
        .contextMenu {
            Button(role: .destructive) { confirmDelete = true } label: {
                Label("Borrar (anotado por error)", systemImage: "trash")
            }
        }
        .confirmationDialog("¿Borrar a \(entry.name) de la lista?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Borrar", role: .destructive, action: onDelete)
        } message: {
            Text("No contará en las métricas. Si se fue sin pasar, usa \"Se fue\".")
        }
    }

    private func positionBadge(_ tone: Color) -> some View {
        Text("\(position)")
            .font(.system(size: 18, weight: .heavy))
            .monospacedDigit()
            .foregroundStyle(tone)
            .frame(width: 44, height: 44)
            .background(Circle().fill(tone.opacity(0.16)))
    }

    private var nameBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(entry.name)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(1)
            HStack(spacing: 8) {
                Menu {
                    ForEach(1...WaitlistViewModel.maxPartySize, id: \.self) { n in
                        Button("\(n) \(n == 1 ? "persona" : "personas")") { onResize(n) }
                    }
                } label: {
                    Label("\(entry.partySize)", systemImage: "person.2.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(Capsule().fill(Color.white.opacity(0.1)))
                }
                if let notes = entry.notes, !notes.isEmpty {
                    Text(notes)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
                Text("Llegó \(Self.timeFormatter.string(from: entry.createdDate))")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.white.opacity(0.4))
                    .lineLimit(1)
            }
        }
    }

    private func timerBlock(_ elapsed: TimeInterval, _ tone: Color) -> some View {
        VStack(alignment: .trailing, spacing: 0) {
            Text(Self.clock(elapsed))
                .font(.system(size: 30, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(tone)
            // Debajo del reloj: cuánto le falta (mínimo aprox.) en vez de "esperando".
            if let m = estimateMinutes {
                Label(WaitlistViewModel.minimumLabel(m), systemImage: m <= 0 ? "checkmark.seal.fill" : "clock")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(m <= 0 ? .green : .cyan)
            } else {
                Text("esperando")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.35))
            }
        }
        .fixedSize()
    }

    private var leftButton: some View {
        Button(action: onLeft) {
            ViewThatFits {
                HStack(spacing: 8) {
                    Image(systemName: "figure.walk.departure").font(.system(size: 16, weight: .semibold))
                    Text("Se fue").font(.system(size: 16, weight: .bold))
                }
                .padding(.horizontal, 14)
                VStack(spacing: 2) {
                    Image(systemName: "figure.walk.departure").font(.system(size: 17, weight: .semibold))
                    Text("Se fue").font(.system(size: 12, weight: .bold))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Capsule())
        }
        .buttonStyle(.flatCapsuleNeutral)
    }

    private var seatButton: some View {
        Button(action: onSeat) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").font(.system(size: 18, weight: .heavy))
                Text("Pasó").font(.system(size: 18, weight: .bold))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Capsule())
        }
        .buttonStyle(.flatCapsule(.green))
    }

    static var lateAfter: TimeInterval { WaitlistViewModel.lateAfter }
    static func tone(for elapsed: TimeInterval) -> Color { WaitlistViewModel.tone(for: elapsed) }

    static func clock(_ elapsed: TimeInterval) -> String {
        let s = Int(elapsed)
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) }
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

// MARK: - Renglón ya atendido

private struct ResolvedRow: View {
    let entry: WaitlistEntry
    let onRestore: () -> Void

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "es_MX")
        f.dateFormat = "h:mm a"
        return f
    }()

    var body: some View {
        let seated = entry.status == "seated"
        HStack(spacing: 14) {
            Image(systemName: seated ? "checkmark.circle.fill" : "figure.walk.departure")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(seated ? .green : Color.white.opacity(0.4))
                .frame(width: 28)
            Text(entry.name)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white.opacity(seated ? 0.9 : 0.55))
                .lineLimit(1)
            Label("\(entry.partySize)", systemImage: "person.2.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.45))
            Spacer()
            Text(summary)
                .font(.system(size: 14, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(Color.white.opacity(0.6))
            Button(action: onRestore) {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 13, weight: .bold))
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.flatCircleNeutral)
            .accessibilityLabel("Regresar a la lista")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .modifier(FlatCard(cornerRadius: 16))
    }

    private var summary: String {
        let waited = WaitlistViewModel.minutesText(entry.waitedSeconds ?? 0)
        let at = entry.resolvedDate.map { " · \(Self.timeFormatter.string(from: $0))" } ?? ""
        return (entry.status == "seated" ? "Pasó tras \(waited)" : "Se fue tras \(waited)") + at
    }
}

// MARK: - Piezas chicas

/// Chips de notas rápidas (multiselección).
private struct FlowTagRow: View {
    let tags: [String]
    @Binding var selected: Set<String>

    var body: some View {
        HStack(spacing: 8) {
            ForEach(tags, id: \.self) { tag in
                let on = selected.contains(tag)
                Button {
                    Haptics.tap()
                    if on { selected.remove(tag) } else { selected.insert(tag) }
                } label: {
                    Text(tag)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 12)
                        .frame(height: 34)
                        .foregroundStyle(on ? .white : Color.white.opacity(0.7))
                        .modifier(FlatPill(isSelected: on, color: .orange))
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

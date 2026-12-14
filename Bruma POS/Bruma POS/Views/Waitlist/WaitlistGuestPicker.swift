import SwiftUI

/// Sección "Lista de espera" dentro del diálogo "¿Cuántas personas?" que sale
/// al abrir una mesa libre. Cada grupo es un renglón completo (lugar en la
/// fila, nombre, personas, cuánto lleva esperando con los mismos colores de la
/// tab). Elegir uno llena las personas; al Confirmar se marca "Pasó" a la hora
/// real, que es justo lo que se le olvida al mesero. Sin nadie esperando no aparece.
struct WaitlistGuestPicker: View {
    /// Cuántas mesas se abrieron (mesas unidas = varias): primero los grupos que caben.
    let tableCount: Int
    @Binding var selectedEntryId: String?
    /// Se llama al elegir un grupo, con su número de personas.
    let onPick: (Int) -> Void

    @ObservedObject private var waitlist = WaitlistViewModel.shared

    static let maxRows = 3

    /// Los que caben primero (en orden de llegada), luego el resto.
    static func candidates(tableCount: Int) -> [WaitlistEntry] {
        let waiting = WaitlistViewModel.shared.waiting
        let fits = waiting.filter { (WaitlistViewModel.tablesNeeded($0.partySize) ?? 99) <= tableCount }
        let rest = waiting.filter { !fits.contains($0) }
        return fits + rest
    }

    /// Alto extra que necesita la hoja para mostrar la sección (0 si nadie espera).
    /// Ojo con el total (base 400 + esto): en iPad, una hoja nativa de más de
    /// ~640 pt cambia de material y el vidrio se ve verdoso/plano. Medido en el
    /// simulador: 490, 570 y 610 se ven como vidrio gris; ~664 ya sale verde.
    /// Por eso `maxTotalSheetHeight` es el tope duro.
    static var extraSheetHeight: CGFloat {
        let count = WaitlistViewModel.shared.waiting.count
        guard count > 0 else { return 0 }
        let wanted = 20 + CGFloat(min(count, maxRows)) * 56 + (count > maxRows ? 22 : 0)
        return min(wanted, maxTotalSheetHeight - 400)
    }
    static let maxTotalSheetHeight: CGFloat = 600

    static func entry(_ id: String?) -> WaitlistEntry? {
        guard let id else { return nil }
        return WaitlistViewModel.shared.waiting.first { $0.id == id }
    }

    /// Llamar al Confirmar del diálogo.
    static func confirm(_ entryId: String?) {
        guard let entry = entry(entryId) else { return }
        WaitlistViewModel.shared.setStatus(entry, to: "seated", offerUndo: false)
    }

    var body: some View {
        let all = Self.candidates(tableCount: tableCount)
        if !all.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                header(total: all.count)
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    VStack(spacing: 8) {
                        ForEach(Array(all.prefix(Self.maxRows))) { entry in
                            row(entry, now: context.date, position: positionInLine(entry))
                        }
                    }
                }
                if all.count > Self.maxRows {
                    Text("+\(all.count - Self.maxRows) más en la lista")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.35))
                        .frame(maxWidth: .infinity)
                }
            }
            // Sin fondo propio a propósito: el vidrio de la hoja se ve a través.
            // Una tarjeta oscura encima lo tapaba y la hoja se veía plana.
            .animation(.spring(response: 0.3, dampingFraction: 0.8), value: selectedEntryId)
        }
    }

    private func header(total: Int) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "person.3.sequence.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.cyan)
                .frame(width: 30, height: 30)
                .background(Circle().fill(Color.cyan.opacity(0.15)))
            VStack(alignment: .leading, spacing: 1) {
                Text("¿Viene de la lista de espera?")
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundStyle(.white)
                Text("Elige el grupo si esta mesa es suya")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.white.opacity(0.45))
            }
            Spacer(minLength: 8)
            Text("\(total) \(total == 1 ? "esperando" : "esperando")")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Color.white.opacity(0.5))
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(Capsule().fill(Color.white.opacity(0.06)))
        }
    }

    /// Lugar real en la fila (por llegada), no el orden "los que caben primero".
    private func positionInLine(_ entry: WaitlistEntry) -> Int {
        (waitlist.waiting.firstIndex { $0.id == entry.id } ?? 0) + 1
    }

    private func row(_ entry: WaitlistEntry, now: Date, position: Int) -> some View {
        let selected = selectedEntryId == entry.id
        let elapsed = max(0, now.timeIntervalSince(entry.createdDate))
        let tone = WaitlistViewModel.tone(for: elapsed)
        let needs = WaitlistViewModel.tablesNeeded(entry.partySize) ?? 1

        return Button {
            Haptics.tap()
            if selected {
                selectedEntryId = nil
            } else {
                selectedEntryId = entry.id
                onPick(entry.partySize)
            }
        } label: {
            HStack(spacing: 12) {
                Text("\(position)")
                    .font(.system(size: 14, weight: .heavy))
                    .monospacedDigit()
                    .foregroundStyle(tone)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(tone.opacity(0.16)))

                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.name)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Label("\(entry.partySize)", systemImage: "person.2.fill")
                            .foregroundStyle(Color.white.opacity(0.7))
                        Text("·").foregroundStyle(Color.white.opacity(0.25))
                        Text(Self.waitingText(elapsed))
                            .foregroundStyle(tone)
                        if needs > tableCount {
                            Text("·").foregroundStyle(Color.white.opacity(0.25))
                            Text("necesita \(needs) mesas")
                                .foregroundStyle(.orange)
                        }
                    }
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                }

                Spacer(minLength: 8)

                ZStack {
                    Circle()
                        .stroke(selected ? Color.clear : Color.white.opacity(0.2), lineWidth: 2)
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 24))
                            .foregroundStyle(.white, .green)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .frame(width: 24, height: 24)
            }
            .padding(.horizontal, 12)
            .frame(height: 56)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    // Selección = borde + ✓ verdes, SIN relleno verde: el vidrio de
                    // iOS 26 toma el color de lo que tiene adentro y teñía la hoja.
                    .fill(Color.white.opacity(selected ? 0.12 : 0.06))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(selected ? Color.green.opacity(0.8) : Color.white.opacity(0.08), lineWidth: selected ? 1.5 : 1)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(PickerRowStyle())
    }

    static func waitingText(_ elapsed: TimeInterval) -> String {
        let m = Int(elapsed / 60)
        if m < 1 { return "recién llegó" }
        if m < 60 { return "espera \(m) min" }
        return "espera \(m / 60) h \(m % 60) min"
    }
}

private struct PickerRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

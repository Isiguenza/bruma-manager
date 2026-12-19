import SwiftUI

/// Lo que OTROS iPads están capturando en esta misma mesa y todavía no mandan a
/// cocina (socket `cart:draft`, ver `POSViewModel.remoteDrafts`). Cada target
/// pinta los renglones con SU tarjeta de carrito en modo solo lectura (iPad:
/// `CartItemRow(remoteChildren:)`, iPhone: `ComandasCartItemRow(isRemote:)`), así
/// se ven igual que al agregarlos — paquetes incluidos — pero en gris y sin
/// controles: editarlos aquí los mandaría dos veces. Al mandarse salen de aquí
/// y entran al carrito normal como enviados. Compartido iPad/iPhone.
struct RemoteDraftsSection<Row: View>: View {
    let drafts: [RemoteCartDraft]
    /// iPad: solo los de primer nivel (los incluidos van dentro de la tarjeta
    /// del paquete). iPhone: todos, como su carrito (incluidos con sangría).
    var topLevelOnly = true
    @ViewBuilder let row: (CartItem, RemoteCartDraft) -> Row

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(drafts, id: \.deviceId) { draft in
                VStack(alignment: .leading, spacing: 8) {
                    header(draft)
                    ForEach(items(of: draft), id: \.id) { item in
                        row(item, draft)
                            .transition(reduceMotion ? .opacity : .asymmetric(
                                insertion: .scale(scale: 0.94, anchor: .top).combined(with: .opacity),
                                removal: .scale(scale: 0.97).combined(with: .opacity)
                            ))
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.42, dampingFraction: 0.86), value: drafts)
    }

    private func items(of draft: RemoteCartDraft) -> [CartItem] {
        topLevelOnly ? draft.items.filter { $0.parentLocalId == nil } : draft.items
    }

    private func header(_ draft: RemoteCartDraft) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "person.fill")
                .font(.system(size: 10, weight: .bold))
            Text("\(draft.displayName) está capturando")
                .lineLimit(1)
            // "Escribiendo…": se mueve mientras el otro iPad tenga algo sin mandar.
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .heavy))
                .symbolEffect(.variableColor.iterative.dimInactiveLayers, options: .repeating, isActive: !reduceMotion)
            Spacer(minLength: 8)
            Text("SIN ENVIAR")
                .font(.system(size: 9, weight: .heavy))
                .kerning(0.8)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.white.opacity(0.08)))
        }
        .font(.caption.weight(.semibold))
        .foregroundColor(Color(white: 0.6))
        .padding(.horizontal, 4)
    }
}

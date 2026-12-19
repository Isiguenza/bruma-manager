import SwiftUI

/// Lo que OTROS iPads están capturando en esta misma mesa y todavía no mandan a
/// cocina (llega por socket `cart:draft`, ver `POSViewModel.remoteDrafts`). Solo
/// se ve: editarlo o mandarlo desde aquí lo duplicaría. Al mandarse, sale de
/// aquí y entra al carrito normal como platillo enviado. Compartido iPad/iPhone.
struct RemoteDraftsView: View {
    let drafts: [RemoteCartDraft]

    var body: some View {
        if !drafts.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(drafts, id: \.deviceId) { draft in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Image(systemName: "pencil.line")
                            Text("\(draft.displayName) está capturando · sin mandar")
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .font(.caption.weight(.bold))
                        .foregroundColor(.blue)

                        ForEach(draft.items, id: \.id) { item in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("\(item.quantity)×")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(.gray)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.productName)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundColor(.white.opacity(0.85))
                                    let details = [item.modifierSummary, item.notes]
                                        .filter { !$0.isEmpty }
                                        .joined(separator: " · ")
                                    if !details.isEmpty {
                                        Text(details)
                                            .font(.caption)
                                            .foregroundColor(.gray)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer(minLength: 0)
                                Text(item.seat == "C" ? "Centro" : item.seat)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundColor(.gray)
                            }
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.blue.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(Color.blue.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    )
                }
            }
            .transition(.opacity)
        }
    }
}

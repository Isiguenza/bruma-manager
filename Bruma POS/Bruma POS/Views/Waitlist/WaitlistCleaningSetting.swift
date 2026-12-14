import SwiftUI

/// Ajustes → Lista de espera: minutos de limpieza que se suman a cada mesa en
/// el estimado. Es GLOBAL (restaurant_settings en el servidor), no del iPad:
/// así todos los iPads le dicen lo mismo al cliente.
struct WaitlistCleaningSetting: View {
    @State private var minutes: Int?
    @State private var saveTask: Task<Void, Never>?
    @State private var failed = false

    private var url: URL? { URL(string: "\(APIService.shared.baseURL)/api/waitlist/settings") }

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Label("Limpieza de mesa", systemImage: "sparkles")
                    .foregroundColor(.primary)
                Text(failed ? "No se pudo guardar, intenta de nuevo" : "Se suma a cada mesa en el estimado de espera")
                    .font(.caption)
                    .foregroundColor(failed ? .red : .secondary)
            }
            Spacer()
            if let m = minutes {
                Stepper("\(m) min", value: Binding(get: { m }, set: { change(to: $0) }), in: 0...60)
                    .fixedSize()
                    .monospacedDigit()
            } else {
                ProgressView()
            }
        }
        .frame(minHeight: 50)
        .task { await load() }
    }

    private func load() async {
        guard let url, let (data, _) = try? await URLSession.shared.data(from: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let m = json["cleaningMin"] as? Int else {
            minutes = 5
            return
        }
        minutes = m
    }

    /// Guarda medio segundo después del último toque (el stepper dispara uno por toque).
    private func change(to value: Int) {
        minutes = value
        failed = false
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, let url else { return }
            var req = URLRequest(url: url)
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["cleaningMin": value])
            let ok = ((try? await URLSession.shared.data(for: req))?.1 as? HTTPURLResponse).map { (200...299).contains($0.statusCode) } ?? false
            if !Task.isCancelled { failed = !ok }
        }
    }
}

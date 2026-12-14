import Foundation
import SwiftUI
import Combine

/// Un grupo en la lista de espera. `status`: waiting | seated | left.
struct WaitlistEntry: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var partySize: Int
    var notes: String?
    var status: String
    var createdBy: String?
    var createdAt: String
    var resolvedAt: String?
    /// Mínimo que se le dijo al anotarlo (minutos, ya redondeado como se mostró).
    var estimatedMin: Int?
    /// Lo calcula el servidor: el "Pasó" coincide con una orden de mesa abierta
    /// cerca de esa hora. Si no (lo marcaron tarde u olvidado), no cuenta en métricas.
    var reliable: Bool?

    var createdDate: Date { WaitlistEntry.parse(createdAt) ?? Date() }
    var resolvedDate: Date? { resolvedAt.flatMap(WaitlistEntry.parse) }
    var isLocal: Bool { id.hasPrefix("local-") }

    /// Minutos que esperó (hasta pasar o irse). Nil si sigue esperando.
    var waitedSeconds: TimeInterval? {
        guard let resolved = resolvedDate else { return nil }
        return max(0, resolved.timeIntervalSince(createdDate))
    }

    nonisolated(unsafe) private static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    nonisolated(unsafe) private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    nonisolated static func parse(_ s: String) -> Date? { isoFrac.date(from: s) ?? iso.date(from: s) }
    nonisolated static func format(_ d: Date) -> String { isoFrac.string(from: d) }
}

/// Respuesta de `GET /api/waitlist/estimate`. Minutos SIN redondear; la vista
/// los muestra como mínimo aproximado con `WaitlistViewModel.minimumLabel`.
struct WaitlistEstimate: Decodable, Equatable {
    var cleaningMin: Int
    var tableCount: Int
    var byEntry: [String: Int?]
    var forNewByTables: [String: Int]
    var usesDeliveryAdjust: Bool
    var historySamples: Int
}

extension Notification.Name {
    /// Lo publica `SocketService` al recibir `waitlist:updated`.
    static let waitlistUpdated = Notification.Name("waitlistUpdated")
}

/// Lista de espera (tab "Espera" del iPad). Todas las acciones son optimistas:
/// la pantalla responde al instante y el servidor se entera atrás. Otros iPads
/// se enteran por el socket `waitlist:updated` (+ poll de 30s de respaldo).
@MainActor
final class WaitlistViewModel: ObservableObject {
    /// Una sola instancia: la usan la tab y el recordatorio "¿Pasó alguien?" al
    /// abrir una mesa (ContentView), así los dos ven la misma lista.
    static let shared = WaitlistViewModel()

    @Published private(set) var entries: [WaitlistEntry] = []
    @Published private(set) var estimate: WaitlistEstimate?
    @Published private(set) var loading = false
    @Published var toast: WaitlistToast?

    struct WaitlistToast: Equatable {
        let id = UUID()
        let message: String
        let isError: Bool
        /// Entrada a regresar a "esperando" si se toca Deshacer.
        let undoEntryId: String?
    }

    private var toastTask: Task<Void, Never>?
    private var baseURL: String { APIService.shared.baseURL }
    private var socketObserver: NSObjectProtocol?

    private init() {
        // Viva toda la sesión (no solo con la tab abierta): el recordatorio de
        // "¿Pasó alguien?" necesita la fila al día en cualquier pantalla.
        socketObserver = NotificationCenter.default.addObserver(forName: .waitlistUpdated, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.load() }
        }
        Task { await load() }
    }

    /// Color del tiempo esperando (tab y diálogo de personas):
    /// verde < 15 min, naranja < 35, rojo después.
    static let warnAfter: TimeInterval = 15 * 60
    static let lateAfter: TimeInterval = 35 * 60

    static func tone(for elapsed: TimeInterval) -> Color {
        if elapsed < warnAfter { return .green }
        if elapsed < lateAfter { return .orange }
        return .red
    }

    /// Límite de la lista (más de 25 no se recibe).
    static let maxPartySize = 25

    /// Mismo criterio que el servidor (`tablesNeeded` en waitlistEstimate.ts):
    /// 1–5 = 1 mesa, 6–10 = 2, 11–15 = 3, 16–25 = 4.
    static func tablesNeeded(_ partySize: Int) -> Int? {
        switch partySize {
        case ...5: return 1
        case 6...10: return 2
        case 11...15: return 3
        case 16...25: return 4
        default: return nil
        }
    }

    // MARK: - Derivados

    /// Esperando, el que llegó primero arriba.
    var waiting: [WaitlistEntry] {
        entries.filter { $0.status == "waiting" }.sorted { $0.createdDate < $1.createdDate }
    }

    /// Lo que ya se resolvió hoy, lo más reciente arriba.
    var resolvedToday: [WaitlistEntry] {
        entries.filter { $0.status != "waiting" }
            .sorted { ($0.resolvedDate ?? .distantPast) > ($1.resolvedDate ?? .distantPast) }
    }

    var waitingPeople: Int { waiting.reduce(0) { $0 + $1.partySize } }

    /// Solo "Pasó" confiables: si lo marcaron tarde, la espera saldría inflada.
    private var reliableSeated: [WaitlistEntry] {
        entries.filter { $0.status == "seated" && $0.reliable == true }
    }

    private var seatedWaits: [TimeInterval] { reliableSeated.compactMap(\.waitedSeconds) }

    var seatedCount: Int { entries.filter { $0.status == "seated" }.count }
    var leftCount: Int { entries.filter { $0.status == "left" }.count }

    /// Pasó hoy pero no hay una mesa abierta cerca de esa hora (marcado tarde).
    var unreliableSeatedCount: Int { seatedCount - reliableSeated.count }

    /// % de grupos (confiables, con estimado) que esperaron AL MENOS el mínimo que se les dijo.
    var hitRate: Double? {
        let judged = reliableSeated.filter { $0.estimatedMin != nil && $0.waitedSeconds != nil }
        guard !judged.isEmpty else { return nil }
        let ok = judged.filter { ($0.waitedSeconds ?? 0) / 60 >= Double($0.estimatedMin ?? 0) }
        return Double(ok.count) / Double(judged.count)
    }

    /// Promedio de espera de los que pasaron hoy (solo confiables).
    var averageWait: TimeInterval? {
        let w = seatedWaits
        return w.isEmpty ? nil : w.reduce(0, +) / Double(w.count)
    }

    var longestWait: TimeInterval? { seatedWaits.max() }

    /// Mínimo (sin redondear) para alguien de `partySize` que llega ahora.
    func minutesForNew(partySize: Int) -> Int? {
        guard let k = Self.tablesNeeded(partySize) else { return nil }
        return estimate?.forNewByTables[String(k)]
    }

    /// Mínimo (sin redondear) para alguien que ya está en la fila.
    func minutes(for entry: WaitlistEntry) -> Int? {
        estimate?.byEntry[entry.id] ?? nil
    }

    /// Lo que se le dice al cliente: siempre hacia abajo, nunca un tiempo exacto.
    static func roundedMinimum(_ minutes: Int) -> Int { minutes < 5 ? 0 : (minutes / 5) * 5 }

    static func minimumLabel(_ minutes: Int) -> String {
        let m = roundedMinimum(minutes)
        if minutes <= 0 { return "Mesa libre" }
        if m == 0 { return "Unos minutos" }
        return "Mín. ~\(m) min"
    }

    // MARK: - Red

    /// Lista + estimado en paralelo.
    func load() async {
        if entries.isEmpty { loading = true }
        async let estimateTask: Void = loadEstimate()
        await loadEntries()
        await estimateTask
        loading = false
    }

    private func loadEntries() async {
        guard let url = URL(string: "\(baseURL)/api/waitlist") else { return }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return }
            let server = try JSONDecoder().decode([WaitlistEntry].self, from: data)
            // Lo que se anotó en este iPad y todavía no regresa del servidor no se pierde.
            let pending = entries.filter { $0.isLocal }
            entries = server + pending
        } catch {
            print("[Waitlist] load error: \(error)")
        }
    }

    func loadEstimate() async {
        guard let url = URL(string: "\(baseURL)/api/waitlist/estimate") else { return }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return }
            let decoded = try JSONDecoder().decode(WaitlistEstimate.self, from: data)
            if decoded != estimate { estimate = decoded }
        } catch {
            print("[Waitlist] estimate error: \(error)")
        }
    }

    func add(name: String, partySize: Int, notes: String?, createdBy: String?) {
        // Se guarda el mínimo que se le está diciendo, para medir después si se cumplió.
        let estimatedMin = minutesForNew(partySize: partySize).map(Self.roundedMinimum)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let localId = "local-\(UUID().uuidString)"
        let local = WaitlistEntry(
            id: localId,
            name: trimmed.isEmpty ? "Grupo de \(partySize)" : trimmed,
            partySize: partySize,
            notes: notes,
            status: "waiting",
            createdBy: createdBy,
            createdAt: WaitlistEntry.format(Date()),
            resolvedAt: nil,
            estimatedMin: estimatedMin,
            reliable: nil
        )
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { entries.append(local) }
        Haptics.success()

        Task {
            var body: [String: Any] = ["name": trimmed, "partySize": partySize]
            if let notes, !notes.isEmpty { body["notes"] = notes }
            if let createdBy { body["createdBy"] = createdBy }
            if let estimatedMin { body["estimatedMin"] = estimatedMin }
            do {
                let saved: WaitlistEntry = try await send("POST", path: "/api/waitlist", body: body)
                if let i = entries.firstIndex(where: { $0.id == localId }) {
                    entries[i] = saved
                } else if !entries.contains(where: { $0.id == saved.id }) {
                    entries.append(saved)
                }
            } catch {
                withAnimation { entries.removeAll { $0.id == localId } }
                showToast("No se pudo anotar a \(local.name). Intenta de nuevo.", isError: true)
            }
        }
    }

    /// Pasó a mesa ("seated"), se fue ("left") o regresa a la lista ("waiting").
    func setStatus(_ entry: WaitlistEntry, to status: String, offerUndo: Bool = true) {
        guard let i = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        let previous = entries[i]
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            entries[i].status = status
            entries[i].resolvedAt = status == "waiting" ? nil : WaitlistEntry.format(Date())
        }

        if status == "seated" { Haptics.success() } else { Haptics.tap() }
        if offerUndo, status != "waiting" {
            let waited = Self.minutesText(entries[i].waitedSeconds ?? 0)
            let msg = status == "seated"
                ? "\(entry.name) pasó · esperó \(waited)"
                : "\(entry.name) se fue · después de \(waited)"
            showToast(msg, undoEntryId: entry.id)
        }

        guard !entry.isLocal else { return }
        Task {
            do {
                let saved: WaitlistEntry = try await send("PATCH", path: "/api/waitlist/\(entry.id)", body: ["status": status])
                if let j = entries.firstIndex(where: { $0.id == saved.id }) { entries[j] = saved }
            } catch {
                if let j = entries.firstIndex(where: { $0.id == entry.id }) {
                    withAnimation { entries[j] = previous }
                }
                showToast("No se pudo guardar el cambio de \(entry.name)", isError: true)
            }
        }
    }

    func updatePartySize(_ entry: WaitlistEntry, to size: Int) {
        guard size >= 1, size <= 99, let i = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        let previous = entries[i]
        entries[i].partySize = size
        guard !entry.isLocal else { return }
        Task {
            do {
                let saved: WaitlistEntry = try await send("PATCH", path: "/api/waitlist/\(entry.id)", body: ["partySize": size])
                if let j = entries.firstIndex(where: { $0.id == saved.id }) { entries[j] = saved }
            } catch {
                if let j = entries.firstIndex(where: { $0.id == entry.id }) { entries[j] = previous }
                showToast("No se pudo cambiar el número de personas", isError: true)
            }
        }
    }

    /// Borrar por error de captura (no cuenta en las métricas).
    func delete(_ entry: WaitlistEntry) {
        guard let i = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        let removed = entries[i]
        withAnimation { _ = entries.remove(at: i) }
        guard !entry.isLocal else { return }
        Task {
            do {
                let _: [String: Bool] = try await send("DELETE", path: "/api/waitlist/\(entry.id)", body: nil)
            } catch {
                withAnimation { entries.append(removed) }
                showToast("No se pudo borrar a \(entry.name)", isError: true)
            }
        }
    }

    func undo(_ toast: WaitlistToast) {
        guard let id = toast.undoEntryId, let entry = entries.first(where: { $0.id == id }) else { return }
        dismissToast()
        setStatus(entry, to: "waiting", offerUndo: false)
    }

    // MARK: - Toast

    func showToast(_ message: String, isError: Bool = false, undoEntryId: String? = nil) {
        toastTask?.cancel()
        let t = WaitlistToast(message: message, isError: isError, undoEntryId: undoEntryId)
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { toast = t }
        if isError { Haptics.error() }
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard self?.toast?.id == t.id else { return }
                withAnimation { self?.toast = nil }
            }
        }
    }

    func dismissToast() {
        toastTask?.cancel()
        withAnimation { toast = nil }
    }

    // MARK: - Helpers

    private func send<T: Decodable>(_ method: String, path: String, body: [String: Any]?) async throws -> T {
        guard let url = URL(string: baseURL + path) else { throw APIError.serverError }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let body { req.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw APIError.serverError
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    static func minutesText(_ seconds: TimeInterval) -> String {
        let m = Int(seconds / 60)
        if m < 1 { return "menos de 1 min" }
        if m < 60 { return "\(m) min" }
        return "\(m / 60) h \(m % 60) min"
    }
}

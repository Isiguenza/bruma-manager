//
//  APIService.swift
//  BRUMA_Dispatch
//
//  Created by Iñaki Sigüenza on 11/04/26.
//

import Foundation

enum APIError: Error {
    /// El servidor contestó, pero con error (4xx/5xx). No es falta de red.
    case http(Int)
}

/// Red del Pase. Dos servidores: el público (`api.cocinabruma.com.mx`) y el del
/// restaurante por red local. Si el que está en uso no responde (falla de red,
/// no un error del servidor), se intenta el otro y, si contesta, se queda con
/// él. Estando en el local, cada 2 min vuelve a probar primero el público.
final class APIService {
    static let shared = APIService()

    enum Environment {
        case development
        case production

        var primaryURL: String {
            switch self {
            case .development: return "http://MacBook-Pro-de-Inaki.local:4000"
            case .production: return "https://api.cocinabruma.com.mx"
            }
        }

        /// Servidor del restaurante (mismo api-server, puerto publicado en la LAN).
        var localURL: String? {
            switch self {
            case .development: return nil
            case .production: return "http://192.168.0.152:4000"
            }
        }
    }

    // Cambiar a .development solo para pruebas.
    private let environment: Environment = .production

    /// Se publica cuando cambia el servidor en uso (el socket se reconecta ahí).
    static let baseURLChanged = Notification.Name("PassBaseURLChanged")

    private let lock = NSLock()
    private var _activeBaseURL: String
    private var lastPrimaryProbe = Date.distantPast

    var baseURL: String {
        lock.lock(); defer { lock.unlock() }
        return _activeBaseURL
    }

    var primaryURL: String { environment.primaryURL }
    var localURL: String? { environment.localURL }
    var isUsingLocal: Bool { localURL != nil && baseURL == localURL }

    /// Timeout corto: en el Pase una petición colgada 60s (el default) deja el
    /// board congelado sin avisar.
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 8
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private init() {
        _activeBaseURL = environment.primaryURL
    }

    // MARK: — Envío con respaldo

    /// Falla de red (no hubo respuesta del servidor): es la que activa el respaldo
    /// y la que deja una marca del Pase en cola en vez de revertirla.
    static func isNetworkError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .notConnectedToInternet, .networkConnectionLost, .timedOut,
             .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
             .internationalRoamingOff, .dataNotAllowed, .secureConnectionFailed:
            return true
        default:
            return false
        }
    }

    private func candidates() -> [String] {
        lock.lock(); defer { lock.unlock() }
        guard let local = environment.localURL else { return [environment.primaryURL] }
        let primary = environment.primaryURL
        if _activeBaseURL == local {
            if Date().timeIntervalSince(lastPrimaryProbe) > 120 {
                lastPrimaryProbe = Date()
                return [primary, local]
            }
            return [local, primary]
        }
        return [primary, local]
    }

    private func setActive(_ url: String) {
        lock.lock()
        let changed = _activeBaseURL != url
        _activeBaseURL = url
        lock.unlock()
        if changed {
            print("🔀 [Pase] Servidor en uso: \(url)")
            NotificationCenter.default.post(name: Self.baseURLChanged, object: url)
        }
    }

    @discardableResult
    private func send(_ path: String, method: String = "GET", json: Any? = nil, timeout: TimeInterval? = nil) async throws -> Data {
        var lastError: Error = URLError(.cannotConnectToHost)
        for base in candidates() {
            guard let url = URL(string: base + path) else { throw URLError(.badURL) }
            var request = URLRequest(url: url)
            request.httpMethod = method
            // Nunca servir una respuesta cacheada: el board debe ser el estado real.
            request.cachePolicy = .reloadIgnoringLocalCacheData
            if let timeout { request.timeoutInterval = timeout }
            if let json {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: json)
            }
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                // Contestó: este servidor está vivo aunque la respuesta sea un error.
                setActive(base)
                guard (200...299).contains(http.statusCode) else { throw APIError.http(http.statusCode) }
                return data
            } catch {
                lastError = error
                if !Self.isNetworkError(error) { throw error }
            }
        }
        throw lastError
    }

    // MARK: — Órdenes

    private static var cacheURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("pass-orders.json")
    }

    /// Órdenes en preparación. La última respuesta buena se guarda en disco para
    /// que, si la app se abre sin conexión, el tablero no salga vacío.
    func fetchPreparingOrders() async throws -> [Order] {
        #if DEBUG
        if DemoBackend.isEnabled { return try DemoBackend.shared.fetchOrders() }
        #endif
        let data = try await send("/api/orders?status=preparing")
        let orders = try JSONDecoder().decode([Order].self, from: data)
        if let url = Self.cacheURL { try? data.write(to: url, options: .atomic) }
        return orders
    }

    func cachedPreparingOrders() -> [Order]? {
        guard let url = Self.cacheURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([Order].self, from: data)
    }

    func rushOrder(orderId: String) async throws {
        try await send("/api/orders/\(orderId)/rush", method: "PATCH")
    }

    func unrushOrder(orderId: String) async throws {
        try await send("/api/orders/\(orderId)/unrush", method: "PATCH")
    }

    func holdOrder(orderId: String) async throws {
        #if DEBUG
        if DemoBackend.isEnabled { return DemoBackend.shared.setHold(orderId, true) }
        #endif
        try await send("/api/orders/\(orderId)/hold", method: "PATCH")
    }

    func unholdOrder(orderId: String) async throws {
        #if DEBUG
        if DemoBackend.isEnabled { return DemoBackend.shared.setHold(orderId, false) }
        #endif
        try await send("/api/orders/\(orderId)/unhold", method: "PATCH")
    }

    /// Reimprime la comanda de cocina. Si `itemIds` no está vacío, reimprime
    /// solo esa ronda; si no, toda la orden. El backend espera el resultado de
    /// la impresora, así que si truena aquí es que la impresora/conexión falló.
    /// Sale con el letrero REIMPRESION (lo pone el servidor).
    func reprintComanda(orderId: String, itemIds: [String]) async throws {
        #if DEBUG
        if DemoBackend.isEnabled { try await Task.sleep(nanoseconds: 1_200_000_000); return }
        #endif
        try await send("/api/orders/\(orderId)/reprint-comanda", method: "POST",
                       json: ["itemIds": itemIds], timeout: 30)
    }

    /// Marca / desmarca items como entregados (tap por platillo en el Pase, o
    /// "Deshacer" en la franja de completadas). `delivered: false` regresa la
    /// orden a "preparando" si se había auto-completado.
    func setItemsDelivered(_ itemIds: [String], delivered: Bool) async throws {
        #if DEBUG
        if DemoBackend.isEnabled { return DemoBackend.shared.setDelivered(itemIds, delivered) }
        #endif
        guard !itemIds.isEmpty else { return }
        try await send("/api/order-items/\(delivered ? "batch-ready" : "batch-unready")",
                       method: "POST", json: ["itemIds": itemIds])
    }

    // MARK: — Ajustes y métricas

    func fetchPassThresholds() async throws -> PassThresholds {
        struct Response: Decodable { let thresholds: PassThresholds }
        return try JSONDecoder().decode(Response.self, from: try await send("/api/pass/settings")).thresholds
    }

    func savePassThresholds(_ thresholds: PassThresholds) async throws {
        let data = try JSONEncoder().encode(thresholds)
        let json = try JSONSerialization.jsonObject(with: data)
        try await send("/api/pass/settings", method: "PUT", json: ["thresholds": json])
    }

    func fetchKitchenMetrics(from: String, to: String, station: String) async throws -> KitchenMetrics {
        let data = try await send("/api/kitchen/metrics?from=\(from)&to=\(to)&station=\(station)")
        return try JSONDecoder().decode(KitchenMetrics.self, from: data)
    }
}

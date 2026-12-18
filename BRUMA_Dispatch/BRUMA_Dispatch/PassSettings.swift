//
//  PassSettings.swift
//  BRUMA_Dispatch
//
//  Tiempos de alerta del Pase. Viven en el servidor (GET/PUT /api/pass/settings,
//  `restaurant_settings.pass_alert_thresholds`) para que todos los iPads del Pase
//  y las métricas de "a tiempo" usen los mismos. Aquí se cachean para arrancar
//  sin red.
//

import Foundation
import Combine

/// Segundos a partir de los cuales el reloj cambia de color.
struct StationThresholds: Codable, Equatable {
    var attention: Int   // amarillo
    var warning: Int     // naranja
    var late: Int        // rojo + franja "FUERA DE TIEMPO"
}

struct PassThresholds: Codable, Equatable {
    var food: StationThresholds
    var beverage: StationThresholds

    /// Los mismos defaults que el servidor (alimentos = los que tenía fijos el Pase).
    static let defaults = PassThresholds(
        food: StationThresholds(attention: 4 * 60, warning: 7 * 60, late: 10 * 60),
        beverage: StationThresholds(attention: 2 * 60, warning: 4 * 60, late: 6 * 60)
    )
}

@MainActor
final class PassSettingsStore: ObservableObject {
    static let shared = PassSettingsStore()

    @Published private(set) var thresholds: PassThresholds
    @Published private(set) var saveError: String?

    private static let cacheKey = "passThresholds"
    private var saveTask: Task<Void, Never>?

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.cacheKey),
           let cached = try? JSONDecoder().decode(PassThresholds.self, from: data) {
            thresholds = cached
        } else {
            thresholds = .defaults
        }
    }

    func load() {
        Task {
            guard let fresh = try? await APIService.shared.fetchPassThresholds() else { return }
            apply(fresh)
        }
    }

    /// Cambio desde Ajustes: se ve al instante y se guarda en el servidor medio
    /// segundo después del último toque (los steppers disparan muchos cambios).
    func update(_ new: PassThresholds) {
        apply(new)
        saveError = nil
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            do {
                try await APIService.shared.savePassThresholds(new)
            } catch {
                self?.saveError = "No se pudo guardar — revisa la conexión"
            }
        }
    }

    private func apply(_ value: PassThresholds) {
        guard value != thresholds else { return }
        thresholds = value
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: Self.cacheKey)
        }
    }
}

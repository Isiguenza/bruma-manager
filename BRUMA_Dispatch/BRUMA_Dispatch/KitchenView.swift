//
//  KitchenView.swift
//  BRUMA_Dispatch
//
//  Tab "Cocina": cuánto tarda cocina, con los tiempos que el Pase ya registra
//  (de que entra la comanda a que se marca entregado). Los números los calcula
//  el servidor: GET /api/kitchen/metrics (api-server/src/lib/kitchenMetrics.ts).
//

import SwiftUI
import Charts

// MARK: — Respuesta del servidor

struct KitchenMetrics: Decodable, Equatable {
    struct Slowest: Decodable, Equatable {
        let name: String
        let avgSeconds: Int
        let count: Int
    }
    struct Summary: Decodable, Equatable {
        let rounds: Int
        let items: Int
        let avgSeconds: Int?
        let p90Seconds: Int?
        let onTimePct: Int?
        let previousAvgSeconds: Int?
        let slowest: Slowest?
    }
    struct Hour: Decodable, Equatable, Identifiable {
        let hour: Int
        let avgSeconds: Int
        let rounds: Int
        var id: Int { hour }
    }
    struct Product: Decodable, Equatable, Identifiable {
        let name: String
        let station: String
        let count: Int
        let avgSeconds: Int
        let p90Seconds: Int
        let latePct: Int
        var id: String { name }
    }

    let from: String
    let to: String
    let station: String
    let thresholds: PassThresholds
    let summary: Summary
    let byHour: [Hour]
    let byProduct: [Product]
}

// MARK: — Vista

struct KitchenView: View {
    enum Range: String, CaseIterable {
        case today = "HOY", week = "7 DÍAS", month = "30 DÍAS"
        var days: Int { self == .today ? 1 : (self == .week ? 7 : 30) }
    }

    @State private var range: Range = .today
    @AppStorage("kitchenStation") private var station: String = "all"
    @State private var metrics: KitchenMetrics?
    @State private var errorMessage: String?
    @State private var isLoading = false

    var body: some View {
        VStack(spacing: 0) {
            header
            controls
            PassTheme.line.frame(height: 1)
            content
        }
        .underFloatingTabBar()
        .background(PassTheme.ground.ignoresSafeArea())
        .foregroundColor(PassTheme.text)
        .preferredColorScheme(.dark)
        .task(id: "\(range.rawValue)|\(station)") {
            // Se recarga al cambiar filtros y cada minuto mientras la tab está abierta.
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }

    // MARK: — Encabezado (mismo acomodo que Comandas: el centro es de la tab bar)

    private var header: some View {
        HStack(spacing: 16) {
            Text("PASE")
                .font(.system(size: 24, weight: .black))
                .kerning(2)
                .fixedSize()
            Spacer(minLength: 0)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(PassDate.hour(context.date))
                    .font(.system(size: 22, weight: .heavy))
                    .monospacedDigit()
                    .fixedSize()
            }
            Button {
                Task { await load() }
            } label: {
                Group {
                    if isLoading {
                        ProgressView().tint(PassTheme.soft)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 17, weight: .semibold))
                    }
                }
                .foregroundColor(PassTheme.soft)
                .frame(width: 44, height: 44)
                .background(PassTheme.card)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(PassTheme.line, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Actualizar métricas")
        }
        .padding(.horizontal, 16)
        .frame(height: 60)
    }

    private var controls: some View {
        HStack(spacing: 14) {
            PassSegment(options: Range.allCases.map { ($0.rawValue, $0.rawValue) },
                        selection: Binding(get: { range.rawValue },
                                           set: { range = Range(rawValue: $0) ?? .today }))
            Text(rangeLabel)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(PassTheme.muted)
                .lineLimit(1)
            Spacer(minLength: 0)
            PassSegment(options: [("TODO", "all"), ("ALIMENTOS", "food"), ("BEBIDAS", "beverages")],
                        selection: $station)
        }
        .padding(.horizontal, 16)
        .frame(height: 50)
    }

    // MARK: — Contenido

    @ViewBuilder
    private var content: some View {
        if let metrics {
            if metrics.summary.rounds == 0 {
                emptyState("Todavía no hay entregas marcadas en este periodo",
                           "Los tiempos salen de lo que el Pase marca como entregado.")
            } else {
                loaded(metrics)
            }
        } else if let errorMessage {
            emptyState("No se pudieron cargar las métricas", errorMessage)
        } else {
            ProgressView().tint(PassTheme.text)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func loaded(_ m: KitchenMetrics) -> some View {
        let alert = station == "beverages" ? m.thresholds.beverage : m.thresholds.food
        return VStack(spacing: 14) {
            HStack(spacing: 12) {
                StatTile(icon: "timer", color: PassTheme.warning,
                         value: m.summary.avgSeconds.map(Self.minutes) ?? "—",
                         label: comparisonLabel(m.summary))
                StatTile(icon: "checkmark", color: PassTheme.done,
                         value: "\(m.summary.rounds)",
                         label: "Rondas entregadas")
                StatTile(icon: "clock", color: Color(hex: 0x60A5FA),
                         value: m.summary.onTimePct.map { "\($0)%" } ?? "—",
                         label: "A tiempo (menos de \(alert.late / 60) min)")
                StatTile(icon: "exclamationmark.triangle", color: PassTheme.late,
                         value: m.summary.slowest.map { Self.minutes($0.avgSeconds) } ?? "—",
                         label: m.summary.slowest.map { "Más lento · \($0.name)" } ?? "Más lento")
            }
            .frame(height: 96)

            // Reparto fijo: la gráfica 58%, la tabla 42% (con prioridad de layout la
            // gráfica se comía todo y la tabla se quedaba sin nombres).
            GeometryReader { geo in
                HStack(spacing: 12) {
                    hourChart(m, alert: alert)
                        .frame(width: max(0, (geo.size.width - 12) * 0.58))
                    slowestList(m, alert: alert)
                        .frame(maxWidth: .infinity)
                }
                .frame(maxHeight: .infinity)
            }
        }
        .padding(16)
    }

    private func hourChart(_ m: KitchenMetrics, alert: StationThresholds) -> some View {
        Panel(title: "TIEMPO PROMEDIO POR HORA",
              subtitle: "De que entra la comanda a que el Pase la marca entregada.") {
            Chart {
                ForEach(m.byHour) { hour in
                    BarMark(x: .value("Hora", "\(hour.hour)"),
                            y: .value("Minutos", Double(hour.avgSeconds) / 60),
                            width: .fixed(34))
                        .foregroundStyle(barColor(hour.avgSeconds, alert: alert))
                        .cornerRadius(5)
                }
                RuleMark(y: .value("Retraso", Double(alert.warning) / 60))
                    .foregroundStyle(PassTheme.warning.opacity(0.6))
                    .lineStyle(StrokeStyle(lineWidth: 2, dash: [5, 4]))
                    .annotation(position: .top, alignment: .trailing) {
                        Text("\(alert.warning / 60) MIN").font(.system(size: 11, weight: .heavy)).foregroundColor(PassTheme.warning)
                    }
                RuleMark(y: .value("Fuera de tiempo", Double(alert.late) / 60))
                    .foregroundStyle(PassTheme.late.opacity(0.75))
                    .lineStyle(StrokeStyle(lineWidth: 2, dash: [5, 4]))
                    .annotation(position: .top, alignment: .trailing) {
                        Text("\(alert.late / 60) MIN").font(.system(size: 11, weight: .heavy)).foregroundColor(PassTheme.late)
                    }
            }
            .chartYAxis {
                AxisMarks(position: .leading) { value in
                    AxisGridLine().foregroundStyle(PassTheme.rowLine)
                    AxisValueLabel {
                        if let v = value.as(Double.self) {
                            Text("\(Int(v))").font(.system(size: 11, weight: .bold)).foregroundColor(PassTheme.muted)
                        }
                    }
                }
            }
            .chartXAxis {
                AxisMarks { value in
                    AxisValueLabel {
                        if let v = value.as(String.self) {
                            Text(v).font(.system(size: 12, weight: .bold)).foregroundColor(PassTheme.muted)
                        }
                    }
                }
            }
        }
    }

    private func barColor(_ seconds: Int, alert: StationThresholds) -> Color {
        if seconds >= alert.late { return PassTheme.late }
        if seconds >= alert.warning { return PassTheme.warning }
        return PassTheme.soft
    }

    private func slowestList(_ m: KitchenMetrics, alert: StationThresholds) -> some View {
        let minCount = range == .today ? 2 : 5
        let rows = Array(m.byProduct.filter { $0.count >= minCount }.prefix(7))
        return Panel(title: "PLATILLOS MÁS LENTOS",
                     subtitle: range == .today ? "Hoy, con al menos 2 entregas." : "Con al menos 5 entregas.") {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("PLATILLO").frame(maxWidth: .infinity, alignment: .leading)
                    Text("VECES").frame(width: 50, alignment: .trailing)
                    Text("PROMEDIO").frame(width: 76, alignment: .trailing)
                    Text("9 DE 10").frame(width: 66, alignment: .trailing)
                }
                .font(.system(size: 11, weight: .heavy))
                .kerning(1)
                .foregroundColor(PassTheme.muted)
                .frame(height: 28)

                if rows.isEmpty {
                    Text("Todavía hay pocas entregas por platillo.")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(PassTheme.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 12)
                }
                ForEach(rows) { row in
                    let late = row.station == "beverages" ? m.thresholds.beverage : m.thresholds.food
                    HStack(spacing: 8) {
                        Text(row.name)
                            .fontWeight(.bold)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text("\(row.count)")
                            .foregroundColor(PassTheme.soft)
                            .frame(width: 50, alignment: .trailing)
                        Text(Self.minutes(row.avgSeconds))
                            .fontWeight(.heavy)
                            .foregroundColor(barColor(row.avgSeconds, alert: late) == PassTheme.soft ? PassTheme.text : barColor(row.avgSeconds, alert: late))
                            .frame(width: 76, alignment: .trailing)
                        Text(Self.minutes(row.p90Seconds))
                            .foregroundColor(PassTheme.soft)
                            .frame(width: 66, alignment: .trailing)
                    }
                    .font(.system(size: 15))
                    .monospacedDigit()
                    .frame(height: 48)
                    .overlay(alignment: .top) { PassTheme.rowLine.frame(height: 1) }
                }
                Spacer(minLength: 0)
                Text("\"9 de 10\": el 90% de las veces sale en menos de ese tiempo.")
                    .font(.system(size: 12))
                    .foregroundColor(PassTheme.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func emptyState(_ title: String, _ detail: String) -> some View {
        VStack(spacing: 8) {
            Text(title.uppercased())
                .font(.system(size: 20, weight: .heavy))
                .kerning(1.2)
                .multilineTextAlignment(.center)
            Text(detail)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(PassTheme.muted)
                .multilineTextAlignment(.center)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: — Datos

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "America/Mexico_City")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let labelFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "es_MX")
        f.timeZone = TimeZone(identifier: "America/Mexico_City")
        f.dateFormat = "EEEE d 'de' MMMM"
        return f
    }()

    private var dates: (from: String, to: String, start: Date) {
        let now = Date()
        let start = Calendar.current.date(byAdding: .day, value: -(range.days - 1), to: now) ?? now
        return (Self.dayFormatter.string(from: start), Self.dayFormatter.string(from: now), start)
    }

    private var rangeLabel: String {
        if range == .today { return Self.labelFormatter.string(from: Date()).capitalized(with: Locale(identifier: "es_MX")) }
        return "Últimos \(range.days) días"
    }

    private func comparisonLabel(_ s: KitchenMetrics.Summary) -> String {
        guard let now = s.avgSeconds, let before = s.previousAvgSeconds else { return "Tiempo promedio" }
        let diff = now - before
        if abs(diff) < 15 { return "Promedio · igual que antes" }
        return "Promedio · \(diff < 0 ? "−" : "+")\(Self.minutes(abs(diff))) vs. antes"
    }

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        let d = dates
        do {
            let fresh = try await APIService.shared.fetchKitchenMetrics(from: d.from, to: d.to, station: station)
            metrics = fresh
            errorMessage = nil
        } catch {
            if metrics == nil {
                errorMessage = APIService.isNetworkError(error) ? "Sin conexión con el servidor." : "El servidor no respondió bien."
            }
        }
    }

    /// 522 s → "8:42".
    nonisolated static func minutes(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

// MARK: — Piezas (mismo look que las tarjetas de la tab Espera del POS)

private struct StatTile: View {
    let icon: String
    let color: Color
    let value: String
    let label: String

    var body: some View {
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
                    .foregroundStyle(Color.white.opacity(0.55))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color.white.opacity(0.045))
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.white.opacity(0.1), lineWidth: 1))
        )
        .accessibilityElement(children: .combine)
    }
}

private struct Panel<Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.system(size: 12, weight: .heavy))
                .kerning(1.6)
                .foregroundColor(PassTheme.muted)
            Text(subtitle)
                .font(.system(size: 13))
                .foregroundColor(Color.white.opacity(0.5))
                .padding(.top, 4)
            content
                .padding(.top, 14)
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color.white.opacity(0.045))
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.white.opacity(0.1), lineWidth: 1))
        )
    }
}

/// Selector del Pase (mismo que el filtro TODO · ALIMENTOS · BEBIDAS de Comandas).
struct PassSegment: View {
    let options: [(title: String, value: String)]
    @Binding var selection: String

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.value) { option in
                let selected = selection == option.value
                Button { selection = option.value } label: {
                    Text(option.title)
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
        }
        .padding(3)
        .background(PassTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(PassTheme.line, lineWidth: 1))
    }
}

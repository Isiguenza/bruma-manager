//
//  BRUMA_DispatchApp.swift
//  BRUMA_Dispatch
//
//  Created by Iñaki Sigüenza on 11/04/26.
//

import SwiftUI

@main
struct BRUMA_DispatchApp: App {
    var body: some Scene {
        WindowGroup {
            PassRootView()
        }
    }
}

/// Tabs nativas (vidrio de iOS 26, como el POS): Comandas y Cocina. En iPad la
/// barra flota arriba al centro; los encabezados de cada tab dejan ese hueco libre.
struct PassRootView: View {
    @SceneStorage("passTab") private var tab = 0

    var body: some View {
        // `.tabItem` (no `Tab`): la app aún soporta iOS 17, y en iPadOS 18+ esta
        // forma también se dibuja como la barra flotante de vidrio.
        TabView(selection: $tab) {
            ContentView()
                .tabItem { Label("Comandas", systemImage: "rectangle.split.3x1") }
                .tag(0)
            KitchenView()
                .tabItem { Label("Cocina", systemImage: "chart.bar.xaxis") }
                .tag(1)
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: — Encabezado en el renglón de la tab bar

/// En iPad, la TabView le agrega arriba a cada tab el alto de la barra flotante,
/// y el encabezado quedaba DEBAJO de ella (le robaba ~60 pt al riel). Esto sube
/// el contenido al borde de la barra de estado: el encabezado comparte renglón
/// con la tab bar, que flota en el centro (hueco que cada encabezado deja libre).
struct UnderFloatingTabBar: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.top, Self.statusBarInset)
            .ignoresSafeArea(.container, edges: .top)
    }

    private static var statusBarInset: CGFloat {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow }
        return window?.safeAreaInsets.top ?? 24
    }
}

extension View {
    func underFloatingTabBar() -> some View { modifier(UnderFloatingTabBar()) }
}

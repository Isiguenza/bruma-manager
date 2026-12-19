import SwiftUI

/// Numpad circular "glass" (mismo `GlassCircle` — iOS 26 `.glassEffect`, sin
/// relleno sólido — que usa el resto de botones circulares de la app) — antes
/// vivía triplicado como `NumpadView` (Login POS), `ComandasNumpad` (Login
/// Mobile) y `pinNumpadButton` inline (`CashRegisterView`, que en realidad
/// usaba el estilo "flat" plano, no glass). Ahora es el único numpad de PIN
/// de toda la app: login (POS/Mobile), re-lock por inactividad y acceso a
/// Caja — todos deben verse igual.
struct PinNumpadView: View {
    let onNumber: (String) -> Void
    let onClear: () -> Void
    let onBackspace: () -> Void

    /// Teclado físico (Magic Keyboard): dígitos (fila de números o keypad),
    /// Borrar = retroceso, Esc = limpiar. Lo captura `HardwareKeyCapture`
    /// (UIKit, primer respondedor): la versión con `.focusable` + `onKeyPress`
    /// de SwiftUI no recibía nada en iPad, porque iPadOS casi nunca le da el
    /// foco a una vista que no es campo de texto. Como TODAS las pantallas de PIN
    /// usan este componente, ninguna necesita código propio para el teclado.
    /// Tecla que se ilumina un instante al teclearla en el teclado físico.
    @State private var flashedKey: String?
    @State private var flashToken = 0
    /// Identifica a ESTE numpad para regresarle el foco al tocar una tecla
    /// (con dos numpads en pantalla no debe ganar el de abajo).
    @State private var captureId = UUID()

    var body: some View {
        VStack(spacing: 12) {
            ForEach(0..<3, id: \.self) { row in
                HStack(spacing: 12) {
                    ForEach(1...3, id: \.self) { col in
                        key(String(row * 3 + col))
                    }
                }
            }
            HStack(spacing: 12) {
                key("", id: Self.clearId, systemImage: "xmark", action: onClear)
                key("0")
                key("", id: Self.backspaceId, systemImage: "delete.left", action: onBackspace)
            }
        }
        .background(
            HardwareKeyCapture(id: captureId) { input in
                switch input {
                case .digit(let d):
                    flash(d)
                    onNumber(d)
                case .backspace:
                    flash(Self.backspaceId)
                    onBackspace()
                case .clear:
                    flash(Self.clearId)
                    onClear()
                }
            }
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
        )
    }

    private static let clearId = "clear"
    private static let backspaceId = "backspace"

    private func flash(_ id: String) {
        flashToken += 1
        let token = flashToken
        flashedKey = id
        Haptics.tap()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
            if flashToken == token { flashedKey = nil }
        }
    }

    private func key(_ text: String, id: String? = nil, systemImage: String? = nil, action: (() -> Void)? = nil) -> some View {
        let isFlashing = flashedKey == (id ?? text)
        return Button {
            // Un toque le regresa el teclado a este numpad aunque un campo de
            // texto lo tuviera (con teclado físico no hay "ocultar teclado").
            HardwareKeyCapture.reclaim(id: captureId)
            if let action { action() } else { onNumber(text) }
        } label: {
            Group {
                if let systemImage {
                    Image(systemName: systemImage).font(.title2)
                } else {
                    Text(text).font(.title.bold())
                }
            }
            .foregroundColor(.white)
            .frame(width: 80, height: 80)
            .modifier(GlassCircle(isActive: isFlashing, color: .blue))
            // Misma respuesta que un toque, pero cuando la tecla vino del
            // teclado físico: se ve qué número entró.
            .scaleEffect(isFlashing ? 0.9 : 1)
            .brightness(isFlashing ? 0.2 : 0)
            .animation(.spring(response: 0.18, dampingFraction: 0.6), value: isFlashing)
            // Toda la tecla es tocable: el glassEffect dibuja el círculo pero
            // no cuenta para hit-testing, así que antes solo el glifo recibía
            // el toque y los taps rápidos a la orilla se perdían.
            .contentShape(Rectangle())
        }
        .buttonStyle(InstantKeyStyle())
    }
}

/// Dispara la tecla al TOCAR (no al soltar), como el teclado de código de
/// iOS: al teclear rápido el siguiente dedo suele bajar antes de que suba el
/// anterior, y con el disparo al soltar se perdían dígitos. Cada tecla tiene
/// su propio gesto, así que toques encimados en teclas distintas cuentan
/// todos. Un solo disparo por toque (aunque el dedo se mueva).
private struct InstantKeyStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        InstantKey(configuration: configuration)
    }

    private struct InstantKey: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @State private var pressed = false

        var body: some View {
            configuration.label
                .scaleEffect(pressed ? 0.9 : 1)
                .brightness(pressed ? 0.15 : 0)
                .animation(.spring(response: 0.18, dampingFraction: 0.6), value: pressed)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            guard !pressed, isEnabled else { return }
                            pressed = true
                            Haptics.tap()
                            configuration.trigger()
                        }
                        .onEnded { _ in pressed = false }
                )
                .accessibilityAction { configuration.trigger() }
        }
    }
}


// MARK: - Teclado físico (UIKit)

enum HardwareKeyInput {
    case digit(String)
    case backspace
    case clear
}

/// Vista invisible que se vuelve primer respondedor y recibe las teclas del
/// teclado físico con `pressesBegan`. Si un campo de texto se lleva el foco
/// (p. ej. el motivo del reembolso), lo recupera al cerrarse su teclado; si hay
/// dos numpads (Caja + re-bloqueo encima), gana el último y, al irse, el de
/// abajo lo recupera.
struct HardwareKeyCapture: UIViewRepresentable {
    let id: UUID
    let onInput: (HardwareKeyInput) -> Void

    static let reclaimNotification = Notification.Name("HardwareKeyCaptureReclaim")
    /// Sin `id`: cualquier numpad libre lo toma (sin quitárselo a un campo de
    /// texto). Con `id`: solo ese, y a la fuerza.
    static func reclaim(id: UUID? = nil) {
        NotificationCenter.default.post(name: reclaimNotification, object: id)
    }

    func makeUIView(context: Context) -> CaptureView {
        let view = CaptureView()
        view.captureId = id
        view.onInput = onInput
        return view
    }

    func updateUIView(_ uiView: CaptureView, context: Context) {
        uiView.onInput = onInput
    }

    static func dismantleUIView(_ uiView: CaptureView, coordinator: ()) {
        uiView.resignFirstResponder()
        // El numpad que quede debajo (si hay) vuelve a escuchar.
        DispatchQueue.main.async { reclaim() }
    }

    final class CaptureView: UIView {
        var onInput: ((HardwareKeyInput) -> Void)?
        var captureId: UUID?
        private var observers: [NSObjectProtocol] = []

        override var canBecomeFirstResponder: Bool { true }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard window != nil else { return }
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: HardwareKeyCapture.reclaimNotification, object: nil, queue: .main) { [weak self] note in
                guard let self else { return }
                if let target = note.object as? UUID {
                    if target == self.captureId { self.claim(force: true) }
                } else {
                    self.claim()
                }
            })
            for name in [UIResponder.keyboardDidHideNotification, UIApplication.didBecomeActiveNotification] {
                observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    self?.claim()
                })
            }
            // Un tick después: dentro de sheets/overlays la vista aún no está
            // lista para ser primer respondedor en el mismo ciclo.
            DispatchQueue.main.async { [weak self] in self?.claim() }
        }

        /// No le quita el foco a un campo de texto que se está usando.
        private func claim(force: Bool = false) {
            guard window != nil, !isFirstResponder else { return }
            if !force, let current = UIResponder.currentFirstResponder, current is UITextInput, current !== self { return }
            becomeFirstResponder()
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            var handled = false
            for press in presses {
                guard let key = press.key else { continue }
                switch key.keyCode {
                case .keyboardDeleteOrBackspace, .keyboardDeleteForward:
                    onInput?(.backspace); handled = true
                case .keyboardEscape:
                    onInput?(.clear); handled = true
                default:
                    let ch = key.charactersIgnoringModifiers
                    if ch.count == 1, let c = ch.first, c.isASCII, c.isNumber {
                        onInput?(.digit(String(c))); handled = true
                    }
                }
            }
            if !handled { super.pressesBegan(presses, with: event) }
        }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    }
}

private extension UIResponder {
    private static weak var found: UIResponder?

    /// El primer respondedor actual (truco de `sendAction` a nil).
    static var currentFirstResponder: UIResponder? {
        found = nil
        UIApplication.shared.sendAction(#selector(captureFirstResponder), to: nil, from: nil, for: nil)
        return found
    }

    @objc func captureFirstResponder() {
        UIResponder.found = self
    }
}

import SwiftUI
import UIKit

extension View {
    /// Devuelve los márgenes seguros reales (barra de estado/Dynamic Island,
    /// indicador de inicio) al contenido de un `fullScreenCover`.
    ///
    /// Cuando el cover se presenta desde una hoja (p. ej. el composer de un
    /// hilo), SwiftUI le pasa safe area 0: la barra superior queda encima de
    /// la barra de estado y la inferior pegada al borde. Este modificador mide
    /// el safe area que llega y el de la ventana, y añade solo lo que falte;
    /// si SwiftUI ya lo respeta, no cambia nada.
    func restoresWindowSafeArea() -> some View {
        modifier(WindowSafeAreaRestorer())
    }
}

private struct WindowSafeAreaRestorer: ViewModifier {
    @State private var received = EdgeInsets()
    @State private var window = UIEdgeInsets.zero

    private var missing: EdgeInsets {
        EdgeInsets(
            top: max(0, window.top - received.top),
            leading: max(0, window.left - received.leading),
            bottom: max(0, window.bottom - received.bottom),
            trailing: max(0, window.right - received.trailing)
        )
    }

    func body(content: Content) -> some View {
        ZStack {
            // Hermano del contenido (no lo envuelve) para medir el safe area
            // que llega sin incluir el que añadimos: así no se retroalimenta.
            GeometryReader { proxy in
                Color.clear
                    .onAppear { received = proxy.safeAreaInsets }
                    .onChange(of: proxy.safeAreaInsets) { _, insets in received = insets }
            }
            .allowsHitTesting(false)

            WindowInsetsProbe { window = $0 }
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            // `safeAreaPadding` (no `padding`) para que los fondos con
            // `ignoresSafeArea()` sigan llegando hasta el borde.
            content.safeAreaPadding(missing)
        }
    }
}

/// Lee `window.safeAreaInsets`, que siempre trae los márgenes del dispositivo
/// aunque la jerarquía de SwiftUI los haya perdido.
private struct WindowInsetsProbe: UIViewRepresentable {
    let onChange: (UIEdgeInsets) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onChange = onChange
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.onChange = onChange
        uiView.report()
    }

    final class ProbeView: UIView {
        var onChange: ((UIEdgeInsets) -> Void)?
        private var lastReported: UIEdgeInsets?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        func report() {
            guard let insets = window?.safeAreaInsets, insets != lastReported else { return }
            lastReported = insets
            // Fuera del pase de layout/actualización de SwiftUI.
            DispatchQueue.main.async { [weak self] in
                self?.onChange?(insets)
            }
        }
    }
}

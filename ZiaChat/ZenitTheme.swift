import SwiftUI
import UIKit

/// Zia · Punto Zenit. Naranja y negro del logo para las acciones principales.
enum ZenitBrand {
    static let orange = Color(zenitHex: 0xFF7400)
    static let onOrange = Color(zenitHex: 0x0E0E0E)
    static let ink = Color(zenitLight: 0x0E0E0E, dark: 0xFFFFFF)
    /// Tinta para enlaces e iconos pequeños sobre la superficie del sistema.
    static let accent = Color(zenitLight: 0xA63D00, dark: 0xFF8729)
    static let accentSoft = Color(zenitLight: 0xFFF0E2, dark: 0x412714)
    static let bubbleMine = Color(zenitLight: 0xFFE4CB, dark: 0x4A2B17)
    static let ground = Color(zenitLight: 0xF7F6F4, dark: 0x0E0E0E)
    static let surface = Color(zenitLight: 0xFFFFFF, dark: 0x191919)
    static let surfaceElevated = Color(zenitLight: 0xFFFFFF, dark: 0x242424)
    static let surfaceMuted = Color(zenitLight: 0xF2F1EF, dark: 0x2B2B2B)
    static let charcoal = Color(zenitHex: 0x262626)
    static let graphite = Color(zenitHex: 0x525252)
    static let voiceFill = Color(zenitHex: 0xA63D00)

    /// Trazo fino de separación sobre cualquier superficie.
    static let hairline = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.09)
            : UIColor.black.withAlphaComponent(0.07)
    })
    static let textPrimary = Color.primary
    static let textSecondary = Color.secondary

    /// Sombra con la opacidad indicada en claro; en oscuro se refuerza para que
    /// siga separando la superficie del fondo.
    static func shadow(_ lightOpacity: Double) -> Color {
        Color(uiColor: UIColor { trait in
            let alpha = trait.userInterfaceStyle == .dark ? min(1, lightOpacity * 2.5) : lightOpacity
            return UIColor.black.withAlphaComponent(alpha)
        })
    }
}

extension Color {
    init(zenitHex hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }

    /// Color que cambia según la apariencia del sistema.
    init(zenitLight light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { trait in
            UIColor(zenitHex: trait.userInterfaceStyle == .dark ? dark : light)
        })
    }
}

extension UIColor {
    convenience init(zenitHex hex: UInt32) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}

/// Tipografía de marca: Funnel Display (Google Fonts), con fallback al
/// sistema si los .ttf no están agregados al target.
/// Para activarla: agrega FunnelDisplay-Regular.ttf (y los pesos que quieras)
/// al proyecto y decláralos en Info.plist (UIAppFonts).
enum ZenitFont {
    static func font(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        let name: String
        switch weight {
        case .light: name = "FunnelDisplay-Light"
        case .medium: name = "FunnelDisplay-Medium"
        case .semibold: name = "FunnelDisplay-SemiBold"
        case .bold: name = "FunnelDisplay-Bold"
        case .heavy, .black: name = "FunnelDisplay-ExtraBold"
        default: name = "FunnelDisplay-Regular"
        }
        if UIFont(name: name, size: size) != nil {
            return .custom(name, size: size)
        }
        return .system(size: size, weight: weight)
    }
}

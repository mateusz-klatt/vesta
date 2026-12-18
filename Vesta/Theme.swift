import SwiftUI

/// Warm, minimal palette echoing hestia's web dashboard (cream surfaces, a
/// terracotta accent) — re-implemented natively, not copied.
enum Theme {
    static let background = Color("BackgroundBase")
    /// Icons, fills and switches. As text it has too little contrast in light mode: use ``accentText``.
    /// By name: `Color.accentColor` follows the surrounding tint, which is ``accentText``.
    static let accent = Color("AccentColor")
    /// Accent-coloured text. Darker than ``accent`` in light mode, the same in dark mode.
    static let accentText = Color("AccentText")

    /// Warm card / row surface that sits above ``background``.
    static let surface = Color("Surface")

    static let textPrimary = Color(.label)
    static let textSecondary = Color(.secondaryLabel)

    static let cornerRadius: CGFloat = 14
    static let cardPadding: CGFloat = 14
}

extension View {
    /// Standard card chrome used by room/device tiles.
    func vestaCard() -> some View {
        self
            .padding(Theme.cardPadding)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
    }
}

import SwiftUI

/// A temperature slider (whole °C). Built on the native `Slider` so it mirrors
/// correctly in RTL and stays accessible; the tint shifts blue (cold) → red
/// (warm) as a visual cue. `onCommit` fires when the user lets go.
struct TemperatureSlider: View {
    @Binding var celsius: Int
    let range: ClosedRange<Int>
    var onEditing: (Bool) -> Void = { _ in /* only for callers that follow the drag */ }
    var onCommit: (Int) -> Void = { _ in /* no callback unless a caller opts in */ }

    var body: some View {
        // `Slider` traps when its bounds are equal; callers hide the slider then, this is a last guard.
        if let bounds = Self.sliderBounds(range) {
            slider(bounds)
        }
    }

    /// The `Double` bounds handed to `Slider`, or `nil` when they would not form a non-empty span.
    /// Checked after conversion, since distinct huge `Int`s can round to the same `Double`.
    nonisolated static func sliderBounds(_ range: ClosedRange<Int>) -> ClosedRange<Double>? {
        let low = Double(range.lowerBound), high = Double(range.upperBound)
        return low < high ? low...high : nil
    }

    private func slider(_ bounds: ClosedRange<Double>) -> some View {
        Slider(
            value: Binding(
                get: { Double(celsius) },
                set: { celsius = Int($0.rounded()) }
            ),
            in: bounds,
            step: 1
        ) { editing in
            onEditing(editing)
            if !editing { onCommit(celsius) }
        }
        .tint(Self.color(forCelsius: celsius, in: range))
    }

    /// Hue 0.6 (blue) at the cold end → 0.0 (red) at the warm end.
    static func color(forCelsius celsius: Int, in range: ClosedRange<Int>) -> Color {
        let span = Double(max(1, range.upperBound - range.lowerBound))
        return color(fraction: Double(celsius - range.lowerBound) / span)
    }

    /// Blue at fraction 0 (cold) → red at fraction 1 (warm); out-of-range fractions are clamped.
    static func color(fraction: Double) -> Color {
        let fraction = min(max(0, fraction), 1)
        return Color(hue: (1 - fraction) * 0.6, saturation: 0.8, brightness: 0.9)
    }
}

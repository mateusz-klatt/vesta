import SwiftUI

/// The A/C setpoint control: nothing for one learned setpoint (the temperature label shows it), a segmented
/// control for two, and a slider that snaps to learned setpoints for more. See `KlimaSetpointControl`.
struct KlimaSetpointPicker: View {
    let control: KlimaSetpointControl
    @Binding var celsius: Int
    let format: @MainActor (Int) -> String

    var body: some View {
        switch control {
        case .none, .fixed:
            EmptyView()
        case .choice(let setpoints):
            Picker("Temperature", selection: selection(in: setpoints)) {
                ForEach(setpoints, id: \.self) { Text(verbatim: format($0)).tag($0) }
            }
            .pickerStyle(.segmented)
        case .stepped(let setpoints):
            stepped(setpoints)
        }
    }

    private func selection(in setpoints: [Int]) -> Binding<Int> {
        Binding(
            get: { KlimaSetpoints.target(temps: setpoints, current: celsius) ?? celsius },
            set: { celsius = $0 }
        )
    }

    private func stepped(_ setpoints: [Int]) -> some View {
        let selected = KlimaSetpoints.target(temps: setpoints, current: celsius) ?? celsius
        let index = KlimaSetpoints.index(of: selected, in: setpoints)
        return Slider(
            value: Binding(
                get: { Double(index) },
                set: { position in
                    if let setpoint = KlimaSetpoints.setpoint(atPosition: position, in: setpoints) { celsius = setpoint }
                }
            ),
            // `stepped` always holds more than two setpoints, so the span is never empty.
            in: 0...Double(setpoints.count - 1),
            step: 1
        )
        .tint(TemperatureSlider.color(
            fraction: KlimaSetpoints.tintFraction(index: index, count: setpoints.count)
        ))
        .accessibilityLabel(Text("Temperature"))
        .accessibilityValue(Text(verbatim: format(selected)))
    }
}

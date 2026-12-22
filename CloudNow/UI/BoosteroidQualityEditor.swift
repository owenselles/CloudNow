import SwiftUI

/// Draft changes stay local until the user confirms them. A live size request
/// affects this allocation only, whereas the bitrate also applies to future ones.
struct BoosteroidQualityEditor: View {
    private let ceiling: BoosteroidMode
    private let apply: (BoosteroidBitrate, BoosteroidMode) -> Bool
    private let cancel: () -> Void
    @State private var retry = false
    @State private var size: BoosteroidMode
    @State private var automatic: Bool
    @State private var manual: Int

    init(bitrate: BoosteroidBitrate, ceiling: BoosteroidMode = .fullHD, size: BoosteroidMode = .fullHD,
         apply: @escaping (BoosteroidBitrate, BoosteroidMode) -> Bool, cancel: @escaping () -> Void)
    {
        self.ceiling = ceiling
        self.apply = apply
        self.cancel = cancel
        _size = State(initialValue: size)
        _automatic = State(initialValue: bitrate == .automatic)
        _manual = State(initialValue: bitrate == .automatic ? 40 : bitrate.mbps)
    }

    var body: some View {
        VStack(spacing: 36) {
            if ceiling != .fullHD {
                Text(L10n.text("resolution")).font(.headline)
                Picker(L10n.text("resolution"), selection: $size) {
                    ForEach(BoosteroidMode.allCases.filter { $0.width <= ceiling.width }) { mode in
                        Text("\(mode.height)p").tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }
            Text(L10n.text("max_bitrate")).font(.headline)
            Toggle(L10n.text("automatic"), isOn: $automatic)
                .accessibilityIdentifier("boosteroid.bitrate.automatic")
            if !automatic {
                HStack(spacing: 28) {
                    adjustment(-10)
                    adjustment(-1)
                    Text("\(manual) Mbps").monospacedDigit().frame(minWidth: 200)
                        .accessibilityIdentifier("boosteroid.bitrate.value")
                    adjustment(1)
                    adjustment(10)
                }
                ProgressView(value: Double(manual), total: Double(BoosteroidBitrate.range.upperBound))
            }
            HStack(spacing: 48) {
                Button(L10n.text("cancel"), action: cancel)
                    .accessibilityIdentifier("boosteroid.bitrate.cancel")
                Button(L10n.text(retry ? "retry" : "ok")) { retry = !apply(automatic ? .automatic : BoosteroidBitrate(manual), size) }
                    .accessibilityIdentifier("boosteroid.bitrate.apply")
            }
        }
        .frame(width: 940)
        .padding(60)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28))
    }

    private func adjustment(_ delta: Int) -> some View {
        let bounds = BoosteroidBitrate.range
        let next = min(bounds.upperBound, max(bounds.lowerBound, manual + delta))
        return Button(delta > 0 ? "+\(delta)" : "−\(-delta)") { manual = next }
            .disabled(manual == next)
            .accessibilityIdentifier("boosteroid.bitrate.adjust.\(delta)")
    }
}

struct BoosteroidBitrateSettings: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var mbps: Int

    var body: some View {
        BoosteroidQualityEditor(bitrate: BoosteroidBitrate(mbps), apply: { limit, _ in
            mbps = limit.mbps
            dismiss()
            return true
        }, cancel: { dismiss() })
    }
}

import SwiftUI

/// A settings sheet's form. In portrait it is one ordinary Form. On a phone in landscape the sections split into two
/// side-by-side columns: rows are half as wide, with no empty middle between a label and its switch, and far less
/// scrolling.
struct AdaptiveForm<Leading: View, Trailing: View>: View {
    @Environment(\.verticalSizeClass) private var vertical
    private let leading: Leading
    private let trailing: Trailing

    init(@ViewBuilder leading: () -> Leading, @ViewBuilder trailing: () -> Trailing) {
        self.leading = leading()
        self.trailing = trailing()
    }

    var body: some View {
        if vertical == .compact {
            HStack(alignment: .top, spacing: 0) {
                Form { leading }
                    .contentMargins(.trailing, 6, for: .scrollContent)
                Form { trailing }
                    .contentMargins(.leading, 6, for: .scrollContent)
            }
            .listSectionSpacing(.compact)
            .contentMargins(.top, 4, for: .scrollContent)
            .environment(\.defaultMinListRowHeight, 40)
        } else {
            Form {
                leading
                trailing
            }
        }
    }
}

/// A slider on one row: name, slider and value side by side instead of a title row above a full-width slider.
struct SliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 0.05
    /// How the value is shown on the right; a percentage by default.
    var text: (Double) -> String = { "\(Int(($0 * 100).rounded()))%" }

    var body: some View {
        HStack(spacing: 12) {
            Text(title.localized).fixedSize()
            Slider(value: $value, in: range, step: step)
                .accessibilityLabel(title.localized)
                .accessibilityValue(text(value))
            Text(text(value))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, alignment: .trailing)
        }
    }
}

extension SliderRow {
    /// For CGFloat settings.
    init(_ title: String, value: Binding<CGFloat>, in range: ClosedRange<CGFloat>, step: CGFloat = 0.05,
         text: @escaping (Double) -> String = { "\(Int(($0 * 100).rounded()))%" }) {
        self.init(title: title,
                  value: Binding(get: { Double(value.wrappedValue) }, set: { value.wrappedValue = CGFloat($0) }),
                  range: Double(range.lowerBound)...Double(range.upperBound), step: Double(step), text: text)
    }
}

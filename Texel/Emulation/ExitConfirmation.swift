import SwiftUI

/// Asks before leaving a game when Exit was chosen with a game controller, so a single stray press can't end the session.
/// "Keep playing" is selected first: left and right move between the two choices, A takes the selected one, B keeps
/// playing. A finger tap on Exit game still leaves at once; touch is deliberate.
@MainActor @Observable
final class ExitConfirmation {
    private(set) var isShown = false
    private(set) var exitSelected = false

    func ask() {
        exitSelected = false
        withAnimation(.snappy(duration: 0.2)) { isShown = true }
    }

    func dismiss() {
        withAnimation(.snappy(duration: 0.2)) { isShown = false }
    }

    /// Handles a controller command while the question is shown. Returns true when the player chose to exit.
    func handle(_ command: PadCommand) -> Bool {
        switch command {
        case .left, .up: exitSelected = false
        case .right, .down: exitSelected = true
        case .confirm:
            if exitSelected { isShown = false; return true }
            dismiss()
        case .back, .menu: dismiss()
        default: break
        }
        return false
    }
}

/// The question itself, drawn over the pause card in Texel's style.
struct ExitConfirmationCard: View {
    let confirmation: ExitConfirmation
    let gameTitle: String
    let exit: () -> Void

    var body: some View {
        if confirmation.isShown {
            ZStack {
                Color.black.opacity(0.45).ignoresSafeArea()
                    .onTapGesture { confirmation.dismiss() }
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        Image(systemName: "xmark.circle.fill").font(.title2).foregroundStyle(Theme.rose)
                        Text("Exit game?").font(.system(.title3, design: .rounded, weight: .bold))
                    }
                    Text(String(format: "%@ closes. Progress since your last save will be lost.".localized, gameTitle))
                        .font(.subheadline).foregroundStyle(.white.opacity(0.75))
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        choice("Keep playing", glyph: confirmation.exitSelected ? "B" : "A", selected: !confirmation.exitSelected,
                               destructive: false) { confirmation.dismiss() }
                        choice("Exit", glyph: confirmation.exitSelected ? "A" : nil, selected: confirmation.exitSelected,
                               destructive: true) { confirmation.dismiss(); exit() }
                    }
                }
                .foregroundStyle(.white)
                .padding(18)
                .frame(maxWidth: 360)
                .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color(red: 0.09, green: 0.09, blue: 0.14)))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.1)))
                .shadow(color: .black.opacity(0.5), radius: 30, y: 10)
                .padding(24)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("exit.confirmation")
            }
            .transition(.opacity.combined(with: .scale(scale: 0.96)))
        }
    }

    private func choice(_ title: String, glyph: String?, selected: Bool, destructive: Bool, action: @escaping () -> Void) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let tint = destructive ? Theme.rose : Theme.v
        return Button(action: action) {
            HStack(spacing: 6) {
                if let glyph {
                    Text(glyph).font(.system(size: 11, weight: .bold, design: .rounded))
                        .frame(width: 20, height: 20).background(.white.opacity(0.14), in: Circle())
                }
                Text(title.localized).font(.system(.subheadline, design: .rounded, weight: .semibold))
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .foregroundStyle(selected ? .white : .white.opacity(0.75))
            .background(shape.fill(selected ? tint.opacity(destructive ? 0.35 : 0.25) : .white.opacity(0.06)))
            .overlay(shape.strokeBorder(selected ? tint : .white.opacity(0.1), lineWidth: selected ? 2 : 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(destructive ? "exit.confirm" : "exit.cancel")
    }
}

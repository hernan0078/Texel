import SwiftUI

/// The one screen for a game that can't start or stopped: the app's aurora ground, the game's cover, a mint
/// eyebrow in the console face, a plain-language message, the brand button for what to do next, and the
/// technical cause folded away under Details for when the player wants to send it to us.
struct GameProblemView: View {
    struct Action: Identifiable {
        let title: String
        var systemImage: String?
        var primary = false
        let perform: () -> Void
        var id: String { title }
    }

    let game: Game?
    /// Short and upper case, like the eyebrows elsewhere in Texel ("COULDN’T START").
    let eyebrow: String
    let message: String
    var symbol = "exclamationmark.triangle.fill"
    /// The engine's own words, shown only on request and copyable.
    var details: String?
    let actions: [Action]
    /// Saves a crash report for this stop (`CrashReporter`) and offers to email it. For real failures, not for setup
    /// prompts such as missing keys.
    var recordsReport = false

    @State private var showsDetails = false
    @State private var report: CrashReport?
    @State private var sending: CrashReport?
    @State private var copied = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(LibraryStore.self) private var library

    var body: some View {
        ZStack {
            AuroraBackground(intensity: 0.55)
            ScrollView {
                card
                    .padding(.horizontal, 20)
                    .padding(.vertical, 40)
                    .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.center)
        }
        .foregroundStyle(Theme.wafer)
        .preferredColorScheme(.dark)
        .task {
            guard recordsReport, report == nil, let game else { return }
            report = CrashReporter.shared.recordStop(game: game, file: library.fileURL(for: game), message: message, details: details)
            #if DEBUG
            // Test hook: `-sendCrashReport` presses Send report two seconds after the card appears.
            if ProcessInfo.processInfo.arguments.contains("-sendCrashReport") {
                try? await Task.sleep(for: .seconds(2))
                sending = report
            }
            #endif
        }
        .crashReportMail($sending)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                artwork
                VStack(alignment: .leading, spacing: 5) {
                    Text(eyebrow.localized)
                        .font(.custom("Oxanium-Bold", size: 12, relativeTo: .caption))
                        .tracking(1.6)
                        .foregroundStyle(Theme.v)
                    Text(game?.title ?? "Texel")
                        .font(Theme.display(22))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
            }
            Text(message.localized)
                .font(.callout)
                .foregroundStyle(Theme.wafer.opacity(0.82))
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 10) {
                ForEach(actions) { action in
                    Button(action: action.perform) { label(action) }
                        .buttonStyle(.plain)
                }
                if let report {
                    Button { sending = report } label: { label(.init(title: "Send report", systemImage: "envelope") {}) }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("problem.sendReport")
                    CrashReportConsentNote()
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if let details, !details.isEmpty { detailSection(details) }
        }
        .padding(22)
        .frame(maxWidth: 440, alignment: .leading)
        .glassCard(cornerRadius: 28)
    }

    private var artwork: some View {
        Group {
            if let game {
                GameArtwork(game: game, showsTitle: false, showsSystemTag: false)
            } else {
                TexelMark().padding(8)
            }
        }
        .frame(width: 64, height: 64)
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Theme.graphite)
                .frame(width: 26, height: 26)
                .background(Theme.v, in: Circle())
                .overlay(Circle().strokeBorder(Theme.graphite, lineWidth: 2.5))
                .offset(x: 7, y: 7)
        }
        .accessibilityHidden(true)
    }

    private func label(_ action: Action) -> some View {
        HStack(spacing: 8) {
            if let image = action.systemImage { Image(systemName: image) }
            Text(action.title.localized)
        }
        .font(Theme.display(16, weight: .semibold))
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, minHeight: action.primary ? 50 : 44)
        .background {
            let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
            if action.primary {
                shape.fill(Theme.brand)
            } else {
                shape.fill(.white.opacity(0.07)).overlay(shape.strokeBorder(.white.opacity(0.14)))
            }
        }
        .contentShape(Rectangle())
    }

    private func detailSection(_ details: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.snappy) { showsDetails.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Text("Details")
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.bold))
                        .rotationEffect(.degrees(showsDetails ? 180 : 0))
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.wafer.opacity(0.6))
                .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            if showsDetails {
                ScrollView {
                    Text(details)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(Theme.wafer.opacity(0.7))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 160)
                .padding(10)
                .background(.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                Button {
                    UIPasteboard.general.string = details
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.v)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

#Preview {
    GameProblemView(game: nil, eyebrow: "GAME STOPPED",
                    message: "The game stopped unexpectedly.",
                    details: "System.InvalidOperationException: The guest program stopped unexpectedly.",
                    actions: [.init(title: "Try again", systemImage: "arrow.clockwise", primary: true) {},
                              .init(title: "Back to library") {}])
}

/// A problem in a list (an import that couldn't be read, say), in the same voice as `GameProblemView`.
struct ProblemNote: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark")
                .font(.system(size: 11, weight: .heavy))
                .foregroundStyle(Theme.graphite)
                .frame(width: 20, height: 20)
                .background(Theme.v, in: Circle())
                .accessibilityHidden(true)
            Text(text.localized)
                .font(.footnote)
                .foregroundStyle(Theme.wafer.opacity(0.85))
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.1)))
    }
}

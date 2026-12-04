import SwiftUI

/// The card shown while Texel decrypts a protected Vita game on the phone, before the game starts.
struct VitaDecryptionView: View {
    let job: VitaDecryptionJob
    /// Called once the game is decrypted (after a short "ready" moment) or when the player closes the card.
    let close: (_ decrypted: Bool) -> Void

    var body: some View {
        ZStack {
            AuroraBackground(intensity: 0.5)
            VStack(spacing: 18) {
                symbol
                Text(headline)
                    .font(Theme.display(22))
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("vitaDecryption.title")
                if showsProgress {
                    VStack(spacing: 8) {
                        ProgressView(value: job.progress)
                            .tint(Theme.v)
                        Text(job.progress.formatted(.percent.precision(.fractionLength(0))))
                            .font(Theme.mono(15, weight: .semibold))
                            .monospacedDigit()
                            .accessibilityIdentifier("vitaDecryption.percent")
                    }
                }
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if case .failed(let failure) = job.phase, !failure.message.isEmpty {
                    Text(failure.message)
                        .font(Theme.mono(11))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                buttons
            }
            .padding(24)
            .frame(maxWidth: 460)
            .glassCard(cornerRadius: 28)
            .padding(20)
        }
        .interactiveDismissDisabled(job.phase == .running || job.phase == .stopping)
        .presentationDetents([.medium, .large])
        .task(id: job.phase) {
            guard job.phase == .finished else { return }
            try? await Task.sleep(for: .seconds(1.2))
            close(true)
        }
    }

    private var showsProgress: Bool {
        switch job.phase {
        case .running, .stopping, .finished, .paused: true
        case .failed: false
        }
    }

    @ViewBuilder
    private var symbol: some View {
        let (name, color): (String, Color) = switch job.phase {
        case .running, .stopping: ("lock.open.rotation", Theme.v)
        case .finished: ("checkmark.circle.fill", Theme.v)
        case .paused: ("pause.circle.fill", Theme.violet)
        case .failed: ("exclamationmark.triangle.fill", Theme.rose)
        }
        Image(systemName: name)
            .font(.system(size: 40, weight: .semibold))
            .foregroundStyle(color)
            .symbolEffect(.pulse, isActive: job.phase == .running)
    }

    private var headline: String {
        switch job.phase {
        case .running: String(format: "Decrypting %@".localized, job.title)
        case .stopping: "Stopping…".localized
        case .finished: String(format: "%@ is ready".localized, job.title)
        case .paused: "Decryption paused".localized
        case .failed: String(format: "Texel couldn't decrypt %@".localized, job.title)
        }
    }

    private var detail: String {
        switch job.phase {
        case .running:
            job.resuming
                ? "Continuing where it stopped. Keep Texel open; you can cancel and continue later.".localized
                : "Texel decrypts this game once, with your Vita keys. Keep Texel open; you can cancel and continue later.".localized
        case .stopping: "Texel stops after the current block. You can continue later.".localized
        case .finished: "Starting the game…".localized
        case .paused: "Press Continue, or Play later: Texel continues where it stopped.".localized
        case .failed(let failure): failure.explanation
        }
    }

    @ViewBuilder
    private var buttons: some View {
        switch job.phase {
        case .running, .stopping:
            Button("Cancel", role: .cancel) { job.cancel() }
                .buttonStyle(.bordered)
                .disabled(job.phase == .stopping)
                .accessibilityIdentifier("vitaDecryption.cancel")
        case .finished:
            EmptyView()
        case .paused, .failed:
            HStack(spacing: 12) {
                Button("Close") { close(false) }
                    .buttonStyle(.bordered)
                if retryable {
                    Button(job.phase == .paused ? "Continue" : "Try Again") { job.start() }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.u)
                }
            }
        }
    }

    /// Worth another run without changing anything first: a pause, or a problem that may have passed.
    private var retryable: Bool {
        switch job.phase {
        case .paused: true
        case .failed(let failure): [VITA_ERR_IO, VITA_ERR_NO_SPACE, VITA_ERR_NO_MEMORY].contains(failure.status)
        default: false
        }
    }
}

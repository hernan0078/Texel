import SwiftUI

/// The card shown while Texel decrypts an encrypted 3DS game on the phone, before the game starts.
struct N3DSDecryptionView: View {
    let job: N3DSDecryptionJob
    @State private var pickingSeed = false
    @State private var seedProblem: String?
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
                    .accessibilityIdentifier("n3dsDecryption.title")
                if showsProgress {
                    VStack(spacing: 8) {
                        ProgressView(value: job.progress)
                            .tint(Theme.v)
                        Text(job.progress.formatted(.percent.precision(.fractionLength(0))))
                            .font(Theme.mono(15, weight: .semibold))
                            .monospacedDigit()
                            .accessibilityIdentifier("n3dsDecryption.percent")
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
                if let seedProblem {
                    Text(seedProblem).font(.footnote).foregroundStyle(Theme.rose).multilineTextAlignment(.center)
                }
                buttons
            }
            .padding(24)
            .frame(maxWidth: 460)
            .glassCard(cornerRadius: 28)
            .padding(20)
        }
        .interactiveDismissDisabled(job.phase == .running || job.phase == .stopping)
        // The seed can be added here, after the game is already in the library: it goes into Texel's seeddb.bin
        // and decryption starts again.
        .fileImporter(isPresented: $pickingSeed, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            var added = 0
            for url in urls {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                if let ids = try? N3DSSeeds.add(from: url, to: SystemFile.n3dsSeedsFile) { added += ids.count }
            }
            if added > 0 {
                seedProblem = nil
                job.start()
            } else {
                seedProblem = "That isn't a seed file. Pick the .dat named after the game's title ID (16 letters and digits), or a seeddb.bin.".localized
            }
        }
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
                : job.restartsWhenStopped
                    ? "Texel decrypts this game once, with your 3DS keys. Keep Texel open until it finishes.".localized
                    : "Texel decrypts this game once, with your 3DS keys. Keep Texel open; you can cancel and continue later.".localized
        case .stopping: "Texel stops after the current block. You can continue later.".localized
        case .finished: "Starting the game…".localized
        case .paused:
            job.restartsWhenStopped
                ? "Press Continue, or Play later, to decrypt the game again from the start.".localized
                : "Press Continue, or Play later: Texel continues where it stopped.".localized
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
                .accessibilityIdentifier("n3dsDecryption.cancel")
        case .finished:
            EmptyView()
        case .paused, .failed:
            HStack(spacing: 12) {
                Button("Close") { close(false) }
                    .buttonStyle(.bordered)
                if needsSeed {
                    Button("Add Seed File") { pickingSeed = true }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.u)
                        .accessibilityIdentifier("n3dsDecryption.addSeed")
                } else if retryable {
                    Button(job.phase == .paused ? "Continue" : "Try Again") { job.start() }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.u)
                }
            }
        }
    }

    private var needsSeed: Bool {
        if case .failed(let failure) = job.phase { return failure.status == N3DS_ERR_NEEDS_SEED }
        return false
    }

    /// Worth another run without changing anything first: a pause, or a problem that may have passed.
    private var retryable: Bool {
        switch job.phase {
        case .paused: true
        case .failed(let failure): [N3DS_ERR_IO, N3DS_ERR_NO_SPACE, N3DS_ERR_NO_MEMORY].contains(failure.status)
        default: false
        }
    }
}

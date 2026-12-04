import MessageUI
import SwiftUI

/// On a game's page: what Texel's own tests found for this game (when it's in the bundled list), and a way for the
/// player to say how it runs on their iPhone. The report is an email the player sends themselves, with the game's ID,
/// the console, the iPhone model and the Texel and iOS versions filled in, so reports line up with the tested list.
struct CompatibilityCard: View {
    let game: Game
    @Environment(LibraryStore.self) private var library
    @State private var entry: GameCompatibility?
    @State private var ids: [String] = []
    @State private var reporting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let entry {
                HStack(spacing: 8) {
                    Image(systemName: entry.status == .works ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(entry.status == .works ? Theme.v : .orange)
                    Text(entry.status == .works ? "Tested: runs well" : "Tested: known issues")
                        .font(.system(.headline, design: .rounded))
                }
                if let note = entry.note {
                    Text(note.localized).font(.subheadline).foregroundStyle(.white.opacity(0.75))
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(entry.devices, id: \.device) { device in
                    HStack {
                        Text(device.device).font(.subheadline)
                        Spacer()
                        Text(device.result.localized).font(.subheadline.monospacedDigit()).foregroundStyle(.white.opacity(0.75))
                    }
                }
                if !entry.reports.isEmpty {
                    Text("Player reports").font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.6))
                        .padding(.top, 4)
                    ForEach(Array(entry.reports.enumerated()), id: \.offset) { _, report in
                        HStack {
                            Text(report.device).font(.subheadline)
                            Spacer()
                            Text(report.result.localized).font(.subheadline.monospacedDigit()).foregroundStyle(.white.opacity(0.75))
                        }
                    }
                }
            }
            Button { reporting = true } label: {
                Label(entry == nil ? "Tell us how this game runs" : "How does it run for you?", systemImage: "hand.thumbsup")
                    .font(.subheadline.weight(.semibold))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(cornerRadius: 18)
        .task(id: game.id) {
            let file = library.fileURL(for: game), system = game.system
            let found = await Task.detached(priority: .utility) { GameCompatibility.ids(of: file, system: system) }.value
            ids = found
            entry = GameCompatibility.match(system: system, ids: found, titles: [game.title, game.originalName ?? ""])
        }
        .sheet(isPresented: $reporting) { Group { CompatibilityReportSheet(game: game, ids: ids) }.texelEnvironment() }
    }
}

/// "How does it run?": three answers and an optional note, sent as an email the player reviews before sending.
struct CompatibilityReportSheet: View {
    enum Rating: String, CaseIterable, Identifiable {
        case great, playable, broken
        var id: String { rawValue }
        var title: String {
            switch self {
            case .great: "Runs great"
            case .playable: "Playable, with some problems"
            case .broken: "Doesn't work"
            }
        }
        var symbol: String {
            switch self {
            case .great: "checkmark.seal.fill"
            case .playable: "exclamationmark.triangle.fill"
            case .broken: "xmark.octagon.fill"
            }
        }
    }

    let game: Game
    let ids: [String]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var rating: Rating = .great
    @State private var note = ""
    @State private var composing = false
    @State private var noMail = false
    /// How fast the game ran the last time it was played, when it played long enough to tell.
    private var frameRate: FrameRateLog.Record? { FrameRateLog.shared.record(for: game.id) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(Rating.allCases) { option in
                        Button { rating = option } label: {
                            HStack {
                                Label(option.title.localized, systemImage: option.symbol)
                                Spacer()
                                if rating == option { Image(systemName: "checkmark").foregroundStyle(Theme.v) }
                            }
                        }
                        .foregroundStyle(.white)
                    }
                } header: {
                    Text(game.title)
                }
                if let frameRate {
                    Section {
                        LabeledContent("Usually", value: "\(Int(frameRate.typical.rounded())) fps")
                        LabeledContent("Lowest", value: "\(Int(frameRate.lowest.rounded())) fps")
                    } header: {
                        Text("Last time you played")
                    } footer: {
                        Text("Texel measured this while you played and adds it to the report.")
                    }
                }
                Section {
                    TextField("Speed, problems, settings you changed (optional)", text: $note, axis: .vertical)
                        .lineLimit(3...6)
                } footer: {
                    Text("Texel adds the game's name and ID, the console, your iPhone model and the Texel and iOS versions. You'll see the email before it's sent.")
                }
            }
            .navigationTitle("How does it run?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Next") {
                        if MFMailComposeViewController.canSendMail() { composing = true } else { noMail = true }
                    }
                }
            }
            .sheet(isPresented: $composing, onDismiss: { dismiss() }) { Group {
                MailComposer(subject: subject, body: body(for: rating))
            }.texelEnvironment() }
            .alert("No email account on this device", isPresented: $noMail) {
                Button("Copy details") { UIPasteboard.general.string = DeveloperContact.email + "\n\n" + body(for: rating) }
                Button("Open in another email app") { if let url = mailto { openURL(url) } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(String(format: "Write to %@. Texel can copy the address and the device details for you.".localized, DeveloperContact.email))
            }
        }
        .preferredColorScheme(.dark)
    }

    private var subject: String {
        String(format: "Texel game report: %@ (%@)".localized, game.title, game.system.name)
    }

    /// The fields first, one per line, so reports can be read into the tested list; the player's note after.
    private func body(for rating: Rating) -> String {
        let device = UIDevice.current
        var lines = [
            "Texel game report",
            "Game: \(game.title)",
            "Console: \(game.system.rawValue)",
            "ID: \(ids.first ?? "-")",
            "Rating: \(rating.rawValue)",
            "Device: \(DiagnosticReport.modelIdentifier)",
            "iOS: \(device.systemVersion)",
            "Texel: \(DiagnosticReport.appVersion)",
        ]
        if let frameRate {
            lines.append(String(format: "Frame rate: %.0f fps usually, %.0f lowest (%d s played, %@)", frameRate.typical,
                                frameRate.lowest, frameRate.seconds,
                                frameRate.date.formatted(.iso8601.year().month().day())))
        }
        lines.append("")
        if !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { lines.append(note) }
        return lines.joined(separator: "\n")
    }

    private var mailto: URL? {
        var parts = URLComponents()
        parts.scheme = "mailto"
        parts.path = DeveloperContact.email
        parts.queryItems = [URLQueryItem(name: "subject", value: subject), URLQueryItem(name: "body", value: body(for: rating))]
        return parts.url
    }
}

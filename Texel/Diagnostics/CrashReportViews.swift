import MessageUI
import SwiftUI
import UIKit

// MARK: - The email

extension CrashReport {
    /// A body longer than this sends the report as an attached text file instead.
    static let inlineLimit = 12_000

    private var stamp: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    /// The report without the MetricKit diagnostic, which always goes as its own attachment.
    private var textWithoutDiagnostic: String {
        var copy = self
        copy.crashDiagnostic = nil
        return copy.text
    }

    private var opening: String {
        "Anything to add? What were you doing when it happened?".localized + "\n\n\n— " + "Crash report".localized + " —\n"
    }

    var mailBody: String {
        let full = textWithoutDiagnostic
        if full.count <= Self.inlineLimit { return opening + full }
        return opening + summary + "\n\n" + "The full report, with the logs, is attached.".localized
    }

    var mailAttachments: [MailComposer.Attachment] {
        var files: [MailComposer.Attachment] = []
        let full = textWithoutDiagnostic
        if full.count > Self.inlineLimit {
            files.append(.init(data: Data(full.utf8), mimeType: "text/plain", fileName: "texel-report-\(stamp).txt"))
        }
        if let crashDiagnostic {
            files.append(.init(data: Data(crashDiagnostic.utf8), mimeType: "application/json", fileName: "texel-crash-\(stamp).json"))
        }
        return files
    }

    /// For the share sheet: what the email would carry.
    var shareMessage: ReportShare {
        ReportShare(subject: subject, body: mailBody, attachments: mailAttachments)
    }

    /// For another email app: the summary only, short enough for a mailto link.
    var mailtoURL: URL? {
        var parts = URLComponents()
        parts.scheme = "mailto"
        parts.path = DeveloperContact.email
        let short = summary.count > 1500 ? String(summary.prefix(1500)) + "\n…" : summary
        parts.queryItems = [URLQueryItem(name: "subject", value: subject), URLQueryItem(name: "body", value: opening + short)]
        return parts.url
    }
}

/// Opens the mail composer for a report, or, on a device with no mail account, offers to copy it.
private struct CrashReportMail: ViewModifier {
    @Binding var report: CrashReport?
    @State private var composing: CrashReport?
    @State private var fallback: CrashReport?
    @State private var sharing: ReportShare?
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        content
            .onChange(of: report) { _, value in
                guard let value else { return }
                report = nil
                if MFMailComposeViewController.canSendMail() { composing = value } else { fallback = value }
            }
            .sheet(item: $composing) { report in Group {
                MailComposer(subject: report.subject, body: report.mailBody, attachments: report.mailAttachments)
                    .ignoresSafeArea()
            }.texelEnvironment() }
            .alert("No email account on this device", isPresented: Binding(get: { fallback != nil }, set: { if !$0 { fallback = nil } })) {
                Button("Copy report") {
                    if let fallback { UIPasteboard.general.string = DeveloperContact.email + "\n\n" + fallback.subject + "\n\n" + fallback.text }
                }
                Button("Open in another email app") {
                    guard let report = fallback else { return }
                    // No app takes the link on a phone without an email app: offer the share sheet instead of nothing.
                    guard let url = report.mailtoURL else { return share(report) }
                    openURL(url) { accepted in if !accepted { share(report) } }
                }
                Button("Share…") {
                    if let report = fallback { share(report) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(String(format: "Write to %@. Texel can copy the whole report for you to paste into the email.".localized, DeveloperContact.email))
            }
            .sheet(item: $sharing) { presented in Group { ReportShareSheet(share: presented).ignoresSafeArea() }.texelEnvironment() }
    }

    /// The whole report for any app in the share sheet, with the same attachments the email would have.
    private func share(_ report: CrashReport) {
        let message = report.shareMessage
        // The alert is still closing when its button runs; a sheet asked for in the same pass is dropped.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { sharing = message }
    }
}

extension View {
    /// Setting `report` opens an email with it. Nothing is sent until the player sends it in Mail.
    func crashReportMail(_ report: Binding<CrashReport?>) -> some View {
        modifier(CrashReportMail(report: report))
    }
}

/// The line under every Send report button.
struct CrashReportConsentNote: View {
    var body: some View {
        Text("Opens an email with the report. Nothing is sent until you press Send.")
            .font(.caption)
            .foregroundStyle(Theme.wafer.opacity(0.6))
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - The library card after an unexpected close

/// Offered once after Texel closed during a game: send the report, or dismiss it (it stays in Settings).
struct CrashReportOfferCard: View {
    @Environment(LibraryStore.self) private var library
    @State private var sending: CrashReport?

    var body: some View {
        Group {
            if let offer = CrashReporter.shared.offer {
                card(offer)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.45, dampingFraction: 0.86), value: CrashReporter.shared.offer?.id)
        .crashReportMail($sending)
        #if DEBUG
        // Test hooks: `-showCrashReports` opens Settings' list of reports, `-showCrashReport` the newest one.
        .sheet(isPresented: $debugScreen) { Group {
            NavigationStack {
                if ProcessInfo.processInfo.arguments.contains("-showCrashReport"), let newest = CrashReporter.shared.reports.first {
                    CrashReportDetailView(reportID: newest.id)
                } else {
                    CrashReportsView()
                }
            }
        }.texelEnvironment() }
        .task {
            let arguments = ProcessInfo.processInfo.arguments
            guard arguments.contains("-showCrashReports") || arguments.contains("-showCrashReport") else { return }
            try? await Task.sleep(for: .seconds(1.5))
            debugScreen = true
        }
        #endif
    }

    #if DEBUG
    @State private var debugScreen = false
    #endif

    private func card(_ report: CrashReport) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                artwork(report)
                VStack(alignment: .leading, spacing: 4) {
                    Text("TEXEL CLOSED UNEXPECTEDLY")
                        .font(.custom("Oxanium-Bold", size: 11, relativeTo: .caption))
                        .tracking(1.4)
                        .foregroundStyle(Theme.v)
                    Text(report.gameTitle)
                        .font(Theme.display(18))
                        .lineLimit(2)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 0)
                Button { CrashReporter.shared.dismissOffer(report.id) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Theme.wafer.opacity(0.7))
                        .frame(width: 32, height: 32)
                        .background(.white.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
            Text("Texel closed while you were playing. A report with the game, console, device and recent logs is ready for the developer.")
                .font(.callout)
                .foregroundStyle(Theme.wafer.opacity(0.82))
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button {
                    sending = report
                    CrashReporter.shared.dismissOffer(report.id)
                } label: {
                    Label("Send report", systemImage: "envelope")
                        .font(Theme.display(15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Theme.brand, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("crashReport.offer.send")
                Button { CrashReporter.shared.dismissOffer(report.id) } label: {
                    Text("Not now")
                        .font(Theme.display(15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background {
                            let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
                            shape.fill(.white.opacity(0.07)).overlay(shape.strokeBorder(.white.opacity(0.14)))
                        }
                }
                .buttonStyle(.plain)
            }
            CrashReportConsentNote()
        }
        .padding(18)
        .frame(maxWidth: 460, alignment: .leading)
        .glassCard(cornerRadius: 24)
        .foregroundStyle(Theme.wafer)
        .accessibilityIdentifier("crashReport.offer")
    }

    private func artwork(_ report: CrashReport) -> some View {
        Group {
            if let game = library.games.first(where: { $0.id == report.gameID }) {
                GameArtwork(game: game, showsTitle: false, showsSystemTag: false)
            } else {
                TexelMark().padding(6)
            }
        }
        .frame(width: 48, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityHidden(true)
    }
}

// MARK: - Settings

/// Settings › Help and feedback › Crash reports: the saved reports, each with Send and Delete.
struct CrashReportsView: View {
    @State private var sending: CrashReport?

    var body: some View {
        let reports = CrashReporter.shared.reports
        List {
            if reports.isEmpty {
                Section {
                    Text("No crash reports. When a game stops with an error, or Texel closes during a game, a report appears here.")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    ForEach(reports) { report in
                        NavigationLink { CrashReportDetailView(reportID: report.id) } label: { row(report) }
                            .swipeActions {
                                Button("Delete", role: .destructive) { CrashReporter.shared.delete(report.id) }
                                Button("Send") { sending = report }.tint(Theme.v)
                            }
                    }
                } footer: {
                    Text(String(format: "Texel keeps the last %lld reports on this device. They hold the game, console, device and recent engine logs, never your keys, BIOS or account details. Nothing is sent until you send the email.".localized, CrashReportStore.limit))
                }
            }
        }
        .navigationTitle("Crash reports")
        .onAppear { CrashReporter.shared.reload() }
        .crashReportMail($sending)
    }

    private func row(_ report: CrashReport) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(report.gameTitle).font(.headline).lineLimit(1)
            Text("\(report.console) · \(report.date.formatted(date: .abbreviated, time: .shortened))")
                .font(.subheadline).foregroundStyle(.secondary)
            Text(report.kind == .gameStopped ? "Game stopped with an error" : "Texel closed unexpectedly")
                .font(.caption).foregroundStyle(Theme.v)
        }
        .padding(.vertical, 2)
    }
}

/// One report as it will be sent.
struct CrashReportDetailView: View {
    let reportID: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var sending: CrashReport?
    @State private var confirmDelete = false

    var body: some View {
        if let report = CrashReporter.shared.reports.first(where: { $0.id == reportID }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Button { sending = report } label: {
                        Label("Send report", systemImage: "envelope")
                            .font(Theme.display(16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .background(Theme.brand, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("crashReport.detail.send")
                    CrashReportConsentNote()
                    Text(report.text)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .padding(16)
            }
            .navigationTitle(report.gameTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .destructiveAction) {
                    Button(role: .destructive) { confirmDelete = true } label: { Image(systemName: "trash") }
                        .accessibilityLabel("Delete report")
                }
            }
            .confirmationDialog("Delete this report?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    CrashReporter.shared.delete(report.id)
                    dismiss()
                }
            }
            .crashReportMail($sending)
        } else {
            Text("This report was deleted.").foregroundStyle(.secondary)
        }
    }
}

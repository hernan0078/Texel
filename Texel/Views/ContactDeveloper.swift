import GameController
import MessageUI
import SwiftUI
import UIKit

/// Settings › Help and feedback: an email to the developer, with the details a bug report needs already filled in.
/// Nothing leaves the phone until the player sends the email themselves.
enum DeveloperContact {
    /// The one address the app writes to. The App Store support page lists the same one.
    static let email = "hello@intrapixel.com"

    enum Kind {
        case feedback, problem

        var subject: String {
            let version = DiagnosticReport.appVersion
            return self == .feedback ? String(format: "Texel feedback (%@)".localized, version)
                : String(format: "Texel problem report (%@)".localized, version)
        }

        var opening: String {
            self == .feedback ? "Your idea or suggestion:".localized
                : "What happened, and what were you doing just before? Which game and console?".localized
        }
    }
}

/// The device and app details attached to a message. Counts only: no game titles, file names or account details.
enum DiagnosticReport {
    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    static var modelIdentifier: String {
        #if targetEnvironment(simulator)
        return ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"].map { "\($0) Simulator" } ?? "Simulator"
        #else
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        #endif
    }

    @MainActor
    static func text(library: LibraryStore, isPro: Bool, screen: CGSize) -> String {
        let device = UIDevice.current
        let counts = Dictionary(grouping: library.games, by: \.system).map { ($0.key, $0.value.count) }
            .sorted { $0.1 > $1.1 }
            .map { "\($0.0.tag) \($0.1)" }
            .joined(separator: ", ")
        let controllers = GCController.controllers().compactMap { $0.vendorName ?? $0.productCategory }
        let free = (try? URL.homeDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        let thermal: String = switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
        var lines = [
            "Texel \(appVersion)",
            "\(device.systemName) \(device.systemVersion) · \(modelIdentifier)",
            "Screen \(Int(screen.width))×\(Int(screen.height)) pt · \(device.userInterfaceIdiom == .pad ? "iPad" : "iPhone") layout",
            "App language \(Bundle.main.preferredLocalizations.first ?? "?") · device \(Locale.preferredLanguages.prefix(3).joined(separator: ", ")) · region \(Locale.current.region?.identifier ?? "?")",
            "Texel Pro \(isPro ? "yes" : "no")",
            "Games: \(library.games.isEmpty ? "none" : counts)",
            "Controllers: \(controllers.isEmpty ? "none" : controllers.joined(separator: ", "))",
            "Free space \(free.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "?") · thermal \(thermal)\(ProcessInfo.processInfo.isLowPowerModeEnabled ? " · Low Power Mode" : "")",
        ]
        if FileManager.default.fileExists(atPath: SwitchCore.keysURL.path) { lines.append("Switch keys installed") }
        return lines.joined(separator: "\n")
    }

    /// The end of the Switch core's error log, attached to problem reports when there is one.
    static var switchErrorLog: Data? {
        let url = SwitchCore.dataDirectory.appending(path: "Logs/errors.log")
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return data.suffix(64 * 1024)
    }

    static func body(_ kind: DeveloperContact.Kind, details: String) -> String {
        "\(kind.opening)\n\n\n\n— " + "Device details, to help with the reply".localized + " —\n" + details
    }
}

/// The Settings section.
struct ContactDeveloperSection: View {
    @Environment(LibraryStore.self) private var library
    @Environment(ProStore.self) private var pro
    @Environment(\.openURL) private var openURL
    @State private var composing: DeveloperContact.Kind?
    @State private var fallback: DeveloperContact.Kind?
    @State private var sharing: ReportShare?

    var body: some View {
        Section {
            Button { open(.feedback) } label: { Label("Send feedback", systemImage: "lightbulb") }
            Button { open(.problem) } label: { Label("Report a problem", systemImage: "ladybug") }
            NavigationLink { CrashReportsView() } label: {
                Label("Crash reports", systemImage: "exclamationmark.bubble")
                    .badge(CrashReporter.shared.reports.count)
            }
            .accessibilityIdentifier("settings.crashReports")
        } header: {
            Text("Help and feedback")
        } footer: {
            Text("Opens an email to the developer with your app version and build, iOS version, device model, language and how many games each console has. Problem reports add the Switch error log if there is one. Nothing is sent until you send it.")
        }
        .sheet(item: $composing) { kind in Group {
            MailComposer(subject: kind.subject, body: DiagnosticReport.body(kind, details: details()),
                         attachments: kind == .problem ? DiagnosticReport.switchErrorLog.map {
                             [.init(data: $0, mimeType: "text/plain", fileName: "texel-switch-errors.txt")]
                         } ?? [] : [])
                .ignoresSafeArea()
        }.texelEnvironment() }
        .alert("No email account on this device", isPresented: Binding(get: { fallback != nil }, set: { if !$0 { fallback = nil } })) {
            Button("Copy details") {
                UIPasteboard.general.string = DeveloperContact.email + "\n\n" + details()
            }
            Button("Open in another email app") {
                guard let kind = fallback else { return }
                // No app takes the link on a phone without an email app: offer the share sheet instead of nothing.
                guard let url = mailtoURL(kind) else { return share(kind) }
                openURL(url) { accepted in if !accepted { share(kind) } }
            }
            Button("Share…") {
                if let kind = fallback { share(kind) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(String(format: "Write to %@. Texel can copy the address and the device details for you.".localized, DeveloperContact.email))
        }
        .sheet(item: $sharing) { presented in Group { ReportShareSheet(share: presented).ignoresSafeArea() }.texelEnvironment() }
    }

    /// The same message the email would carry, for any app in the share sheet (Messages, Notes, another mail app).
    private func share(_ kind: DeveloperContact.Kind) {
        let files = kind == .problem ? DiagnosticReport.switchErrorLog.map {
            [MailComposer.Attachment(data: $0, mimeType: "text/plain", fileName: "texel-switch-errors.txt")]
        } ?? [] : []
        let message = ReportShare(subject: kind.subject, body: DiagnosticReport.body(kind, details: details()), attachments: files)
        // The alert is still closing when its button runs; a sheet asked for in the same pass is dropped.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { sharing = message }
    }

    private func details() -> String {
        let screen = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen.bounds.size }.first ?? .zero
        return DiagnosticReport.text(library: library, isPro: pro.isPro, screen: screen)
    }

    private func open(_ kind: DeveloperContact.Kind) {
        if MFMailComposeViewController.canSendMail() { composing = kind } else { fallback = kind }
    }

    private func mailtoURL(_ kind: DeveloperContact.Kind) -> URL? {
        var parts = URLComponents()
        parts.scheme = "mailto"
        parts.path = DeveloperContact.email
        parts.queryItems = [URLQueryItem(name: "subject", value: kind.subject),
                            URLQueryItem(name: "body", value: DiagnosticReport.body(kind, details: details()))]
        return parts.url
    }
}

extension DeveloperContact.Kind: Identifiable {
    var id: Int { self == .feedback ? 0 : 1 }
}

/// A report for the system share sheet: the text an email would carry, with the developer's address on top, and its
/// attachments as files. For players with no email account on the phone.
struct ReportShare: Identifiable {
    let id = UUID()
    let text: String
    let files: [URL]

    init(subject: String, body: String, attachments: [MailComposer.Attachment] = [], folder: URL? = nil) {
        text = DeveloperContact.email + "\n" + subject + "\n\n" + body
        let folder = folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("report-share", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        files = attachments.compactMap { file in
            let url = folder.appendingPathComponent(file.fileName)
            return (try? file.data.write(to: url)) != nil ? url : nil
        }
    }

    var items: [Any] { [text] + files }
}

struct ReportShareSheet: UIViewControllerRepresentable {
    let share: ReportShare

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: share.items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// The system mail sheet, addressed to the developer. The player sends it (or not) from there.
struct MailComposer: UIViewControllerRepresentable {
    struct Attachment {
        let data: Data
        let mimeType: String
        let fileName: String
    }

    let subject: String
    let body: String
    var attachments: [Attachment] = []
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let mail = MFMailComposeViewController()
        mail.mailComposeDelegate = context.coordinator
        mail.setToRecipients([DeveloperContact.email])
        mail.setSubject(subject)
        mail.setMessageBody(body, isHTML: false)
        for file in attachments { mail.addAttachmentData(file.data, mimeType: file.mimeType, fileName: file.fileName) }
        return mail
    }

    func updateUIViewController(_ controller: MFMailComposeViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(dismiss: dismiss) }

    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        let dismiss: DismissAction
        init(dismiss: DismissAction) { self.dismiss = dismiss }
        func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) {
            dismiss()
        }
    }
}

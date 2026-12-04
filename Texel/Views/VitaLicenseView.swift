import SwiftUI
import UniformTypeIdentifiers

struct VitaLicenseView: View {
    let file: URL
    let showLaunchMessage: Bool
    @State private var game: VitaContent?
    @State private var source: VitaLicenseStore.Source?
    @State private var managing = false
    @State private var picking = false
    @State private var saving = false
    @State private var code = ""
    @State private var problem: String?
    private let store = VitaLicenseStore()

    var body: some View {
        VStack(spacing: 0) {
            if let game, game.contentID != nil {
                Button {
                    problem = nil
                    managing = true
                } label: {
                    HStack {
                        Label(source == nil ? "Add Vita License" : "Vita License", systemImage: "key")
                        Spacer()
                        Text(status.localized).foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 48)
                    .glassCard(cornerRadius: 18)
                }
                .buttonStyle(.plain)
                .sheet(isPresented: $managing, onDismiss: { code = ""; problem = nil }) { Group {
                    NavigationStack {
                        Form {
                            Section {
                                Text(game.title)
                                Text(game.contentID ?? "").font(.footnote.monospaced()).foregroundStyle(.secondary)
                                if source != nil { Label(status.localized, systemImage: "checkmark.circle") }
                            }
                            Section {
                                Button("Choose License File", systemImage: "folder") { picking = true }
                            } footer: {
                                Text("Choose your .rif or work.bin for this edition. The attached license stays on this device.")
                            }
                            Section("zRIF code") {
                                SecureField("Paste your zRIF code", text: $code)
                                    .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                                Button("Save License") {
                                    let input = code
                                    apply(to: game) { [store] in try store.attach(code: input, to: game) }
                                }
                                .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                            if source == .attached {
                                Section {
                                    Button("Remove Attached License", role: .destructive) {
                                        apply(to: game) { [store] in try store.removeAttached(for: game) }
                                    }
                                }
                            }
                            if let problem { Text(problem.localized).foregroundStyle(.red).accessibilityLabel(String(format: "License error. %@".localized, problem.localized)) }
                        }
                        .disabled(saving)
                        .navigationTitle("Vita License")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { managing = false }.disabled(saving) } }
                        .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { result in
                            do {
                                let url = try result.get()
                                apply(to: game) { [store] in try store.attach(file: url, to: game) }
                            } catch let error as CocoaError where error.code == .userCancelled {
                                return
                            } catch { problem = error.localizedDescription }
                        }
                    }
                    .interactiveDismissDisabled(saving)
                }.texelEnvironment() }
            }
            if showLaunchMessage {
                Text(VitaContent.launchMessage(for: file, license: source))
                    .font(.callout)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .glassCard(cornerRadius: 18)
                    .padding(.top, 8)
            }
        }
        .task(id: file) {
            game = VitaContent.at(file)
            source = game.flatMap { store.resolve(for: $0, launchFile: file)?.source }
        }
    }

    private var status: String {
        switch source {
        case .attached: "Attached"
        case .included: "Included with game"
        case nil: "Optional"
        }
    }

    private func apply(to game: VitaContent, operation: @escaping @Sendable () throws -> Void) {
        saving = true
        problem = nil
        Task {
            do {
                try await Task.detached(priority: .userInitiated, operation: operation).value
                source = store.resolve(for: game, launchFile: file)?.source
                code = ""
                managing = false
            } catch { problem = error.localizedDescription }
            saving = false
        }
    }
}

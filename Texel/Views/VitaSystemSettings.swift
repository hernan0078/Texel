import SwiftUI
import UniformTypeIdentifiers

struct VitaSystemSettings: View {
    private enum Picker { case installFolder, installFile, linkFolder }
    @State private var status = VitaSystemFiles.Status.unlinked
    @State private var usePersonalFiles = false
    @State private var picker = Picker.installFolder
    @State private var picking = false
    @State private var installing = false
    @State private var problem: String?
    private let files = VitaSystemFiles()

    var body: some View {
        Form {
            Section {
                LabeledContent("System services", value: personalFilesActive ? "Personal firmware" : "Built into Texel")
                if status != .unlinked {
                    Toggle("Use personal firmware for games", isOn: Binding(
                        get: { usePersonalFiles },
                        set: { enabled in
                            do { try files.setUsePersonalFiles(enabled); usePersonalFiles = enabled; problem = nil }
                            catch { problem = error.localizedDescription }
                        }))
                }
                if status == .unavailable && usePersonalFiles {
                    Text("Texel is using its built-in services while the selected folder is unavailable.")
                }
                if let problem { Text(problem.localized).foregroundStyle(.red) }
            } footer: {
                Text("Import a compatible Vita game and tap Play. Texel supplies the system services and uses the libraries included with the game.")
            }
            Section {
                DisclosureGroup("PS Vita game formats") {
                    Text("Import a .vpk, a .zip or .7z archive, or a complete game folder. Keep eboot.bin, sce_sys/param.sfo and all game assets together.")
                    Text("The importer also opens .tar, .tar.gz, .tar.xz and .tar.bz2 archives. For .rar, extract the archive first and import the game folder.")
                    Text("A protected game folder (one with sce_pfs) plays once it has its license and you add your Vita keys file in Settings › System files: Texel decrypts it on your iPhone the first time you press Play. A .pkg must be installed on a Vita or in Vita3K first.")
                    Text("To attach your own .rif, work.bin or zRIF, open the game in your library and choose Vita options → Add Vita License.")
                }
                .font(.subheadline)
                NavigationLink("Personal firmware (optional)") { personalFirmware }
            }
        }
        .navigationTitle("PlayStation Vita")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: refresh)
    }

    private var personalFirmware: some View {
        Form {
            Section {
                switch status {
                case .linked(let installation):
                    installedDetails(installation, location: "Linked folder")
                case .installed(let installation):
                    installedDetails(installation, location: "Installed in Texel")
                case .unavailable:
                    Text("The selected firmware is unavailable. Choose it again to restore access.")
                case .unlinked:
                    Text("You can supply your own system files for games that need additional Vita modules or fonts.")
                }
            }
            Section {
                Link("Download Firmware from PlayStation", destination: URL(string: "http://dus01.psv.update.playstation.net/update/psv/image/2022_0209/rel_f2c7b12fe85496ec88a0391b514d6e3b/PSVUPDAT.PUP")!)
                Link("PlayStation Firmware Page", destination: URL(string: "https://www.playstation.com/en-us/support/hardware/psvita/system-software/")!)
                Link("Vita3K Firmware Setup", destination: URL(string: "https://vita3k.org/quickstart.html#firmware")!)
            } header: {
                Text("Get firmware")
            } footer: {
                Text("The download opens in your browser. On your Mac, open Vita3K → File → Install Firmware and select the .PUP. Then transfer the installed system folder to your iPhone using Files or AirDrop.")
            }
            Section {
                Button("Import Installed Folder", systemImage: "folder") { show(.installFolder) }
                Button("Import Firmware ZIP", systemImage: "doc.zipper") { show(.installFile) }
                if case .linked = status {
                    Button("Copy Linked Firmware into Texel", systemImage: "square.and.arrow.down") {
                        install { try files.installLinked() }
                    }
                }
                if installing { ProgressView("Installing firmware…") }
                if let problem { Text(problem.localized).foregroundStyle(.red) }
            } footer: {
                Text("Choose Vion → fs in On My iPhone, or a folder or ZIP from Vita3K containing vs0. Include sa0 for fonts. Texel keeps a private copy of the system files.")
            }
            Section {
                Button("Choose Installed System Folder", systemImage: "link") { show(.linkFolder) }
                if status != .unlinked {
                    Button(statusIsInstalled ? "Remove Personal Firmware" : "Disconnect Folder", role: .destructive) {
                        do { try files.unlink(); refresh(); problem = nil }
                        catch { problem = error.localizedDescription }
                    }
                }
            } footer: {
                Text("Link a folder to read it in place. Keep that folder available in Files while playing.")
            }
        }
        .disabled(installing)
        .navigationTitle("Personal Firmware")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $picking, allowedContentTypes: picker == .installFile ? [.zip, UTType(filenameExtension: "pup") ?? .data] : [.folder]) { result in
            do {
                let url = try result.get()
                if picker == .linkFolder { status = .linked(try files.link(url)); usePersonalFiles = true; problem = nil }
                else { install { try files.install(from: url) } }
            } catch let error as CocoaError where error.code == .userCancelled { }
            catch { problem = error.localizedDescription }
        }
    }

    private var statusIsInstalled: Bool {
        if case .installed = status { return true }
        return false
    }

    private var personalFilesActive: Bool {
        switch status {
        case .installed, .linked: usePersonalFiles
        case .unlinked, .unavailable: false
        }
    }

    private func refresh() {
        status = files.status()
        usePersonalFiles = files.usesPersonalFiles
    }

    @ViewBuilder
    private func installedDetails(_ installation: VitaSystemFiles.Installation, location: String) -> some View {
        LabeledContent("System software", value: location)
        LabeledContent("Fonts", value: installation.hasFonts ? "Found" : "Missing")
        LabeledContent("Preinstalled content", value: installation.hasPreinstall ? "Found" : "Missing")
    }

    private func show(_ selection: Picker) {
        problem = nil
        picker = selection
        picking = true
    }

    private func install(_ operation: @escaping @Sendable () throws -> VitaSystemFiles.Installation) {
        installing = true
        problem = nil
        Task {
            do {
                status = .installed(try await Task.detached(priority: .userInitiated, operation: operation).value)
                usePersonalFiles = true
            }
            catch { problem = error.localizedDescription }
            installing = false
        }
    }
}

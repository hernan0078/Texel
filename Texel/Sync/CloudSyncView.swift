import SwiftUI
import UniformTypeIdentifiers

struct CloudSyncView: View {
    @Environment(CloudSync.self) private var sync
    @State private var pickFolder = false
    @State private var confirmDisconnect = false
    @State private var folderError: String?
    @State private var folderService: SyncService?

    var body: some View {
        Form {
            if let connection = sync.connection {
                Section {
                    LabeledContent("Service", value: connection.service.title)
                    if let folder = connection.folderName { LabeledContent("Folder", value: folder) }
                    Toggle("Sync automatically", isOn: Binding(get: { sync.automatic }, set: { sync.setAutomatic($0) }))
                    if let date = sync.lastSync { LabeledContent("Last sync") { Text(date, format: .dateTime.month().day().hour().minute()) } }
                    if sync.isWorking {
                        HStack { ProgressView(); Text(sync.status.localized) }
                        Button("Stop sync") { sync.stop() }
                    } else {
                        Button("Sync now") { sync.syncNow() }
                    }
                } footer: {
                    Text("Automatic sync runs when you open Texel, import a game, or finish playing.")
                }
                if !sync.conflicts.isEmpty {
                    Section("Choose a save version") {
                        ForEach(sync.conflicts) { conflict in
                            NavigationLink {
                                SaveConflictView(conflict: conflict)
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(conflict.title.localized)
                                    Text(SyncSlot.title(conflict.slot)).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                Section {
                    Button("Restore games removed from this device") { sync.syncNow(restoreRemoved: true) }
                    Button("Disconnect", role: .destructive) { confirmDisconnect = true }
                } footer: {
                    Text("Removing a game from your library keeps its cloud copy. Disconnecting keeps your games and saves on this device and in the cloud.")
                }
                .disabled(sync.isWorking)
            } else {
                Section {
                    Button { pickFolder = true } label: { Label("Choose iCloud Drive folder", systemImage: "icloud") }
                } footer: {
                    Text("Choose the same folder on each device. Texel creates a Texel Sync folder inside it. Other Files locations that allow folder access work here too.")
                }
                Section {
                    ForEach([SyncService.google, .dropbox], id: \.self) { service in
                        if service.configured {
                            Button { Task { await sync.connectAccount(service) } } label: {
                                Label(String(format: "Connect %@".localized, service.title), systemImage: "person.crop.circle")
                            }
                        } else {
                            Button { folderService = service } label: {
                                Label(String(format: "Use %@ in Files".localized, service.title), systemImage: "folder")
                            }
                        }
                    }
                    if sync.signingIn { ProgressView("Signing in") }
                } footer: {
                    Text("Connect the same account on each device to sync ROMs, battery saves, and save states with their screenshots.")
                }
                .disabled(sync.signingIn)
            }
            if let error = sync.problem ?? folderError {
                Section("Sync needs attention") { Text(error.localized).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("Cloud Sync")
        .fileImporter(isPresented: $pickFolder, allowedContentTypes: [.folder]) { result in
            do { let url = try result.get(); folderError = nil; sync.chooseFolder(url) }
            catch let error as CocoaError where error.code == .userCancelled {}
            catch { folderError = error.localizedDescription }
        }
        .confirmationDialog("Disconnect this device from cloud sync?", isPresented: $confirmDisconnect) {
            Button("Disconnect", role: .destructive) { sync.disconnect() }
        }
        .alert(String(format: "Use %@ in Files".localized, folderService?.title ?? "a provider".localized),
               isPresented: Binding(get: { folderService != nil }, set: { if !$0 { folderService = nil } })) {
            Button("Choose folder") { pickFolder = true }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Sign in to the provider’s iOS app and enable its location in Files. Choose the same folder on each device if the provider allows folder selection. Direct account sign-in requires a configured Texel build.")
        }
    }
}

private struct SaveConflictView: View {
    let conflict: SyncConflict
    @Environment(CloudSync.self) private var sync
    @Environment(\.dismiss) private var dismiss
    @State private var selected: SaveRevision?

    var body: some View {
        List {
            Section {
                ForEach(conflict.versions) { version in
                    Button { selected = version } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(version.deviceName + (version.writer == sync.connection?.id ? " " + "(this device)".localized : ""))
                            Text(version.date.formatted(date: .abbreviated, time: .standard))
                            Text(version.files.isEmpty ? "Deleted".localized : ByteCountFormatter.string(fromByteCount: version.files.values.reduce(0) { $0 + $1.size }, countStyle: .file))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } header: { Text(conflict.title.localized) } footer: {
                Text("These versions were changed independently. Choose the one you want to use across your devices.")
            }
        }
        .disabled(sync.isWorking)
        .navigationTitle(SyncSlot.title(conflict.slot))
        .confirmationDialog("Use this version across your devices?", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }), presenting: selected) { version in
            Button(version.files.isEmpty ? "Use deletion" : "Use this save", role: .destructive) {
                sync.syncNow(choice: SyncChoice(conflict: conflict, versionID: version.id))
                dismiss()
            }
        }
    }
}

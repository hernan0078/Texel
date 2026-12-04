import SwiftUI
import UniformTypeIdentifiers

/// The full-screen batch import: pick any number of files, archives or folders, review what was found, then add it all.
struct AddGamesView: View {
    @Environment(AppModel.self) private var app
    @Environment(LibraryStore.self) private var library
    @Environment(ControllerManager.self) private var pad
    @Environment(\.dismiss) private var dismiss
    @State private var session = ImportSession()
    @State private var password = ""
    @State private var showPicker = false
    @State private var pickFolders = false
    @State private var installProblem: String?
    @State private var installNote: String?

    var body: some View {
        ZStack {
            AuroraBackground(intensity: 0.8)
            VStack(spacing: 0) {
                header
                if session.staged.isEmpty && !session.isScanning {
                    Spacer(minLength: 0)
                    intro
                    Spacer(minLength: 0)
                } else {
                    review
                    footer
                }
            }
        }
        .fileImporter(
            isPresented: $showPicker,
            allowedContentTypes: pickFolders ? [.folder] : [.data, .archive],
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result {
                Task { await session.scan(urls, library: library) }
            }
        }
        .task {
            let queued = app.pendingImports
            app.pendingImports = []
            if !queued.isEmpty { await session.scan(queued, library: library) }
        }
        .onAppear {
            pad.push("add") { command in
                switch command {
                case .back: close()
                case .confirm: if session.staged.isEmpty { pick(folders: false) } else { add() }
                default: break
                }
            }
        }
        .alert("Archive password", isPresented: Binding(get: { session.passwordPrompt != nil }, set: { _ in })) {
            SecureField("Password", text: $password)
            Button("Open") { session.answerPassword(password); password = "" }
                .disabled(password.isEmpty)
            Button("Skip", role: .cancel) { session.answerPassword(nil); password = "" }
        } message: { Text(session.passwordPrompt ?? "") }
        .alert("Some items weren’t installed", isPresented: Binding(get: { installProblem != nil }, set: { if !$0 { installProblem = nil } })) {
            Button("OK") { installProblem = nil; dismiss() }
        } message: { Text(installProblem ?? "") }
        .alert("Installed, but the game is missing", isPresented: Binding(get: { installNote != nil }, set: { if !$0 { installNote = nil } })) {
            Button("OK") { installNote = nil; dismiss() }
        } message: { Text(installNote ?? "") }
        .onDisappear { session.cancelScan(); pad.pop("add") }
    }

    // MARK: Sections

    private var header: some View {
        HStack {
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 15, weight: .bold))
                    .frame(width: 40, height: 40)
                    .glassCard(cornerRadius: 20)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            Spacer()
            Text("Add games").font(Theme.display(19))
            Spacer()
            Color.clear.frame(width: 40, height: 40)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var intro: some View {
        VStack(spacing: 0) {
            Image(systemName: "square.and.arrow.down.on.square")
                .font(.system(size: 42, weight: .medium))
                .foregroundStyle(Theme.brand)
                .padding(.bottom, 14)
            Text("Add as many as you like")
                .font(Theme.display(24)).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 8)
            Text("Game files, folders or archives (ZIP, 7z, RAR and more). Texel identifies each game so you can review it first.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 22)
            pickerButtons(prominent: true)
            // The Files route, as one quiet line under the buttons rather than another paragraph above them.
            Label("Or copy games into Files › Texel › Import", systemImage: "folder")
                .font(.footnote).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 16)
            ForEach(session.problems, id: \.self) { problem in ProblemNote(text: problem).padding(.top, 12) }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 28)
        .frame(maxWidth: 520)
        .glassCard(cornerRadius: 32)
        .padding(.horizontal, 20)
    }

    /// On the intro card the two choices stack full width; in the review footer they sit side by side and stack
    /// only when their labels don't fit (long languages, large text).
    private func pickerButtons(prominent: Bool) -> some View {
        Group {
            if prominent {
                VStack(spacing: 10) { pickerButtonPair(prominent: true) }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { pickerButtonPair(prominent: false) }
                    VStack(spacing: 8) { pickerButtonPair(prominent: false) }
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(session.isScanning || session.isCommitting)
    }

    @ViewBuilder private func pickerButtonPair(prominent: Bool) -> some View {
        pickerButton("Choose files", systemImage: "doc.on.doc", prominent: prominent, primary: true) { pick(folders: false) }
        pickerButton("Choose a folder", systemImage: "folder", prominent: prominent, primary: false) { pick(folders: true) }
    }

    private func pickerButton(_ title: String, systemImage: String, prominent: Bool, primary: Bool,
                              action: @escaping () -> Void) -> some View {
        let shape = RoundedRectangle(cornerRadius: prominent ? 16 : 13, style: .continuous)
        return Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                Text(title.localized).lineLimit(1)
            }
            .font(Theme.display(prominent ? 17 : 14, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity, minHeight: prominent ? 52 : 40)
            .background {
                if primary { shape.fill(Theme.brand) } else { shape.fill(.white.opacity(0.12)).overlay(shape.strokeBorder(.white.opacity(0.14))) }
            }
            .contentShape(shape)
        }
    }

    private var review: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let name = session.scanningName {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(name.isEmpty ? "Reading files" : "Reading \(name)").font(.callout).lineLimit(1).truncationMode(.middle)
                    }
                    .padding(.horizontal, 14).frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                    .glassCard(cornerRadius: 16)
                }

                Text(summary.localized).font(Theme.mono(13)).foregroundStyle(.white.opacity(0.75))

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 330), spacing: 12)], spacing: 12) {
                    ForEach(session.staged) { game in
                        StagedRow(game: game, session: session)
                    }
                }

                ForEach(session.problems, id: \.self) { problem in ProblemNote(text: problem) }

                pickerButtons(prominent: false)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
    }

    private var footer: some View {
        Button(action: add) {
            HStack(spacing: 10) {
                if session.isCommitting { ProgressView().tint(.white) }
                Text(addTitle.localized).font(Theme.display(18))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: 560, minHeight: 56)
            .frame(maxWidth: .infinity)
            .background(Theme.brand, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .opacity(canAdd ? 1 : 0.4)
        }
        .buttonStyle(.plain)
        .disabled(!canAdd)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        // A fade rather than a band, so the list doesn't end at a hard line above the button.
        .background(
            LinearGradient(colors: [.clear, Theme.graphite.opacity(0.9)], startPoint: .top, endPoint: .center),
            ignoresSafeAreaEdges: .bottom)
    }

    // MARK: State

    private var canAdd: Bool {
        session.selectedCount > 0 && !session.isScanning && !session.isCommitting
    }

    private var addTitle: String {
        if session.isCommitting { return "Adding" }
        switch session.selectedCount {
        case 0: return "Nothing selected"
        case 1: return "Add 1 game"
        default: return String(format: "Add %lld games".localized, session.selectedCount)
        }
    }

    private var summary: String {
        var parts = [String(format: "%lld found".localized, session.staged.count)]
        if session.duplicateCount > 0 { parts.append(String(format: "%lld already in library".localized, session.duplicateCount)) }
        if !session.problems.isEmpty { parts.append(String(format: "%lld with problems".localized, session.problems.count)) }
        return parts.joined(separator: " · ")
    }

    private func pick(folders: Bool) {
        pickFolders = folders
        showPicker = true
    }

    private func add() {
        guard canAdd else { return }
        Task {
            _ = await session.commit(into: library)
            // Files copied into Texel › Import in the Files app are removed once they're in the library.
            ImportFolder.removeImported(session.committedSources)
            if !session.commitProblems.isEmpty {
                installProblem = (session.commitProblems + session.commitNotes).joined(separator: "\n\n")
            } else if !session.commitNotes.isEmpty {
                installNote = session.commitNotes.joined(separator: "\n\n")
            } else {
                dismiss()
            }
        }
    }

    private func close() {
        session.discard()
        dismiss()
    }
}

/// One game in the review list: cover, editable title, system and whether to include it.
private struct StagedRow: View {
    let game: StagedGame
    let session: ImportSession

    var body: some View {
        HStack(spacing: 12) {
            cover
            VStack(alignment: .leading, spacing: 5) {
                TextField("Title", text: Binding(get: { game.title }, set: { session.setTitle($0, for: game.id) }))
                    .font(Theme.display(16, weight: .semibold))
                    .foregroundStyle(.white)
                    .submitLabel(.done)
                HStack(spacing: 4) {
                    if game.databaseName != nil && !game.isDuplicate {
                        Image(systemName: "checkmark.seal.fill").foregroundStyle(Theme.v)
                            .accessibilityLabel("Identified from the file's contents")
                    }
                    Text(game.isDuplicate ? "Already in your library".localized : "\(game.source) · \(game.sizeText)")
                        .foregroundStyle(game.isDuplicate ? .orange : .white.opacity(0.6))
                        .lineLimit(1).truncationMode(.middle)
                }
                .font(.caption)
                Menu {
                    ForEach(GameSystem.allCases) { system in
                        Button(system.name) { session.setSystem(system, for: game.id) }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(game.system.name)
                        Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .bold))
                    }
                    .font(Theme.mono(11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8).frame(height: 24)
                    .background(game.system.gradient, in: Capsule())
                }
                .accessibilityLabel("System: \(game.system.name)")
            }
            Spacer(minLength: 0)
            Button {
                session.setInclude(!game.include, for: game.id)
            } label: {
                Image(systemName: game.include && !game.isDuplicate ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 26))
                    .foregroundStyle(game.include && !game.isDuplicate ? Theme.v : .white.opacity(0.4))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .disabled(game.isDuplicate)
            .accessibilityLabel(game.include ? "Included" : "Not included")
        }
        .padding(10)
        .glassCard(cornerRadius: 20)
        .opacity(game.isDuplicate ? 0.6 : 1)
    }

    private var cover: some View {
        ZStack {
            game.system.gradient
            if let image = game.cover {
                Image(uiImage: image).resizable().scaledToFill()
            } else if game.coverState == .searching {
                ProgressView().tint(.white)
            } else {
                Text(game.system.tag).font(Theme.mono(11, weight: .bold)).foregroundStyle(.white)
            }
        }
        .frame(width: 62, height: 78)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityHidden(true)
    }
}

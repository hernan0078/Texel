import SwiftUI

/// Settings > Controller mapping: every console's profiles, and which one the console uses.
struct MappingListView: View {
    @Environment(MappingStore.self) private var mappings
    @Environment(ProStore.self) private var pro
    @Environment(AppModel.self) private var app

    private var systems: [GameSystem] { GameSystem.allCases.filter(\.supportsMapping) }

    var body: some View {
        List {
            Section {
                Text("A profile changes what each controller button does on one console. The console uses the profile with the checkmark; with Texel Pro a game can use its own.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(systems) { system in
                Section(system.name) {
                    let current = mappings.defaultProfile(for: system)
                    Button { mappings.setDefault(nil, for: system) } label: {
                        row("Standard layout", detail: "Buttons by position", checked: current == nil)
                    }
                    ForEach(mappings.profiles(for: system)) { profile in
                        NavigationLink { MappingEditorView(profileID: profile.id) } label: {
                            row(profile.name, detail: profile.isStandard ? "No changes yet" : "Custom", checked: current?.id == profile.id)
                        }
                        .swipeActions {
                            Button(role: .destructive) { mappings.delete(profile) } label: { Label("Delete", systemImage: "trash") }
                            Button { mappings.setDefault(profile, for: system) } label: { Label("Use", systemImage: "checkmark") }.tint(Theme.u)
                        }
                    }
                    Button { addProfile(for: system) } label: {
                        HStack {
                            Label("New profile", systemImage: "plus")
                            if needsPro(for: system) { Spacer(); ProBadge() }
                        }
                    }
                }
            }
        }
        .navigationTitle("Controller mapping")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func needsPro(for system: GameSystem) -> Bool {
        !pro.isPro && mappings.profiles(for: system).count >= MappingStore.freeProfilesPerSystem
    }

    private func addProfile(for system: GameSystem) {
        guard !needsPro(for: system) else { return app.showPaywall = true }
        let count = mappings.profiles(for: system).count
        mappings.add(name: count == 0 ? String(format: "My %@ layout".localized, system.name) : String(format: "Layout %lld".localized, count + 1), system: system)
    }

    private func row(_ title: String, detail: String, checked: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title.localized).foregroundStyle(.primary)
                Text(detail.localized).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if checked { Image(systemName: "checkmark").foregroundStyle(Theme.v).accessibilityLabel("In use") }
        }
    }
}

struct ProBadge: View {
    var body: some View {
        Text("PRO")
            .font(Theme.mono(10, weight: .bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 7).frame(height: 20)
            .background(Theme.brand, in: Capsule())
    }
}

/// Edits one profile, as a list or on 3D controllers.
struct MappingEditorView: View {
    let profileID: UUID
    var startIn3D = false

    @Environment(MappingStore.self) private var mappings
    @Environment(ProStore.self) private var pro
    @Environment(AppModel.self) private var app
    @State private var mode = Mode.list
    @State private var selection: PadSource?

    private enum Mode: String, CaseIterable { case list = "List", model = "3D" }
    private static let offers3D = false

    var body: some View {
        if let profile = mappings.profile(profileID) {
            content(profile)
        } else {
            ContentUnavailableView("Profile deleted", systemImage: "gamecontroller")
        }
    }

    private func content(_ profile: MappingProfile) -> some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 0).onAppear { if Self.offers3D, startIn3D, pro.isPro { mode = .model; selection = .south } }
            // The 3D view is held back until the controller guide is finished (Texel 1.1); profiles are edited as a list.
            if Self.offers3D {
                Picker("View", selection: $mode) {
                    ForEach(Mode.allCases, id: \.self) { Text($0.rawValue.localized) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            Color.clear.frame(height: 0)
            .onChange(of: mode) { _, new in
                // The 3D view is part of Pro.
                if new == .model, !pro.isPro {
                    mode = .list
                    app.showPaywall = true
                }
            }

            if mode == .model {
                model(profile)
            } else {
                list(profile)
            }
        }
        .navigationTitle(profile.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Reset") {
                    var copy = profile
                    copy.assignments = [:]
                    mappings.update(copy)
                }
                .disabled(profile.isStandard)
            }
        }
    }

    private func list(_ profile: MappingProfile) -> some View {
        List {
            Section("Name") {
                TextField("Name", text: Binding(
                    get: { profile.name },
                    set: { var copy = profile; copy.name = $0; mappings.update(copy) }))
            }
            Section {
                ForEach(PadSource.allCases) { source in
                    Picker(selection: Binding(
                        get: { profile.target(for: source).map { Int($0.rawValue) } ?? -1 },
                        set: { raw in assign(raw < 0 ? nil : RetroPad(rawValue: UInt32(raw)), to: source, in: profile) })
                    ) {
                        ForEach(profile.system.padButtons, id: \.button) { entry in
                            Text(entry.name.localized).tag(Int(entry.button.rawValue))
                        }
                        Text("Nothing").tag(-1)
                    } label: {
                        Text(source.title.localized)
                    }
                }
            } header: {
                Text("Controller button → \(profile.system.name) button")
            } footer: {
                Text("The d-pad and sticks keep their jobs. Menu opens Texel's in-game menu.")
            }
        }
    }

    private func model(_ profile: MappingProfile) -> some View {
        VStack(spacing: 10) {
            MappingSceneView(profile: profile, selection: $selection) { source, button in
                assign(button, to: source, in: profile)
            }
            .background(AuroraBackground().opacity(0.6))
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .padding(.horizontal, 12)

            HStack(spacing: 14) {
                legend(profile.system.name, "left")
                legend("Your controller", "right")
            }
            Text(selection.map { String(format: "%@ presses %@. Tap a %@ button to change it.".localized, $0.title.localized,
                                     profile.system.padButtonName(profile.target(for: $0)).localized, profile.system.name) }
                 ?? String(format: "Tap a button on your controller, then the %@ button it should press. Drag to rotate, pinch to zoom.".localized, profile.system.name))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
                .frame(minHeight: 54)
        }
    }

    private func legend(_ title: String, _ side: String) -> some View {
        Label(title.localized, systemImage: side == "left" ? "arrow.left" : "arrow.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
    }

    private func assign(_ button: RetroPad?, to source: PadSource, in profile: MappingProfile) {
        var copy = profile
        copy.set(button, for: source)
        mappings.update(copy)
    }
}

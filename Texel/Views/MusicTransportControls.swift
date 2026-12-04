import MediaPlayer
import SwiftUI

struct MusicTransportControls: View {
    enum Focus { case source, track, playback }
    var controllerFocus: Focus? = nil
    var providersPresented: Binding<Bool>? = nil

    @Environment(MusicLink.self) private var music
    @Environment(\.scenePhase) private var scenePhase
    @State private var localPresentation = false

    private var presentation: Binding<Bool> { providersPresented ?? $localPresentation }
    private var spotifySelected: Bool { music.source == .spotify }
    private var title: String? { spotifySelected ? music.spotify.title : music.title }
    private var artist: String? { spotifySelected ? music.spotify.artist : music.artist }
    private var playing: Bool { spotifySelected ? !music.spotify.paused : music.isPlaying }

    private var status: String {
        if spotifySelected {
            switch music.spotify.status {
            case .authorizing: return "Authorizing Spotify"
            case .connecting, .suspended: return "Connecting to Spotify"
            case .idle: return "Spotify unlinked"
            case .connected: break
            }
        }
        return "Nothing playing"
    }

    var body: some View {
        HStack(spacing: 5) {
            sourceControl

            Button(action: openTrack) {
                HStack(spacing: 3) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title ?? status.localized).font(.caption.weight(.semibold))
                        if let artist, !artist.isEmpty {
                            Text(artist).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(1)
                    Image(systemName: "arrow.up.right").font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.secondary).accessibilityHidden(true)
                }
                .padding(.horizontal, 3)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
                .overlay { ring(controllerFocus == .track) }
            }
            .accessibilityHint(music.hasSelectedSource ? (spotifySelected ? "Opens Spotify." : "Opens Apple Music.") : "Choose a music service.")
            .accessibilityIdentifier("music.track")

            HStack(spacing: 0) {
                transport("Previous track", "backward.fill", "music.previous",
                          spotifySelected ? canPlay && music.spotify.canSkipPrevious : canPlay, music.previous)
                transport(playing ? "Pause" : "Play", playing ? "pause.fill" : "play.fill",
                          "music.playback", canPlay, music.togglePlayback)
                transport("Next track", "forward.fill", "music.next",
                          spotifySelected ? canPlay && music.spotify.canSkipNext : canPlay, music.next)
            }
            .overlay { ring(controllerFocus == .playback) }
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .buttonStyle(.plain)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("music.strip")
        .onAppear { music.start() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { music.start() } }
        .sheet(isPresented: presentation) { Group { MusicProvidersSheet() }.texelEnvironment() }
    }

    private var sourceControl: some View {
        ZStack {
            if music.hasSelectedSource {
                if let artwork = music.artwork {
                    Image(uiImage: artwork).resizable().scaledToFill()
                        .frame(width: 40, height: 40).clipShape(RoundedRectangle(cornerRadius: 6))
                        .accessibilityHidden(true)
                } else {
                    MusicServiceMark(spotify: spotifySelected, size: 26)
                }
            } else {
                HStack(spacing: 6) {
                    MusicServiceMark(spotify: false, size: 20)
                    MusicServiceMark(spotify: true, size: 21)
                }
            }
        }
        .frame(width: music.hasSelectedSource ? 44 : 58, height: 44)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
        .overlay { ring(controllerFocus == .source) }
        .contentShape(Rectangle())
        .gesture(LongPressGesture(minimumDuration: 0.45).exclusively(before: TapGesture()).onEnded { result in
            switch result {
            case .first: presentation.wrappedValue = true
            case .second: openTrack()
            }
        })
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(music.hasSelectedSource ? (spotifySelected ? "Spotify artwork" : "Apple Music artwork") : "Choose music service")
        .accessibilityValue(music.hasSelectedSource ? (spotifySelected ? "Spotify" : "Apple Music") : "No service selected")
        .accessibilityHint(music.hasSelectedSource ? "Opens the music app. Touch and hold to change services." : "Opens the music service picker.")
        .accessibilityAction { openTrack() }
        .accessibilityAction(named: "Change music service") { presentation.wrappedValue = true }
        .accessibilityIdentifier("music.source")
    }

    private func openTrack() {
        Self.activateTrack(music, providers: presentation)
    }

    static func activateTrack(_ music: MusicLink, providers: Binding<Bool>) {
        if music.hasSelectedSource { music.openSelectedMusicApp() }
        else { providers.wrappedValue = true }
    }

    private var canPlay: Bool { Self.canPlay(music) }

    static func canPlay(_ music: MusicLink) -> Bool {
        guard music.hasSelectedSource else { return false }
        return music.source == .spotify ? music.spotify.status == .connected : music.libraryAccess == .authorized && music.hasQueue
    }

    private func transport(_ label: String, _ icon: String, _ id: String, _ enabled: Bool,
                           _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 32, height: 44)
                .contentShape(Rectangle())
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.38)
        .accessibilityLabel(label.localized)
        .accessibilityIdentifier(id)
    }

    @ViewBuilder private func ring(_ selected: Bool) -> some View {
        if selected {
            RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.brand, lineWidth: 2)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

private struct MusicServiceMark: View {
    let spotify: Bool
    let size: CGFloat

    var body: some View {
        Group {
            if spotify {
                // Unmodified primary mark from Spotify's Press Center.
                // https://newsroom.spotify.com/media-kit/logo-and-brand-assets/
                Image("SpotifyPrimaryMark").resizable().scaledToFit()
            } else {
                Image(systemName: "music.note").font(.system(size: size * 0.85, weight: .bold)).foregroundStyle(.pink)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct MusicProvidersSheet: View {
    private enum Row: Int, CaseIterable { case apple, spotify, action }
    @Environment(MusicLink.self) private var music
    @Environment(ControllerManager.self) private var pad
    @Environment(\.dismiss) private var dismiss
    @State private var focus = Row.apple

    private var spotify: Bool { music.source == .spotify }
    private var actionLabel: String {
        if !spotify {
            switch music.libraryAccess {
            case .authorized: return "Open Apple Music"
            case .denied: return "Allow in Settings"
            default: return "Link Apple Music"
            }
        }
        switch music.spotify.status {
        case .connected: return "Disconnect Spotify"
        case .authorizing, .connecting, .suspended: return "Cancel connection"
        case .idle: return music.spotify.isConfigured && music.spotify.isInstalled ? "Connect to Spotify" : "Open Spotify"
        }
    }

    private var detail: String {
        if !spotify {
            switch music.libraryAccess {
            case .authorized: return "Apple Music is linked."
            case .denied: return "Allow music library access in Settings to use playback controls."
            case .restricted: return "Music library access is restricted on this device."
            default: return "Allow music library access to show and control your current track."
            }
        }
        if let message = music.spotify.message { return message }
        switch music.spotify.status {
        case .authorizing: return "Continue in Spotify to authorize playback."
        case .connecting, .suspended: return "Connecting to the Spotify app."
        case .connected: return "Spotify is connected."
        case .idle:
            if !music.spotify.isConfigured { return "Spotify playback control is unavailable in this build." }
            if !music.spotify.isInstalled { return "Install the Spotify app on this device to connect." }
            return "Connecting opens Spotify and may resume your last track."
        }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        source(.appleMusic, "Apple Music", .apple, "music.provider.apple").id(Row.apple)
                        source(.spotify, "Spotify", .spotify, "music.provider.spotify").id(Row.spotify)
                        if music.hasSelectedSource {
                            Text(detail.localized).font(.subheadline).foregroundStyle(.secondary)
                            Button(actionLabel.localized, action: perform)
                                .buttonStyle(.borderedProminent)
                                .disabled(!spotify && music.libraryAccess == .restricted)
                                .padding(3)
                                .overlay { highlight(.action) }
                                .accessibilityIdentifier("music.provider.action")
                                .id(Row.action)
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: focus) { _, row in
                    if pad.isConnected { withAnimation { scroll.scrollTo(row, anchor: .center) } }
                }
            }
            .navigationTitle("Music services")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("music.providers.close")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .accessibilityIdentifier("music.providers")
        .onAppear {
            focus = spotify ? .spotify : .apple
            pad.push("music-providers", handle)
        }
        .onDisappear { pad.pop("music-providers") }
        .onChange(of: music.spotify.status) { old, new in
            if spotify && old != .connected && new == .connected { dismiss() }
        }
        .onChange(of: music.libraryAccess) { old, new in
            if !spotify && old != .authorized && new == .authorized { dismiss() }
        }
    }

    private func source(_ service: MusicLink.Source, _ name: String, _ row: Row, _ id: String) -> some View {
        Button {
            choose(service)
        } label: {
            HStack {
                MusicServiceMark(spotify: service == .spotify, size: 25)
                Text(name).font(.body.weight(.semibold))
                Spacer()
                if music.hasSelectedSource && music.source == service { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
            .padding(.horizontal, 12)
            .frame(height: 44)
            .background(.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
            .overlay { highlight(row) }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(music.hasSelectedSource && music.source == service ? .isSelected : [])
        .accessibilityIdentifier(id)
    }

    @ViewBuilder private func highlight(_ row: Row) -> some View {
        if pad.isConnected && focus == row {
            RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.brand, lineWidth: 2)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private func choose(_ service: MusicLink.Source) {
        music.select(service)
        let linked = service == .spotify ? music.spotify.status == .connected : music.libraryAccess == .authorized
        if linked {
            dismiss()
        } else {
            focus = .action
        }
    }

    private func perform() {
        if !spotify {
            switch music.libraryAccess {
            case .authorized: music.openSelectedMusicApp()
            case .denied:
                if let settings = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(settings) }
            case .notDetermined: Task { await music.linkAppleMusic() }
            default: break
            }
        } else {
            switch music.spotify.status {
            case .connected, .authorizing, .connecting, .suspended: music.spotify.disconnect()
            case .idle:
                if music.spotify.isConfigured && music.spotify.isInstalled { music.spotify.connectAndPlay() }
                else { music.openSelectedMusicApp() }
            }
        }
    }

    private func handle(_ command: PadCommand) {
        switch command {
        case .back: dismiss()
        case .up: focus = Row(rawValue: max(0, focus.rawValue - 1)) ?? .apple
        case .down:
            let last = music.hasSelectedSource ? Row.action : Row.spotify
            focus = Row(rawValue: min(last.rawValue, focus.rawValue + 1)) ?? last
        case .confirm:
            switch focus {
            case .apple: choose(.appleMusic)
            case .spotify: choose(.spotify)
            case .action: perform()
            }
        default: break
        }
    }
}

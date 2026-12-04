import MediaPlayer
import Observation
import UIKit

@MainActor
protocol AppleMusicTransport: AnyObject {
    var nowPlayingItem: MPMediaItem? { get }
    var playbackState: MPMusicPlaybackState { get }
    func beginGeneratingPlaybackNotifications()
    func endGeneratingPlaybackNotifications()
    func play()
    func pause()
    func skipToNextItem()
    func skipToPreviousItem()
}

extension MPMusicPlayerController: AppleMusicTransport {}

/// Transport controls for the music source the player selected.
@MainActor @Observable
final class MusicLink {
    enum Source: String { case appleMusic, spotify }
    private static let sourceKey = "music.preferredService"
    private var preferredSource: Source?
    var source: Source { preferredSource ?? .appleMusic }
    var hasSelectedSource: Bool { preferredSource != nil || (libraryAccess == .authorized && hasQueue) }
    var artwork: UIImage? { source == .spotify ? spotify.artwork : appleArtwork }
    private var appleArtwork: UIImage?
    @ObservationIgnored private var artworkItemID: MPMediaEntityPersistentID?
    private let sourceDefaults: UserDefaults?
    let spotify: SpotifyLink
    private(set) var libraryAccess: MPMediaLibraryAuthorizationStatus
    private(set) var title: String?
    private(set) var artist: String?
    private(set) var isPlaying = false
    private(set) var hasQueue = false

    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var askingForAccess = false
    private let authorization: () -> MPMediaLibraryAuthorizationStatus
    private let requestAccess: () async -> MPMediaLibraryAuthorizationStatus
    private let openURL: (URL) -> Void
    private let player: () -> any AppleMusicTransport

    convenience init() { self.init(sourceDefaults: .standard) }

    init(authorization: @escaping () -> MPMediaLibraryAuthorizationStatus = MPMediaLibrary.authorizationStatus,
         requestAccess: @escaping () async -> MPMediaLibraryAuthorizationStatus = {
             await MPMediaLibrary.requestAuthorization()
         },
         player: @escaping () -> any AppleMusicTransport = { MPMusicPlayerController.systemMusicPlayer },
         spotify: SpotifyLink? = nil,
         sourceDefaults: UserDefaults? = nil,
         openURL: @escaping (URL) -> Void = { url in
             UIApplication.shared.open(url) { opened in
                 guard !opened else { return }
                 let fallback: URL?
                 switch url.scheme {
                 case "music": fallback = URL(string: "https://music.apple.com/")
                 case "spotify": fallback = URL(string: "https://open.spotify.com/")
                 default: fallback = nil
                 }
                 if let fallback { UIApplication.shared.open(fallback) }
             }
         }) {
        self.sourceDefaults = sourceDefaults
        preferredSource = sourceDefaults?.string(forKey: Self.sourceKey).flatMap(Source.init(rawValue:))
        self.authorization = authorization
        self.requestAccess = requestAccess
        self.player = player
        self.spotify = spotify ?? SpotifyLink()
        self.openURL = openURL
        libraryAccess = authorization()
    }

    func start() {
        libraryAccess = authorization()
        guard libraryAccess == .authorized else {
            if !observers.isEmpty {
                observers.forEach(NotificationCenter.default.removeObserver)
                observers.removeAll()
                player().endGeneratingPlaybackNotifications()
            }
            appleArtwork = nil
            artworkItemID = nil
            title = nil
            artist = nil
            isPlaying = false
            hasQueue = false
            return
        }
        let player = player()
        if observers.isEmpty {
            player.beginGeneratingPlaybackNotifications()
            for name in [Notification.Name.MPMusicPlayerControllerNowPlayingItemDidChange,
                         .MPMusicPlayerControllerPlaybackStateDidChange] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: player, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refresh() }
                })
            }
        }
        refresh()
    }

    func linkAppleMusic() async {
        guard source == .appleMusic, !askingForAccess else { return }
        libraryAccess = authorization()
        if libraryAccess == .denied {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            return
        }
        if libraryAccess == .notDetermined {
            askingForAccess = true
            libraryAccess = await requestAccess()
            askingForAccess = false
        }
        start()
    }

    func select(_ source: Source) {
        guard preferredSource != source else { return }
        if self.source == .spotify && source != .spotify { spotify.disconnect() }
        preferredSource = source
        sourceDefaults?.set(source.rawValue, forKey: Self.sourceKey)
    }

    func handleSpotifyCallback(_ url: URL) -> SpotifyLink.CallbackResult {
        let result = spotify.handleCallback(url)
        switch result {
        case .handled, .restored: select(.spotify)
        case .ignored, .unrelated: break
        }
        return result
    }

    func togglePlayback() {
        if source == .spotify {
            spotify.perform(spotify.paused ? .play : .pause)
        } else if libraryAccess == .authorized && hasQueue {
            if isPlaying { player().pause() } else { player().play() }
        }
    }

    func next() {
        if source == .spotify { spotify.perform(.next) }
        else if libraryAccess == .authorized && hasQueue { player().skipToNextItem() }
    }
    func previous() {
        if source == .spotify { spotify.perform(.previous) }
        else if libraryAccess == .authorized && hasQueue { player().skipToPreviousItem() }
    }

    func openSelectedMusicApp() {
        let scheme = source == .appleMusic ? "music://" : "spotify://"
        if let url = URL(string: scheme) { openURL(url) }
    }

    private func refresh() {
        guard libraryAccess == .authorized else { return }
        let player = player()
        let item = player.nowPlayingItem
        if item?.persistentID != artworkItemID || item?.title != title || item?.artist != artist || (appleArtwork == nil && item?.artwork != nil) {
            appleArtwork = item?.artwork?.image(at: CGSize(width: 120, height: 120))
            artworkItemID = item?.persistentID
        }
        title = item?.title
        artist = item?.artist
        let state = player.playbackState
        isPlaying = state == .playing
        // Some system players report index zero for an empty queue. An active
        // stream can also lack library metadata while the player is paused.
        let holdsPreviousItem = state == .paused || state == .interrupted
        hasQueue = item != nil || isPlaying || (hasQueue && holdsPreviousItem)
    }
}

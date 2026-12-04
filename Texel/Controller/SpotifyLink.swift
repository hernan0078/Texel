import Foundation
import Observation
import OSLog
import UIKit

enum SpotifyCommand { case play, pause, next, previous }

enum SpotifyRemoteEvent {
    case connected
    case disconnected
    case connectionFailed
    case playback(paused: Bool, canSkipNext: Bool, canSkipPrevious: Bool, title: String? = nil, artist: String? = nil)
    case artwork(UIImage?)
    case stateUnavailable
    case commandFailed
}

enum SpotifyAuthorizationIssue {
    case denied, registration, unsupported, invalidResponse
}

@MainActor
protocol SpotifyRemoteTransport: AnyObject {
    var onEvent: ((SpotifyRemoteEvent) -> Void)? { get set }
    func authorize(completion: @escaping @MainActor @Sendable (Bool) -> Void)
    func accessToken(from url: URL) -> String?
    func authorizationIssue(from url: URL) -> SpotifyAuthorizationIssue
    func connect(token: String)
    func disconnect()
    func perform(_ command: SpotifyCommand)
}

extension SpotifyRemoteTransport {
    func authorizationIssue(from url: URL) -> SpotifyAuthorizationIssue { .invalidResponse }
}

private let spotifyLog = Logger(subsystem: "app.texel.emulator", category: "SpotifyLink")

/// Only the date of a pending app switch survives termination. Access tokens stay in memory.
@MainActor @Observable
final class SpotifyLink {
    enum Status { case idle, authorizing, connecting, connected, suspended }
    enum CallbackResult { case unrelated, ignored, handled, restored }
    static let callback = URL(string: "app-texel-spotify-login://callback")!
    private static let pendingKey = "Spotify.pendingAuthorizationDate"
    private static let missingPlayback = "Connected to Spotify. Playback details are unavailable."
    private static let handoffLifetime: TimeInterval = 600
    private(set) var status = Status.idle
    private(set) var message: String?
    private(set) var title: String?
    private(set) var artist: String?
    private(set) var artwork: UIImage?
    private(set) var paused = true
    private(set) var canSkipNext = false
    private(set) var canSkipPrevious = false
    private(set) var isInstalled = UIApplication.shared.canOpenURL(URL(string: "spotify:")!)

    @ObservationIgnored private var remote: SpotifyRemoteTransport?
    @ObservationIgnored private let makeRemote: () -> SpotifyRemoteTransport?
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let returnGrace: Duration
    @ObservationIgnored private let retryDelay: Duration
    @ObservationIgnored private var token: String?
    @ObservationIgnored private var foreground = true
    @ObservationIgnored private var authorizationID: UUID?
    @ObservationIgnored private var pendingDate: Date?
    @ObservationIgnored private var coldHandoff = false
    @ObservationIgnored private var connectionID: UUID?
    @ObservationIgnored private var timer: Task<Void, Never>?

    var isConfigured: Bool { remote != nil }

    convenience init() {
        self.init(clientID: Bundle.main.object(forInfoDictionaryKey: "TexelSpotifyClientID") as? String,
                  pendingStore: .standard) { id in
            #if canImport(SpotifyiOS)
            SpotifyAppRemoteTransport(clientID: id, callback: Self.callback)
            #else
            nil
            #endif
        }
    }

    init(clientID: String?, pendingStore: UserDefaults? = nil, now: @escaping () -> Date = Date.init,
         returnGrace: Duration = .seconds(4), retryDelay: Duration = .milliseconds(700),
         makeRemote: @escaping (String) -> SpotifyRemoteTransport?) {
        defaults = pendingStore
        self.now = now
        self.returnGrace = returnGrace
        self.retryDelay = retryDelay
        if let id = clientID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !id.isEmpty, !id.hasPrefix("$("), id != "unconfigured" {
            self.makeRemote = { makeRemote(id) }
            remote = makeRemote(id)
        } else {
            self.makeRemote = { nil }
        }
        if let date = pendingStore?.object(forKey: Self.pendingKey) as? Date {
            if remote != nil && (0..<Self.handoffLifetime).contains(now().timeIntervalSince(date)) {
                pendingDate = date
                coldHandoff = true
                authorizationID = UUID()
                status = .authorizing
            } else {
                pendingStore?.removeObject(forKey: Self.pendingKey)
            }
        }
    }

    func connectAndPlay() {
        guard let remote, status == .idle else { return }
        let id = UUID()
        authorizationID = id
        pendingDate = now()
        defaults?.set(pendingDate, forKey: Self.pendingKey)
        coldHandoff = false
        status = .authorizing
        message = nil
        spotifyLog.notice("Authorization requested")
        // Covers an app switch that iOS never completes. Time in Spotify's consent screen is separate.
        awaitCallback(after: .seconds(20))
        remote.authorize { [weak self] opened in
            guard let self, self.authorizationID == id else { return }
            spotifyLog.notice("Spotify app switch available: \(opened, privacy: .public)")
            if !opened {
                self.clearHandoff()
                self.status = .idle
                self.message = "Install Spotify on this iPhone to connect."
            }
        }
    }

    func handleCallback(_ url: URL) -> CallbackResult {
        guard url.scheme?.lowercased() == Self.callback.scheme else { return .unrelated }
        guard url.host?.lowercased() == Self.callback.host, url.path == Self.callback.path,
              url.port == nil, url.user == nil, url.password == nil else {
            spotifyLog.notice("Spotify callback route did not match the registration")
            return .unrelated
        }
        guard let remote, let date = pendingDate, authorizationID != nil,
              (0..<Self.handoffLifetime).contains(now().timeIntervalSince(date)) else {
            if pendingDate != nil { clearHandoff(); status = .idle }
            spotifyLog.notice("Spotify callback ignored without current consent attempt")
            return .ignored
        }
        let result: CallbackResult = coldHandoff ? .restored : .handled
        clearHandoff()
        guard let access = remote.accessToken(from: url), !access.isEmpty else {
            status = .idle
            switch remote.authorizationIssue(from: url) {
            case .denied:
                spotifyLog.notice("Authorization declined")
                message = "Spotify authorization was declined. You can connect again."
            case .registration:
                spotifyLog.notice("Spotify rejected the app registration")
                message = "Spotify rejected this app registration. Check the iOS bundle ID and redirect URI in the Spotify dashboard."
            case .unsupported:
                spotifyLog.notice("Spotify does not support this authorization request")
                message = "Spotify doesn’t support this sign-in request. Update Spotify, then try again."
            case .invalidResponse:
                spotifyLog.notice("Spotify returned no access token")
                message = "Spotify didn’t return playback access. Check your Spotify sign-in and try connecting again."
            }
            return result
        }
        spotifyLog.notice("Spotify authorization received; cold handoff: \(result == .restored, privacy: .public)")
        token = access
        status = .suspended
        if foreground { reconnect() }
        return result
    }

    @discardableResult
    func handle(_ url: URL) -> Bool { handleCallback(url) != .unrelated }

    func setForeground(_ active: Bool) {
        let wasForeground = foreground
        foreground = active
        if active {
            isInstalled = UIApplication.shared.canOpenURL(URL(string: "spotify:")!)
            if status == .suspended { reconnect() }
            if status == .authorizing && (!wasForeground || coldHandoff) { awaitCallback(after: returnGrace) }
        } else {
            timer?.cancel()
            if status == .connecting || status == .connected {
                stopConnection()
                status = .suspended
            }
        }
    }

    func disconnect() {
        clearHandoff()
        stopConnection()
        token = nil
        status = .idle
        clearPlayback()
        message = nil
        spotifyLog.notice("Spotify session ended by user")
    }

    func perform(_ command: SpotifyCommand) {
        guard status == .connected else { return }
        if command == .next && !canSkipNext || command == .previous && !canSkipPrevious { return }
        message = nil
        remote?.perform(command)
    }

    private func awaitCallback(after delay: Duration) {
        guard let id = authorizationID else { return }
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.foreground, self.authorizationID == id else { return }
            self.clearHandoff()
            self.status = .idle
            self.message = "Spotify didn’t return to Texel. Try connecting again after signing in to Spotify."
            spotifyLog.notice("Authorization returned without a callback")
        }
    }

    private func clearHandoff() {
        timer?.cancel()
        timer = nil
        authorizationID = nil
        pendingDate = nil
        coldHandoff = false
        defaults?.removeObject(forKey: Self.pendingKey)
    }

    private func stopConnection() {
        artwork = nil
        connectionID = nil
        timer?.cancel()
        timer = nil
        remote?.onEvent = nil
        remote?.disconnect()
    }

    private func clearPlayback() {
        title = nil
        artist = nil
        paused = true
        canSkipNext = false
        canSkipPrevious = false
    }

    private func reconnect(canRetry: Bool = true) {
        guard let token, foreground else { return }
        guard let next = makeRemote() else {
            self.token = nil
            status = .idle
            message = "Spotify couldn’t start a connection. Try connecting again."
            return
        }
        // A previous socket may still deliver delegate callbacks after disconnect. Its
        // adapter and event handler must never act on the replacement connection.
        remote?.onEvent = nil
        let id = UUID()
        connectionID = id
        remote = next
        next.onEvent = { [weak self] event in
            guard let self, self.connectionID == id else { return }
            self.receive(event, canRetry: canRetry)
        }
        status = .connecting
        spotifyLog.notice("Connecting to Spotify App Remote; retry: \(!canRetry, privacy: .public)")
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            guard let self, self.connectionID == id, self.status == .connecting else { return }
            self.receive(.connectionFailed, canRetry: canRetry)
        }
        next.connect(token: token)
    }

    private func receive(_ event: SpotifyRemoteEvent, canRetry: Bool) {
        switch event {
        case .connected:
            guard status == .connecting, foreground else { return }
            timer?.cancel()
            timer = nil
            status = .connected
            message = nil
            spotifyLog.notice("Spotify App Remote connected")
        case .disconnected, .connectionFailed:
            let retry = canRetry && status == .connecting && foreground
            stopConnection()
            clearPlayback()
            if retry {
                timer = Task { [weak self] in
                    guard let delay = self?.retryDelay else { return }
                    do { try await Task.sleep(for: delay) } catch { return }
                    self?.reconnect(canRetry: false)
                }
            } else {
                token = nil
                status = .idle
                message = "Spotify disconnected. Start a song in Spotify, then connect again."
            }
        case let .playback(paused, next, previous, title, artist):
            guard status == .connected else { return }
            self.paused = paused
            canSkipNext = next
            canSkipPrevious = previous
            self.title = title
            self.artist = artist
            if message == Self.missingPlayback { message = nil }
        case let .artwork(image):
            if status == .connected { artwork = image }
        case .stateUnavailable:
            if status == .connected { message = Self.missingPlayback }
        case .commandFailed:
            if status == .connected { message = "Spotify couldn’t complete that action." }
        }
    }
}

#if canImport(SpotifyiOS)
@preconcurrency import SpotifyiOS

@MainActor
final class SpotifyAppRemoteTransport: NSObject, SpotifyRemoteTransport, @preconcurrency SPTAppRemoteDelegate, @preconcurrency SPTAppRemotePlayerStateDelegate {
    var onEvent: ((SpotifyRemoteEvent) -> Void)?
    private let remote: SPTAppRemote
    private var stateRevision = 0
    private var subscribed = false
    private var artworkTrack: String?
    private var artworkRevision = 0

    init(clientID: String, callback: URL) {
        let config = SPTConfiguration(clientID: clientID, redirectURL: callback)
        remote = SPTAppRemote(configuration: config, logLevel: .none)
        super.init()
        remote.delegate = self
    }

    func authorize(completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        remote.authorizeAndPlayURI("") { opened in
            Task { @MainActor in completion(opened) }
        }
    }
    func accessToken(from url: URL) -> String? {
        remote.authorizationParameters(from: url)?[SPTAppRemoteAccessTokenKey]
    }

    func authorizationIssue(from url: URL) -> SpotifyAuthorizationIssue {
        let parameters = remote.authorizationParameters(from: url)
        // Spotify can return OAuth errors in the query even when its token parser
        // handles the fragment. Compare only known codes and never log response contents.
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let code = parameters?[SPTAppRemoteErrorKey] ?? query.first { $0.name == "error" }?.value
        let description = parameters?[SPTAppRemoteErrorDescriptionKey] ?? query.first { $0.name == "error_description" }?.value
        for value in [code, description].compactMap({ $0?.lowercased() }) {
            switch value {
            case "access_denied", "user_denied", "access denied": return .denied
            case "invalid_client", "invalid_redirect_uri", "unauthorized_client", "invalid client", "invalid redirect uri": return .registration
            case "unsupported_response_type", "unsupported_grant_type", "invalid_scope": return .unsupported
            default: continue
            }
        }
        return .invalidResponse
    }

    func connect(token: String) {
        remote.connectionParameters.accessToken = token
        remote.connect()
    }
    func disconnect() {
        artworkTrack = nil
        artworkRevision += 1
        remote.playerAPI?.delegate = nil
        remote.disconnect()
        remote.connectionParameters.accessToken = nil
    }

    func perform(_ command: SpotifyCommand) {
        guard let api = remote.playerAPI else { onEvent?(.commandFailed); return }
        let result: SPTAppRemoteCallback = { [weak self] _, error in
            if let error {
                spotifyLog.notice("Spotify player command failed, SDK code \((error as NSError).code, privacy: .public)")
                self?.onEvent?(.commandFailed)
            } else if let self, !self.subscribed {
                self.requestPlayerState()
            }
        }
        switch command {
        case .play: api.resume(result)
        case .pause: api.pause(result)
        case .next: api.skip(toNext: result)
        case .previous: api.skip(toPrevious: result)
        }
    }

    func appRemoteDidEstablishConnection(_ appRemote: SPTAppRemote) {
        guard appRemote.connectionParameters.accessToken != nil else {
            appRemote.disconnect()
            return
        }
        onEvent?(.connected)
        guard let api = appRemote.playerAPI else { onEvent?(.stateUnavailable); return }
        api.delegate = self
        api.subscribe(toPlayerState: { [weak self] result, error in
            guard let self else { return }
            self.subscribed = error == nil
            if let error {
                spotifyLog.notice("Player-state subscription failed, SDK code \((error as NSError).code, privacy: .public)")
            }
            if self.stateRevision == 0, let state = result as? SPTAppRemotePlayerState {
                self.playerStateDidChange(state)
            }
        })
        requestPlayerState()
    }

    private func requestPlayerState() {
        let revision = stateRevision
        remote.playerAPI?.getPlayerState { [weak self] result, _ in
            guard let self, self.stateRevision == revision else { return }
            if let state = result as? SPTAppRemotePlayerState {
                self.playerStateDidChange(state)
            } else if revision == 0 {
                self.onEvent?(.stateUnavailable)
            }
        }
    }

    func appRemote(_ appRemote: SPTAppRemote, didDisconnectWithError error: Error?) {
        spotifyLog.notice("Spotify socket disconnected, SDK code \((error as NSError?)?.code ?? 0, privacy: .public)")
        onEvent?(.disconnected)
    }
    func appRemote(_ appRemote: SPTAppRemote, didFailConnectionAttemptWithError error: Error?) {
        spotifyLog.notice("Spotify socket connection failed, SDK code \((error as NSError?)?.code ?? 0, privacy: .public)")
        onEvent?(.connectionFailed)
    }
    func playerStateDidChange(_ state: SPTAppRemotePlayerState) {
        stateRevision += 1
        onEvent?(.playback(paused: state.isPaused, canSkipNext: state.playbackRestrictions.canSkipNext,
                           canSkipPrevious: state.playbackRestrictions.canSkipPrevious,
                           title: state.track.name, artist: state.track.artist.name))
        let track = state.track
        updateArtwork(for: track.uri.isEmpty ? track.imageIdentifier : track.uri) { finish in
            guard let api = remote.imageAPI, !track.imageIdentifier.isEmpty else { return }
            api.fetchImage(forItem: track, with: CGSize(width: 120, height: 120)) { result, _ in
                finish(result as? UIImage)
            }
        }
    }

    func updateArtwork(for track: String, fetch: (@escaping (UIImage?) -> Void) -> Void) {
        guard artworkTrack != track else { return }
        artworkTrack = track
        artworkRevision += 1
        let revision = artworkRevision
        onEvent?(.artwork(nil))
        guard !track.isEmpty else { return }
        fetch { [weak self] image in
            guard let self, self.artworkRevision == revision, let image else { return }
            self.onEvent?(.artwork(image))
        }
    }
}
#endif

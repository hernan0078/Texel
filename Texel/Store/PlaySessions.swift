import StoreKit
import UIKit

/// How long people play, used for two gentle asks after a game closes: an App Store rating after a few good sessions,
/// and one Texel Pro offer after a few hours of play. Neither ever interrupts a game.
@MainActor
final class PlaySessions {
    static let shared = PlaySessions()

    /// What to ask, if anything, once the game has closed.
    enum Ask: Equatable { case none, rating, proOffer }

    /// A session counts as good from this many seconds of play, without an error card or a crash report.
    static let goodSessionSeconds: TimeInterval = 10 * 60
    /// The rating is asked after this many good sessions, at most once per app version.
    static let goodSessionsBeforeRating = 3
    /// The Pro offer is shown once, after this much play in total.
    static let proOfferSeconds: TimeInterval = 3 * 60 * 60

    private let defaults: UserDefaults
    private var startedAt: Date?
    private var backgroundedAt: Date?
    private var pausedSeconds: TimeInterval = 0
    private var reportsAtStart = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.backgroundedAt = Date() }
        }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let since = self.backgroundedAt else { return }
                self.pausedSeconds += Date().timeIntervalSince(since)
                self.backgroundedAt = nil
            }
        }
    }

    var totalSeconds: TimeInterval { defaults.double(forKey: Keys.total) }
    var goodSessions: Int { defaults.integer(forKey: Keys.good) }

    func begin(reportCount: Int) {
        startedAt = Date()
        pausedSeconds = 0
        backgroundedAt = nil
        reportsAtStart = reportCount
    }

    /// Ends the session and says what to ask now. `reportCount` is the crash reporter's count after the game closed:
    /// a new report means the game stopped or crashed, so the session wasn't a good one.
    func end(reportCount: Int, isPro: Bool, appVersion: String? = nil, now: Date = Date()) -> Ask {
        let appVersion = appVersion ?? Self.appVersion
        guard let startedAt else { return .none }
        self.startedAt = nil
        let seconds = max(0, now.timeIntervalSince(startedAt) - pausedSeconds)
        defaults.set(totalSeconds + seconds, forKey: Keys.total)
        let good = seconds >= Self.goodSessionSeconds && reportCount == reportsAtStart
        if good { defaults.set(goodSessions + 1, forKey: Keys.good) }

        if !isPro, totalSeconds >= Self.proOfferSeconds, !defaults.bool(forKey: Keys.proOfferShown) {
            defaults.set(true, forKey: Keys.proOfferShown)
            return .proOffer
        }
        if good, goodSessions >= Self.goodSessionsBeforeRating, defaults.string(forKey: Keys.ratedVersion) != appVersion {
            defaults.set(appVersion, forKey: Keys.ratedVersion)
            return .rating
        }
        return .none
    }

    /// Asks iOS for the rating sheet. iOS decides whether it actually appears (at most three times a year).
    static func requestRating() {
        guard let scene = UIApplication.shared.connectedScenes
            .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene else { return }
        AppStore.requestReview(in: scene)
    }

    nonisolated static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private enum Keys {
        static let total = "play.totalSeconds"
        static let good = "play.goodSessions"
        static let ratedVersion = "play.ratingAskedVersion"
        static let proOfferShown = "play.proOfferShown"
    }
}

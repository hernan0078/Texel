import SwiftUI

/// What changed in this version, shown once on the first launch after an update (not on a fresh install, where there
/// is nothing to compare with). Edit `items` and `version` for each release; the App Store notes in
/// `Config/AppStoreRelease.md` say the same in more words.
enum WhatsNew {
    struct Item: Identifiable {
        let symbol: String
        let title: String
        let detail: String
        var id: String { title }
    }

    static let version = "1.0.4"

    static let items: [Item] = [
        Item(symbol: "bolt.fill", title: "Faster Switch games",
             detail: "The Switch engine is faster and steadier, and games that ask you to type now open Texel's text box."),
        Item(symbol: "arrow.down.circle.fill", title: "3DS updates and DLC",
             detail: "Add a game's update or DLC (.cia) the same way you add a game, and Texel installs it for that game."),
        Item(symbol: "checkmark.seal.fill", title: "Tested games",
             detail: "A game's page shows how it ran in our tests on each iPhone, and How does it run? lets you tell us how it runs on yours."),
        Item(symbol: "externaldrive.fill", title: "Move your 3DS saves",
             detail: "Export a 3DS game's save to Files, or import one from Checkpoint, JKSM or another emulator, in Save files."),
        Item(symbol: "book", title: "DS games held sideways",
             detail: "For Brain Age and other DS games you hold like a book, turn on Hold sideways in the game's settings."),
    ]

    private static let key = "whatsNew.lastShownVersion"

    /// True once per version for players who already used Texel. A fresh install records the version silently.
    @MainActor
    static func shouldShow(hasGames: Bool, defaults: UserDefaults = .standard, arguments: [String] = ProcessInfo.processInfo.arguments) -> Bool {
        // Device and UI test launches go straight to their game or screen.
        let testHooks = ["-openGame", "-playPath", "-importInbox", "-installSystemFile", "-forceTouchPad", "-skipWhatsNew", "-showWhatsNew"]
        if arguments.contains("-showWhatsNew") { return true }
        if arguments.contains(where: testHooks.contains) { return false }
        let shown = defaults.string(forKey: key)
        if shown == version { return false }
        if shown == nil && !hasGames {
            defaults.set(version, forKey: key)
            return false
        }
        return true
    }

    static func markShown(defaults: UserDefaults = .standard) {
        defaults.set(version, forKey: key)
    }
}

struct WhatsNewSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(String(format: "What's new in Texel %@".localized, WhatsNew.version))
                        .font(Theme.display(30))
                        .foregroundStyle(Theme.brand)
                    Text("Here's what changed in this update.")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.7))
                }
                .padding(.top, 28)

                VStack(alignment: .leading, spacing: 18) {
                    ForEach(WhatsNew.items) { item in
                        HStack(alignment: .top, spacing: 14) {
                            Image(systemName: item.symbol)
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(Theme.v)
                                .frame(width: 40, height: 40)
                                .background(Theme.v.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title.localized)
                                    .font(.system(.headline, design: .rounded))
                                    .foregroundStyle(.white)
                                Text(item.detail.localized)
                                    .font(.subheadline)
                                    .foregroundStyle(.white.opacity(0.72))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(18)
                .glassCard(cornerRadius: 22)

                WhatsNewTips()
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 12)
            .frame(maxWidth: 620, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        // The button sits in its own bar below the list, so the list scrolls up to it and never under it.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Button {
                WhatsNew.markShown()
                dismiss()
            } label: {
                Text("Continue")
                    .font(.system(.headline, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(maxWidth: 420, minHeight: 52)
                    .background(Theme.brand, in: Capsule())
            }
            .accessibilityIdentifier("whatsNew.continue")
            .padding(.horizontal, 22)
            .padding(.top, 14)
            .padding(.bottom, 10)
            .frame(maxWidth: .infinity)
            .background(Theme.graphite)
            .overlay(alignment: .top) {
                LinearGradient(colors: [Theme.graphite.opacity(0), Theme.graphite], startPoint: .top, endPoint: .bottom)
                    .frame(height: 24)
                    .offset(y: -24)
                    .allowsHitTesting(false)
            }
        }
        .background(Theme.graphite.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onDisappear { WhatsNew.markShown() }
    }
}


/// Tips, once per version under the changes: optional, never next to Texel Pro's plans (App Review read tips beside
/// the plans as subscription prices in another app), and never in the way of Continue. If the tips can't load, it
/// says so and offers Try again instead of an empty space.
private struct WhatsNewTips: View {
    @Environment(ProStore.self) private var store
    /// The thank-you (or a problem) shows only for a tip bought here, not for an older purchase's message.
    @State private var triedHere = false
    @State private var reloading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "heart.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Theme.rose)
                    .frame(width: 40, height: 40)
                    .background(Theme.rose.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text("Enjoying Texel?")
                        .font(.system(.headline, design: .rounded))
                        .foregroundStyle(.white)
                    Text("Tips help keep Texel improving. They don't unlock anything.")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.72))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if store.tips.isEmpty {
                HStack {
                    if store.didLoad && !reloading {
                        Text("Tips aren't available right now.").font(.footnote).foregroundStyle(.white.opacity(0.7))
                        Spacer()
                        Button("Try again") {
                            reloading = true
                            Task {
                                await store.loadProducts()
                                reloading = false
                            }
                        }
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.v)
                    } else {
                        ProgressView().tint(.white)
                        Text("Loading").font(.footnote).foregroundStyle(.white.opacity(0.7))
                    }
                }
                .frame(minHeight: 44)
            } else {
                HStack(spacing: 10) {
                    ForEach(store.tips, id: \.id) { tip in
                        Button {
                            triedHere = true
                            Task { await store.purchase(tip) }
                        } label: {
                            VStack(spacing: 4) {
                                Text(tip.displayName)
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.75))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.7)
                                if store.purchasing == tip.id {
                                    ProgressView().tint(.white)
                                } else {
                                    Text(tip.displayPrice)
                                        .font(.system(.headline, design: .rounded))
                                        .foregroundStyle(.white)
                                        .monospacedDigit()
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 58)
                            .background(Theme.v.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.v.opacity(0.35)))
                        }
                        .buttonStyle(.plain)
                        .disabled(store.purchasing != nil)
                        .accessibilityLabel("\(tip.displayName), \(tip.displayPrice)")
                    }
                }
            }
            if triedHere, let message = store.message {
                Text(message.localized)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.v)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18)
        .glassCard(cornerRadius: 22)
        .accessibilityIdentifier("whatsNew.tips")
    }
}

import SwiftUI

/// The welcome tour: shown once to people who install Texel for the first time (never after an update, where What's
/// New says what changed instead), and again from Settings › Welcome tour.
enum Onboarding {
    private static let doneKey = "onboarding.done"

    /// True on a first launch with an empty library. Call it before `WhatsNew.shouldShow`, which records a version
    /// silently on a fresh install: a recorded version is how this tells a returning player from a new one.
    @MainActor
    static func shouldShow(hasGames: Bool, defaults: UserDefaults = .standard, arguments: [String] = ProcessInfo.processInfo.arguments) -> Bool {
        if arguments.contains("-showOnboarding") { return true }
        // Device and UI test launches go straight to their game or screen.
        let testHooks = ["-openGame", "-playPath", "-importInbox", "-installSystemFile", "-forceTouchPad", "-skipWhatsNew", "-showWhatsNew",
                         "-skipOnboarding"]
        if arguments.contains(where: testHooks.contains) { return false }
        if defaults.bool(forKey: doneKey) { return false }
        // Someone who used Texel before the tour existed: games in the library, or What's New already shown.
        if hasGames || defaults.string(forKey: "whatsNew.lastShownVersion") != nil {
            markDone(defaults: defaults)
            return false
        }
        return true
    }

    static func markDone(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: doneKey)
    }
}

struct OnboardingView: View {
    /// Called when the tour closes; true when the player chose to add games straight away.
    var finished: (_ addGames: Bool) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @State private var page = 0
    /// The iPhone Duo's fold, in the tour's coordinates; nil on other devices and on the Duo's cover screen.
    @State private var fold: CGRect?
    @State private var partiallyOpen = false
    /// A big screen (iPad, the open iPhone Duo): larger type, so the pages don't look sparse.
    @State private var big = false

    private enum Page: Int, CaseIterable { case welcome, yourGames, addGames, play, speed, extras }

    /// Held sideways, the Duo's fold runs top to bottom like a book's spine: the heading goes on its left and the
    /// details on its right, so no line of text crosses it.
    private func spine(in size: CGSize) -> CGRect? {
        guard let fold, fold.height > fold.width, size.width > size.height else { return nil }
        return fold
    }

    var body: some View {
        GeometryReader { root in
            let spine = spine(in: root.size)
            ZStack {
                AuroraBackground().ignoresSafeArea()
                if page == 0 {
                    TexelDrift().ignoresSafeArea().transition(.opacity)
                }
                TabView(selection: $page) {
                    ForEach(Page.allCases, id: \.self) { item in
                        pageView(item, spine: spine).tag(item.rawValue)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                // Behind the buttons, edge to edge (the Duo's cover screen has a strip beside its camera).
                VStack(spacing: 0) {
                    Spacer()
                    LinearGradient(stops: [.init(color: Theme.graphite.opacity(0), location: 0), .init(color: Theme.graphite, location: 0.22)],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: (isLast ? 200 : 146) + (big ? 34 : 0))
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }
            .overlay(alignment: .topTrailing) {
                if page < Page.allCases.count - 1 {
                    Button("Skip") { close(addGames: false) }
                        .font(.system(big ? .title2 : .body, design: .rounded).weight(.semibold))
                        .foregroundStyle(.white.opacity(0.8))
                        .padding(.horizontal, 16).frame(minHeight: 44)
                        .background(.white.opacity(0.1), in: Capsule())
                        .padding(.trailing, 18).padding(.top, 10)
                        .accessibilityIdentifier("onboarding.skip")
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar(leading: spine.map { $0.maxX } ?? 0) }
            // Read on every update: the Duo reports its fold a moment after the tour appears.
            .onChange(of: Measure(fold: Self.fold(in: root), size: root.size), initial: true) { _, value in
                fold = value.fold
                big = min(value.size.width, value.size.height) >= 600
            }
        }
        .observeDuoHinge { _, partial in partiallyOpen = partial }
        .preferredColorScheme(.dark)
        .animation(.easeInOut(duration: 0.25), value: page)
    }

    private struct Measure: Equatable {
        let fold: CGRect?
        let size: CGSize
    }

    private static func fold(in geo: GeometryProxy) -> CGRect? {
        if #available(iOS 27.1, *) {
            return geo.reservedRegions(kind: .division, options: .includeInactive).first?.frame
        }
        return nil
    }

    @ViewBuilder
    private func pageView(_ item: Page, spine: CGRect?) -> some View {
        if let spine {
            GeometryReader { geo in
                HStack(spacing: 0) {
                    column { lead(item) }.frame(width: max(0, spine.minX))
                    Color.clear.frame(width: spine.width)
                    column { detail(item) }.frame(width: max(0, geo.size.width - spine.maxX))
                }
            }
        } else if let fold, partiallyOpen, fold.width > fold.height {
            // Half open upright, like a laptop: the heading above the fold, the details and buttons below it.
            GeometryReader { geo in
                VStack(spacing: 0) {
                    column { lead(item) }.frame(height: max(0, fold.minY))
                    Color.clear.frame(height: fold.height)
                    column(top: 12) { detail(item) }.frame(height: max(0, geo.size.height - fold.maxY))
                }
            }
        } else {
            column { VStack(alignment: .leading, spacing: big ? 26 : 18) { lead(item); detail(item) } }
        }
    }

    /// Centred on its space when it fits; scrolls on small screens and with large text.
    private func column<Content: View>(top: CGFloat = 64, @ViewBuilder _ content: () -> Content) -> some View {
        let body = content()
        return GeometryReader { geo in
            ScrollView {
                body
                    .padding(.horizontal, 24)
                    .padding(.top, top)
                    .padding(.bottom, 24)
                    .frame(maxWidth: big ? 780 : 600, alignment: .leading)
                    .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var isLast: Bool { page == Page.allCases.count - 1 }

    private func bottomBar(leading: CGFloat) -> some View {
        VStack(spacing: 14) {
            HStack(spacing: 7) {
                ForEach(Page.allCases, id: \.self) { item in
                    Capsule()
                        .fill(item.rawValue == page ? AnyShapeStyle(Theme.brand) : AnyShapeStyle(.white.opacity(0.25)))
                        .frame(width: item.rawValue == page ? 22 : 7, height: 7)
                }
            }
            .accessibilityElement()
            .accessibilityLabel(String(format: "Page %lld of %lld".localized, page + 1, Page.allCases.count))
            if isLast {
                VStack(spacing: 10) {
                    primaryButton("Add games") { close(addGames: true) }
                        .accessibilityIdentifier("onboarding.addGames")
                    Button("Start playing") { close(addGames: false) }
                        .font(.system(big ? .title2 : .headline, design: .rounded).weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("onboarding.done")
                }
            } else {
                primaryButton(page == 0 ? "Get started" : "Continue") { page += 1 }
                    .accessibilityIdentifier("onboarding.next")
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 12)
        .padding(.bottom, 10)
        // Held sideways on the Duo, the buttons stay right of the fold, under the details.
        .padding(.leading, leading)
        .frame(maxWidth: .infinity)
    }

    private func primaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title.localized)
                .font(.system(big ? .title2 : .headline, design: .rounded).weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: big ? 520 : 420, minHeight: big ? 64 : 52)
                .background(Theme.brand, in: Capsule())
        }
        .frame(maxWidth: .infinity)
    }

    private func close(addGames: Bool) {
        Onboarding.markDone()
        dismiss()
        finished(addGames)
    }

    // MARK: Pages

    /// The page's picture and heading.
    @ViewBuilder
    private func lead(_ item: Page) -> some View {
        switch item {
        case .welcome:
            VStack(alignment: .leading, spacing: 18) {
                // Smaller on the Duo, where the heading shares half the screen with it.
                WelcomeLogo(size: fold != nil ? 150 : (big ? 250 : 180))
                    .frame(maxWidth: .infinity)
                heading("Welcome to Texel", "Play the games you own from 18 consoles, from the NES to the Nintendo Switch, with touch controls shaped like each console or any controller you have.")
                    .modifier(RiseIn(delay: 0.75))
            }
        case .yourGames:
            leadStack("opticaldisc.fill", "Your games, your copies", "Texel doesn't include or download games. Make copies of the discs and cartridges you own, and Texel plays them.")
        case .addGames:
            leadStack("plus.circle.fill", "How to add games", "It takes a minute the first time.")
        case .play:
            leadStack("gamecontroller.fill", "Play your way", "Every console comes with its own controls.")
        case .speed:
            leadStack("speedometer", "What to expect", "App Store apps can't generate code while they run, so Texel interprets every console instead. That's slower than emulators on a computer.")
        case .extras:
            leadStack("sparkles", "Easy to miss", "A few things Texel does that you might not find on your own.")
        }
    }

    /// The page's cards and notes.
    @ViewBuilder
    private func detail(_ item: Page) -> some View {
        switch item {
        case .welcome:
            ConsoleMarquee(big: big)
                .modifier(RiseIn(delay: 1.0))
        case .yourGames:
            card {
                row("checkmark.circle.fill", "Most consoles need nothing else", "Copy the game, add it, play.")
                row("key.fill", "A few need files from your console", "Switch games need your console's keys, and PS2 games need its BIOS. Settings › System files shows what each console needs.")
            }
        case .addGames:
            VStack(alignment: .leading, spacing: 18) {
                card {
                    step(1, "Put the game files in Files", "On this device or in iCloud Drive. ZIP and 7z archives work too.")
                    step(2, "Tap + in the library", "Choose Add games and pick one or more files.")
                    step(3, "Texel does the rest", "Each game goes under its console, with its cover art.")
                }
                note("You can also open a game file with Texel from Files, Safari or AirDrop.")
            }
        case .play:
            card {
                row("hand.tap.fill", "Touch controls", "Shaped like each console, or a full-screen overlay you can rearrange and resize.")
                row("gamecontroller", "Controllers", "PlayStation, Xbox, Switch and other controllers connect in Bluetooth settings, and Texel switches to them on its own.")
                row("line.3.horizontal.circle.fill", "The MENU button", "Pauses the game: saves, rewind, the game's settings and more.")
                if fold != nil {
                    row("rectangle.split.1x2.fill", "Half-close your iPhone Duo", "The game stays above the fold and the controls move below it.")
                } else if UIDevice.current.userInterfaceIdiom == .pad {
                    row("rectangle.split.2x1.fill", "Beside another app", "On iPad, play in Split View or Stage Manager next to a guide or a chat.")
                }
            }
        case .speed:
            VStack(alignment: .leading, spacing: 18) {
                card {
                    row("checkmark.seal.fill", "Most consoles run at full speed", "From the NES to the GameCube, Wii and 3DS, on recent iPhones.")
                    row("flame.fill", "PS2, Wii U and Switch are the hardest", "Many games play well; the heaviest ones can run below full speed.")
                }
                card {
                    row("exclamationmark.triangle.fill", "Nintendo Switch", "2D and lighter games run best. Big 3D games can run slowly, and some don't start yet. Each game's page shows how it ran in our tests, and How does it run for you? lets you tell us.")
                }
                note("Newer iPhones run games faster, and a hot iPhone slows down. Texel gets faster with each update.")
            }
        case .extras:
            card {
                row("light.max", "Ambient glow", "The game's colours glow around the picture. Switch it in the MENU.")
                row("clock.arrow.circlepath", "Rewind", "Go back a few seconds, or pick a moment on the timeline (Texel Pro).")
                row("character.bubble", "Translate game text", "A game's text in your language, over the picture.")
                row("tv", "Play on a TV", "By cable or AirPlay, with this device as the controller.")
                row("icloud", "Cloud Sync", "Your saves on all your devices.")
            }
        }
    }

    private func leadStack(_ symbolName: String, _ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            symbol(symbolName)
            heading(title, text)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text.localized)
            .font(big ? .title3 : .subheadline)
            .foregroundStyle(.white.opacity(0.7))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: big ? 42 : 30, weight: .semibold))
            .foregroundStyle(Theme.brand)
            .frame(width: big ? 88 : 64, height: big ? 88 : 64)
            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: big ? 22 : 18, style: .continuous))
            .accessibilityHidden(true)
    }

    private func heading(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.localized)
                .font(Theme.display(big ? 52 : 32))
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(detail.localized)
                .font(big ? .title2 : .body)
                .foregroundStyle(.white.opacity(0.78))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: big ? 22 : 16) { content() }
            .padding(big ? 24 : 18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard(cornerRadius: 22)
    }

    private func row(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: big ? 25 : 18, weight: .semibold))
                .foregroundStyle(Theme.v)
                .frame(width: big ? 52 : 36, height: big ? 52 : 36)
                .background(Theme.v.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title.localized).font(.system(big ? .title2 : .headline, design: .rounded).weight(.semibold)).foregroundStyle(.white)
                Text(detail.localized).font(big ? .title3 : .subheadline).foregroundStyle(.white.opacity(0.72))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func step(_ number: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Text("\(number)")
                .font(Theme.display(big ? 23 : 17))
                .foregroundStyle(.white)
                .frame(width: big ? 52 : 36, height: big ? 52 : 36)
                .background(Theme.brand, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title.localized).font(.system(big ? .title2 : .headline, design: .rounded).weight(.semibold)).foregroundStyle(.white)
                Text(detail.localized).font(big ? .title3 : .subheadline).foregroundStyle(.white.opacity(0.72))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

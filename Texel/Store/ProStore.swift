import Observation
import StoreKit

/// What Texel Pro adds. Each case is something that exists in the app today.
enum ProFeature: String, CaseIterable, Identifiable {
    case rewind, fastForward, saveStates, skins, mapping, touchLayout

    var id: String { rawValue }

    var title: String {
        switch self {
        case .rewind: "Rewind & automatic saves"
        case .fastForward: "Fast forward"
        case .saveStates: "Save states"
        case .skins: "Controller skins"
        case .mapping: "Controller mapping"
        case .touchLayout: "Touch layouts"
        }
    }

    var symbol: String {
        switch self {
        case .rewind: "clock.arrow.circlepath"
        case .fastForward: "forward.fill"
        case .saveStates: "square.and.arrow.down"
        case .skins: "paintpalette.fill"
        case .mapping: "gamecontroller.fill"
        case .touchLayout: "hand.draw.fill"
        }
    }

    var free: String {
        switch self {
        case .rewind: "3 automatic saves, every 5 minutes"
        case .fastForward: "Up to 2×"
        case .saveStates: String(format: "%lld per game".localized, ProStore.freeSaveSlots)
        case .skins: "Original and Texel skins, plus imports"
        case .mapping: "1 profile per console"
        case .touchLayout: "1 layout per console"
        }
    }

    var pro: String {
        switch self {
        case .rewind: "Scrub back through recent gameplay on supported systems. Keep up to 40 automatic saves."
        case .fastForward: "Play at up to 4× speed."
        case .saveStates: "Keep unlimited manual save slots for each game."
        case .skins: "Play with the Midnight, Clear and Sorbet finishes."
        case .mapping: "Create unlimited profiles and assign them per game."
        case .touchLayout: "Give each game its own on-screen button layout."
        }
    }
}

/// Purchases and entitlement for Texel Pro, plus the tip jar. Uses StoreKit 2.
@Observable
final class ProStore {
    static let monthlyID = "app.texel.emulator.pro.monthly"
    static let lifetimeID = "app.texel.emulator.pro.lifetime"
    static let tipIDs = ["app.texel.emulator.tip.small", "app.texel.emulator.tip.medium", "app.texel.emulator.tip.large"]
    static let freeSaveSlots = 3

    static let termsURL = URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!
    /// Set this to the published privacy policy before the app is submitted. The paywall shows the link once it exists.
    static var privacyURL: URL? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "TexelPrivacyPolicyURL") as? String,
              let url = URL(string: value), url.scheme == "https", url.host != nil else { return nil }
        return url
    }

    private var hasPurchasedPro = false
    #if DEBUG && TEXEL_PRO_PREVIEW
    var previewUnlock = UserDefaults.standard.object(forKey: "texel.previewUnlock") as? Bool ?? true {
        didSet { UserDefaults.standard.set(previewUnlock, forKey: "texel.previewUnlock") }
    }
    #endif

    var isPro: Bool {
        #if DEBUG && TEXEL_PRO_PREVIEW
        hasPurchasedPro || previewUnlock || debugUnlock
        #elseif DEBUG
        hasPurchasedPro || debugUnlock
        #else
        hasPurchasedPro
        #endif
    }
    private(set) var products: [String: Product] = [:]
    private(set) var didLoad = false
    private(set) var purchasing: String?
    var message: String?

    @ObservationIgnored private var updates: Task<Void, Never>?
    #if DEBUG
    @ObservationIgnored private let debugUnlock = ProcessInfo.processInfo.arguments.contains("-unlockPro")
    #endif

    var monthly: Product? { products[Self.monthlyID] }
    var lifetime: Product? { products[Self.lifetimeID] }
    var tips: [Product] { Self.tipIDs.compactMap { products[$0] } }

    func start() {
        guard updates == nil else { return }
        updates = Task { [weak self] in
            for await result in Transaction.updates {
                if case .verified(let transaction) = result {
                    await transaction.finish()
                    await self?.refresh()
                }
            }
        }
        Task {
            await loadProducts()
            await refresh()
        }
    }

    @MainActor
    func loadProducts() async {
        let ids = [Self.monthlyID, Self.lifetimeID] + Self.tipIDs
        let loaded = (try? await Product.products(for: ids)) ?? []
        products = Dictionary(uniqueKeysWithValues: loaded.map { ($0.id, $0) })
        didLoad = true
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-logStoreKit") {
            let report = "Texel StoreKit: \(loaded.count) of \(ids.count) products, Pro active: \(isPro). " +
                loaded.map(\.id).sorted().joined(separator: ", ")
            let url = URL.cachesDirectory.appending(path: "TexelStoreKitTest.txt")
            try? report.write(to: url, atomically: true, encoding: .utf8)
            FileHandle.standardOutput.write(Data((report + "\n").utf8))
        }
        #endif
    }

    /// Pro is on while a verified, unrevoked lifetime purchase or active subscription exists.
    @MainActor
    func refresh() async {
        var entitled = false
        for await result in Transaction.currentEntitlements {
            if case .verified(let transaction) = result,
               [Self.monthlyID, Self.lifetimeID].contains(transaction.productID),
               transaction.revocationDate == nil {
                entitled = true
            }
        }
        hasPurchasedPro = entitled
    }

    @MainActor
    func purchase(_ product: Product) async {
        guard purchasing == nil else { return }
        purchasing = product.id
        defer { purchasing = nil }
        do {
            switch try await product.purchase() {
            case .success(let verification):
                if case .verified(let transaction) = verification {
                    await transaction.finish()
                    await refresh()
                    message = Self.tipIDs.contains(product.id) ? "Thank you for the tip." : "Texel Pro is unlocked."
                } else {
                    message = "The purchase couldn't be verified. You have not been charged twice; try Restore Purchases."
                }
            case .pending:
                message = "The purchase is waiting for approval."
            case .userCancelled:
                break
            @unknown default:
                break
            }
        } catch {
            message = String(format: "The purchase didn't go through: %@".localized, error.localizedDescription)
        }
    }

    @MainActor
    func restore() async {
        do {
            try await AppStore.sync()
            await refresh()
            message = hasPurchasedPro ? "Texel Pro is restored." : "No Texel Pro purchase was found for this Apple Account."
        } catch {
            message = "Purchases couldn’t be restored. Please try again."
        }
    }
}

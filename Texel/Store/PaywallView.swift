import StoreKit
import SwiftUI

struct PaywallView: View {
    var highlight: ProFeature?
    @Environment(ProStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .largeTitle) private var titleSize: CGFloat = 48
    @State private var selectedPlan = Plan.yearly
    @State private var compareFree = false
    @State private var reloading = false
    @State private var restoring = false

    private enum Plan: String, CaseIterable {
        case yearly = "Yearly"
        case monthly = "Monthly"
        case lifetime = "Lifetime"
    }

    private func payment(for plan: Plan) -> String {
        switch plan {
        case .yearly: store.trialLength.map { String(format: "%@, then yearly".localized, $0) } ?? "Renews yearly".localized
        case .monthly: "Renews monthly".localized
        case .lifetime: "One-time purchase".localized
        }
    }

    private var features: [ProFeature] {
        guard let highlight else { return ProFeature.allCases }
        return [highlight] + ProFeature.allCases.filter { $0 != highlight }
    }

    private func product(for plan: Plan) -> Product? {
        switch plan {
        case .yearly: store.yearly
        case .monthly: store.monthly
        case .lifetime: store.lifetime
        }
    }

    private var availablePlan: Plan {
        if product(for: selectedPlan) != nil { return selectedPlan }
        return Plan.allCases.first { product(for: $0) != nil } ?? selectedPlan
    }

    private var busy: Bool { store.purchasing != nil || restoring || reloading }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            LinearGradient(colors: [Color(hex: 0x22203F), Color(hex: 0x111522), Theme.graphite],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    hero
                    if !store.isPro {
                        plans
                        // At accessibility sizes the bar would cover most of the screen, so it scrolls with the rest.
                        if typeSize.isAccessibilitySize { purchaseBar }
                    }
                    if let message = store.message {
                        Text(message.localized)
                            .font(.callout)
                            .foregroundStyle(Theme.wafer)
                            .accessibilityIdentifier("purchaseStatus")
                    }
                    RewindDemo()
                    benefits
                    if store.isPro { purchaseLinks }
                }
                .frame(maxWidth: columnWidth, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 28)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
            // The purchase button stays on screen with Restore, Terms and Privacy on one line beside it, so the
            // features start right under the plans.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !store.isPro && !typeSize.isAccessibilitySize {
                    purchaseBar
                        .frame(maxWidth: columnWidth)
                        .padding(.horizontal, 24)
                        .padding(.top, 12)
                        .padding(.bottom, 4)
                        .frame(maxWidth: .infinity)
                        .background {
                            Rectangle().fill(Color(hex: 0x0C0F1A).opacity(0.86)).background(.ultraThinMaterial)
                                .overlay(alignment: .top) { Divider().overlay(.white.opacity(0.08)) }
                                .ignoresSafeArea()
                        }
                }
            }
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 34, height: 34)
                    .background(.ultraThinMaterial, in: Circle())
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            .padding(8)
        }
        .foregroundStyle(Theme.wafer)
        .preferredColorScheme(.dark)
        .onAppear { store.message = nil }
        // On a Mac the paywall fills the Texel window, with a wider column.
        .fillsWindowOnMac()
    }

    /// The content column: phone width, wider when the paywall fills a Mac window.
    private var columnWidth: CGFloat { MacSupport.isMac ? 720 : 520 }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 4) {
                VStack(alignment: .leading, spacing: -7) {
                    Text("Texel")
                    Text("Pro").foregroundStyle(Theme.v)
                }
                .font(.system(size: titleSize, weight: .bold, design: .rounded))
                .tracking(-1.8)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Texel Pro")
                .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if !typeSize.isAccessibilitySize {
                    TexelMark()
                        .frame(width: 126, height: 126)
                        .shadow(color: Theme.v.opacity(0.16), radius: 14, y: 4)
                        .background { isometricGrid }
                        .padding(.trailing, 21)
                }
            }
            if store.isPro {
                Label("Pro is active", systemImage: "checkmark.circle.fill")
                    .font(.headline)
                    .foregroundStyle(Theme.v)
            } else {
                Text("Rewind gameplay, keep more saves, and set up your controls for each game.")
                    .font(.body)
                    .foregroundStyle(Theme.wafer.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
            }
            macNote
        }
    }

    /// The Mac version is coming with the same purchase: one more reason to buy, and an answer players keep asking for.
    private var macNote: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "macbook.and.iphone")
                .font(.body.weight(.medium))
                .foregroundStyle(Theme.v)
                .accessibilityHidden(true)
            Text("Texel for Mac is on its way, and Pro includes it: one purchase for iPhone, iPad and Mac, with your saves in sync.")
                .font(.subheadline)
                .foregroundStyle(Theme.wafer.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The grid follows the same isometric axes as the five tiles in the app icon.
    private var isometricGrid: some View {
        Canvas { context, size in
            var lines = Path()
            for x in stride(from: -size.width * 2, through: size.width * 3, by: 23) {
                for slope: CGFloat in [-0.67, 0.67] {
                    lines.move(to: CGPoint(x: x, y: size.height))
                    lines.addLine(to: CGPoint(x: x + size.height / slope, y: 0))
                }
            }
            context.stroke(lines, with: .color(Theme.v.opacity(0.26)), lineWidth: 0.7)
        }
        .mask(RadialGradient(colors: [.white, .clear], center: .center, startRadius: 16, endRadius: 108))
        .padding(-23)
        .accessibilityHidden(true)
    }

    private var plans: some View {
        VStack(alignment: .leading, spacing: 12) {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
            layout {
                ForEach(Plan.allCases, id: \.self) { plan in
                    planChoice(plan)
                }
            }
            priceNotes
        }
    }

    /// The purchase button, the renewal note when Monthly is chosen, and the links Apple asks for next to it.
    private var purchaseBar: some View {
        VStack(spacing: 6) {
            if let renewal {
                Text(renewal)
                    .font(.caption).foregroundStyle(Theme.wafer.opacity(0.7))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let product = product(for: availablePlan) {
                Button {
                    Task { await store.purchase(product) }
                } label: { purchaseLabel }
                .buttonStyle(.plain)
                .disabled(busy)
                .accessibilityHint(purchaseHint(product))
            } else if Self.layoutPreview {
                purchaseLabel
            }
            purchaseLinks
        }
    }

    private var purchaseLabel: some View {
        HStack(spacing: 8) {
            if store.purchasing != nil { ProgressView().tint(Theme.graphite) }
            Text(purchaseTitle)
                .font(.headline)
            Image(systemName: "arrow.right").font(.body.weight(.semibold))
        }
        .foregroundStyle(Theme.graphite)
        .frame(maxWidth: .infinity, minHeight: 52)
        .background(Theme.v, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
    }

    private var purchaseTitle: String {
        switch availablePlan {
        case .yearly: store.trialLength != nil ? "Start free trial".localized : "Subscribe yearly".localized
        case .monthly: "Subscribe monthly".localized
        case .lifetime: "Unlock Lifetime".localized
        }
    }

    /// What a subscription costs after the free days and how to cancel it, next to the button (App Review 3.1.2).
    private var renewal: String? {
        switch availablePlan {
        case .yearly:
            let price = store.yearly?.displayPrice ?? ""
            if let trial = store.trialLength {
                return String(format: "%@, then %@ a year. Renews automatically until you cancel. Cancel in your Apple Account subscription settings at least 24 hours before the trial or the year ends.".localized, trial, price)
            }
            return String(format: "%@ a year. Renews automatically. Cancel in your Apple Account subscription settings at least 24 hours before the year ends.".localized, price)
        case .monthly:
            return "Monthly renews automatically. Cancel in your Apple Account subscription settings at least 24 hours before the period ends.".localized
        case .lifetime:
            return nil
        }
    }

    private func purchaseHint(_ product: Product) -> String {
        switch availablePlan {
        case .yearly:
            if let trial = store.trialLength {
                return String(format: "Starts Texel Pro Yearly: %@, then %@ a year.".localized, trial, product.displayPrice)
            }
            return String(format: "Buy Texel Pro Yearly for %@ a year.".localized, product.displayPrice)
        case .monthly: return String(format: "Buy Texel Pro Monthly for %@ a month.".localized, product.displayPrice)
        case .lifetime: return String(format: "Buy Texel Pro Lifetime for %@.".localized, product.displayPrice)
        }
    }

    /// Test hook: `-paywallLayout` draws the purchase button without products (simulator runs have no StoreKit).
    #if DEBUG
    private static let layoutPreview = ProcessInfo.processInfo.arguments.contains("-paywallLayout")
    #else
    private static let layoutPreview = false
    #endif

    private var priceNotes: some View {
        Group {
            if store.didLoad && Plan.allCases.contains(where: { product(for: $0) == nil }) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Some prices are unavailable from the App Store.").font(.footnote)
                    Button("Reload prices") {
                        Task {
                            reloading = true
                            await store.loadProducts()
                            reloading = false
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.v)
                    .frame(minHeight: 44)
                    .disabled(busy)
                }
            }
        }
    }

    private func planChoice(_ plan: Plan) -> some View {
        let product = product(for: plan)
        let selected = product != nil && availablePlan == plan
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return Button { selectedPlan = plan } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    // Three plans share the width: names stay on one line ("Monthly", not "Month-ly").
                    Text(plan.rawValue.localized).font(.subheadline.weight(.semibold))
                        .lineLimit(1).minimumScaleFactor(0.7)
                    Spacer(minLength: 2)
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? Theme.v : .white.opacity(0.35))
                        .accessibilityHidden(true)
                }
                if let product {
                    Text(product.displayPrice)
                        .font(.title2.weight(.bold).monospacedDigit())
                } else if !store.didLoad || reloading {
                    ProgressView().controlSize(.small).accessibilityLabel("Loading price")
                } else {
                    Text("Unavailable").font(.subheadline)
                }
                Text(payment(for: plan)).font(.footnote).foregroundStyle(Theme.wafer.opacity(0.75))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(14)
            .background(shape.fill(selected ? Theme.v.opacity(0.09) : .white.opacity(0.035)))
            .overlay { shape.strokeBorder(selected ? Theme.v : .white.opacity(0.17), lineWidth: selected ? 1.7 : 1) }
        }
        .buttonStyle(.plain)
        .disabled(product == nil || busy)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("plan-\(plan.rawValue)")
    }

    private var benefits: some View {
        VStack(alignment: .leading, spacing: 0) {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
            layout {
                Text("Pro features")
                    .font(.title2.weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                if !typeSize.isAccessibilitySize { Spacer() }
                Button(compareFree ? "Hide comparison" : "Compare Free") { compareFree.toggle() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.v)
                    .frame(minHeight: 44)
            }
            ForEach(features) { feature in
                Divider().overlay(.white.opacity(0.09))
                HStack(alignment: .top, spacing: 13) {
                    Image(systemName: feature.symbol)
                        .font(.body.weight(.medium))
                        .foregroundStyle(feature == highlight ? Theme.v : Color(hex: 0xB3B1F4))
                        .frame(width: 24, height: 24)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(feature.title.localized).font(.headline)
                        Text(feature.pro.localized).font(.subheadline).foregroundStyle(Theme.wafer.opacity(0.76))
                        if compareFree {
                            Text("Free · \(feature.free.localized)").font(.footnote).foregroundStyle(Theme.v)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 12)
                .accessibilityElement(children: .combine)
            }
            if compareFree {
                Text("Every system, game import, cover art and controller support are included with Free.")
                    .font(.footnote).foregroundStyle(Theme.wafer.opacity(0.75))
                    .padding(.top, 8)
            }
        }
    }

    private var purchaseLinks: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) { links(short: false) }.font(.footnote.weight(.semibold))
            HStack(spacing: 0) { links(short: false) }.font(.caption.weight(.semibold))
            HStack(spacing: 0) { links(short: true) }.font(.caption.weight(.semibold))
            VStack(alignment: .leading, spacing: 0) { links(short: false) }.font(.footnote.weight(.semibold))
        }
        .frame(maxWidth: .infinity)
        .tint(Theme.v)
    }

    private var dot: some View {
        Text("·").foregroundStyle(Theme.wafer.opacity(0.4)).padding(.horizontal, 7).accessibilityHidden(true)
    }

    @ViewBuilder private func links(short: Bool) -> some View {
        if !store.isPro {
            Button {
                Task {
                    restoring = true
                    await store.restore()
                    restoring = false
                }
            } label: {
                HStack {
                    if restoring { ProgressView().controlSize(.small) }
                    Text(short ? "Restore" : "Restore Purchases")
                }
                .frame(minHeight: 44)
            }
            .disabled(busy)
            .accessibilityLabel("Restore Purchases")
            dot
        }
        Link("Terms of Use", destination: ProStore.termsURL).frame(minHeight: 44)
        if let privacy = ProStore.privacyURL {
            dot
            Link(short ? "Privacy" : "Privacy Policy", destination: privacy)
                .frame(minHeight: 44)
                .accessibilityLabel("Privacy Policy")
        }
    }
}

/// Three optional tips, shown in Settings. They unlock nothing.
struct TipJarSection: View {
    @Environment(ProStore.self) private var store

    var body: some View {
        Section {
            if store.tips.isEmpty {
                Text(store.didLoad ? "Tips aren't available right now." : "Loading")
                    .foregroundStyle(.secondary)
            }
            ForEach(store.tips, id: \.id) { tip in
                Button {
                    Task { await store.purchase(tip) }
                } label: {
                    HStack {
                        Text(tip.displayName)
                        Spacer()
                        if store.purchasing == tip.id { ProgressView() } else { Text(tip.displayPrice).foregroundStyle(.secondary) }
                    }
                }
                .disabled(store.purchasing != nil)
            }
            if let message = store.message { Text(message.localized).font(.footnote).foregroundStyle(.secondary) }
        } header: {
            Text("Tip jar")
        } footer: {
            Text("Tips support development. They don't unlock anything.")
        }
    }
}

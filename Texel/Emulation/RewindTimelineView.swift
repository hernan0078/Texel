import SwiftUI

/// The rewind timeline: every automatic and manual save for this game laid out in time order, ending at "now".
/// Move left to go back, then play from that moment or test it while keeping your place.
struct RewindTimelineView: View {
    let session: EmulatorSession
    let game: Game
    @Binding var interval: Int
    let isPro: Bool
    /// Opens the Pro screen, for the parts of the timeline that are Pro.
    let onUpgrade: () -> Void
    /// Closes the timeline and resumes the game, optionally showing a short notice.
    let onResume: (String?) -> Void

    @Environment(ControllerManager.self) private var pad
    @State private var moments: [Moment] = []
    @State private var selection = 0

    static let intervals = [0, 10, 30, 60, 120]
    /// Automatic saves kept per game before the oldest is dropped.
    static let autoLimit = 40
    /// Without Pro: a fixed pace and a short history.
    static let freeInterval = 300
    static let freeAutoLimit = 3

    struct Moment: Identifiable {
        let id: String
        let date: Date
        let image: UIImage?
        let slot: SaveSlot?
        var isManual: Bool { slot?.kind == .manual }
        var isCurrent: Bool { slot == nil }
    }

    private var selected: Moment? { moments.indices.contains(selection) ? moments[selection] : nil }

    var body: some View {
        ZStack {
            // The selected moment fills the background so you can see where you would land.
            Color.black.ignoresSafeArea()
            if let image = selected?.image {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .opacity(0.42)
                    .blur(radius: 2)
                    .ignoresSafeArea()
            }
            LinearGradient(colors: [.black.opacity(0.75), .black.opacity(0.35), .black.opacity(0.8)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 8)
                strip
                if moments.count > 1 {
                    Slider(value: Binding(get: { Double(selection) }, set: { selection = Int($0.rounded()) }),
                           in: 0...Double(moments.count - 1), step: 1)
                        .tint(Theme.brand)
                        .frame(maxWidth: 420)
                        .padding(.horizontal, 24)
                        .accessibilityLabel("Scrub saved moments")
                        .accessibilityValue(selected?.isCurrent == true ? "Now".localized : selected?.date.formatted() ?? "")
                }
                Spacer(minLength: 8)
                bottomBar
            }
            .padding(.vertical, 10)
        }
        .foregroundStyle(.white)
        .onAppear {
            load()
            pad.push("rewind") { command in
                switch command {
                case .left: move(-1)
                case .right: move(1)
                case .confirm: play()
                case .secondary: test()
                case .back: onResume(nil)
                default: break
                }
            }
        }
        .onDisappear { pad.pop("rewind") }
    }

    // MARK: Bars

    private var topBar: some View {
        HStack(spacing: 10) {
            if game.system.supportsAutoSave {
                if isPro {
                    Menu {
                        ForEach(Self.intervals, id: \.self) { seconds in
                            Button(Self.label(for: seconds)) { interval = seconds }
                        }
                    } label: {
                        intervalPill(Self.label(for: interval))
                    }
                } else {
                    // Free saves automatically at a fixed pace; choosing the pace is part of Pro.
                    Button(action: onUpgrade) {
                        HStack(spacing: 8) {
                            intervalPill(Self.label(for: Self.freeInterval))
                            Text("PRO")
                                .font(Theme.mono(10, weight: .bold))
                                .padding(.horizontal, 7).frame(height: 20)
                                .background(Theme.brand, in: Capsule())
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Automatic saves every 5 minutes. Change with Texel Pro.")
                }
            }
            Spacer()
            if let selected {
                HStack(spacing: 10) {
                    Text(selected.date, format: .dateTime.month(.twoDigits).day(.twoDigits).year(.twoDigits))
                    Rectangle().fill(.white.opacity(0.5)).frame(width: 2, height: 20)
                    Text(selected.date, format: .dateTime.hour().minute().second())
                }
                .font(Theme.mono(17, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.7)
            }
        }
        .padding(.horizontal, 20)
    }

    private func intervalPill(_ value: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "clock.arrow.circlepath")
            Text("Auto save · \(value)").lineLimit(1).fixedSize(horizontal: true, vertical: false)
            Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold))
        }
        .font(Theme.display(14, weight: .semibold))
        .padding(.horizontal, 14).frame(height: 38)
        .glassCard(cornerRadius: 19)
    }

    private var strip: some View {
        let aspect = session.frameSize.width / max(session.frameSize.height, 1)
        return ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(Array(moments.enumerated()), id: \.element.id) { index, moment in
                        card(moment, selected: index == selection, aspect: aspect)
                            .id(moment.id)
                            .onTapGesture {
                                if selection == index { play() } else { selection = index }
                            }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 6)
            }
            .scrollIndicators(.hidden)
            .onChange(of: selection) { _, index in
                guard moments.indices.contains(index) else { return }
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(moments[index].id, anchor: .center) }
            }
            .onChange(of: moments.count) { _, _ in
                if let last = moments.last { proxy.scrollTo(last.id, anchor: .trailing) }
            }
        }
    }

    /// Thumbnail size: 156 points wide for wide pictures; tall ones (DS and 3DS, two screens stacked) are limited to
    /// 170 points high, so the whole card and its marker fit the strip.
    static func thumbnail(_ aspect: CGFloat) -> CGSize {
        let aspect = max(aspect, 0.3)
        let height = 156 / aspect
        return height <= 170 ? CGSize(width: 156, height: height) : CGSize(width: 170 * aspect, height: 170)
    }

    private func card(_ moment: Moment, selected: Bool, aspect: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return VStack(spacing: 6) {
            Image(systemName: "arrowtriangle.down.fill")
                .font(.system(size: 16))
                .foregroundStyle(Theme.v)
                .opacity(selected ? 1 : 0)
            ZStack {
                Color.white.opacity(0.08)
                if let image = moment.image {
                    Image(uiImage: image).interpolation(.none).resizable().scaledToFill()
                }
            }
            .frame(width: Self.thumbnail(aspect).width, height: Self.thumbnail(aspect).height)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Theme.brand, lineWidth: selected ? 3 : 0))
            // Inside the corner, outlined, so it shows on any picture and is never cut off at the strip's edge.
            .overlay(alignment: .topLeading) {
                if moment.isManual {
                    Circle().fill(Color.green)
                        .frame(width: 16, height: 16)
                        .overlay(Circle().strokeBorder(.white, lineWidth: 2))
                        .shadow(color: .black.opacity(0.6), radius: 2)
                        .padding(7)
                        .accessibilityLabel("Manual save")
                }
            }
            .scaleEffect(selected ? 1.06 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.75), value: selected)

            if moment.isCurrent {
                Text("Now").font(Theme.display(13, weight: .semibold))
            } else {
                HStack(spacing: 5) {
                    if moment.isManual { Circle().fill(Color.green).frame(width: 8, height: 8) }
                    Text(moment.date, format: .dateTime.hour().minute().second())
                        .font(Theme.mono(12))
                        .monospacedDigit()
                }
                .foregroundStyle(moment.isManual ? Color.green : .white)
            }
        }
        .foregroundStyle(.white.opacity(selected ? 1 : 0.7))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(moment.isCurrent ? "Now".localized : "\(moment.isManual ? "Manual save".localized : "Automatic save".localized), \(moment.date.formatted(date: .omitted, time: .standard))")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private var bottomBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                timelineActions
                manualLegend
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(spacing: 6) {
                HStack(spacing: 6) { timelineActions }
                manualLegend
            }
        }
        .padding(.horizontal, 12)
    }

    @ViewBuilder private var timelineActions: some View {
        action("A", selected?.isCurrent == true ? "Resume" : "Play", prominent: true, perform: play)
        action("X", "Test", prominent: false, perform: test)
            .disabled(selected?.isCurrent != false)
            .opacity(selected?.isCurrent != false ? 0.4 : 1)
        action("B", "Back", prominent: false) { onResume(nil) }
    }

    private var manualLegend: some View {
        HStack(spacing: 6) {
            Circle().fill(Color.green).frame(width: 10, height: 10)
            Text("Manual saves").font(.caption).fixedSize()
        }
        .foregroundStyle(.white.opacity(0.75))
    }

    private func action(_ glyph: String, _ title: String, prominent: Bool, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 8) {
                Text(glyph)
                    .font(Theme.mono(11, weight: .bold))
                    .frame(width: 22, height: 22)
                    .background(.white.opacity(0.22), in: Circle())
                Text(title.localized).font(Theme.display(14, weight: .semibold)).lineLimit(1)
            }
            .padding(.horizontal, 12).frame(height: 40)
            .background {
                if prominent {
                    Capsule().fill(Theme.brand)
                } else {
                    Capsule().fill(.white.opacity(0.14))
                }
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: Actions

    static func label(for seconds: Int) -> String {
        switch seconds {
        case 0: "Off".localized
        case ..<60: String(format: "%lld sec".localized, seconds)
        default: String(format: "%lld min".localized, seconds / 60)
        }
    }

    private func load() {
        moments = Self.savedMoments(in: session)
        selection = moments.count - 1
    }

    static func savedMoments(in session: EmulatorSession) -> [Moment] {
        let slots = (session.slots(kind: .auto) + session.slots(kind: .manual)).sorted {
            $0.date == $1.date ? $0.id < $1.id : $0.date < $1.date
        }
        var list = slots.map { Moment(id: $0.id, date: $0.date, image: $0.thumbnail, slot: $0) }
        list.append(Moment(id: "now", date: Date(), image: session.currentImage.map { UIImage(cgImage: $0) }, slot: nil))
        return list
    }

    private func move(_ step: Int) {
        selection = min(max(selection + step, 0), max(moments.count - 1, 0))
    }

    /// Jumps to the selected moment and carries on from there.
    private func play() {
        guard let selected else { return }
        guard let slot = selected.slot else { return onResume(nil) }
        let ok = session.loadSlot(slot)
        onResume(ok ? String(format: "Rewound to %@".localized, slot.date.formatted(date: .omitted, time: .standard)) : "Couldn't load that moment")
    }

    /// Jumps to the selected moment but first stores where you are, so it stays on the timeline to come back to.
    private func test() {
        guard let slot = selected?.slot else { return }
        guard isPro else { return onUpgrade() }
        let kind: SaveSlot.Kind = game.system.supportsAutoSave ? .auto : .manual
        let saved = session.slots(kind: kind)
        let next = (saved.map(\.index).max() ?? 0).addingReportingOverflow(1)
        guard !next.overflow, session.saveSlot(next.partialValue, kind: kind) != nil else {
            return onResume("Couldn't save your current place")
        }
        let ok = session.loadSlot(slot)
        onResume(ok ? "Testing this moment. Your place is saved in Rewind." : "Couldn't load that moment")
    }
}

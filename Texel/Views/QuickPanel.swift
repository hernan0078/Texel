import SwiftUI

/// Time, network, speaker level and battery in one row. Used in the quick menu and the grid's top bar.
struct StatusCluster: View {
    @Environment(DeviceStatus.self) private var status
    @Environment(SystemControls.self) private var controls
    var large = false

    var body: some View {
        HStack(spacing: large ? 12 : 12) {
            TimelineView(.periodic(from: .now, by: 15)) { context in
                Text(context.date, format: .dateTime.hour().minute())
                    .font(Theme.mono(large ? 18 : 15, weight: .semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
            }
            Image(systemName: status.linkSymbol)
                .accessibilityLabel(status.linkLabel.localized)
            Image(systemName: DeviceStatus.speakerSymbol(for: controls.volume), variableValue: controls.volume)
                .contentTransition(.symbolEffect(.replace))
                .accessibilityLabel("Volume \(Int(controls.volume * 100)) percent")
            HStack(spacing: 5) {
                Image(systemName: status.batterySymbol)
                if let percent = status.batteryPercent {
                    Text("\(percent)%").font(Theme.mono(large ? 14 : 12))
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(status.batteryPercent.map { "Battery \($0) percent" } ?? "Battery level unavailable")
        }
        .font(.system(size: large ? 16 : 15, weight: .semibold))
        .foregroundStyle(.white)
    }
}

/// The quick menu: status, brightness, the audio mixer and music transport, by touch or controller.
struct QuickPanel: View {
    @Environment(AppModel.self) private var app
    @Environment(ControllerManager.self) private var pad
    @Environment(SystemControls.self) private var controls
    @Environment(MenuAudio.self) private var audio
    @Environment(MusicLink.self) private var music
    @State private var selection = 0
    @State private var showMusicProviders = false

    private enum Row: Int, CaseIterable {
        case brightness, volume, game, music, sounds, musicSource, musicTrack, nowPlaying, keepAwake, layout
    }

    var body: some View {
        // A small panel hanging from the top-right controls, with a clear layer behind it to catch outside taps.
        ZStack(alignment: .topTrailing) {
            Color.black.opacity(0.001)
                .ignoresSafeArea()
                .onTapGesture { app.showPanel = false }

            VStack(spacing: 10) {
                HStack {
                    StatusCluster(large: true)
                    Spacer()
                    if pad.isConnected {
                        Label(pad.battery.map { "\(Int($0 * 100))%" } ?? "On", systemImage: "gamecontroller.fill")
                            .font(Theme.mono(13))
                            .foregroundStyle(.white.opacity(0.8))
                    }
                    Button { app.showPanel = false } label: {
                        Image(systemName: "xmark").font(.system(size: 13, weight: .bold))
                            .frame(width: 32, height: 32)
                            .background(.white.opacity(0.12), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close")
                }

                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 8) {
                            level(.brightness, "Brightness", "sun.max.fill", value: controls.brightness) { controls.brightness = $0 }
                            level(.volume, "Volume", DeviceStatus.speakerSymbol(for: controls.volume), variable: true, value: controls.volume) { controls.setVolume($0) }
                            level(.game, "Game", "gamecontroller.fill", value: controls.gameLevel) { controls.gameLevel = $0 }
                            level(.music, "Menu music", "music.note", value: audio.musicLevel) { audio.musicLevel = $0 }
                            level(.sounds, "Sounds", "waveform", value: audio.soundLevel) { audio.soundLevel = $0 }
                            nowPlaying
                            HStack(spacing: 10) {
                                toggle(.keepAwake, "Keep awake", controls.keepAwake ? "On" : "Off", "moon.zzz.fill") {
                                    controls.keepAwake.toggle()
                                }
                                .accessibilityIdentifier("quick.keepAwake")
                                toggle(.layout, "Layout", app.layoutMode.label, "square.grid.2x2.fill") { cycleLayout() }
                                    .accessibilityIdentifier("quick.layout")
                            }
                            .id(Row.keepAwake.rawValue)
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicators(.hidden)
                    .frame(maxHeight: 356)
                    .onChange(of: selection) { _, row in
                        let target = (Row.musicSource.rawValue...Row.nowPlaying.rawValue).contains(row)
                            ? Row.nowPlaying.rawValue : min(row, Row.keepAwake.rawValue)
                        withAnimation { proxy.scrollTo(target, anchor: .center) }
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: 344)
            .glassCard(cornerRadius: 28)
            .shadow(color: .black.opacity(0.45), radius: 30, y: 14)
            .padding(.trailing, 12)
            .padding(.leading, 12)
            .padding(.top, 58)
            .padding(.bottom, 8)
        }
        .onAppear {
            controls.refreshBrightness()
            pad.push("panel", handle)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScreen.brightnessDidChangeNotification)) { _ in
            controls.refreshBrightness()
        }
        .onDisappear { pad.pop("panel") }
    }

    // MARK: Rows

    private func rowBackground(_ row: Row) -> some View {
        let selected = selection == row.rawValue
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return shape.fill(.white.opacity(selected ? 0.14 : 0.06))
            .overlay(shape.strokeBorder(Theme.brand, lineWidth: selected && pad.isConnected ? 2 : 0))
    }

    private func level(
        _ row: Row, _ title: String, _ symbol: String, variable: Bool = false, value: Double,
        set: @escaping (Double) -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol, variableValue: variable ? value : nil)
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 26)
                .contentTransition(.symbolEffect(.replace))
            Text(title.localized)
                .font(Theme.display(14, weight: .semibold))
                .lineLimit(1)
                .frame(width: 82, alignment: .leading)
            LevelBar(value: value, onChange: { selection = row.rawValue; set($0) })
            Text("\(Int((value * 100).rounded()))%")
                .font(Theme.mono(13))
                .monospacedDigit()
                .frame(width: 40, alignment: .trailing)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(rowBackground(row))
        .id(row.rawValue)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title.localized)
        .accessibilityValue("\(Int((value * 100).rounded())) percent")
        .accessibilityAdjustableAction { direction in
            set(min(max(value + (direction == .increment ? 0.1 : -0.1), 0), 1))
        }
    }

    private var nowPlaying: some View {
        let focus: MusicTransportControls.Focus? = switch Row(rawValue: selection) {
        case .musicSource: .source
        case .musicTrack: .track
        case .nowPlaying: .playback
        default: nil
        }
        return MusicTransportControls(controllerFocus: pad.isConnected ? focus : nil, providersPresented: $showMusicProviders)
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .frame(minHeight: 44)
            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .id(Row.nowPlaying.rawValue)
    }

    private func toggle(
        _ row: Row, _ title: String, _ value: String, _ symbol: String, action: @escaping () -> Void
    ) -> some View {
        Button {
            selection = row.rawValue
            action()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 15, weight: .semibold))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title.localized).font(.caption).foregroundStyle(.white.opacity(0.65))
                    Text(value.localized).font(Theme.display(15, weight: .semibold))
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(rowBackground(row))
        }
        .buttonStyle(.plain)
    }

    // MARK: Controller

    private func handle(_ command: PadCommand) {
        guard let row = Row(rawValue: selection) else { return }
        switch command {
        case .up, .down:
            // Layout and Keep awake occupy one line. A source only shows its options when available.
            let rows = Row.allCases.filter { $0 != .layout }
            guard let index = rows.firstIndex(of: row == .layout ? .keepAwake : row) else { return }
            selection = rows[min(max(0, index + (command == .down ? 1 : -1)), rows.count - 1)].rawValue
        case .left:
            switch row {
            case .layout: selection = Row.keepAwake.rawValue
            case .musicTrack: selection = Row.musicSource.rawValue
            case .nowPlaying:
                if MusicTransportControls.canPlay(music) { music.previous() }
                else { selection = Row.musicTrack.rawValue }
            default: adjust(row, by: -1.0 / 16)
            }
        case .right:
            switch row {
            case .keepAwake: selection = Row.layout.rawValue
            case .musicSource: selection = Row.musicTrack.rawValue
            case .musicTrack: selection = Row.nowPlaying.rawValue
            case .nowPlaying:
                if MusicTransportControls.canPlay(music) { music.next() }
            default: adjust(row, by: 1.0 / 16)
            }
        case .confirm:
            switch row {
            case .keepAwake: controls.keepAwake.toggle()
            case .layout: cycleLayout()
            case .musicSource: showMusicProviders = true
            case .musicTrack: MusicTransportControls.activateTrack(music, providers: $showMusicProviders)
            case .nowPlaying:
                if MusicTransportControls.canPlay(music) { music.togglePlayback() }
            default: break
            }
        case .back:
            app.showPanel = false
        default:
            break
        }
    }

    private func adjust(_ row: Row, by delta: Double) {
        func stepped(_ value: Double) -> Double { min(max(value + delta, 0), 1) }
        switch row {
        case .brightness: controls.brightness = stepped(controls.brightness)
        case .volume: controls.setVolume(stepped(controls.volume))
        case .game: controls.gameLevel = stepped(controls.gameLevel)
        case .music: audio.musicLevel = stepped(audio.musicLevel)
        case .sounds: audio.soundLevel = stepped(audio.soundLevel)
        default: break
        }
    }

    private func cycleLayout() {
        let modes = AppModel.LayoutMode.allCases
        let index = modes.firstIndex(of: app.layoutMode) ?? 0
        app.layoutMode = modes[(index + 1) % modes.count]
    }
}

/// A draggable level track filled with the brand gradient.
private struct LevelBar: View {
    let value: Double
    let onChange: (Double) -> Void

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.14))
                Capsule().fill(Theme.brand)
                    .frame(width: max(10, width * value))
                Circle().fill(.white)
                    .frame(width: 20, height: 20)
                    .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                    .offset(x: min(max(width * value - 10, 0), max(width - 20, 0)))
            }
            .frame(height: 10)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0).onChanged { drag in
                    onChange(min(max(drag.location.x / max(width, 1), 0), 1))
                })
        }
        .frame(height: 44)
    }
}

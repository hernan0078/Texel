import AVFoundation
import Observation

/// Menu music and interface sounds, each with its own level.
/// Both are synthesised for now: a slow ambient chord for music and short tones for navigation.
@Observable
final class MenuAudio {
    var musicLevel: Double {
        didSet {
            UserDefaults.standard.set(musicLevel, forKey: "musicLevel")
            state.music = gamePlaying ? 0 : Float(musicLevel)
            if musicLevel > 0, !gamePlaying { startIfNeeded() } else { scheduleIdleStop() }
        }
    }

    var soundLevel: Double {
        didSet {
            UserDefaults.standard.set(soundLevel, forKey: "soundLevel")
            state.sound = Float(soundLevel)
        }
    }

    enum Cue { case move, confirm, back }

    /// Values the render callback reads. Plain floats, written from the main thread.
    private final class RenderState {
        var music: Float = 0
        var sound: Float = 0
        var blipFrequency: Float = 0
        var blipRemaining = 0
        var blipLength = 1
        var time: Double = 0
        var blipPhase: Float = 0
    }

    @ObservationIgnored private let state = RenderState()
    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private var configured = false
    /// True while a game's player is on screen: menu music is silent and the engine stops when idle,
    /// so it doesn't synthesise a chord beside the game's audio for the whole session.
    @ObservationIgnored private var gamePlaying = false
    /// Bumped by every sound; an idle stop only runs if no newer sound followed it.
    @ObservationIgnored private var idleGeneration = 0

    init() {
        let defaults = UserDefaults.standard
        musicLevel = defaults.object(forKey: "musicLevel") as? Double ?? 0
        soundLevel = defaults.object(forKey: "soundLevel") as? Double ?? 0.4
        state.music = Float(musicLevel)
        state.sound = Float(soundLevel)
    }

    func resumeIfWanted() {
        if musicLevel > 0, !gamePlaying { startIfNeeded() }
    }

    func setGamePlaying(_ playing: Bool) {
        guard playing != gamePlaying else { return }
        gamePlaying = playing
        state.music = playing ? 0 : Float(musicLevel)
        if playing {
            idleGeneration += 1
            if engine.isRunning { engine.pause() }
        } else {
            resumeIfWanted()
        }
    }

    func play(_ cue: Cue) {
        guard soundLevel > 0 else { return }
        startIfNeeded()
        let (frequency, milliseconds): (Float, Int) = switch cue {
        case .move: (880, 35)
        case .confirm: (1320, 90)
        case .back: (520, 70)
        }
        state.blipFrequency = frequency
        state.blipLength = max(1, 44_100 * milliseconds / 1000)
        state.blipPhase = 0
        state.blipRemaining = state.blipLength
        scheduleIdleStop()
    }

    /// Without music the engine only renders silence between interface sounds. It used to keep running for
    /// the rest of the launch, beside a game's own audio, costing an audio thread on every render cycle.
    /// Stop it two seconds after the last sound; the next sound starts it again.
    private func scheduleIdleStop() {
        idleGeneration += 1
        let generation = idleGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, generation == self.idleGeneration, self.musicLevel == 0 || self.gamePlaying,
                  self.engine.isRunning else { return }
            self.engine.pause()
        }
    }

    private func startIfNeeded() {
        if configured {
            if !engine.isRunning { try? engine.start() }
            return
        }
        let sampleRate = 44_100.0
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else { return }
        let state = state
        // An open A major ninth, each voice breathing at its own slow rate.
        let voices: [(frequency: Double, rate: Double)] = [
            (110.0, 0.050), (164.81, 0.071), (220.0, 0.043), (277.18, 0.093), (329.63, 0.061), (493.88, 0.117),
        ]

        let source = AVAudioSourceNode { _, _, frameCount, bufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            for frame in 0..<Int(frameCount) {
                var sample: Float = 0
                if state.music > 0 {
                    let t = state.time
                    var chord = 0.0
                    for voice in voices {
                        let swell = 0.5 + 0.5 * sin(2 * .pi * voice.rate * t)
                        chord += sin(2 * .pi * voice.frequency * t) * swell
                    }
                    sample += Float(chord) * 0.035 * state.music
                }
                if state.blipRemaining > 0 {
                    let envelope = Float(state.blipRemaining) / Float(state.blipLength)
                    sample += sin(state.blipPhase) * envelope * envelope * 0.22 * state.sound
                    state.blipPhase += 2 * .pi * state.blipFrequency / Float(sampleRate)
                    state.blipRemaining -= 1
                }
                state.time += 1 / sampleRate
                for buffer in buffers {
                    buffer.mData?.assumingMemoryBound(to: Float.self)[frame] = sample
                }
            }
            return noErr
        }

        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        configured = true
        try? engine.start()
    }
}

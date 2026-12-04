import AVFoundation
import os

/// Plays the core's audio. The core pushes 16-bit stereo frames into a ring buffer and an AVAudioSourceNode drains it.
/// The app's audio session stays `.ambient` with mixWithOthers, so a music app keeps playing underneath.
final class GameAudio {
    /// Output gain, 0 to 1. Driven by the Game level in the quick menu.
    var gain: Float = 1
    /// Frames received from the core since start, for diagnostics.
    private(set) var totalFrames = 0

    private let engine = AVAudioEngine()
    private var node: AVAudioSourceNode?
    private var lock = os_unfair_lock()
    private let capacity = 16_384
    private var ring: [Int16]
    private var readIndex = 0
    private var count = 0

    init() {
        ring = [Int16](repeating: 0, count: capacity * 2)
    }

    func start(sampleRate: Double) {
        guard node == nil, sampleRate > 0,
              let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else { return }
        let source = AVAudioSourceNode { [unowned self] _, _, frameCount, bufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            let left = buffers[0].mData?.assumingMemoryBound(to: Float.self)
            let right = buffers.count > 1 ? buffers[1].mData?.assumingMemoryBound(to: Float.self) : nil
            let scale = self.gain / 32_768
            os_unfair_lock_lock(&self.lock)
            for frame in 0..<Int(frameCount) {
                if self.count > 0 {
                    left?[frame] = Float(self.ring[self.readIndex * 2]) * scale
                    right?[frame] = Float(self.ring[self.readIndex * 2 + 1]) * scale
                    self.readIndex = (self.readIndex + 1) % self.capacity
                    self.count -= 1
                } else {
                    left?[frame] = 0
                    right?[frame] = 0
                }
            }
            os_unfair_lock_unlock(&self.lock)
            return noErr
        }
        node = source
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        try? engine.start()
    }

    func stop() {
        engine.stop()
        if let node { engine.detach(node) }
        node = nil
    }

    /// Called on the emulation thread. When the buffer is full (fast-forward) the oldest audio is dropped.
    func push(_ samples: UnsafePointer<Int16>, frames: Int) {
        os_unfair_lock_lock(&lock)
        for frame in 0..<frames {
            if count == capacity {
                readIndex = (readIndex + 1) % capacity
                count -= 1
            }
            let writeIndex = (readIndex + count) % capacity
            ring[writeIndex * 2] = samples[frame * 2]
            ring[writeIndex * 2 + 1] = samples[frame * 2 + 1]
            count += 1
        }
        totalFrames += frames
        os_unfair_lock_unlock(&lock)
    }

    func flush() {
        os_unfair_lock_lock(&lock)
        count = 0
        os_unfair_lock_unlock(&lock)
    }
}

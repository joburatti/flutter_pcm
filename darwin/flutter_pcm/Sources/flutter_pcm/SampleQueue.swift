import Accelerate
import os

// A double buffer between the main thread and the real-time render thread.
//
// The render thread only tries `lock`, so it never waits for the main thread,
// which holds it just long enough to read or set a few fields. If the lock is
// taken, or the back buffer isn't ready when the front one runs out, it plays
// silence. The back buffer's samples are written without the lock: while it
// isn't ready, the render thread doesn't touch it.
final class SampleQueue {
    let channels: Int
    // Frames per buffer
    let capacity: Int
    var frameSize: Int { channels * MemoryLayout<Float>.size }

    private let lock: UnsafeMutablePointer<os_unfair_lock>

    // Guarded by lock
    private var front: UnsafeMutablePointer<Float>
    private var back: UnsafeMutablePointer<Float>
    private var frontFrames = 0
    private var readFrame = 0
    // Zero while the back buffer is not ready
    private var backFrames = 0
    private var gain: Float = 1

    init(channels: Int, capacity: Int) {
        self.channels = channels
        self.capacity = capacity
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        let samples = capacity * channels
        front = .allocate(capacity: samples)
        front.initialize(repeating: 0, count: samples)
        back = .allocate(capacity: samples)
        back.initialize(repeating: 0, count: samples)
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
        front.deallocate()
        back.deallocate()
    }

    func setGain(_ gain: Float) {
        locked { self.gain = gain }
    }

    // Main thread
    var needsSamples: Bool { locked { backFrames == 0 } }

    // Main thread. Returns the number of frames taken, at most `capacity`.
    func fill(from bytes: UnsafeRawBufferPointer) -> Int {
        let frames = min(bytes.count / frameSize, capacity)
        guard frames > 0, let source = bytes.baseAddress else {
            return 0
        }
        let target = locked { () -> UnsafeMutablePointer<Float>? in
            backFrames == 0 ? back : nil
        }
        guard let target else {
            return 0
        }
        UnsafeMutableRawPointer(target).copyMemory(
            from: source,
            byteCount: frames * frameSize
        )
        locked { backFrames = frames }
        return frames
    }

    // Render thread. Returns whether the buffers were swapped, so the back
    // buffer needs samples.
    func render(into out: UnsafeMutablePointer<Float>, frames: Int) -> Bool {
        var written = 0
        var swapped = false
        if os_unfair_lock_trylock(lock) {
            var g = gain
            while written < frames {
                if readFrame == frontFrames {
                    if backFrames == 0 {
                        break
                    }
                    (front, back) = (back, front)
                    frontFrames = backFrames
                    backFrames = 0
                    readFrame = 0
                    swapped = true
                }
                let n = min(frames - written, frontFrames - readFrame)
                vDSP_vsmul(
                    front + readFrame * channels,
                    1,
                    &g,
                    out + written * channels,
                    1,
                    vDSP_Length(n * channels)
                )
                readFrame += n
                written += n
            }
            os_unfair_lock_unlock(lock)
        }
        if written < frames {
            (out + written * channels).update(
                repeating: 0,
                count: (frames - written) * channels
            )
        }
        return swapped
    }

    private func locked<T>(_ body: () -> T) -> T {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return body()
    }
}

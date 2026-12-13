import AVFoundation
import AudioToolbox

// Asks Dart for up to maxFrames frames. The reply's bytes (nil if it wasn't
// a Float32List) must be passed to the completion on the main thread.
typealias SampleCallback = (
    _ maxFrames: Int, _ completion: @escaping (Data?) -> Void
) -> Void
enum PlayingChange { case playing, paused, interrupted }
typealias PlayingCallback = (_ change: PlayingChange) -> Void

// The render callback runs on a real-time thread and asks for a few hundred
// frames at a time, too often and too urgently to call Dart each time. So it
// plays from a SampleQueue, and when it swaps buffers it wakes the main thread
// through a dispatch source, which asks Dart to fill the free one.
//
// Every method is called on the main thread.
final class PcmPlayer {
    // Pending means playback should start as soon as it can: when setup has
    // run, if setPlaying(true) came before it, or when an interruption ends
    private enum PlayState { case paused, playing, pending }

    private let sampleCallback: SampleCallback
    private let playingCallback: PlayingCallback

    // Set by setup
    private var queue: SampleQueue?
    private var signal: DispatchSourceUserDataAdd?
    private var sampleRate: Double = 0

    // Nil before setup, and after the media services were reset
    private var audioUnit: AUAudioUnit?
    private var hardwareRunning = false

    private var playState = PlayState.paused
    private var requestPending = false
    private var retryTimer: DispatchSourceTimer?
    private var gain: Float = 1

    #if os(iOS)
        private var observers: [NSObjectProtocol] = []
    #endif

    init(
        sampleCallback: @escaping SampleCallback,
        playingCallback: @escaping PlayingCallback
    ) {
        self.sampleCallback = sampleCallback
        self.playingCallback = playingCallback
    }

    deinit {
        release()
    }

    var isSetUp: Bool { queue != nil }
    // Not while waiting for setup or the end of an interruption
    var isPlaying: Bool { playState == .playing }

    var volume: Float {
        get { gain }
        set {
            guard !newValue.isNaN else {
                return
            }
            gain = min(max(newValue, 0), 1)
            queue?.setGain(gain)
        }
    }

    // If this throws, the player isn't set up and setup can be called again
    func setup() throws -> (frequency: Int, channels: Int) {
        precondition(!isSetUp)

        #if os(iOS)
            try readSessionSampleRate()
        #endif

        let unit = try makeAudioUnit()
        #if os(macOS)
            sampleRate = unit.outputBusses[0].format.sampleRate
        #endif
        if sampleRate <= 0 {
            sampleRate = 48000
        }

        // Each buffer must hold at least one render call, or every call that
        // swaps buffers would also run out
        let capacity = max(
            Int(sampleRate) / 20,
            Int(unit.maximumFramesToRender)
        )
        let queue = SampleQueue(channels: 2, capacity: capacity)
        queue.setGain(gain)

        let signal = DispatchSource.makeUserDataAddSource(queue: .main)
        signal.setEventHandler { [weak self] in
            self?.requestSamples()
        }
        signal.activate()

        do {
            try configure(unit, queue: queue, signal: signal)
        } catch {
            signal.cancel()
            throw error
        }
        self.queue = queue
        self.signal = signal
        audioUnit = unit
        #if os(iOS)
            observeSession()
        #endif
        return (Int(sampleRate), queue.channels)
    }

    // Starts playing if setPlaying(true) came before setup. Called after the
    // reply to setup, so that Dart gets the first sample request, or the
    // refusal, once setup has completed.
    func startIfPending() {
        if playState == .pending {
            setPlaying(true)
        }
    }

    func setPlaying(_ play: Bool) {
        if play {
            if !start() {
                playingCallback(.paused)
            }
        } else {
            stop()
        }
    }

    func release() {
        stop()
        #if os(iOS)
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
            observers = []
        #endif
        audioUnit?.deallocateRenderResources()
        audioUnit = nil
        signal?.cancel()
        signal = nil
        retryTimer?.cancel()
        retryTimer = nil
    }

    private func makeAudioUnit() throws -> AUAudioUnit {
        #if os(macOS)
            let subType = kAudioUnitSubType_DefaultOutput
        #else
            let subType = kAudioUnitSubType_RemoteIO
        #endif
        let description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: subType,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        let unit = try AUAudioUnit(componentDescription: description)
        #if os(iOS)
            // When the screen is locked, iOS renders 4096 frames at a time
            unit.maximumFramesToRender = 4096
        #endif
        return unit
    }

    private func configure(
        _ unit: AUAudioUnit,
        queue: SampleQueue,
        signal: DispatchSourceUserDataAdd
    ) throws {
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: AVAudioChannelCount(queue.channels),
                interleaved: true
            )
        else {
            throw NSError(domain: "flutter_pcm", code: 1)
        }
        try unit.inputBusses[0].setFormat(format)

        // Runs on the real-time thread: only touches the queue and the signal,
        // which don't allocate or wait
        let frameSize = queue.frameSize
        unit.outputProvider = {
            _, _, frameCount, _, bufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            guard buffers.count > 0, let data = buffers[0].mData else {
                return kAudio_ParamError
            }
            let frames = min(
                Int(frameCount),
                Int(buffers[0].mDataByteSize) / frameSize
            )
            if queue.render(
                into: data.assumingMemoryBound(to: Float.self),
                frames: frames
            ) {
                signal.add(data: 1)
            }
            return noErr
        }
        try unit.allocateRenderResources()
    }

    // Returns false, leaving playback paused, if starting fails
    private func start() -> Bool {
        guard let queue, let signal else {
            // setup starts playing
            playState = .pending
            return true
        }
        playState = .playing
        if hardwareRunning {
            return true
        }
        do {
            #if os(iOS)
                try AVAudioSession.sharedInstance().setActive(true)
            #endif
            if audioUnit == nil {
                let unit = try makeAudioUnit()
                try configure(unit, queue: queue, signal: signal)
                audioUnit = unit
            }
            // Ask for samples first; the reply should come shortly after the
            // hardware starts
            requestSamples()
            try audioUnit!.startHardware()
            hardwareRunning = true
            return true
        } catch {
            NSLog("flutter_pcm: can't start playback: %@", "\(error)")
            stop()
            return false
        }
    }

    // Stops the hardware. Pass .pending to resume when an interruption ends.
    // On iOS, pausing also deactivates the session, so that other apps' audio
    // can resume; during an interruption the system has already done that.
    private func stop(into state: PlayState = .paused) {
        playState = state
        if hardwareRunning {
            audioUnit?.stopHardware()
            hardwareRunning = false
        }
        #if os(iOS)
            if state == .paused {
                try? AVAudioSession.sharedInstance().setActive(
                    false,
                    options: .notifyOthersOnDeactivation
                )
            }
        #endif
    }

    private func requestSamples() {
        guard playState == .playing, !requestPending, let queue,
            queue.needsSamples
        else {
            return
        }
        requestPending = true
        sampleCallback(queue.capacity) { [weak self] data in
            self?.onSamples(data)
        }
    }

    // A reply that arrives while paused is kept and played on resume
    private func onSamples(_ data: Data?) {
        guard let queue else {
            return
        }
        let frames = data?.withUnsafeBytes { queue.fill(from: $0) } ?? 0
        if frames > 0 {
            requestPending = false
            return
        }
        // An empty or failed reply: ask again after 10 ms. The timer is
        // strict, because with the default leeway macOS stretches it to tens
        // of milliseconds while the app is in the background.
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(
            deadline: .now() + .milliseconds(10),
            leeway: .milliseconds(1)
        )
        timer.setEventHandler { [weak self] in
            guard let self else {
                return
            }
            self.retryTimer?.cancel()
            self.retryTimer = nil
            self.requestPending = false
            self.requestSamples()
        }
        retryTimer = timer
        timer.activate()
    }

    #if os(iOS)
        // Sets the session's category and reads its sample rate. An inactive
        // session may report a rate the route doesn't run at, so activate it
        // briefly first, mixable so that other apps' audio isn't interrupted.
        private func readSessionSampleRate() throws {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, options: .mixWithOthers)
            if (try? session.setActive(true)) != nil {
                sampleRate = session.sampleRate
                try? session.setActive(false)
            } else {
                sampleRate = session.sampleRate
            }
            try session.setCategory(.playback)
        }

        private func observeSession() {
            let center = NotificationCenter.default
            let session = AVAudioSession.sharedInstance()
            observers = [
                center.addObserver(
                    forName: AVAudioSession.interruptionNotification,
                    object: session,
                    queue: .main
                ) { [weak self] notification in
                    self?.onInterruption(notification)
                },
                center.addObserver(
                    forName: AVAudioSession.routeChangeNotification,
                    object: session,
                    queue: .main
                ) { [weak self] notification in
                    self?.onRouteChange(notification)
                },
                center.addObserver(
                    forName: AVAudioSession.mediaServicesWereResetNotification,
                    object: session,
                    queue: .main
                ) { [weak self] _ in
                    self?.onMediaServicesReset()
                },
            ]
        }

        private func onInterruption(_ notification: Notification) {
            guard
                let rawType = notification.userInfo?[
                    AVAudioSessionInterruptionTypeKey
                ] as? UInt,
                let type = AVAudioSession.InterruptionType(rawValue: rawType)
            else {
                return
            }
            switch type {
            case .began:
                // The system has already stopped the unit
                guard playState == .playing else {
                    return
                }
                // iOS 15 tells a suspended app about an interruption once it
                // runs again, and no end follows: that is a pause
                let rawReason =
                    notification.userInfo?[AVAudioSessionInterruptionReasonKey]
                    as? UInt
                if let rawReason,
                    AVAudioSession.InterruptionReason(rawValue: rawReason)
                        == .appWasSuspended
                {
                    stop()
                    playingCallback(.paused)
                } else {
                    stop(into: .pending)
                    playingCallback(.interrupted)
                }
            case .ended:
                guard playState == .pending else {
                    return
                }
                let rawOptions =
                    notification.userInfo?[AVAudioSessionInterruptionOptionKey]
                    as? UInt ?? 0
                let options = AVAudioSession.InterruptionOptions(
                    rawValue: rawOptions
                )
                // The app was told playback would resume, so a pause is
                // reported too
                if !options.contains(.shouldResume) {
                    playState = .paused
                    playingCallback(.paused)
                } else if start() {
                    playingCallback(.playing)
                } else {
                    playingCallback(.paused)
                }
            @unknown default:
                break
            }
        }

        private func onRouteChange(_ notification: Notification) {
            guard
                let rawReason = notification.userInfo?[
                    AVAudioSessionRouteChangeReasonKey
                ] as? UInt,
                AVAudioSession.RouteChangeReason(rawValue: rawReason)
                    == .oldDeviceUnavailable
            else {
                return
            }
            // Also cancels resuming after an interruption, which is reported
            // too. Observed from setup on, so pending means interrupted.
            let wasActive = playState != .paused
            stop()
            if wasActive {
                playingCallback(.paused)
            }
        }

        // The audio unit and the session's settings are gone. The next play
        // builds a new unit.
        private func onMediaServicesReset() {
            let wasActive = playState != .paused
            stop()
            audioUnit = nil
            try? AVAudioSession.sharedInstance().setCategory(.playback)
            if wasActive {
                playingCallback(.paused)
            }
        }
    #endif
}

import Foundation

#if os(macOS)
    import FlutterMacOS
#elseif os(iOS)
    import Flutter
#endif

public class FlutterPcmPlugin: NSObject, FlutterPlugin {
    private let channel: FlutterMethodChannel
    private let player: PcmPlayer
    private let sleepPreventer: SleepPreventer

    public static func register(with registrar: FlutterPluginRegistrar) {
        let instance = FlutterPcmPlugin(registrar: registrar)
        registrar.addMethodCallDelegate(instance, channel: instance.channel)
    }

    init(registrar: FlutterPluginRegistrar) {
        #if os(macOS)
            let messenger = registrar.messenger
        #elseif os(iOS)
            let messenger = registrar.messenger()
        #endif
        let channel = FlutterMethodChannel(
            name: "flutter_pcm",
            binaryMessenger: messenger
        )
        self.channel = channel
        let sleepPreventer = SleepPreventer()
        self.sleepPreventer = sleepPreventer
        // The player calls these on the main thread
        player = PcmPlayer(
            sampleCallback: { maxFrames, completion in
                channel.invokeMethod("getSamples", arguments: maxFrames) {
                    reply in
                    let samples = reply as? FlutterStandardTypedData
                    completion(samples?.type == .float32 ? samples?.data : nil)
                }
            },
            playingCallback: { change in
                sleepPreventer.playing = change == .playing
                switch change {
                case .playing:
                    channel.invokeMethod("onPlayingChanged", arguments: true)
                case .paused:
                    channel.invokeMethod("onPlayingChanged", arguments: false)
                case .interrupted:
                    channel.invokeMethod("onInterrupted", arguments: nil)
                }
            }
        )
        super.init()
    }

    public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
        player.release()
        sleepPreventer.playing = false
    }

    public func handle(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        switch call.method {
        case "setup":
            guard !player.isSetUp else {
                result(
                    FlutterError(
                        code: "already_set_up",
                        message: "setup has already been called",
                        details: nil
                    )
                )
                return
            }
            do {
                let format = try player.setup()
                result([
                    "frequency": format.frequency,
                    "channels": format.channels,
                ])
                player.startIfPending()
                sleepPreventer.playing = player.isPlaying
            } catch {
                result(
                    FlutterError(
                        code: "setup_failed",
                        message: "\(error)",
                        details: nil
                    )
                )
            }
        case "setPlaying":
            guard let playing = call.arguments as? Bool else {
                result(
                    FlutterError(
                        code: "bad_arguments",
                        message: "setPlaying takes a bool",
                        details: nil
                    )
                )
                return
            }
            // Reply first, so that a refusal's onPlayingChanged(false)
            // arrives after setPlaying completes
            result(nil)
            player.setPlaying(playing)
            // Not before setup
            sleepPreventer.playing = player.isPlaying
        case "setPreventSleep":
            if let prevent = call.arguments as? Bool {
                sleepPreventer.enabled = prevent
            }
            result(nil)
        case "setVolume":
            if let volume = call.arguments as? Double {
                player.volume = Float(volume)
            }
            result(nil)
        case "getVolume":
            result(Double(player.volume))
        default:
            result(FlutterMethodNotImplemented)
        }
    }
}

import AVFoundation
import Flutter

// Lets the integration test post the audio session notifications that the
// system sends for a phone call, unplugged headphones or a media services
// reset, none of which can be caused for real on a simulator. Observers on the
// main queue run before post returns, so the player has handled the
// notification when the call completes.
public class TestHooksPlugin: NSObject, FlutterPlugin {
    public static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: "flutter_pcm_example/session",
            binaryMessenger: registrar.messenger()
        )
        registrar.addMethodCallDelegate(TestHooksPlugin(), channel: channel)
    }

    public func handle(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        let name: Notification.Name
        var userInfo: [AnyHashable: Any] = [:]
        switch call.method {
        case "interruptionBegan":
            name = AVAudioSession.interruptionNotification
            userInfo[AVAudioSessionInterruptionTypeKey] =
                AVAudioSession.InterruptionType.began.rawValue
        case "interruptionEnded":
            let shouldResume = call.arguments as? Bool ?? false
            name = AVAudioSession.interruptionNotification
            userInfo[AVAudioSessionInterruptionTypeKey] =
                AVAudioSession.InterruptionType.ended.rawValue
            userInfo[AVAudioSessionInterruptionOptionKey] =
                shouldResume
                ? AVAudioSession.InterruptionOptions.shouldResume.rawValue : 0
        case "oldDeviceUnavailable":
            name = AVAudioSession.routeChangeNotification
            userInfo[AVAudioSessionRouteChangeReasonKey] =
                AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
        case "mediaServicesReset":
            name = AVAudioSession.mediaServicesWereResetNotification
        default:
            result(FlutterMethodNotImplemented)
            return
        }
        NotificationCenter.default.post(
            name: name,
            object: AVAudioSession.sharedInstance(),
            userInfo: userInfo
        )
        result(nil)
    }
}

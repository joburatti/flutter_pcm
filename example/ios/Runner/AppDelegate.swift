import AVFoundation
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "SessionNotifications") {
      registerSessionNotifications(messenger: registrar.messenger())
    }
  }

  // Lets the integration test post the audio session notifications that the
  // system sends for a phone call, unplugged headphones or a media services
  // reset. Observers on the main queue run before post returns, so the
  // player has handled the notification when the call completes.
  private func registerSessionNotifications(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "flutter_pcm_example/session", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      let session = AVAudioSession.sharedInstance()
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
          shouldResume ? AVAudioSession.InterruptionOptions.shouldResume.rawValue : 0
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
      NotificationCenter.default.post(name: name, object: session, userInfo: userInfo)
      result(nil)
    }
  }
}

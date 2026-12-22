import 'dart:typed_data';

import 'package:flutter/services.dart';

/// The format that the sample callback must produce: 32-bit float samples
/// at [frequency] frames per second, with [channels] samples per frame.
///
/// The rate is the output device's own, so nothing has to resample.
/// [channels] is currently always 2 (left, then right), whatever the
/// device's layout. The system maps stereo onto the device: it is mixed down
/// on a mono device, and on a surround setup often plays only from the front
/// pair. Use [channels] rather than assuming 2, since other layouts may be
/// offered later.
class AudioFormat {
  final int frequency;
  final int channels;

  AudioFormat(this.frequency, this.channels);
}

/// Produces the next block of audio, at most [maxFrames] frames.
///
/// A frame holds one sample per channel, so the returned list holds up to
/// `maxFrames * channels` samples, interleaved, nominally from -1 to 1.
/// Returning fewer frames is fine. Samples beyond [maxFrames] frames, and a
/// trailing partial frame, are dropped.
///
/// [maxFrames] changes from call to call. It can be anything from a single
/// frame up to about 100 ms of audio, and the callback must handle any size
/// in that range.
///
/// Every frame returned is played, pauses included, unless the audio device
/// fails (see [PlayingCallback]).
///
/// An empty list, or a callback that throws, plays nothing: the next request
/// comes after a short delay.
typedef SampleCallback = Float32List Function(int maxFrames);

/// Reports a volume change made outside the app, in the system mixer
/// (Windows and Linux only). See [FlutterPcm.setVolume] for the scale.
typedef VolumeCallback = void Function(double volume);

/// What the system did to playback, as reported to [PlayingCallback].
enum PlayingState {
  /// Playback resumed after an interruption.
  playing,

  /// Playback paused, until the app calls `setPlaying(true)`.
  paused,

  /// Playback paused for an interruption, such as a phone call, and resumes
  /// by itself when it ends (reported as [playing]). If it ends without
  /// resuming, or playback is stopped meanwhile by something that pauses
  /// for good, [paused] follows. A `setPlaying(false)` meanwhile cancels the
  /// resume without a report. Only on Android and iOS.
  ///
  /// iOS doesn't promise to report the end of every interruption, so an app
  /// that keeps something up while interrupted shouldn't wait forever.
  /// `setPlaying(true)` tries to play again at any time.
  interrupted,
}

/// Reports playback that the system paused or resumed on its own, and a
/// [FlutterPcm.setPlaying] call that was refused (as [PlayingState.paused]).
///
/// Playback pauses when the audio device or server fails, for example when
/// the output device is unplugged or disabled on Windows, the sound server
/// restarts on Linux, or the audio server dies on Android. Audio that was
/// buffered then is lost. The next `setPlaying(true)` reopens the device
/// with the format returned by [FlutterPcm.setup], so the sample callback
/// can keep producing that format. On macOS playback doesn't pause when the
/// output device goes away: it follows the default device.
///
/// On Android, playback also pauses when audio focus is lost and when
/// headphones are unplugged. A transient focus loss (for example to a phone
/// call) is an interruption; a permanent one (another app playing) pauses.
/// On iOS, playback is interrupted when the system or another app takes the
/// audio session (a phone call, an alarm), and pauses when headphones are
/// unplugged or the media services are reset. An interruption resumes when
/// the system allows it.
///
/// An app that keeps playing in the background (for example with a
/// foreground service on Android) can keep it up during an interruption,
/// since playback will resume, and let it go on a pause.
typedef PlayingCallback = void Function(PlayingState state);

class FlutterPcm {
  static final _methodChannel = _createChannel();
  static SampleCallback? _sampleCallback;
  static VolumeCallback? _volumeCallback;
  static PlayingCallback? _playingCallback;

  /// Opens the audio device and returns the format that [sampleCallback]
  /// must produce.
  ///
  /// Throws a [PlatformException] if it fails. Its code is `already_set_up`
  /// if setup has already succeeded, and `setup_failed` otherwise; then
  /// setup can be called again. A failed call keeps the previous callbacks.
  static Future<AudioFormat> setup(
    SampleCallback sampleCallback, {
    VolumeCallback? volumeCallback,
    PlayingCallback? playingCallback,
  }) async {
    final previousSample = _sampleCallback;
    final previousVolume = _volumeCallback;
    final previousPlaying = _playingCallback;
    _sampleCallback = sampleCallback;
    _volumeCallback = volumeCallback;
    _playingCallback = playingCallback;
    final Map<String, dynamic> res;
    try {
      res = (await _methodChannel.invokeMapMethod<String, dynamic>('setup'))!;
    } catch (_) {
      _sampleCallback = previousSample;
      _volumeCallback = previousVolume;
      _playingCallback = previousPlaying;
      rethrow;
    }

    return AudioFormat(res["frequency"], res["channels"]);
  }

  /// Sets the playback volume, a linear gain (amplitude) from 0 to 1: 0.5 is
  /// about -6 dB. Values outside that range are clamped, and NaN is ignored.
  ///
  /// On Windows and Linux this is the app's volume in the system mixer,
  /// which the user can change too (reported through the volume callback)
  /// and which the system remembers between runs. Linux mixers show a cubic
  /// scale, so 0.5 shows as 79%. Android and iOS/macOS have no per-app
  /// mixer volume; the volume is a gain the player applies, and starts at 1
  /// on every launch.
  ///
  /// It can be called before [setup]. Then [setup] applies it, replacing the
  /// volume the system remembered.
  static Future<void> setVolume(double volume) {
    return _methodChannel.invokeMethod<void>("setVolume", volume);
  }

  /// Returns the playback volume, on the same scale as [setVolume].
  ///
  /// Before [setup], it is 1 unless [setVolume] was called. After [setup],
  /// on Windows and Linux, it is the volume the system remembered, unless
  /// [setVolume] was called before [setup].
  static Future<double> getVolume() async {
    return await _methodChannel.invokeMethod<double>("getVolume") ?? 1;
  }

  /// Keeps the computer from going to sleep by itself while playing, on
  /// Windows, macOS and Linux. The display still turns off and the
  /// screensaver still starts, and the user can still put the computer to
  /// sleep. Off by default.
  ///
  /// It applies from a `setPlaying(true)` until a `setPlaying(false)`, or a
  /// pause reported to the playing callback. It can be called before
  /// [setup].
  ///
  /// - Windows: a system power request, listed by `powercfg /requests`.
  /// - macOS: an activity that disables idle system sleep, listed by
  ///   `pmset -g assertions`.
  /// - Linux: a suspend inhibitor from the desktop, through the XDG desktop
  ///   portal, or else a sleep inhibitor from systemd-logind. That one also
  ///   holds off the user's own suspend: logind asks for an admin password
  ///   to override it. Failures are only logged.
  ///
  /// On Android and iOS it does nothing: a phone keeps playing with the
  /// screen off, as long as the app is allowed to run in the background.
  static Future<void> setPreventSleep(bool prevent) {
    return _methodChannel.invokeMethod<void>("setPreventSleep", prevent);
  }

  /// Starts or pauses playback.
  ///
  /// Pausing keeps the audio that hasn't been played yet, including a block
  /// that was being requested; it plays when playback resumes. Calling
  /// `setPlaying(true)` before [setup] starts playback once [setup] has run.
  /// If the system refuses to play, the playing callback reports `false`.
  static Future<void> setPlaying(bool p) async {
    return _methodChannel.invokeMethod<void>("setPlaying", p);
  }

  static Future<dynamic> _channelMethodCallHandler(MethodCall call) async {
    switch (call.method) {
      case "getSamples":
        int maxFrames = call.arguments;
        return _sampleCallback!(maxFrames);
      case "onVolumeChanged":
        if (_volumeCallback != null) {
          _volumeCallback!(call.arguments);
        }
      case "onPlayingChanged":
        _playingCallback?.call(
          call.arguments as bool ? PlayingState.playing : PlayingState.paused,
        );
      case "onInterrupted":
        _playingCallback?.call(PlayingState.interrupted);
      default:
        throw MissingPluginException();
    }
  }

  static MethodChannel _createChannel() {
    final channel = MethodChannel('flutter_pcm');
    channel.setMethodCallHandler(_channelMethodCallHandler);
    return channel;
  }
}

# CLAUDE.md

This file guides Claude Code (claude.ai/code) when working with code in this repository.

## What this is

`flutter_pcm` is a Flutter plugin that plays raw PCM audio. The app does not push audio. The native side pulls it: when the output device needs data, the native code calls back into Dart for a block of samples. Samples are always interleaved float32 stereo (left, then right) on every platform. The system maps stereo onto the device's layout: mixed down on mono, and on surround often only to the front pair (whether it upmixes depends on the platform and its settings). The audio device decides the rate, and `setup()` reports the rate and channel count to the caller; producing at the device's own rate means nothing has to resample. The channel count is in the API so that other layouts (surround) can be offered later.

Platform status:
- **Windows**: complete (WASAPI, shared mode).
- **Linux**: complete (PulseAudio client API; on this machine served by PipeWire through `pipewire-pulse`).
- **Android**: complete (`AudioTrack` in Kotlin, with audio focus handling).
- **iOS/macOS**: plays, under `darwin/` with `sharedDarwinSource: true` (`AUAudioUnit`, double buffer). Not yet confirmed by ear.
- No web implementation.

## Commands

This machine is Linux with the Flutter SDK (`~/flurp/flutter`, linked into `~/.local/bin`) and the Android SDK (`~/Android/Sdk`, with an emulator), so Linux and Android builds and tests run here. Windows and Darwin builds need their own hosts.

```sh
flutter pub get                       # in repo root and/or example/
flutter analyze                       # lints: package:flutter_lints/flutter.yaml
cd example && flutter run -d windows  # run the demo app (sine wave + volume slider)
cd example && flutter test            # widget test (test/widget_test.dart)
cd example && flutter test integration_test/windows_playback_test.dart -d windows   # needs an audio device
cd example && flutter build linux --debug
cd example && flutter test integration_test/linux_playback_test.dart -d linux
cd example && flutter build apk --debug
cd example && ../.github/scripts/android_test.sh integration_test/android_playback_test.dart   # google_apis emulator (adb root)
cd example && flutter test integration_test/darwin_playback_test.dart -d macos   # Darwin hosts only
cd example && flutter test integration_test/play_before_setup_test.dart -d linux # any platform
```

Run one integration test file per `flutter test` command: on desktop, the app for a second file fails to launch ("Unable to start the app on the device").

The checks shared by every platform live in `integration_test/common.dart`. `SilentSource` is a sample callback that replies with silence and counts frames. `Playback` holds one test's state (`setup` can only be called once per process) and has the steps every platform test takes in order, with its own checks in between:
- `setup`: the format is stereo, `getVolume` is 1 before `setup`, a volume set before it is applied, a second `setup` throws `already_set_up` and keeps the first one's callbacks, and nothing is pulled until playing.
- `play`: the pull rate.
- `expectVolumesApplied`: volume changes are applied, clamped (NaN ignored) and not reported back, optionally checked in the system mixer through a callback.
- `pause` and `resume`.
- `expectOddRepliesHandled`: a slow reply, oversized replies, partial frames, empty replies and a throwing callback don't stop playback.

`play_before_setup_test.dart` runs on every platform: `setPlaying(true)` before `setup` starts playback once `setup` has run. It needs its own file (and process), because the platform tests check that `setup` alone doesn't play.

`linux_playback_test.dart` plays silence. Besides the shared steps, it uses `pactl` to check that the stream is created as float32 stereo (also on CI's 5.1 sink), corked and uncorked, that a volume set before `setup` and our later changes reach the mixer, and that mixer changes are reported back. It finds our stream by matching `application.process.id`. It also restarts `pipewire`/`pipewire-pulse` with `systemctl --user` (briefly interrupting other audio) to check that a server failure pauses and reports, that playing while the server is down is refused, and that playing afterwards reconnects with the same format and volume.

`windows_playback_test.dart` adds to the shared steps: it reads our session's state (active only while playing), and reads and sets its volume from outside, as the Volume Mixer does, with a PowerShell script (C# COM interop through `Add-Type`, `IAudioSessionManager2`, matched by process id). This checks that a volume set before `setup` and our later changes reach the session, and that outside changes are reported. It also stops and starts the Windows Audio service (`Audiosrv`; this needs admin rights and briefly interrupts other audio) to check that a failed stream pauses and reports, that playing while the service is stopped is refused, and that playing afterwards reopens the device with the volume set meanwhile. Disabling the device doesn't work on the CI runner: VB-CABLE refuses `Disable-PnpDevice`, and its endpoint stays enabled after `pnputil /disable-device`. A PowerShell command run with `-Command` needs `$ErrorActionPreference = 'Stop'`, or a failing cmdlet still exits with 0. To check device removal by hand, play in the example app and unplug or disable the output device in Sound settings. The app should switch to paused, and pressing play should continue on the new default device.

`android_playback_test.dart` runs on the device, so it can't inspect the stream from outside. Besides the shared steps, it checks audio focus: a transient loss that allows ducking keeps playing, a transient loss pauses and the regained focus resumes, pausing while waiting for focus cancels the resume, and a permanent loss pauses until the app plays again. To take focus away, it calls the `flutter_pcm_example/focus` channel in the example's `MainActivity`, which requests focus with its own listener; Android tracks focus per listener, so this competes with the player inside the same app. To check a real call by hand, play in the example app and simulate a call with `adb emu gsm call 5551234` and then `adb emu gsm cancel 5551234`. During the call, `adb shell dumpsys audio` should show our player `paused`, and afterwards `started`.

It also asks the host for what an app can't do: it calls the `flutter_pcm_example/host` channel in `MainActivity`, which logs the request as `<id> <command>` with the tag `flutter_pcm_host` and replies when a broadcast with that id arrives. `.github/scripts/android_test.sh` follows that log, runs the command through adb as root and sends the broadcast, so the test must run through the script, on an emulator whose image allows `adb root` (`google_apis`, not `google_apis_playstore`). With it, the test sends `AUDIO_BECOMING_NOISY` (headphones unplugged), while playing and while waiting for a transient focus loss to end, and kills `audioserver`. Killing the server doesn't reach the player's failed-write path: `AudioTrack` restores itself (while the server is down, its calls wait for it), so playback goes on unreported. The `ERROR_DEAD_OBJECT` handling stays untested.

`darwin_playback_test.dart` runs on macOS or iOS. On iOS it adds the session notifications, posted through the `flutter_pcm_example/session` channel of `example/test_hooks` (none of them can be caused for real on a simulator): an interruption pauses, and its end resumes only with `shouldResume` and unless the app paused meanwhile; `oldDeviceUnavailable` (headphones unplugged) pauses until the app plays again, also cancelling a resume after an interruption; and a media services reset pauses, after which playing builds a new audio unit.

The example app has `windows/`, `linux/` and `android/` runners. To try the Darwin code, first run `flutter create --platforms=macos,ios .` in `example/`. The Darwin runners aren't checked in, so that they follow the Flutter version: native code that the tests need there lives in `example/test_hooks`, an iOS-only plugin (a dev dependency of the example) that the generated runners register by themselves.

### CI
`.github/workflows/ci.yml` runs on pull requests and on pushes to `main`; other branches can be run by hand with `gh workflow run CI --ref <branch>`. It has one job per platform, and each runs its platform's integration test and then `play_before_setup_test.dart`:
- **linux**: analyze, widget test, and `linux_playback_test.dart`. The runner has no session or sound card. The job starts a user systemd manager with `loginctl enable-linger`, so the test's `systemctl --user` restarts work, and runs PipeWire with a 5.1 null sink defined in a config file, so the sink survives restarts and our stereo stream is remapped. It uses `xvfb-run`. It builds with clang 19 through symlinks on `PATH`, because Flutter always uses plain `clang++`, and Ubuntu 24.04's clang 18 can't use `std::expected` from libstdc++ 14.
- **android**: builds the APK, then runs `android_playback_test.dart` on API 24 and API 35 emulators (KVM). API 24, the minSdk, runs the code for before Android 8 (the deprecated focus API, and the player ducking itself). Emulator audio stays enabled. Installing the app sometimes hangs (seen on API 24), so `.github/scripts/android_test.sh` (which also runs `adb root` and answers the test's host requests) turns off the package verifier, waits for the package manager, and gives each test file 5 minutes and one retry after uninstalling the app.
- **windows**: installs the VB-CABLE virtual sound card (`LABSN/sound-ci-helpers`), starts `Audiosrv`, and runs `windows_playback_test.dart`. The runner's MSVC builds with `/WX`, and newer versions warn about more than older ones.
- **darwin**: installs the Background Music virtual device (`LABSN/sound-ci-helpers`), generates the `macos/` and `ios/` runners with `flutter create`, and builds and runs `darwin_playback_test.dart` on macOS and on a booted iPhone simulator. Installing or launching on the simulator sometimes hangs, so each iOS test file gets 10 minutes and one retry on an erased and rebooted simulator.

The Flutter version is pinned in `FLUTTER_VERSION`.

## Architecture

### Dart API: `lib/flutter_pcm.dart`
The whole public API is the static class `FlutterPcm`, which talks over one `MethodChannel('flutter_pcm')`.

Dart → native calls:
- `setup` returns `{frequency, channels}`. The sample format is always float32, and `channels` is always 2.
  On failure every backend returns an error: `already_set_up` for a second call, `setup_failed` otherwise (with a message). Dart throws it as a `PlatformException` and restores the previous callbacks.
- `setPlaying(bool)`
- `setVolume(double)` (returns `Future<void>` in Dart, like `setPlaying`)
- `getVolume`

Volume is a linear gain (amplitude) from 0 to 1 on every platform. Every backend clamps it to 0..1 and ignores NaN. Before `setup`, `getVolume` returns 1, or the value given to `setVolume`; `setup` applies a volume set before it. On Windows and Linux the volume is the app's volume in the system mixer, which the system remembers between runs (a volume set before `setup` replaces it). Android and Darwin have no per-app mixer volume, so it is a gain the player applies, starting at 1 on every launch.

Native → Dart calls (handled in `_channelMethodCallHandler`):
- `getSamples(int maxFrames)`: Dart must return a `Float32List` of interleaved samples (`SampleCallback`, whose argument is named `maxFrames`). It arrives as `std::vector<float>` on Windows, `FL_VALUE_TYPE_FLOAT32_LIST` on Linux, `FloatArray` on Android and `.float32` typed data on Darwin. At most one request is outstanding at a time. Native code never blocks on the reply and never gives up on it: a late reply is still played, also when it arrives while paused (it is written on resume). Pausing keeps the buffered audio too, so every frame Dart returns is played unless the device fails. A reply always fits in one write, since nothing is written while a request is outstanding. The exception is a reply written to a device reopened after a failure, whose buffer may be smaller; what doesn't fit is dropped. An error (including a callback that throws) or non-`Float32List` reply counts as empty, and the next request comes after 10 ms on every backend (on Windows the wait rounds up to the timer tick, about 16 ms by default). That is short enough to retry several times before the buffer runs out, and long enough not to keep the CPU and the UI thread busy. A call to Dart is only really lost if its isolate goes away (hot restart); that isn't handled yet, and a second `setup()` currently fails. The argument counts **frames** (one sample per channel). The public docs only promise anything from one frame up to about 100 ms; apps shouldn't depend on the per-platform sizes (Darwin always asks for a full buffer, the others for the free space, and Android may ask for a few frames while refilling). Returning fewer frames is allowed. Native code keeps at most the requested frames and drops a trailing partial frame.
- `onVolumeChanged(double)`: the session volume was changed outside the app (for example in the Windows volume mixer).
- `onPlayingChanged(bool)`: the system paused or resumed playback on its own, or refused a `setPlaying(true)`. Windows, Linux and Android send it when the audio device or server fails; Android also sends it for audio focus changes, and iOS for interruptions, unplugged headphones and media services resets. On macOS the default output unit follows device changes by itself.

### Windows: `windows/`
- `flutter_pcm_plugin_c_api.cpp` is the registration entry point (`FlutterPcmPluginCApi` in pubspec).
- `FlutterPcmPlugin` (`flutter_pcm_plugin.{h,cpp}`) handles the method channel. Method names are dispatched with a constexpr string hash (`hash("setup")`).
  - **Threading**: Native → Dart messages must be sent on the platform thread (the engine logs an error in debug builds otherwise; only replies to Dart → native calls may come from any thread), and the plugin registrar has no way to post a task to it. The audio thread therefore calls `CallSampleCallback`, `CallVolumeCallback` and `CallPlayingCallback`, which queue a `FlutterMethodInvocation` under a mutex and `PostMessage(top_level_window_, WM_PROCESS_INVOCATIONS)`. A top-level WindowProc delegate drains the queue on the UI thread. The `getSamples` reply is handed to `PcmPlayer::OnSamples` on the platform thread, guarded by a `weak_ptr` token (`alive_`) in case the plugin is gone. The delegate is unregistered in the plugin destructor, before `pcm_player_` is torn down.
  - `top_level_window_` is captured during `setup` as the root ancestor (`GA_ROOT`) of the implicit view's HWND (`GetViewById(0)`), because the delegate only runs in the top-level window's WindowProc. `setup` fails if there is no implicit view. (It used to be `GetActiveWindow()`, which returned null when the app had no focus, so no message reached Dart.)
- `PcmPlayer` (`pcm_player.{h,cpp}`) owns a dedicated audio thread (`ThreadRunner`).
  - The thread opens the device in `OpenDevice` (COM objects held in a `Device` struct): the default render endpoint, a float32 stereo `WAVEFORMATEXTENSIBLE` at the mix format's rate (`FloatFormat`; `AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM` converts to the mix format's sample type and channel layout), a 100 ms shared-mode buffer, and `IAudioSessionEvents` for volume and disconnect notifications.
  - It fulfills the setup promise with the `AudioFormat`, then loops in `ThreadMainLoop`.
  - The stream only runs while playing: the loop calls `Start()` when playback starts and `Stop()` when it pauses, which keeps the buffered audio for resuming and leaves the session inactive. While paused, it waits on a condition variable. While playing, it sleeps until about half the buffer is free, then writes the last reply in full, or else requests frames from Dart and waits on the condition variable for `OnSamples`.
  - If a WASAPI call fails (typically `AUDCLNT_E_DEVICE_INVALIDATED`) or the session is disconnected, the thread releases the device, pauses and sends `onPlayingChanged(false)` if it was playing, then waits without a device (the thread does not exit). When `setPlaying(true)` wakes it, it opens the current default endpoint with the original `WAVEFORMATEXTENSIBLE`, which Windows converts, and re-applies the volume. If that fails, it pauses and sends `onPlayingChanged(false)` again. Because the thread reopens the device, `setPlaying` returns before the outcome is known. WASAPI does not follow default-device changes by itself.
  - Volume is the session's `ISimpleAudioVolume` master volume, an amplitude gain (measured once in CI by capturing the endpoint through WASAPI loopback: 0.5 gives −6.02 dB, 0.1 gives −20 dB). `set_volume` clamps it, because `SetMasterVolume` fails outside 0..1, and a failed `SetMasterVolume` counts as a device failure. `OpenDevice` reads the session's volume, unless the app set one before `setup` or the device is being reopened; then it applies ours.
  - Volume set from the app uses `CONTEXT_GUID` as the event context, so the change does not echo back as `onVolumeChanged`. Notifications that don't change the volume are ignored too; Windows sends one when the audio service stops.
  - `Teardown()` (called from the destructor) sets `kExiting` and joins the thread.
- Requires **C++23**: `std::expected`, `std::out_ptr`, `std::format`.
- Any new `.cpp`/`.h` file must be added to `PLUGIN_SOURCES` in `windows/CMakeLists.txt`.

### Linux: `linux/`
- `flutter_pcm_plugin.cc` is a GObject plugin using the `flutter_linux` C API.
  - Native → Dart calls are moved to the GTK main thread with `g_idle_add_full`. This replaces the Windows `PostMessage` queue. A `SampleRequest` carries a `std::promise` that the async `invoke_method` reply fulfills.
  - Each queued call holds its own ref on the `FlMethodChannel`. Plugin `dispose` deletes the `PcmPlayer` (joining its threads) before it releases the channel.
  - The channel's handler holds a ref on the plugin and the plugin holds the channel, the same pattern as the template and the official plugins. In practice the plugin lives until the process exits.
- `PcmPlayer` (`pcm_player.{h,cc}`) mirrors the Windows class, using `pa_threaded_mainloop`.
  - All PulseAudio state is guarded by the mainloop lock. `pa_threaded_mainloop_wait`/`signal` is the only condition variable; the write, state and operation callbacks and the setters all signal it.
  - The format is `PA_SAMPLE_FLOAT32NE` stereo (an explicit front-left, front-right channel map) at the server's default rate. The server converts the sample type and remaps the channels to the sink's. The buffer is 100 ms, with `minreq` at half.
  - The stream starts corked. `setPlaying` corks or uncorks it.
  - `audio_thread_` waits until `writable >= minreq`, then writes the last reply in full, or else requests `writable / frame_size` frames from Dart and waits on the mainloop for `OnSamples`. The plugin's `SampleRequest` holds a ref on the plugin, so the reply can reach the player.
  - If the stream or context fails (typically the server restarted), the audio thread drops the context and stream, pauses and sends `onPlayingChanged(false)` if it was playing, then waits with `stream_` null (the thread does not exit). The mainloop survives. When `setPlaying(true)` wakes it, the thread reconnects with the stored `sample_spec_` (the server converts), and creates the stream with the last known volume (`pa_volume_`, which keeps a mixer boost above 100%). If that fails, it pauses and sends `onPlayingChanged(false)` again. `set_play_state` only corks a stream that is ready; a stream that connects later catches up with the play state. Removing a sink is not a failure; the server moves the stream.
  - Volume is the sink-input volume, converted with `pa_sw_volume_from_linear`/`pa_sw_volume_to_linear`. PulseAudio's scale is cubic, so the mixer shows 0.5 as 79%. Mixer volumes above 100% are reported as 1. Setup reads the sink-input volume (restored by the server), unless the app set one before `setup`; then it passes ours to `pa_stream_connect_playback`, so the stream is created with it and the server doesn't restore its own.
  - External changes arrive through a sink-input subscription. Echoes of our own changes are suppressed by ignoring sink-input info while `pending_volume_sets_ > 0`; this works because replies arrive in request order.
- Builds as C++23 (`target_compile_features` in `linux/CMakeLists.txt`), with `-Wall -Werror` from the runner's `apply_standard_settings`. Links `libpulse` via pkg-config; build hosts need `libpulse-dev`.

### Android: `android/`
- Kotlin with no JNI or NDK; minSdk 24. Package and namespace `com.example.flutter_pcm`.
- `FlutterPcmPlugin.kt` handles the method channel. The audio thread's `getSamples` requests are posted to the main looper, and the reply is handed to `PcmPlayer.onSamples`.
- `PcmPlayer.kt` uses an `AudioTrack` in stream mode. The format is fixed at float32 stereo at the device's native rate (`PROPERTY_OUTPUT_SAMPLE_RATE`), which is the mixer's fast path. The buffer is 100 ms.
  - The audio thread works out free space from `playbackHeadPosition` (an unsigned 32-bit value that wraps). Once half the buffer is free, it requests that many frames and writes them **non-blocking**, because a blocking write on a paused track would stall. Samples that didn't fit (only possible on a rebuilt track) are logged and dropped. After an underrun (`underrunCount` went up), and after a pause, the track only starts once its buffer is full, so the thread then requests whatever is writable until it is.
  - Volume is a per-track gain (`AudioTrack.setVolume`). Android has no per-app mixer volume, so `onVolumeChanged` is never sent.
  - `setPlaying(true)` requests `AUDIOFOCUS_GAIN`. If focus is denied, playback stays paused and `onPlayingChanged(false)` is sent. A transient loss pauses playback, and regaining focus resumes it; each change is reported. A permanent loss, or `ACTION_AUDIO_BECOMING_NOISY` (headphones unplugged), pauses until the app plays again, including when it happens while playback waits for a transient loss to end. Besides `PAUSED`/`PLAYING`/`EXITING`, `PlayState` has `PENDING` ("start as soon as possible"). It covers `setPlaying(true)` before `setup()` and waiting for a transient focus loss to end; the audio thread treats it as paused. Ducking is left to the system (Android 8+), except below 8, where the player ducks itself.
  - If a track write fails (for example `ERROR_DEAD_OBJECT`), playback pauses, `onPlayingChanged(false)` is sent and the track is dropped. The next `setPlaying(true)` rebuilds it with the format reported by `setup()`.
  - `release()` (from `onDetachedFromEngine`) sets the exiting state and joins the thread.

### Darwin: `darwin/flutter_pcm/Sources/flutter_pcm/`
- `FlutterPcmPlugin.swift` handles the method channel. Everything runs on the main thread, so no thread hopping is needed for channel calls.
- `PcmPlayer.swift` owns an output `AUAudioUnit`: `DefaultOutput` on macOS (follows the default device by itself), `RemoteIO` on iOS (with an `AVAudioSession` in the playback category, activated on play and deactivated on every pause except an interruption, which the system has already deactivated).
  - The format is fixed at float32 **interleaved** stereo at the hardware rate, set on `inputBusses[0]`; the unit converts. On iOS, `setup` reads the rate after briefly activating the session with `.mixWithOthers` (an inactive session may report a stale rate, and a mixable one doesn't interrupt other apps), and `maximumFramesToRender` is 4096 (screen locked). A failed `setup` leaves the player not set up, so it can be retried.
  - The render callback (`outputProvider`) is real-time and asks for a few hundred frames at a time, so it can't call Dart. It plays from a `SampleQueue` and captures only the queue and a `DispatchSourceUserDataAdd` on the main queue, not the player, so the player can be released.
  - `setPlaying` starts and stops the hardware. `PlayState` is `paused`, `playing` or `pending` ("start as soon as possible"); `pending` covers `setPlaying(true)` before `setup()` and waiting for an iOS interruption to end. Volume is a gain applied while copying (`vDSP_vsmul`); there's no per-app mixer, so `onVolumeChanged` is never sent.
  - iOS: an interruption pauses and reports; when it ends with `shouldResume`, playback resumes and reports. `oldDeviceUnavailable` route changes (headphones unplugged) pause until the app plays again. A media services reset pauses and drops the unit; the next play rebuilds it.
- `SampleQueue.swift` is the double buffer. Each buffer holds `max(rate / 20, maximumFramesToRender)` frames (a render call must fit in one buffer). The render thread reads the front buffer, counting frames read; when it is used up and the back buffer is ready, it swaps them and signals the dispatch source, whose handler asks Dart to fill the new back buffer. If the back buffer isn't ready, it plays silence. The fields are guarded by an `os_unfair_lock`; the render thread only uses `trylock`, and the main thread holds it just to read or flip fields. The back buffer's samples are copied without the lock, since the render thread doesn't touch an unready back buffer. A reply that arrives while paused is kept, like on the other platforms. The retry after an empty reply uses a `.strict` `DispatchSourceTimer`: with `asyncAfter`'s default leeway, macOS stretched the 10 ms to about 37 ms on average for a background app in CI.

There is no Swift toolchain on this machine; CI builds and tests both macOS and iOS.

The plugin supports both Swift Package Manager (`darwin/flutter_pcm/Package.swift`, which Flutter finds at `darwin/<plugin name>/`) and CocoaPods (`darwin/flutter_pcm.podspec`, whose `source_files` point into the package's `Sources/flutter_pcm/`). Both link `AVFoundation`, `AudioToolbox` and `Accelerate`, with deployment targets iOS 15 and macOS 12 (so no `Synchronization.Atomic`); keep them in sync. New Swift files go in `darwin/flutter_pcm/Sources/flutter_pcm/`.

## Known issues / gotchas
- There is no `teardown` in the Dart API. Native players are torn down only when the plugin is destroyed.

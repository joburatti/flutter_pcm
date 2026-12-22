# CLAUDE.md

`flutter_pcm` is a Flutter plugin that plays raw PCM by pull: when the output device needs data, native code calls into Dart for a block of samples. Samples are interleaved float32 stereo on every platform, at the device's own rate (reported by `setup()`), so nothing resamples; the system maps stereo onto the device's layout. `channels` stays in the API so that surround can be offered later.

Backends: Windows (WASAPI, shared mode), Linux (PulseAudio client API; on this machine PipeWire through `pipewire-pulse`), Android (`AudioTrack`, Kotlin), iOS/macOS (`AUAudioUnit`, in `darwin/` with `sharedDarwinSource: true`). No web. Darwin playback hasn't been checked by ear.

## Writing docs & comments

Claude is the main reader of both. Write for a reader who has the code open.

- **Comments say why, never what.** Keep the non-obvious constraint, the rejected obvious alternative ("not X, because Y"), the threading or ordering invariant. Delete anything that restates the next lines.
- **No history.** No incident narratives, "used to", shipped/phase status, dates, or lists of what was tried. State the rule and one line of why; git log holds the story.
- **CLAUDE.md holds constraints and procedures**, not descriptions of code that can be read directly. If a section only explains what a file does, it belongs nowhere.
- Checklists and design notes are for work not yet done. Once it's done, fold the surviving constraints into CLAUDE.md and delete the note.
- The dartdoc of the public API in `lib/` is for the plugin's users: it states the contract, so it says what.

## Commands

This machine has the Flutter SDK (`~/flurp/flutter`, linked into `~/.local/bin`) and the Android SDK (`~/Android/Sdk`, with an emulator), so Linux and Android build and test here. Windows and Darwin need their own hosts or CI; there is no Swift toolchain here.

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
cd example && flutter test integration_test/prevent_sleep_test.dart -d linux     # desktop; Windows needs admin
```

## Integration tests

- **Run one file per `flutter test` command**: on desktop, the app for a second file fails to launch ("Unable to start the app on the device").
- `setup` succeeds once per process, so each file uses one `Playback` (`integration_test/common.dart`) and takes its steps in order. `play_before_setup_test.dart` is a file of its own because the platform tests check that `setup` alone doesn't play.
- **The Linux test restarts `pipewire`/`pipewire-pulse`, and the Windows test stops `Audiosrv`** (which needs admin rights). Both briefly interrupt the machine's other audio.
- Windows: stopping the service is the device failure that works on CI. VB-CABLE refuses `Disable-PnpDevice`, and its endpoint stays enabled after `pnputil /disable-device`. A PowerShell command run with `-Command` needs `$ErrorActionPreference = 'Stop'`, or a failing cmdlet still exits with 0.
- Android: **run through `.github/scripts/android_test.sh`, on a `google_apis` image** (not `google_apis_playstore`). The test asks the host for what needs root (`AUDIO_BECOMING_NOISY`, killing `audioserver`) by logging `<id> <command>` under the tag `flutter_pcm_host`, and the script runs it through `adb root` and answers with a broadcast. Killing `audioserver` doesn't reach the failed-write path (`AudioTrack` restores itself), so the `ERROR_DEAD_OBJECT` handling is untested.
- Darwin: the `macos/` and `ios/` runners aren't checked in, so that they follow the Flutter version. Run `flutter create --platforms=macos,ios .` in `example/` first. Native code the tests need goes in `example/test_hooks`, an iOS-only plugin (a dev dependency of the example) that the generated runners register by themselves. The iOS session notifications are posted from there, since none can be caused on a simulator.

Checking by hand what the tests can't:
- Windows device removal: play in the example app and unplug or disable the output device in Sound settings. The app should switch to paused, and pressing play should continue on the new default device.
- Android phone call: play, then `adb emu gsm call 5551234` and `adb emu gsm cancel 5551234`. During the call `adb shell dumpsys audio` should show our player `paused`, afterwards `started`.

## CI

`.github/workflows/ci.yml` runs on pull requests and pushes to `main`; run another branch with `gh workflow run CI --ref <branch>`. The Flutter version is pinned in its `FLUTTER_VERSION`. How each runner gets an audio device, and the retries for hanging emulator and simulator installs, are commented there.

What CI demands of the code:
- Windows: the runner's MSVC builds with `/WX`, and newer versions warn about more than older ones.
- Linux: builds with clang 19 (symlinked as `clang++`, which Flutter always uses), because Ubuntu 24.04's clang 18 can't use `std::expected` from libstdc++ 14.
- Android: the API 24 job (the minSdk) is the only coverage of the code for before Android 8 (the deprecated focus API, and the player ducking itself).

## The channel contract

The public API is the static class `FlutterPcm` (`lib/flutter_pcm.dart`) over `MethodChannel('flutter_pcm')`. Every backend must behave the same; when changing one, check the others against this.

- `setup` returns `{frequency, channels}`; `channels` is always 2. It fails with `already_set_up` on a second call and `setup_failed` (with a message) otherwise; a failed `setup` can be retried. Dart restores the previous callbacks on failure.
- `setPlaying(true)` before `setup` starts playback once `setup` has run. The reply to `setPlaying` goes out before any `onPlayingChanged` it causes.
- **Volume is a linear gain (amplitude), clamped to 0..1, NaN ignored.** Before `setup`, `getVolume` returns 1 or the value set; `setup` applies a volume set before it, replacing the one the system remembered. On Windows and Linux it is the app's volume in the system mixer, which the system remembers between runs; changes from outside are reported through `onVolumeChanged`, ours never echo back. Android and Darwin have no per-app mixer volume: it is a gain the player applies, 1 on every launch, and `onVolumeChanged` is never sent.
- `getSamples(maxFrames)` counts **frames**. At most one request is outstanding.
  - Native code never blocks on the reply and never gives up on it: a late reply is played, also one that arrives while paused (written on resume), and pausing keeps the buffered audio. So every frame Dart returns is played unless the device fails.
  - Nothing is written while a request is outstanding, so a reply always fits. Only a device reopened after a failure may have a smaller buffer; what doesn't fit is dropped.
  - Native code keeps at most `maxFrames` frames and drops a trailing partial frame. An error, a throwing callback or a non-`Float32List` reply counts as empty.
  - After an empty reply, the next request comes after 10 ms: short enough to retry several times before the buffer runs out, long enough not to keep the CPU and the UI thread busy. Windows rounds it up to the timer tick (about 16 ms).
  - The public docs promise only "one frame up to about 100 ms". Request sizes differ per platform (Darwin always asks for a full buffer, Android may ask for a few frames while refilling); don't document them.
- `onPlayingChanged(bool)`: the system paused or resumed on its own, or refused `setPlaying(true)`. Windows, Linux and Android send it when the device or server fails; Android also for a permanent focus loss and unplugged headphones; iOS for unplugged headphones and media services resets. macOS doesn't pause: the default output unit follows device changes.
- `onInterrupted()` (Android and iOS): paused by an interruption that resumes by itself, a transient focus loss or an audio session interruption. Its end sends `onPlayingChanged(true)`. If anything but `setPlaying(false)` ends the wait without resuming (a permanent loss, unplugged headphones, an interruption that ends without `shouldResume`, a failed restart), `onPlayingChanged(false)` follows, since apps keep background services up while interrupted. iOS doesn't promise an interruption's end (the public docs say so); an interruption that iOS 15 reports with reason `appWasSuspended` never ends, so it's a pause. Dart maps both messages to `PlayingState`.
- **After a device failure the audio thread survives**, paused. The next `setPlaying(true)` reopens the current default device with the format `setup` reported (the system converts), since Dart keeps producing that format, and applies the current volume. If that fails, it pauses and reports again.
- `setPreventSleep(bool)` (desktop; Android and iOS accept it and do nothing): while set, from `setPlaying(true)` until `setPlaying(false)` or `onPlayingChanged(false)`, hold the system's "don't sleep when idle" (never "keep the display on", which would block the screensaver). Each plugin tracks that playing state itself, on the platform thread, since the players only report pauses. The reason shown to the system is "Playing audio"; `prevent_sleep_test.dart` looks for it.
- Native → Dart calls are made on the platform (main) thread.
- Buffers hold about 100 ms and are refilled when about half is free.

Known gaps: there is no `teardown` in the Dart API, so native players live until the plugin is destroyed. A hot restart loses the request outstanding in the old isolate, and the new isolate's `setup()` fails with `already_set_up`.

## Windows (`windows/`)

- **Native → Dart messages must be sent on the platform thread**, and the plugin registrar can't post a task there. So the audio thread queues invocations and `PostMessage`s the top-level window, whose WindowProc delegate drains the queue. That window is the `GA_ROOT` ancestor of the implicit view (id 0), not `GetActiveWindow()`, which is null while the app has no focus.
- WASAPI doesn't follow default-device changes; reopening on `setPlaying(true)` after a failure is how playback moves. So `setPlaying` returns before the outcome is known.
- C++23 (`std::expected`, `std::out_ptr`, `std::format`). Add every new `.cpp`/`.h` to `PLUGIN_SOURCES` in `windows/CMakeLists.txt`.
- `ISimpleAudioVolume` is an amplitude gain (measured through WASAPI loopback: 0.5 gives −6.02 dB, 0.1 gives −20 dB).

## Linux (`linux/`)

- Sleep is inhibited through the XDG desktop portal's `Inhibit` (flag 4, suspend), else systemd-logind's `Inhibit("sleep", …, "block")`. logind has no inhibitor for idle sleep alone: its sleep block also refuses the user's suspend without an admin password, and the public docs say so. Outside a login session (CI), polkit refuses a sleep block unless a rule allows it.
- **Close a portal request only after its `Response` signal**, and keep the session bus connection open: the portal drops a caller's requests when its connection closes or when they are closed early, while GNOME's backend still creates the inhibitor, which then leaks until the backend restarts. There is deliberately no timeout: a portal that never answers only leaves sleep unprevented, while giving up on a request would leak whatever it creates later. Portals before 0.9 (2017), which ignore `handle_token`, aren't supported. libportal was considered and doesn't help: it does the same token and `Response` handling, closes on cancel before the `Response`, and has no logind fallback.

- PulseAudio's volume scale is cubic, so convert with `pa_sw_volume_from_linear`/`pa_sw_volume_to_linear` (the mixer shows 0.5 as 79%).
- Removing a sink isn't a failure: the server moves the stream.
- C++23, with `-Wall -Werror` from the runner's `apply_standard_settings`. Links `libpulse` via pkg-config; build hosts need `libpulse-dev`.

## Android (`android/`)

- Kotlin, no JNI or NDK; minSdk 24. Package and namespace `io.github.joburatti.flutter_pcm`.
- Focus: a permanent loss or `ACTION_AUDIO_BECOMING_NOISY` pauses until the app plays again, also while waiting for a transient loss to end. Android 8+ ducks for us; below 8 the player ducks itself.

## Darwin (`darwin/flutter_pcm/Sources/flutter_pcm/`)

- The render callback is real-time: it can't call Dart, allocate or wait, which is why `SampleQueue` exists.
- Both Swift Package Manager (`darwin/flutter_pcm/Package.swift`) and CocoaPods (`darwin/flutter_pcm.podspec`, whose `source_files` point into the package's `Sources/flutter_pcm/`) are supported. Keep their frameworks (`AVFoundation`, `AudioToolbox`, `Accelerate`) and deployment targets (iOS 15, macOS 12, so no `Synchronization.Atomic`) in sync. New Swift files go in `Sources/flutter_pcm/`.

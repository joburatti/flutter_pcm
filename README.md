# flutter_pcm

Plays raw PCM audio generated in Dart, by pull: when the output device needs
more audio, the plugin calls your callback for the next block of samples.

Samples are interleaved 32-bit float stereo, at the output device's own
sample rate, so nothing resamples them.

| Platform | Backend                          |
| -------- | -------------------------------- |
| Android  | `AudioTrack` (API 24+)           |
| iOS      | `AUAudioUnit` (iOS 15+)          |
| macOS    | `AUAudioUnit` (macOS 12+)        |
| Linux    | PulseAudio (or PipeWire's pulse) |
| Windows  | WASAPI, shared mode              |

There is no web support.

## Usage

```dart
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_pcm/flutter_pcm.dart';

late AudioFormat format;
var frame = 0;

// A 440 Hz sine wave. Return any number of frames up to maxFrames.
Float32List nextSamples(int maxFrames) {
  final samples = Float32List(maxFrames * format.channels);
  for (var i = 0; i < maxFrames; i++, frame++) {
    final v = 0.2 * sin(2 * pi * 440 * frame / format.frequency);
    for (var c = 0; c < format.channels; c++) {
      samples[i * format.channels + c] = v;
    }
  }
  return samples;
}

Future<void> start() async {
  format = await FlutterPcm.setup(
    nextSamples,
    playingCallback: (state) => print('playing: $state'),
  );
  await FlutterPcm.setPlaying(true);
}
```

- `setup` opens the audio device once per process and returns the format
  to produce: `frequency` (frames per second) and `channels` (currently
  always 2). A second call fails with `already_set_up`.
- The sample callback runs on the UI isolate and must return quickly. It
  is asked for anything from one frame up to about 100 ms of audio. An
  empty list plays nothing, and the request is repeated shortly after.
- `setPlaying(false)` pauses without losing buffered audio; every frame
  you return is played unless the device fails.
- `setVolume` takes a linear gain from 0 to 1. On Windows and Linux it is
  the app's volume in the system mixer: the system remembers it between
  runs, and changes the user makes there are reported to the
  `volumeCallback`. On Android, iOS and macOS it starts at 1 on every
  launch.
- The `playingCallback` reports when the system pauses or resumes playback
  on its own (device failure, audio focus, interruptions, unplugged
  headphones) and when it refuses `setPlaying(true)`. On Android and iOS
  it tells an interruption that will resume by itself (a phone call) from
  a pause that lasts until the app plays again. After a device failure,
  the next `setPlaying(true)` opens the current default device.
- `setPreventSleep(true)` keeps the computer from going to sleep by itself
  while playing, on Windows, macOS and Linux. The display still turns off
  and the screensaver still starts.

The API docs in `lib/flutter_pcm.dart` give the details per platform.

## Building

- **Linux**: needs the PulseAudio client headers (`libpulse-dev` on
  Debian and Ubuntu), and C++23 support from the `clang++` that Flutter
  builds with: Clang 19 or later with libstdc++ 13 or later. On Ubuntu
  24.04, whose default is Clang 18, install `clang-19` and put it first
  on the path as `clang++`.
- **Windows**: needs a Visual Studio 2022 toolchain with C++23 support.
- **iOS**: playback uses the `playback` audio session category. To keep
  playing in the background, add `audio` to `UIBackgroundModes` in the
  app's `Info.plist`.

## Limitations

- iOS and macOS playback passes the integration tests but hasn't yet
  been listened to on real hardware.
- There is no teardown: the player lives as long as the app.
- After a hot restart, `setup` fails with `already_set_up`; use a full
  restart.
- Output is stereo only; on surround setups the system maps it onto the
  device.

## License

LGPL-3.0 (see `LICENSE`, which supplements the GPL-3.0 in `COPYING`).

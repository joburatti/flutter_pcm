// Android-only integration test: plays silence through AudioTrack.
//
// Run from example/ with:
//   ../.github/scripts/android_test.sh integration_test/android_playback_test.dart
// on an emulator with a google_apis image, where adb can run as root.
//
// The test runs on the device, so it can't inspect the stream from the
// outside the way the Linux test does with pactl. Audio focus is taken away
// through a channel in the example's MainActivity, which requests focus
// itself the way a phone call or another app would. What needs root
// (unplugging headphones, restarting the audio server) is asked of the host
// through another channel there, which the script answers.

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'package:flutter_pcm/flutter_pcm.dart';

import 'common.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('playback, pause, volume and audio focus', (
    WidgetTester tester,
  ) async {
    final playback = Playback();
    final source = playback.source;
    final playingChanges = playback.playingChanges;

    await playback.setup();

    await playback.play();
    // Volume is a per-track gain; nothing reports it back
    await playback.expectVolumesApplied();
    await playback.pause();
    await playback.resume();
    await playback.expectOddRepliesHandled();

    const focus = MethodChannel('flutter_pcm_example/focus');
    // Takes focus as `gain` (permanently), `transient` or `duck` (transient,
    // letting others duck)
    Future<void> takeFocus(String kind) async {
      expect(await focus.invokeMethod<bool>('request', kind), isTrue);
      await Future.delayed(const Duration(milliseconds: 300));
    }

    Future<void> returnFocus() async {
      await focus.invokeMethod<void>('abandon');
      await Future.delayed(const Duration(milliseconds: 300));
    }

    // A transient loss that lets us duck (like a notification) keeps playing.
    // Since Android 8 the system lowers our volume; before, the player does.
    // Neither changes the volume the app set.
    await takeFocus('duck');
    final duckedFrom = source.framesRequested;
    await Future.delayed(const Duration(milliseconds: 300));
    expect(source.framesRequested, greaterThan(duckedFrom));
    expect(await FlutterPcm.getVolume(), closeTo(0.5, 0.001));
    await returnFocus();
    expect(await FlutterPcm.getVolume(), closeTo(0.5, 0.001));
    expect(playingChanges, isEmpty);

    const playing = PlayingState.playing;
    const paused = PlayingState.paused;
    const interrupted = PlayingState.interrupted;

    // A transient focus loss (like a phone call) interrupts, and regaining
    // focus resumes. Both are reported.
    await takeFocus('transient');
    expect(playingChanges, [interrupted]);
    await playback.expectNoPulling();
    final resumedFrom = source.framesRequested;
    await returnFocus();
    expect(playingChanges, [interrupted, playing]);
    await Future.delayed(const Duration(milliseconds: 300));
    expect(source.framesRequested, greaterThan(resumedFrom));

    // Pausing while waiting for focus cancels the resume, without a report
    await takeFocus('transient');
    expect(playingChanges, [interrupted, playing, interrupted]);
    await FlutterPcm.setPlaying(false);
    await returnFocus();
    expect(playingChanges, [interrupted, playing, interrupted]);
    await playback.expectNoPulling();

    // A permanent loss pauses until the app plays again
    await FlutterPcm.setPlaying(true);
    await Future.delayed(const Duration(milliseconds: 300));
    await takeFocus('gain');
    expect(playingChanges, [interrupted, playing, interrupted, paused]);
    await returnFocus();
    expect(playingChanges, [interrupted, playing, interrupted, paused]);
    await playback.expectNoPulling();

    // Playing again takes focus back
    final replayedFrom = source.framesRequested;
    await FlutterPcm.setPlaying(true);
    await Future.delayed(const Duration(milliseconds: 500));
    expect(source.framesRequested, greaterThan(replayedFrom));
    expect(playingChanges, [interrupted, playing, interrupted, paused]);

    // Unplugging headphones pauses until the app plays again
    await runOnHost('becoming-noisy');
    expect(playingChanges, [interrupted, playing, interrupted, paused, paused]);
    await playback.expectNoPulling();
    final unpluggedFrom = source.framesRequested;
    await FlutterPcm.setPlaying(true);
    await Future.delayed(const Duration(milliseconds: 500));
    expect(source.framesRequested, greaterThan(unpluggedFrom));

    // Also while waiting for a transient focus loss to end: the resume is
    // cancelled, and the pause is reported after the interruption
    final beforeInterruption = [...playingChanges];
    await takeFocus('transient');
    expect(playingChanges, [...beforeInterruption, interrupted]);
    await runOnHost('becoming-noisy');
    await returnFocus();
    expect(playingChanges, [...beforeInterruption, interrupted, paused]);
    await playback.expectNoPulling();
    await FlutterPcm.setPlaying(true);
    await Future.delayed(const Duration(milliseconds: 300));

    // A restart of the audio server is hidden from the app: AudioTrack
    // restores itself, and playback goes on without a report. (So the
    // player's own handling of a failed write, ERROR_DEAD_OBJECT, can't be
    // reached this way.)
    final beforeRestart = [...playingChanges];
    await runOnHost('kill-audioserver');
    await Future.delayed(const Duration(seconds: 1));
    await playback.expectNormalRate();
    expect(playingChanges, beforeRestart);

    await FlutterPcm.setPlaying(false);
  });
}

const _host = MethodChannel('flutter_pcm_example/host');

/// Asks the host to run [command] through adb as root, and waits until it
/// has. Only works when run by `.github/scripts/android_test.sh`.
Future<void> runOnHost(String command) async {
  await _host
      .invokeMethod<void>('run', command)
      .timeout(
        const Duration(seconds: 30),
        onTimeout: () => fail(
          'The host didn\'t run "$command". Run this test with '
          '.github/scripts/android_test.sh.',
        ),
      );
  // Let the effects reach Dart
  await Future.delayed(const Duration(milliseconds: 300));
}

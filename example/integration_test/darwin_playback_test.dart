// macOS and iOS integration test: plays silence through an output audio unit.
//
// Run with: flutter test integration_test/darwin_playback_test.dart -d macos
// (or -d <iOS simulator or device>)
//
// The test can't inspect the stream from the outside. On iOS, it posts the
// audio session's notifications for interruptions, unplugged headphones and
// media services resets through a channel of the test_hooks plugin
// (example/test_hooks), since none of them can be caused for real on a
// simulator.

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'package:flutter_pcm/flutter_pcm.dart';

import 'common.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('playback, pause and volume', (WidgetTester tester) async {
    final playback = Playback();

    await playback.setup();

    await playback.play();
    // Volume is a gain applied by the player; nothing reports it back
    await playback.expectVolumesApplied();
    await playback.pause();
    await playback.resume();
    await playback.expectOddRepliesHandled();

    if (Platform.isIOS) {
      await expectSessionNotificationsHandled(playback);
    }

    await FlutterPcm.setPlaying(false);
  });
}

const _session = MethodChannel('flutter_pcm_example/session');

/// Posts an audio session notification, as the system would
Future<void> post(String notification, [bool? shouldResume]) async {
  await _session.invokeMethod<void>(notification, shouldResume);
  // Let the reports reach Dart
  await Future.delayed(const Duration(milliseconds: 300));
}

/// Checks the iOS session notifications. Call while playing.
Future<void> expectSessionNotificationsHandled(Playback playback) async {
  final playingChanges = playback.playingChanges;

  Future<void> expectPulling() async {
    final from = playback.source.framesRequested;
    await Future.delayed(const Duration(milliseconds: 500));
    expect(playback.source.framesRequested, greaterThan(from));
  }

  Future<void> play() async {
    await FlutterPcm.setPlaying(true);
    await expectPulling();
  }

  const playing = PlayingState.playing;
  const paused = PlayingState.paused;
  const interrupted = PlayingState.interrupted;

  // An interruption (like a phone call) pauses, and its end resumes when the
  // system says playback should. Both are reported.
  await post('interruptionBegan');
  expect(playingChanges, [interrupted]);
  await playback.expectNoPulling();
  await post('interruptionEnded', true);
  expect(playingChanges, [interrupted, playing]);
  await expectPulling();

  // When the system says playback shouldn't resume, it stays paused until
  // the app plays again
  await post('interruptionBegan');
  await post('interruptionEnded', false);
  expect(playingChanges, [interrupted, playing, interrupted, paused]);
  await playback.expectNoPulling();
  await play();

  // Pausing during an interruption cancels the resume, without a report
  playingChanges.clear();
  await post('interruptionBegan');
  await FlutterPcm.setPlaying(false);
  await post('interruptionEnded', true);
  expect(playingChanges, [interrupted]);
  await playback.expectNoPulling();
  await play();

  // Unplugging headphones pauses until the app plays again
  playingChanges.clear();
  await post('oldDeviceUnavailable');
  expect(playingChanges, [paused]);
  await playback.expectNoPulling();
  await play();

  // Also during an interruption: the resume is cancelled, and the pause is
  // reported after the interruption
  playingChanges.clear();
  await post('interruptionBegan');
  await post('oldDeviceUnavailable');
  await post('interruptionEnded', true);
  expect(playingChanges, [interrupted, paused]);
  await playback.expectNoPulling();
  await play();

  // A media services reset pauses and drops the audio unit. Playing again
  // builds a new one, which plays at the normal rate.
  playingChanges.clear();
  await post('mediaServicesReset');
  expect(playingChanges, [paused]);
  await playback.expectNoPulling();
  await FlutterPcm.setPlaying(true);
  await playback.expectNormalRate();
  expect(playingChanges, [paused]);
}

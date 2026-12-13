// Integration test for Windows, macOS and Linux: setPreventSleep keeps the
// computer from going to sleep while playing, and only then. Checked in the
// system's own list of what keeps it awake.
//
// Run with: flutter test integration_test/prevent_sleep_test.dart -d <device>
//
// On Windows `powercfg /requests` needs admin rights. On Linux the inhibitor
// is found in systemd-logind's list or, through the desktop portal, in GNOME
// session's; other desktops' portals aren't checked.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'package:flutter_pcm/flutter_pcm.dart';

import 'common.dart';

const _reason = 'Playing audio';

Future<String> _run(String executable, List<String> arguments) async {
  final res = await Process.run(executable, arguments);
  return '${res.stdout}';
}

// The reasons GNOME session lists inhibitors for, if it runs
Future<String> _gnomeSessionReasons() async {
  final list = await _run('gdbus', [
    'call', '--session', '--dest', 'org.gnome.SessionManager', //
    '--object-path', '/org/gnome/SessionManager',
    '--method', 'org.gnome.SessionManager.GetInhibitors',
  ]);
  final reasons = StringBuffer();
  for (final path in RegExp(
    r"'(/org/gnome/SessionManager/Inhibitor\d+)'",
  ).allMatches(list).map((m) => m[1]!)) {
    reasons.write(
      await _run('gdbus', [
        'call', '--session', '--dest', 'org.gnome.SessionManager', //
        '--object-path', path,
        '--method', 'org.gnome.SessionManager.Inhibitor.GetReason',
      ]),
    );
  }
  return '$reasons';
}

/// Whether the system lists our request to stay awake
Future<bool> sleepPrevented() async {
  // Requests are asynchronous on Linux
  await Future.delayed(const Duration(milliseconds: 500));
  if (Platform.isWindows) {
    return (await _run('powercfg', ['/requests'])).contains(_reason);
  }
  if (Platform.isMacOS) {
    return (await _run('pmset', ['-g', 'assertions'])).contains(_reason);
  }
  return (await _run('systemd-inhibit', [
        '--list',
        '--no-pager',
      ])).contains(_reason) ||
      (await _gnomeSessionReasons()).contains(_reason);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('prevent sleep', (WidgetTester tester) async {
    final playback = Playback();

    // Not before setup, though playing is asked for, since nothing plays
    // if setup fails
    await FlutterPcm.setPreventSleep(true);
    await FlutterPcm.setPlaying(true);
    expect(await sleepPrevented(), isFalse);

    // Applies while playing
    await playback.setup(playing: true);
    expect(await sleepPrevented(), isTrue);
    await FlutterPcm.setPlaying(false);
    expect(await sleepPrevented(), isFalse);
    await FlutterPcm.setPlaying(true);
    expect(await sleepPrevented(), isTrue);

    // Toggling quickly ends in the last state
    await FlutterPcm.setPlaying(false);
    await FlutterPcm.setPlaying(true);
    await FlutterPcm.setPlaying(false);
    expect(await sleepPrevented(), isFalse);

    // Turning it off while playing lets the computer sleep again
    await FlutterPcm.setPlaying(true);
    expect(await sleepPrevented(), isTrue);
    await FlutterPcm.setPreventSleep(false);
    expect(await sleepPrevented(), isFalse);

    await FlutterPcm.setPlaying(false);
  }, skip: !(Platform.isWindows || Platform.isMacOS || Platform.isLinux));
}

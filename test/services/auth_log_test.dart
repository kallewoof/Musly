import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:musly/services/auth_log.dart';
import 'package:musly/services/device_log.dart';

import '../bootstrap.dart';

void main() {
  initializeTestEnvironment();

  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('musly_auth_log_');
    AuthLog.instance.file = () async => File('${dir.path}/auth_log.txt');
  });

  tearDown(() => dir.deleteSync(recursive: true));

  // RD: the log is appended to forever, so a phone that starts the app in the background many times a day fills
  // its storage; or the trim keeps the oldest lines, so the sign-out being explained is the one dropped.
  test('keeps only the newest lines', () async {
    final log = AuthLog.instance;
    for (var i = 0; i < log.maxLines * 2 - 1; i++) {
      log.record('event $i');
    }
    await log.record('last');

    final lines = await File('${dir.path}/auth_log.txt').readAsLines();
    expect(lines, hasLength(log.maxLines));
    expect(lines.first, endsWith('event ${log.maxLines}'));
    expect(lines.last, endsWith('last'));
  });

  // RD: the line count starts at zero in every run, so a log already long from earlier runs is never trimmed.
  test('counts the lines already in the file', () async {
    final log = DeviceLog('unused', maxLines: 3)
      ..file = () async => File('${dir.path}/other_log.txt');
    File('${dir.path}/other_log.txt').writeAsStringSync('a\nb\nc\nd\ne\n');

    await log.record('f');

    final lines = await File('${dir.path}/other_log.txt').readAsLines();
    expect(lines, hasLength(3));
    expect(lines.first, 'd');
    expect(lines.last, endsWith('f'));
  });
}

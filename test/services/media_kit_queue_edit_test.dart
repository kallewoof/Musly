import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:just_audio_media_kit/mediakit_player.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
// ignore: implementation_imports
import 'package:media_kit/src/player/native/player/real.dart' show NativePlayer;

/// Silent mono WAV of [seconds].
Uint8List _wav(int seconds) {
  const rate = 8000;
  final data = rate * 2 * seconds;
  final b = ByteData(44 + data);
  void str(int at, String s) {
    for (var i = 0; i < s.length; i++) {
      b.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  str(0, 'RIFF');
  b.setUint32(4, 36 + data, Endian.little);
  str(8, 'WAVE');
  str(12, 'fmt ');
  b.setUint32(16, 16, Endian.little);
  b.setUint16(20, 1, Endian.little);
  b.setUint16(22, 1, Endian.little);
  b.setUint32(24, rate, Endian.little);
  b.setUint32(28, rate * 2, Endian.little);
  b.setUint16(32, 2, Endian.little);
  b.setUint16(34, 16, Endian.little);
  str(36, 'data');
  b.setUint32(40, data, Endian.little);
  return b.buffer.asUint8List();
}

/// The queue edits Musly makes through the bridge it carries a patched copy of (packages/just_audio_media_kit),
/// played by the real mpv, with its output off.
void main() {
  late Directory dir;
  late List<String> files;

  setUpAll(() {
    JustAudioMediaKit.ensureInitialized();
    NativePlayer.test = true;
    dir = Directory.systemTemp.createTempSync('queue-edit');
    // Lengths 20 to 25 s tell the songs apart by the duration the bridge reports.
    files = [
      for (var i = 0; i < 6; i++)
        (File('${dir.path}/song$i.wav')..writeAsBytesSync(_wav(20 + i))).path
    ];
  });
  tearDownAll(() => dir.deleteSync(recursive: true));

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 100 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(done(), isTrue, reason: 'mpv did not get there in 5 s');
  }

  // RD: the songs before the playing one are removed one at a time, so the player reports a run of track
  // changes, which Musly takes for skips of the new picks, playing each at that song's ReplayGain.
  test(
      'removing the songs before the playing one changes its index once, and keeps it playing',
      () async {
    final player = MediaKitPlayer('queue-edit');
    addTearDown(player.release);
    PlaybackEventMessage? last;
    final indexes = <int?>[];
    final positions = <Duration>[];
    final sub = player.playbackEventMessageStream.listen((e) {
      last = e;
      indexes.add(e.currentIndex);
      positions.add(e.updatePosition);
    });
    addTearDown(sub.cancel);
    await player.load(LoadRequest(
      audioSourceMessage: ConcatenatingAudioSourceMessage(
        id: 'queue',
        children: [
          for (final f in files)
            ProgressiveAudioSourceMessage(id: f, uri: Uri.file(f).toString())
        ],
        useLazyPreparation: true,
        shuffleOrder: [for (var i = 0; i < files.length; i++) i],
      ),
      initialIndex: 4,
    ));
    await player.play(PlayRequest());
    await until(() => last?.duration == const Duration(seconds: 24));

    await until(() => last!.updatePosition > const Duration(seconds: 1));
    final before = last!.updatePosition;
    indexes.clear();
    positions.clear();
    await player.concatenatingRemoveRange(ConcatenatingRemoveRangeRequest(
        id: 'queue', startIndex: 0, endIndex: 4, shuffleOrder: [0, 1]));
    await Future<void>.delayed(const Duration(milliseconds: 500));

    // Events sent before mpv reports the move still carry the old index.
    final changes = [
      for (var i = 0; i < indexes.length; i++)
        if (i == 0 || indexes[i] != indexes[i - 1]) indexes[i]
    ];
    expect(changes, anyOf(equals([0]), equals([4, 0])));
    // The same song plays on from where it was: the bridge reports zero at the index change, then mpv's
    // position, which for a song started over would climb from zero.
    await until(() => last!.updatePosition > before);
    expect(positions.where((p) => p > Duration.zero && p < before), isEmpty);

    await player.seek(SeekRequest(position: Duration.zero, index: 1));
    await until(() => last?.duration == const Duration(seconds: 25));
    expect(last?.currentIndex, 1, reason: 'the song after it stayed next');
  });
}

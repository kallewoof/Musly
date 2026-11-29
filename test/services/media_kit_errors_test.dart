import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_media_kit/fatal_error.dart';

/// Which errors from mpv end playback, in the bridge Musly carries a patched copy of
/// (packages/just_audio_media_kit).
void main() {
  // RD: a damaged frame, which mpv drops and plays past, is taken as fatal, so the player goes idle mid-song
  // and the song stops until the stall check reloads it.
  test('a damaged frame does not end playback', () {
    expect(isFatalPlayerError('Error decoding audio.', 'http://nas/song'),
        isFalse);
    expect(isFatalPlayerError(' Error decoding audio. ', null), isFalse);
  });

  // RD: the decoder rule swallows real failures too, so a stream that cannot be opened (the server down) leaves
  // the player waiting instead of reporting the error.
  test('a song that cannot be opened, or a stream error, still does', () {
    const uri = 'http://nas/rest/stream?id=1';
    expect(isFatalPlayerError('Failed to open $uri.', uri), isTrue);
    expect(isFatalPlayerError('tcp: Connection refused', uri), isTrue);
    expect(isFatalPlayerError('Could not open audio decoder.', uri), isTrue);
  });

  // RD: a failure to open the next song, loaded ahead for gapless playback, stops the one playing.
  test('failing to open another item does not end the current one', () {
    expect(
        isFatalPlayerError('Failed to open http://nas/rest/stream?id=2.',
            'http://nas/rest/stream?id=1'),
        isFalse);
  });
}

/// What mpv's audio decoder logs, as an error, for a damaged frame: it drops the frame and plays on.
const decoderFrameError = 'Error decoding audio.';

/// Whether an error media_kit reports ends the playback of [currentUri]. Not a damaged frame mpv skipped
/// (media_kit reports every error the decoder logs), nor a failure to open another item, such as one loaded
/// ahead for gapless playback.
bool isFatalPlayerError(String error, String? currentUri) {
  if (error.trim() == decoderFrameError) return false;
  final errorUri = RegExp(r'Failed to open (.*)\.').firstMatch(error)?[1];
  return errorUri == null || errorUri == currentUri;
}

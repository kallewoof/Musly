import 'device_log.dart';

/// What started and stopped playback and where each command came from (the screen, or the system: headphones,
/// the lock screen, a car), what the audio player did, and what the system did to the audio (interruptions,
/// outputs coming and going), so a play that stutters, goes to the wrong output or lands in another app can be
/// explained afterwards.
abstract final class PlaybackLog {
  static final DeviceLog instance =
      DeviceLog('playback_log.txt', maxLines: 600);
}

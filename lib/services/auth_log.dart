import 'device_log.dart';

/// How each start found the saved login, which address it used, how the server answered, how the check ended,
/// and the languages it chose from, so an unexpected sign-out or a start stuck on "connecting" can be explained
/// afterwards.
abstract final class AuthLog {
  static final DeviceLog instance = DeviceLog('auth_log.txt', maxLines: 300);
}

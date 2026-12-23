import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:uuid/uuid.dart';
import 'auth_log.dart';
import 'smart_shuffle.dart';
import '../models/server_config.dart';

/// A saved secret exists but cannot be read now: the keychain is locked (the phone has not been unlocked since
/// it started). Not the same as no secret: the user is still signed in.
class SecretsUnavailableException implements Exception {
  SecretsUnavailableException(this.key, this.cause);

  final String key;
  final Object cause;

  @override
  String toString() => 'Secret $key cannot be read now: $cause';
}

class StorageService {
  static final StorageService _instance = StorageService._internal();
  factory StorageService() => _instance;
  StorageService._internal();

  SharedPreferences? _prefsInstance;

  /// Secrets are readable from the phone's first unlock after it starts, so a launch while it is locked (a
  /// play button on the lock screen) can still sign in. The keychain's default makes them readable only while
  /// the phone is unlocked, and a password that cannot be read looked like no password: a sign-out.
  @visibleForTesting
  FlutterSecureStorage secureStorage = const FlutterSecureStorage(
      iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock));

  /// The secrets as kept before, readable only while unlocked, until [_moveSecretsToFirstUnlock] has moved
  /// them. The keychain plugin finds an item only at the accessibility its query names, so these are read
  /// with the old setting.
  @visibleForTesting
  FlutterSecureStorage unlockedOnlyStorage = const FlutterSecureStorage();

  /// Whether the keychain keeps an accessibility per item (iOS), so secrets kept before have to be moved.
  @visibleForTesting
  bool keychainHasAccessibility = !kIsWeb && Platform.isIOS;

  static const String _secretsMovedKey = 'secrets_first_unlock';

  FlutterSecureStorage get _secureStorage => secureStorage;

  static const String _serverConfigKey = 'server_config';
  static const String _serverProfilesKey = 'server_profiles';
  static const String _lastPlayedKey = 'last_played';
  static const String _queueKey = 'queue';
  static const String _queueIndexKey = 'queue_index';
  static const String _shuffleModeKey = 'shuffle_mode';
  static const String _smartShuffleTasteKey = 'smart_shuffle_taste';
  static const String _exclusiveLikedKey = 'smart_shuffle_exclusive_liked';
  static const String _repeatModeKey = 'repeat_mode';
  static const String _gaplessPlaybackKey = 'gapless_playback';
  static const String _lrcLibFallbackKey = 'lrclib_fallback';
  static const String _volumeKey = 'volume';

  String _profileKey(ServerConfig config) {
    final raw =
        '${config.serverFamily}_${config.serverUrl}_${config.username}_${config.name ?? ""}';
    return md5.convert(utf8.encode(raw)).toString();
  }

  static const String _fallbackEntropyKey = '_fallback_entropy_key_v1';
  static const String _legacyFallbackSecretKey = 'MuslyFallbackSecretKey2026!';

  Future<List<int>> _getFallbackKey() async {
    final prefs = await _prefs;
    String? storedKey = prefs.getString(_fallbackEntropyKey);
    if (storedKey == null || storedKey.isEmpty) {
      storedKey = const Uuid().v4() + const Uuid().v4();
      await prefs.setString(_fallbackEntropyKey, storedKey);
    }
    return utf8.encode(storedKey);
  }

  Future<String> _obfuscate(String plain) async {
    final key = await _getFallbackKey();
    final bytes = utf8.encode(plain);
    final obfuscated = <int>[];
    for (int i = 0; i < bytes.length; i++) {
      obfuscated.add(bytes[i] ^ key[i % key.length]);
    }
    return 'v2:${base64Encode(obfuscated)}';
  }

  Future<String> _deobfuscate(String obfuscated) async {
    try {
      if (obfuscated.startsWith('v2:')) {
        final raw = obfuscated.substring(3);
        final key = await _getFallbackKey();
        final bytes = base64Decode(raw);
        final plain = <int>[];
        for (int i = 0; i < bytes.length; i++) {
          plain.add(bytes[i] ^ key[i % key.length]);
        }
        return utf8.decode(plain);
      } else {
        final key = utf8.encode(_legacyFallbackSecretKey);
        final bytes = base64Decode(obfuscated);
        final plain = <int>[];
        for (int i = 0; i < bytes.length; i++) {
          plain.add(bytes[i] ^ key[i % key.length]);
        }
        return utf8.decode(plain);
      }
    } catch (_) {
      return '';
    }
  }

  Future<bool> _secretsMoved() async =>
      !keychainHasAccessibility ||
      ((await _prefs).getBool(_secretsMovedKey) ?? false);

  /// Moves the secrets kept with the old accessibility to [secureStorage], once. Each is deleted before it is
  /// written: the keychain refuses a second item under the same key. A locked keychain fails the read, and the
  /// move is tried again at the next launch.
  Future<void> _moveSecretsToFirstUnlock() async {
    if (await _secretsMoved()) return;
    final Map<String, String> old;
    try {
      old = await unlockedOnlyStorage.readAll();
    } catch (e) {
      unawaited(AuthLog.instance
          .record('keychain secrets not moved yet, unreadable: $e'));
      return;
    }
    for (final MapEntry(:key, :value) in old.entries) {
      await unlockedOnlyStorage.delete(key: key);
      await _safeSecureWrite(key, value);
    }
    await (await _prefs).setBool(_secretsMovedKey, true);
    unawaited(AuthLog.instance
        .record('keychain secrets moved to first-unlock: ${old.length}'));
  }

  /// [mustRead]: a secret the saved config needs, so a failed read throws [SecretsUnavailableException]
  /// rather than returning null, which means there is none.
  Future<String?> _safeSecureRead(String key, {bool mustRead = false}) async {
    final String? value;
    try {
      value = await _secureStorage.read(key: key) ??
          (await _secretsMoved()
              ? null
              : await unlockedOnlyStorage.read(key: key));
    } catch (e) {
      debugPrint('Secure storage read failed for $key: $e');
      final kept = await _readFallback(key);
      if (kept != null) return kept;
      if (mustRead) throw SecretsUnavailableException(key, e);
      return null;
    }
    if (value != null) return value;
    // A value written while the keychain refused writes is in the fallback; now that it reads again, the value
    // moves into it, and leaves the fallback only once the keychain has it.
    final kept = await _readFallback(key);
    if (kept == null) return null;
    try {
      await _secureStorage.write(key: key, value: kept);
      await (await _prefs).remove('fallback_secure_$key');
    } catch (e) {
      debugPrint('Secret $key stays in the fallback: $e');
    }
    return kept;
  }

  /// The value [_safeSecureWrite] kept outside the keychain, if any.
  Future<String?> _readFallback(String key) async {
    final prefs = await _prefs;
    final val = prefs.getString('fallback_secure_$key');
    if (val == null) return null;
    final plain = await _deobfuscate(val);
    if (!val.startsWith('v2:') && plain.isNotEmpty) {
      await prefs.setString('fallback_secure_$key', await _obfuscate(plain));
    }
    return plain;
  }

  Future<void> _safeSecureWrite(String key, String value) async {
    try {
      await _secureStorage.write(key: key, value: value);
      // An older value kept while the keychain refused writes would otherwise come back if this one is removed.
      await (await _prefs).remove('fallback_secure_$key');
    } on PlatformException catch (e) {
      debugPrint('Secure storage write failed for $key: ${e.message}');
      final prefs = await _prefs;
      final obfuscated = await _obfuscate(value);
      await prefs.setString('fallback_secure_$key', obfuscated);
    } catch (e) {
      debugPrint('Unknown secure storage write error: $e');
      final prefs = await _prefs;
      final obfuscated = await _obfuscate(value);
      await prefs.setString('fallback_secure_$key', obfuscated);
    }
  }

  Future<void> _safeSecureDelete(String key) async {
    try {
      await _secureStorage.delete(key: key);
      if (!await _secretsMoved()) await unlockedOnlyStorage.delete(key: key);
    } on PlatformException catch (e) {
      debugPrint('Secure storage delete failed for $key: ${e.message}');
      final prefs = await _prefs;
      await prefs.remove('fallback_secure_$key');
    } catch (e) {
      debugPrint('Unknown secure storage delete error: $e');
      final prefs = await _prefs;
      await prefs.remove('fallback_secure_$key');
    }
  }

  Future<void> _safeSecureDeleteAll() async {
    try {
      await _secureStorage.deleteAll();
      if (!await _secretsMoved()) await unlockedOnlyStorage.deleteAll();
    } on PlatformException catch (_) {}
  }

  Future<void> init() async {
    _prefsInstance = await SharedPreferences.getInstance();
  }

  Future<SharedPreferences> get _prefs async {
    _prefsInstance ??= await SharedPreferences.getInstance();
    return _prefsInstance!;
  }

  Future<void> saveServerConfig(ServerConfig config) async {
    final prefs = await _prefs;

    if (config.password.isNotEmpty) {
      await _safeSecureWrite('server_pwd_active', config.password);
    }
    if (config.apiToken != null && config.apiToken!.isNotEmpty) {
      await _safeSecureWrite('server_token_active', config.apiToken!);
    }
    if (config.clientCertificatePassword != null &&
        config.clientCertificatePassword!.isNotEmpty) {
      await _safeSecureWrite(
          'server_cert_pwd_active', config.clientCertificatePassword!);
    }

    final map = config.toJson();
    map['password'] = '';
    map['apiToken'] = null;
    map['clientCertificatePassword'] = null;
    await prefs.setString(_serverConfigKey, json.encode(map));
  }

  Future<ServerConfig?> getServerConfig() async {
    final prefs = await _prefs;
    final configJson = prefs.getString(_serverConfigKey);
    if (configJson != null) {
      final map = json.decode(configJson) as Map<String, dynamic>;

      await _moveSecretsToFirstUnlock();
      final securePwd =
          await _safeSecureRead('server_pwd_active', mustRead: true);
      final secureToken = await _safeSecureRead('server_token_active');
      final secureCertPwd = await _safeSecureRead('server_cert_pwd_active');

      if (securePwd == null &&
          map['password'] != null &&
          map['password'].toString().isNotEmpty) {
        await _safeSecureWrite('server_pwd_active', map['password'].toString());
      } else if (securePwd != null) {
        map['password'] = securePwd;
      }

      if (secureToken == null &&
          map['apiToken'] != null &&
          map['apiToken'].toString().isNotEmpty) {
        await _safeSecureWrite(
            'server_token_active', map['apiToken'].toString());
      } else if (secureToken != null) {
        map['apiToken'] = secureToken;
      }

      if (secureCertPwd == null &&
          map['clientCertificatePassword'] != null &&
          map['clientCertificatePassword'].toString().isNotEmpty) {
        await _safeSecureWrite('server_cert_pwd_active',
            map['clientCertificatePassword'].toString());
      } else if (secureCertPwd != null) {
        map['clientCertificatePassword'] = secureCertPwd;
      }

      final config = ServerConfig.fromJson(map);
      if (!kIsWeb && Platform.isIOS && config.isYoutube) {
        return null;
      }
      return config;
    }
    return null;
  }

  Future<void> clearServerConfig() async {
    final prefs = await _prefs;
    await prefs.remove(_serverConfigKey);
    await _safeSecureDelete('server_pwd_active');
    await _safeSecureDelete('server_token_active');
    await _safeSecureDelete('server_cert_pwd_active');
  }

  Future<List<ServerConfig>> getSavedProfiles() async {
    final prefs = await _prefs;
    final jsonStr = prefs.getString(_serverProfilesKey);
    if (jsonStr == null) return [];

    final list = jsonDecode(jsonStr) as List<dynamic>;
    final profiles = <ServerConfig>[];

    for (int i = 0; i < list.length; i++) {
      final map = Map<String, dynamic>.from(list[i] as Map);
      final pTemp = ServerConfig.fromJson(map);
      final pKey = _profileKey(pTemp);

      String? securePwd = await _safeSecureRead('server_profile_pwd_$pKey');
      if (securePwd == null) {
        final legacyRaw =
            '${pTemp.serverFamily}_${pTemp.serverUrl}_${pTemp.username}';
        final legacyKey = md5.convert(utf8.encode(legacyRaw)).toString();
        securePwd = await _safeSecureRead('server_profile_pwd_$legacyKey');
        if (securePwd != null) {
          await _safeSecureWrite('server_profile_pwd_$pKey', securePwd);
        }
      }
      if (securePwd == null) {
        securePwd = await _safeSecureRead('server_profile_pwd_$i');
        if (securePwd != null) {
          await _safeSecureWrite('server_profile_pwd_$pKey', securePwd);
          await _safeSecureDelete('server_profile_pwd_$i');
        }
      }
      if (securePwd == null &&
          map['password'] != null &&
          map['password'].toString().isNotEmpty) {
        await _safeSecureWrite(
            'server_profile_pwd_$pKey', map['password'].toString());
      } else if (securePwd != null) {
        map['password'] = securePwd;
      }

      String? secureToken = await _safeSecureRead('server_profile_token_$pKey');
      if (secureToken == null) {
        final legacyRaw =
            '${pTemp.serverFamily}_${pTemp.serverUrl}_${pTemp.username}';
        final legacyKey = md5.convert(utf8.encode(legacyRaw)).toString();
        secureToken = await _safeSecureRead('server_profile_token_$legacyKey');
        if (secureToken != null) {
          await _safeSecureWrite('server_profile_token_$pKey', secureToken);
        }
      }
      if (secureToken == null &&
          map['apiToken'] != null &&
          map['apiToken'].toString().isNotEmpty) {
        await _safeSecureWrite(
            'server_profile_token_$pKey', map['apiToken'].toString());
      } else if (secureToken != null) {
        map['apiToken'] = secureToken;
      }

      String? secureCertPwd =
          await _safeSecureRead('server_profile_cert_pwd_$pKey');
      if (secureCertPwd == null) {
        final legacyRaw =
            '${pTemp.serverFamily}_${pTemp.serverUrl}_${pTemp.username}';
        final legacyKey = md5.convert(utf8.encode(legacyRaw)).toString();
        secureCertPwd =
            await _safeSecureRead('server_profile_cert_pwd_$legacyKey');
        if (secureCertPwd != null) {
          await _safeSecureWrite(
              'server_profile_cert_pwd_$pKey', secureCertPwd);
        }
      }
      if (secureCertPwd == null &&
          map['clientCertificatePassword'] != null &&
          map['clientCertificatePassword'].toString().isNotEmpty) {
        await _safeSecureWrite('server_profile_cert_pwd_$pKey',
            map['clientCertificatePassword'].toString());
      } else if (secureCertPwd != null) {
        map['clientCertificatePassword'] = secureCertPwd;
      }

      final cfg = ServerConfig.fromJson(map);
      if (!kIsWeb && Platform.isIOS && cfg.isYoutube) {
        continue;
      }
      profiles.add(cfg);
    }
    return profiles;
  }

  Future<void> saveProfile(ServerConfig config) async {
    if (!kIsWeb && Platform.isIOS && config.isYoutube) {
      return;
    }
    final profiles = await getSavedProfiles();
    final idx = profiles.indexWhere(config.isSameProfile);

    final pKey = _profileKey(config);
    if (config.password.isNotEmpty) {
      await _safeSecureWrite('server_profile_pwd_$pKey', config.password);
    }
    if (config.apiToken != null && config.apiToken!.isNotEmpty) {
      await _safeSecureWrite('server_profile_token_$pKey', config.apiToken!);
    }
    if (config.clientCertificatePassword != null &&
        config.clientCertificatePassword!.isNotEmpty) {
      await _safeSecureWrite(
          'server_profile_cert_pwd_$pKey', config.clientCertificatePassword!);
    }

    if (idx >= 0) {
      profiles[idx] = config;
    } else {
      profiles.add(config);
    }

    final prefs = await _prefs;
    final safeProfiles = profiles.map((p) {
      final map = p.toJson();
      map['password'] = '';
      map['apiToken'] = null;
      map['clientCertificatePassword'] = null;
      return map;
    }).toList();

    await prefs.setString(_serverProfilesKey, jsonEncode(safeProfiles));
  }

  Future<bool> hasYoutubeProfile() async {
    if (!kIsWeb && Platform.isIOS) return false;
    final profiles = await getSavedProfiles();
    return profiles.any((p) => p.isYoutube);
  }

  Future<void> deleteProfile(ServerConfig config) async {
    final profiles = await getSavedProfiles();
    final idx = profiles.indexWhere(config.isSameProfile);

    if (idx >= 0) {
      final removed = profiles.removeAt(idx);
      final pKey = _profileKey(removed);
      await _safeSecureDelete('server_profile_pwd_$pKey');
      await _safeSecureDelete('server_profile_token_$pKey');
      await _safeSecureDelete('server_profile_cert_pwd_$pKey');

      final prefs = await _prefs;
      final safeProfiles = profiles.map((p) {
        final map = p.toJson();
        map['password'] = '';
        map['apiToken'] = null;
        map['clientCertificatePassword'] = null;
        return map;
      }).toList();
      await prefs.setString(_serverProfilesKey, jsonEncode(safeProfiles));
    }
  }

  Future<void> saveLastPlayed(String songId) async {
    final prefs = await _prefs;
    await prefs.setString(_lastPlayedKey, songId);
  }

  Future<String?> getLastPlayed() async {
    final prefs = await _prefs;
    return prefs.getString(_lastPlayedKey);
  }

  Future<void> saveQueue(List<Map<String, dynamic>> queue) async {
    final prefs = await _prefs;
    await prefs.setString(_queueKey, json.encode(queue));
  }

  Future<List<Map<String, dynamic>>> getQueue() async {
    final prefs = await _prefs;
    final queueJson = prefs.getString(_queueKey);
    if (queueJson != null) {
      final list = json.decode(queueJson) as List;
      return list.cast<Map<String, dynamic>>();
    }
    return [];
  }

  Future<void> saveQueueIndex(int index) async {
    final prefs = await _prefs;
    await prefs.setInt(_queueIndexKey, index);
  }

  Future<int> getQueueIndex() async {
    final prefs = await _prefs;
    return prefs.getInt(_queueIndexKey) ?? 0;
  }

  Future<void> saveShuffleMode(bool enabled) async {
    final prefs = await _prefs;
    await prefs.setBool(_shuffleModeKey, enabled);
  }

  Future<bool> getShuffleMode() async {
    final prefs = await _prefs;
    return prefs.getBool(_shuffleModeKey) ?? false;
  }

  Future<void> saveSmartShuffleTaste(double taste) async {
    final prefs = await _prefs;
    await prefs.setDouble(_smartShuffleTasteKey, taste);
  }

  Future<double> getSmartShuffleTaste() async {
    final prefs = await _prefs;
    return prefs.getDouble(_smartShuffleTasteKey) ?? SmartShuffle.neutralTaste;
  }

  Future<void> saveExclusiveLiked(bool on) async {
    final prefs = await _prefs;
    await prefs.setBool(_exclusiveLikedKey, on);
  }

  Future<bool> getExclusiveLiked() async {
    final prefs = await _prefs;
    return prefs.getBool(_exclusiveLikedKey) ?? false;
  }

  Future<void> saveRepeatMode(int mode) async {
    final prefs = await _prefs;
    await prefs.setInt(_repeatModeKey, mode);
  }

  Future<int> getRepeatMode() async {
    final prefs = await _prefs;
    return prefs.getInt(_repeatModeKey) ?? 0;
  }

  Future<void> saveGaplessPlayback(bool enabled) async {
    final prefs = await _prefs;
    await prefs.setBool(_gaplessPlaybackKey, enabled);
  }

  Future<bool> getGaplessPlayback() async {
    final prefs = await _prefs;
    return prefs.getBool(_gaplessPlaybackKey) ?? true;
  }

  Future<void> saveLrcLibFallback(bool enabled) async {
    final prefs = await _prefs;
    await prefs.setBool(_lrcLibFallbackKey, enabled);
  }

  Future<bool> getLrcLibFallback() async {
    final prefs = await _prefs;
    return prefs.getBool(_lrcLibFallbackKey) ?? true;
  }

  Future<void> saveVolume(double volume) async {
    final prefs = await _prefs;
    await prefs.setDouble(_volumeKey, volume);
  }

  Future<double> getVolume() async {
    final prefs = await _prefs;
    return prefs.getDouble(_volumeKey) ?? 1.0;
  }

  Future<void> saveDiscordRpcEnabled(bool enabled) async {
    final prefs = await _prefs;
    await prefs.setBool('discord_rpc_enabled', enabled);
  }

  Future<bool> getDiscordRpcEnabled() async {
    final prefs = await _prefs;
    return prefs.getBool('discord_rpc_enabled') ?? true;
  }

  Future<void> saveMuslyConnectEnabled(bool enabled) async {
    final prefs = await _prefs;
    await prefs.setBool('musly_connect_enabled', enabled);
  }

  Future<bool> getMuslyConnectEnabled() async {
    final prefs = await _prefs;
    return prefs.getBool('musly_connect_enabled') ?? true;
  }

  Future<void> saveDiscordRpcStateStyle(String style) async {
    final prefs = await _prefs;
    await prefs.setString('discord_rpc_state_style', style);
  }

  Future<String> getDiscordRpcStateStyle() async {
    final prefs = await _prefs;
    return prefs.getString('discord_rpc_state_style') ?? 'artist';
  }

  Future<String> getOrCreateSubsonicSalt() async {
    final prefs = await _prefs;
    String? salt = prefs.getString('subsonic_client_salt');
    if (salt == null || salt.isEmpty) {
      salt = const Uuid().v4().substring(0, 16);
      await prefs.setString('subsonic_client_salt', salt);
    }
    return salt;
  }

  Future<String> getOrCreateInstallId() async {
    final prefs = await _prefs;
    String? id = prefs.getString('install_id');
    if (id == null || id.isEmpty) {
      id = const Uuid().v4().substring(0, 8);
      await prefs.setString('install_id', id);
    }
    return id;
  }

  Future<void> saveLastSelectedFamily(String family) async {
    final prefs = await _prefs;
    await prefs.setString('last_selected_server_family', family);
  }

  Future<String?> getLastSelectedFamily() async {
    final prefs = await _prefs;
    return prefs.getString('last_selected_server_family');
  }

  Future<void> saveHideWindowTitlebar(bool hide) async {
    final prefs = await _prefs;
    await prefs.setBool('hide_window_titlebar', hide);
  }

  Future<bool> getHideWindowTitlebar() async {
    final prefs = await _prefs;
    return prefs.getBool('hide_window_titlebar') ?? false;
  }

  Future<bool> isOnboardingCompleted() async {
    final prefs = await _prefs;
    return prefs.getBool('onboarding_completed') ?? false;
  }

  Future<void> setOnboardingCompleted(bool completed) async {
    final prefs = await _prefs;
    await prefs.setBool('onboarding_completed', completed);
  }

  Future<int> getListenedSongsCount() async {
    final prefs = await _prefs;
    return prefs.getInt('listened_songs_count') ?? 0;
  }

  Future<int> incrementListenedSongsCount() async {
    final prefs = await _prefs;
    final current = prefs.getInt('listened_songs_count') ?? 0;
    final next = current + 1;
    await prefs.setInt('listened_songs_count', next);
    return next;
  }

  Future<bool> is50SongsMilestoneShown() async {
    final prefs = await _prefs;
    return prefs.getBool('milestone_50_songs_shown') ?? false;
  }

  Future<void> set50SongsMilestoneShown(bool shown) async {
    final prefs = await _prefs;
    await prefs.setBool('milestone_50_songs_shown', shown);
  }

  Future<bool> is50SongsMilestonePending() async {
    final prefs = await _prefs;
    return prefs.getBool('milestone_50_songs_pending') ?? false;
  }

  Future<void> set50SongsMilestonePending(bool pending) async {
    final prefs = await _prefs;
    await prefs.setBool('milestone_50_songs_pending', pending);
  }

  Future<String?> getClientId() async {
    final prefs = await _prefs;
    return prefs.getString('spotify_client_id');
  }

  Future<void> setClientId(String id) async {
    final prefs = await _prefs;
    await prefs.setString('spotify_client_id', id);
  }

  Future<String?> getClientSecret() async {
    final prefs = await _prefs;
    return prefs.getString('spotify_client_secret');
  }

  Future<void> setClientSecret(String secret) async {
    final prefs = await _prefs;
    await prefs.setString('spotify_client_secret', secret);
  }

  Future<void> clearAll() async {
    final prefs = await _prefs;
    await prefs.clear();
    await _safeSecureDeleteAll();
  }
}

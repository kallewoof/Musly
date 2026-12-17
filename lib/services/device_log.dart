import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

/// An on-device record of events, for explaining afterwards what the app did. It stays on the device (on iOS,
/// read from the app's container with devicectl) and must never hold a secret.
class DeviceLog {
  DeviceLog(String fileName, {required this.maxLines})
      : _file = (() async => File(
            '${(await getApplicationSupportDirectory()).path}/$fileName'));

  /// The newest lines kept. The file is trimmed to them once it holds twice as many, so that recording an
  /// event is an append, not a rewrite.
  final int maxLines;

  Future<File> Function() _file;

  @visibleForTesting
  set file(Future<File> Function() file) {
    _file = file;
    _lines = null;
  }

  Future<void> _writes = Future.value();

  /// Lines in the file, counted when first written to.
  int? _lines;

  /// Appends [event] with the time and the app's lifecycle state (a start in the background shows here).
  /// Never throws: the log must not stand in the way of what it records.
  Future<void> record(String event) {
    final line = '${DateTime.now().toIso8601String()} '
        '[${WidgetsBinding.instance.lifecycleState?.name ?? 'starting'}] $event';
    debugPrint('[${_name ?? 'log'}] $line');
    return _writes = _writes
        .then((_) => _append(line))
        .catchError((Object e) => debugPrint('[DeviceLog] not written: $e'));
  }

  String? _name;

  Future<void> _append(String line) async {
    final f = await _file();
    _name = f.uri.pathSegments.last;
    var lines = _lines;
    if (lines == null) {
      await f.parent.create(recursive: true);
      lines = await f.exists() ? (await f.readAsLines()).length : 0;
    }
    await f.writeAsString('$line\n', mode: FileMode.append);
    lines++;
    if (lines >= maxLines * 2) {
      final all = await f.readAsLines();
      await f.writeAsString(
          '${all.skip(max(0, all.length - maxLines)).join('\n')}\n');
      lines = maxLines;
    }
    _lines = lines;
  }
}

import 'dart:convert';
import 'dart:io';

import 'package:otzaria/core/app_paths.dart';
import 'package:otzaria/library_update/services/companion_assets_service.dart';
import 'package:path/path.dart' as p;

/// מה כבר נמסר למחשב הזה מהמראה שבכונן, לכל פריט נלווה: ה-digest של הנכס,
/// ובהיעדרו תג ה-release. קובץ פגום נקרא כריק — הצעה חוזרת עדיפה על כשל.
class MirrorCompanionDeliveryStore {
  MirrorCompanionDeliveryStore({Future<String> Function()? dataRootProvider})
    : _dataRoot = dataRootProvider ?? AppPaths.getDataRootPath;

  static const String deliveredFileName = 'mirror_delivered_companions.json';

  final Future<String> Function() _dataRoot;

  Future<File> _file() async =>
      File(p.join(await _dataRoot(), deliveredFileName));

  Future<String?> read(CompanionItem item) async =>
      (await _readAll())[item.name];

  Future<void> record(CompanionItem item, String marker) async {
    final all = await _readAll();
    all[item.name] = marker;
    final target = await _file();
    await target.parent.create(recursive: true);
    final tmp = File('${target.path}.tmp');
    await tmp.writeAsString(jsonEncode(all), flush: true);
    await tmp.rename(target.path);
  }

  Future<Map<String, String>> _readAll() async {
    try {
      final decoded = jsonDecode(await (await _file()).readAsString());
      if (decoded is! Map) return {};
      return {
        for (final MapEntry(:key, :value) in decoded.entries)
          if (key is String && value is String && value.isNotEmpty) key: value,
      };
    } on FileSystemException {
      return {};
    } on FormatException {
      return {};
    }
  }
}

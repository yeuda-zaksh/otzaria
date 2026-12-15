import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/semantic_search/models/semantic_engine_models.dart';
import 'package:otzaria/semantic_search/repository/semantic_drive_files.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart'
    show PatchDownloadCancelled;

/// כונן תקוע: ה-isolate אינו מדווח ואינו מסיים.
Future<void> _stuckHasher((SendPort, String) args) => Completer<void>().future;

/// הקובץ משתנה בזמן החישוב, ואחר כך מדווח את ה-SHA-256 הנכון.
Future<void> _touchingHasher((SendPort, String) args) async {
  final (port, path) = args;
  final file = File(path);
  final digest = sha256.convert(file.readAsBytesSync()).toString();
  file.setLastModifiedSync(DateTime(2001));
  port.send(digest);
}

/// מדווח התקדמות כמה פעמים ואז נתקע.
Future<void> _progressThenStuckHasher((SendPort, String) args) async {
  for (var i = 0; i < 3; i++) {
    args.$1.send(i);
  }
  await Completer<void>().future;
}

void main() {
  late Directory dir;
  final bytes = utf8.encode('segment bytes ' * 100);
  final digest = sha256.convert(bytes).toString();

  setUp(() {
    dir = Directory.systemTemp.createTempSync('semantic_drive_files_');
    File(p.join(dir.path, 'seg.zst')).writeAsBytesSync(bytes);
  });

  tearDown(() => dir.deleteSync(recursive: true));

  String path() => p.join(dir.path, 'seg.zst');

  Future<bool> matches({
    int? size,
    String? sha,
    SemanticCancelHandle? cancel,
    Duration stall = const Duration(minutes: 5),
    SemanticFileHasher? hasher,
    String? at,
  }) => semanticFileMatches(
    at ?? path(),
    size: size ?? bytes.length,
    sha256: sha ?? digest,
    cancel: cancel ?? SemanticCancelHandle(),
    stallTimeout: stall,
    hasher: hasher,
  );

  test('גודל ו-SHA-256 תואמים', () async {
    expect(await matches(), isTrue);
  });

  test('ה-SHA-256 מושווה בלי תלות באותיות גדולות', () async {
    expect(await matches(sha: digest.toUpperCase()), isTrue);
  });

  test('גודל שונה נדחה בלי לקרוא את הקובץ', () async {
    expect(await matches(size: bytes.length + 1), isFalse);
  });

  test('תוכן שונה באותו גודל נדחה', () async {
    File(path()).writeAsBytesSync(List.filled(bytes.length, 7));

    expect(await matches(), isFalse);
  });

  test('קובץ שחסר או תיקייה אינם תואמים', () async {
    expect(await matches(at: p.join(dir.path, 'missing')), isFalse);
    expect(await matches(at: dir.path, size: 0), isFalse);
  });

  test('ביטול לפני ההתחלה נזרק כביטול', () async {
    await expectLater(
      matches(cancel: SemanticCancelHandle()..cancel()),
      throwsA(isA<PatchDownloadCancelled>()),
    );
  });

  test('ביטול באמצע החישוב נקטע ואינו אימות', () async {
    final cancel = SemanticCancelHandle();
    final result = matches(cancel: cancel, hasher: _stuckHasher);

    cancel.cancel();

    await expectLater(result, throwsA(isA<PatchDownloadCancelled>()));
  });

  test('כונן תקוע: נקטע אחרי זמן בלי התקדמות', () async {
    await expectLater(
      matches(stall: const Duration(milliseconds: 50), hasher: _stuckHasher),
      throwsA(isA<TimeoutException>()),
    );
  });

  test('דיווח התקדמות אינו מציל כונן שנתקע אחריו', () async {
    await expectLater(
      matches(
        stall: const Duration(milliseconds: 50),
        hasher: _progressThenStuckHasher,
      ),
      throwsA(isA<TimeoutException>()),
    );
  });

  test('קובץ שהשתנה בזמן החישוב אינו תואם גם כש-SHA-256 נכון', () async {
    expect(await matches(hasher: _touchingHasher), isFalse);
  });
}

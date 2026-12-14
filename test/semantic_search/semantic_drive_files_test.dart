import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/semantic_search/repository/semantic_drive_files.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart'
    show PatchDownloadCancelled;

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

  test('גודל ו-SHA-256 תואמים', () async {
    expect(
      await semanticFileMatches(path(), size: bytes.length, sha256: digest),
      isTrue,
    );
  });

  test('ה-SHA-256 מושווה בלי תלות באותיות גדולות', () async {
    expect(
      await semanticFileMatches(
        path(),
        size: bytes.length,
        sha256: digest.toUpperCase(),
      ),
      isTrue,
    );
  });

  test('גודל שונה נדחה בלי לקרוא את הקובץ', () async {
    expect(
      await semanticFileMatches(path(), size: bytes.length + 1, sha256: digest),
      isFalse,
    );
  });

  test('תוכן שונה באותו גודל נדחה', () async {
    File(path()).writeAsBytesSync(List.filled(bytes.length, 7));

    expect(
      await semanticFileMatches(path(), size: bytes.length, sha256: digest),
      isFalse,
    );
  });

  test('קובץ שחסר או תיקייה אינם תואמים', () async {
    expect(
      await semanticFileMatches(
        p.join(dir.path, 'missing'),
        size: bytes.length,
        sha256: digest,
      ),
      isFalse,
    );
    expect(
      await semanticFileMatches(dir.path, size: 0, sha256: digest),
      isFalse,
    );
  });

  test('ביטול לפני ההתחלה נזרק כביטול', () async {
    await expectLater(
      semanticFileMatches(
        path(),
        size: bytes.length,
        sha256: digest,
        isCancelled: () => true,
      ),
      throwsA(isA<PatchDownloadCancelled>()),
    );
  });

  test('ביטול באמצע החישוב נזרק כביטול ואינו אימות', () async {
    var checks = 0;

    await expectLater(
      semanticFileMatches(
        path(),
        size: bytes.length,
        sha256: digest,
        isCancelled: () => ++checks > 1,
      ),
      throwsA(isA<PatchDownloadCancelled>()),
    );
  });
}

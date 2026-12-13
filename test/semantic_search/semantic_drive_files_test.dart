import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/semantic_search/repository/semantic_drive_files.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart'
    show PatchDownloadCancelled;

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('semantic_drive_'));
  tearDown(() async {
    for (var attempt = 0; attempt < 5 && dir.existsSync(); attempt++) {
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  File write(List<int> bytes) =>
      File(p.join(dir.path, 'segment.zst'))..writeAsBytesSync(bytes);

  group('semanticFileMatches', () {
    final bytes = List<int>.generate(1000, (i) => i % 251);
    final hex = sha256.convert(bytes).toString();

    test('גודל ו-SHA-256 תואמים', () async {
      final file = write(bytes);

      expect(
        await semanticFileMatches(file.path, size: bytes.length, sha256: hex),
        isTrue,
      );
      expect(
        await semanticFileMatches(
          file.path,
          size: bytes.length,
          sha256: hex.toUpperCase(),
        ),
        isTrue,
      );
    });

    test('תוכן שונה, גודל שונה וקובץ חסר נדחים', () async {
      final file = write(bytes);

      expect(
        await semanticFileMatches(
          file.path,
          size: bytes.length,
          sha256: sha256.convert([1, 2, 3]).toString(),
        ),
        isFalse,
      );
      expect(
        await semanticFileMatches(
          file.path,
          size: bytes.length + 1,
          sha256: hex,
        ),
        isFalse,
      );
      file.deleteSync();
      expect(
        await semanticFileMatches(file.path, size: bytes.length, sha256: hex),
        isFalse,
      );
    });

    test('מדווח התקדמות וניתן לביטול באמצע', () async {
      final big = List<int>.filled(17 * 1024 * 1024, 3);
      final file = write(big);
      final reads = <int>[];
      var cancelled = false;

      await expectLater(
        semanticFileMatches(
          file.path,
          size: big.length,
          sha256: sha256.convert(big).toString(),
          onProgress: (read) {
            reads.add(read);
            cancelled = true;
          },
          isCancelled: () => cancelled,
        ),
        throwsA(isA<PatchDownloadCancelled>()),
      );

      expect(reads, isNotEmpty);
      expect(reads.first, greaterThanOrEqualTo(16 * 1024 * 1024));
    });

    test('ביטול לפני ההתחלה אינו קורא את הקובץ', () async {
      final file = write(bytes);

      await expectLater(
        semanticFileMatches(
          file.path,
          size: bytes.length,
          sha256: hex,
          isCancelled: () => true,
        ),
        throwsA(isA<PatchDownloadCancelled>()),
      );
    });
  });

  group('unrecognizedVectorsTag', () {
    const known = ['vectors-qa491-windows-', 'vectors-qa491-'];

    test('תחילית מוכרת או תג ספרייה בלבד: null', () {
      expect(
        unrecognizedVectorsTag(
          [
            {'tag_name': 'v31-20260930165019'},
            {'tag_name': 'vectors-qa491-windows-v31-20260930165019'},
            {'tag_name': 'vectors-qa491-v31-20260930165019'},
          ],
          'v31-20260930165019',
          known,
        ),
        isNull,
      );
    });

    test('תחילית לא מוכרת של אותו תג ספרייה', () {
      expect(
        unrecognizedVectorsTag(
          [
            {'tag_name': 'vectors-newmodel-v31-20260930165019'},
          ],
          'v31-20260930165019',
          known,
        ),
        'vectors-newmodel-v31-20260930165019',
      );
    });

    test('תג ספרייה אחר, או פריטים פגומים: null', () {
      expect(
        unrecognizedVectorsTag(
          [
            {'tag_name': 'vectors-newmodel-v30-20260930165019'},
            'not a release',
            {'tag_name': 5},
          ],
          'v31-20260930165019',
          known,
        ),
        isNull,
      );
    });
  });
}

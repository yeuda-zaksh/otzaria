import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/core/messages/library_messages.dart';
import 'package:otzaria/library_update/mirror/library_mirror.dart';
import 'package:otzaria/library_update/services/companion_assets_service.dart';
import 'package:otzaria/search_feedback/search_feedback_api.dart';
import 'package:otzaria/semantic_search/models/semantic_engine_models.dart';
import 'package:otzaria/semantic_search/models/semantic_failure.dart';
import 'package:otzaria/semantic_search/models/semantic_model_identity.dart';
import 'package:otzaria/semantic_search/models/semantic_paths.dart';
import 'package:otzaria/semantic_search/models/semantic_update_frequency.dart';
import 'package:otzaria/semantic_search/models/semantic_vectors_family.dart';
import 'package:otzaria/semantic_search/models/semantic_vectors_release.dart';
import 'package:otzaria/semantic_search/repository/semantic_mirror_vectors.dart';
import 'package:otzaria/semantic_search/repository/semantic_search_repository.dart';
import 'package:otzaria/semantic_search/services/semantic_data_failure_log.dart';
import 'package:path/path.dart' as p;

import 'semantic_test_support.dart';

const _releaseTag = 'vectors-qa491-v31-20260930165019';
final _manifestSha = 'ab' * 32;

/// מנוע שהכונן נשלף בזמן ההתקנה שלו.
class _DrivePullingBackend extends FakeBackend {
  _DrivePullingBackend(this.file);

  final File file;

  @override
  Future<SemanticInstallSummary> installVectors(
    SemanticInstallRequest request, {
    required SemanticCancelHandle cancel,
  }) async {
    installRequests.add(request);
    file.deleteSync();
    throw const SemanticFailure(SemanticFailureKind.artifactMissing);
  }
}

/// התקנה שממתינה לביטול ונעצרת בו, כמו המנוע.
class _CancellableInstallBackend extends FakeBackend {
  final installing = Completer<void>();
  var sawCancel = false;

  @override
  Future<SemanticInstallSummary> installVectors(
    SemanticInstallRequest request, {
    required SemanticCancelHandle cancel,
  }) async {
    installRequests.add(request);
    installing.complete();
    while (!cancel.isCancelled) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    sawCancel = true;
    throw const SemanticFailure(SemanticFailureKind.cancelled);
  }
}

Matcher _failedWith(String message) => isA<CompanionItemFailed>().having(
  (failure) => failure.message,
  'message',
  message,
);

class _ThrowingLocator extends FakeLocator {
  _ThrowingLocator(this.error);

  final Object error;

  @override
  Future<SemanticVectorsRelease?> findForLibraryVersion(
    int libraryVersion, {
    String? libraryTag,
    required List<SemanticVectorsCandidate> candidates,
  }) async => throw error;
}

void main() {
  late Directory root;
  late Directory driveDir;
  final segment = utf8.encode('vectors segment bytes ' * 50);

  Future<void> deleteTree(Directory dir) async {
    for (var attempt = 0; attempt < 5 && dir.existsSync(); attempt++) {
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  }

  setUp(() {
    root = Directory.systemTemp.createTempSync('semantic_mirror_');
    driveDir = Directory.systemTemp.createTempSync('semantic_drive_');
    File(p.join(driveDir.path, 'vectors', 'seg.zst'))
      ..createSync(recursive: true)
      ..writeAsBytesSync(segment);
  });

  tearDown(() async {
    await deleteTree(root);
    await deleteTree(driveDir);
  });

  String driveRoot() => p.normalize(p.absolute(driveDir.path));
  String segmentOnDrive() => p.joinAll([driveRoot(), 'vectors', 'seg.zst']);

  String tokenizerUrl() => testModelReleases[SemanticQuantization.int8]!.urlOf(
    testModelReleases[SemanticQuantization.int8]!.tokenizer,
  );

  LibraryMirror mirror({
    List<Map<String, Object?>>? libraryReleases,
    String segmentPath = 'vectors/seg.zst',
    Iterable<String> modelUrls = const [],
  }) {
    if (libraryReleases != null) {
      File(p.join(driveDir.path, 'api', 'releases.json'))
        ..createSync(recursive: true)
        ..writeAsStringSync(jsonEncode(libraryReleases));
    }
    return LibraryMirror.parse(driveRoot(), {
      'formatVersion': 1,
      'repositories': {
        if (libraryReleases != null)
          'Otzaria/SeforimLibrary': {'releases': 'api/releases.json'},
      },
      'files': {
        'https://github.test/vectors/0': {
          'path': segmentPath,
          'size': segment.length,
        },
        for (final url in modelUrls)
          url: {'path': 'model/${url.split('/').last}', 'size': 1},
      },
    });
  }

  SemanticVectorsRelease release31({
    int parts = 1,
    String? digest = 'ab',
    String name = 'seg.zst',
  }) => SemanticVectorsRelease(
    libraryTag: 'v31-20260930165019',
    releaseTag: _releaseTag,
    toLibraryVersion: 31,
    kind: 'base',
    manifestJson: '{"kind":"base"}',
    publishedManifestSha256: digest == null ? null : _manifestSha,
    files: [
      for (var i = 0; i < parts; i++)
        SemanticVectorsFile(
          name: parts == 1 ? name : '$name.part-00$i',
          downloadUrl: 'https://github.test/vectors/$i',
          size: segment.length,
          sha256: sha256.convert(segment).toString(),
          assetId: '$i',
        ),
    ],
    segmentUncompressedSize: 10,
  );

  const installed31 = SemanticInstallSummary(
    kind: 'base',
    libraryVersion: 31,
    segments: 1,
    bytesOnDisk: 10,
    needsCompaction: false,
    alreadyApplied: false,
  );

  ({
    SemanticSearchRepository repository,
    FakeBackend backend,
    FakeSettingsStore settings,
    FakeLocator locator,
    FakeDownloads downloads,
  })
  subject({
    SemanticVectorsRelease? release,
    FakeLocator? locator,
    FakeBackend? backend,
    bool enabled = true,
    bool installed = true,
    bool offline = false,
    bool paused = false,
    SearchFeedbackConsent consent = SearchFeedbackConsent.granted,
    int freeBytes = -1,
    SemanticFileDownloader? download,
  }) {
    installModelFiles(root);
    final settings = FakeSettingsStore()
      ..dataEnabled = enabled
      ..isOfflineMode = offline
      ..downloadPaused = paused;
    final engine = backend ?? FakeBackend();
    engine
      ..vectors = installed ? installedV30 : SemanticVectorsSummary.absent
      ..installResults.add(installed31);
    final finder = locator ?? FakeLocator(release ?? release31());
    final downloads = FakeDownloads();
    final repository = buildRepository(
      root: root,
      backend: engine,
      settings: settings,
      consent: FakeConsentStore(consent),
      libraryVersion: 31,
      freeBytes: freeBytes,
      mirrorLocator: (_) => finder,
      mirrorDownload: (_) => download ?? downloads.call,
    );
    repository.failureLog = SemanticDataFailureLog(
      write: (failure, details) {},
    );
    return (
      repository: repository,
      backend: engine,
      settings: settings,
      locator: finder,
      downloads: downloads,
    );
  }

  group('הסימונים מול הכונן', () {
    test('הסימון בכונן: תג ה-release ו-digest של המניפסט', () async {
      final f = subject();

      final marker = await f.repository.mirrorVectorsMarker(mirror());

      expect(marker, (tag: _releaseTag, digest: _manifestSha));
      expect(f.locator.lookups, [31]);
    });

    test('הסימון המותקן באותה צורה: תחילית המשפחה ותג הספרייה', () async {
      final f = subject();

      expect(
        await f.repository.installedVectorsMarker(),
        'vectors-qa491-v30-20260930165019',
      );
    });

    test('בלי סט מותקן אין סימון מותקן', () async {
      final f = subject(installed: false);

      expect(await f.repository.installedVectorsMarker(), isNull);
    });

    test('שום דבר אינו מוצע כשהחיפוש החכם לא הופעל', () async {
      final f = subject(enabled: false);

      expect(await f.repository.mirrorVectorsMarker(mirror()), isNull);
      expect(f.locator.lookups, isEmpty);
    });

    test('בלי הסכמה או אחרי עצירה ידנית: אין הצעה', () async {
      final declined = subject(consent: SearchFeedbackConsent.declined);
      expect(await declined.repository.mirrorVectorsMarker(mirror()), isNull);

      final paused = subject(paused: true);
      expect(await paused.repository.mirrorVectorsMarker(mirror()), isNull);
      expect(paused.locator.lookups, isEmpty);
    });

    test('בלי סט מותקן אין התקנה ראשונה מהכונן', () async {
      final f = subject(installed: false);

      expect(await f.repository.mirrorVectorsMarker(mirror()), isNull);
      await f.repository.updateVectorsFromMirror(mirror: mirror());

      expect(f.locator.lookups, isEmpty);
      expect(f.backend.installRequests, isEmpty);
      expect(f.downloads.urls, isEmpty);
    });

    test('כונן בלי סט לגרסת הספרייה: אין הצעה', () async {
      final f = subject(locator: FakeLocator());

      expect(await f.repository.mirrorVectorsMarker(mirror()), isNull);
    });

    test('release שנדחה בעבר אינו מוצע', () async {
      final f = subject();
      f.settings.skippedVectorsRelease = _releaseTag;

      expect(await f.repository.mirrorVectorsMarker(mirror()), isNull);
    });
  });

  group('כונן שאינו תקין', () {
    test('כשל בקריאת הכונן הוא CompanionSourceUnreadable', () async {
      for (final error in [
        const LibraryMirrorException('drive gone'),
        const FileSystemException('drive gone'),
        const SemanticFailure(SemanticFailureKind.releaseMalformed),
        const SemanticFailure(SemanticFailureKind.releaseUnverified),
      ]) {
        final f = subject(locator: _ThrowingLocator(error));

        await expectLater(
          f.repository.mirrorVectorsMarker(mirror()),
          throwsA(isA<CompanionSourceUnreadable>()),
          reason: '$error',
        );
      }
    });

    test('מודל או chunking שאינם של הגרסה: הכונן אינו תואם', () async {
      final f = subject(
        locator: _ThrowingLocator(
          const SemanticFailure(
            SemanticFailureKind.artifactIncompatible,
            'unexpected model',
            'model.family_id',
          ),
        ),
      );

      await expectLater(
        f.repository.mirrorVectorsMarker(mirror()),
        throwsA(_failedWith(LibraryMessages.mirrorSemanticIncompatible)),
      );
    });

    test('סט בתחילית לא מוכרת: הכונן אינו תואם, ושום דבר לא מותקן', () async {
      final f = subject(locator: FakeLocator());
      final drive = mirror(
        libraryReleases: [
          {'tag_name': 'v31-20260930165019'},
          {'tag_name': 'vectors-newmodel-v31-20260930165019'},
        ],
      );

      await expectLater(
        f.repository.updateVectorsFromMirror(mirror: drive),
        throwsA(_failedWith(LibraryMessages.mirrorSemanticIncompatible)),
      );
      expect(f.backend.installRequests, isEmpty);
    });

    test('סט בתחילית מוכרת שאינו של המועמד: שקט, בלי אי-תאימות', () async {
      final f = subject(locator: FakeLocator());
      final drive = mirror(
        libraryReleases: [
          {'tag_name': 'v31-20260930165019'},
          {'tag_name': 'vectors-qa491-windows-v31-20260930165019'},
        ],
      );

      expect(await f.repository.mirrorVectorsMarker(drive), isNull);
    });
  });

  group('התקנה במקום מהכונן', () {
    test('מאמת ומעביר למנוע את נתיב הכונן, בלי העתקה', () async {
      final f = subject();
      final statuses = <String>[];
      final progress = <(int, int?)>[];

      await f.repository.updateVectorsFromMirror(
        mirror: mirror(),
        onStatus: (message, _) => statuses.add(message),
        onProgress: (received, total) => progress.add((received, total)),
        isCancelled: () => false,
      );

      expect(f.backend.installRequests, hasLength(1));
      expect(f.backend.installRequests.single.segmentPath, segmentOnDrive());
      expect(f.backend.installRequests.single.manifestJson, '{"kind":"base"}');
      expect(f.downloads.urls, isEmpty);
      final paths = SemanticPaths(p.join(root.path, 'otzaria'));
      expect(Directory(paths.vectorsDownloadDirectory).existsSync(), isFalse);
      expect(File(segmentOnDrive()).existsSync(), isTrue);
      // אימות אינו הורדה: הבתים שנקראו אינם עוברים למד ההורדה של העדכון.
      expect(progress, isEmpty);
      expect(statuses, [
        LibraryMessages.mirrorSemanticVerifying,
        LibraryMessages.mirrorSemanticInstalling,
      ]);
      expect(f.backend.vectors.libraryVersion, 31);
      expect(f.settings.lastVectorsUpdate, isNotNull);
      expect(await f.repository.installedVectorsMarker(), _releaseTag);
    });

    test('מצב לא מקוון אינו חוסם ריצה מהכונן', () async {
      final f = subject(offline: true);

      await f.repository.updateVectorsFromMirror(mirror: mirror());

      expect(f.backend.installRequests, hasLength(1));
    });

    test('התדירות "ידני" אינה חלה על בקשת עדכון מהכונן', () async {
      final f = subject();
      f.settings.updateFrequency = SemanticUpdateFrequency.manual;

      await f.repository.updateVectorsFromMirror(mirror: mirror());

      expect(f.backend.installRequests, hasLength(1));
    });

    test('לא הופעל: הריצה מדלגת ואינה פונה לכונן', () async {
      final f = subject(enabled: false);

      await f.repository.updateVectorsFromMirror(mirror: mirror());

      expect(f.locator.lookups, isEmpty);
      expect(f.backend.installRequests, isEmpty);
    });

    test('הסט כבר מותקן: אין התקנה חוזרת', () async {
      final f = subject();
      f.backend.vectors = const SemanticVectorsSummary(
        present: true,
        modelFamilyId: kTestModelFamilyId,
        libraryVersion: 31,
        libraryReleaseTag: 'v31-20260930165019',
      );

      await f.repository.updateVectorsFromMirror(mirror: mirror());

      expect(f.backend.installRequests, isEmpty);
    });

    test('ביטול לפני ההתחלה: לא מאמת ולא מתקין', () async {
      final f = subject();

      await f.repository.updateVectorsFromMirror(
        mirror: mirror(),
        isCancelled: () => true,
      );

      expect(f.backend.installRequests, isEmpty);
      expect(f.backend.vectors, installedV30);
    });

    test('אין מקום לסט הפרוס: הודעה, ושום דבר לא מותקן', () async {
      final f = subject(freeBytes: 5);

      await expectLater(
        f.repository.updateVectorsFromMirror(mirror: mirror()),
        throwsA(_failedWith(LibraryMessages.mirrorSemanticNoDiskSpace)),
      );

      expect(f.backend.installRequests, isEmpty);
      expect(f.backend.vectors, installedV30);
    });

    test('segment פגום לפי המנוע: הודעת כשל, והסט הישן נשאר', () async {
      final f = subject();
      f.backend.installFailures.add(
        const SemanticFailure(SemanticFailureKind.artifactCorrupt),
      );

      await expectLater(
        f.repository.updateVectorsFromMirror(mirror: mirror()),
        throwsA(_failedWith(LibraryMessages.mirrorSemanticFailed)),
      );

      expect(f.backend.installRequests, hasLength(1));
      expect(f.backend.vectors, installedV30);
    });

    test('המנוע דוחה את הסט כלא תואם: הודעת אי-תאימות', () async {
      for (final field in [null, 'segment_id']) {
        final f = subject();
        f.backend.installFailures.add(
          SemanticFailure(
            SemanticFailureKind.artifactIncompatible,
            'not for this engine',
            field,
          ),
        );

        await expectLater(
          f.repository.updateVectorsFromMirror(mirror: mirror()),
          throwsA(_failedWith(LibraryMessages.mirrorSemanticIncompatible)),
          reason: 'field $field',
        );
        expect(f.backend.vectors, installedV30, reason: 'field $field');
      }
    });

    test('הסט המותקן חדש מזה שבכונן: אין הצעה ואין התקנה', () async {
      final f = subject();
      f.backend.vectors = const SemanticVectorsSummary(
        present: true,
        modelFamilyId: kTestModelFamilyId,
        libraryVersion: 32,
        libraryReleaseTag: 'v32-20261001000000',
      );

      expect(await f.repository.mirrorVectorsMarker(mirror()), isNull);
      await f.repository.updateVectorsFromMirror(mirror: mirror());

      expect(f.backend.installRequests, isEmpty);
      expect(f.backend.vectors.libraryVersion, 32);
    });

    test('בלי digest למניפסט: הכונן אינו נקרא, ושום דבר לא מותקן', () async {
      final f = subject(release: release31(digest: null));

      await expectLater(
        f.repository.mirrorVectorsMarker(mirror()),
        throwsA(isA<CompanionSourceUnreadable>()),
      );
      await expectLater(
        f.repository.updateVectorsFromMirror(mirror: mirror()),
        throwsA(isA<CompanionSourceUnreadable>()),
      );
      expect(f.backend.installRequests, isEmpty);
    });

    test('ביטול באמצע האימות: לא מותקן ולא נזרק', () async {
      final f = subject();
      var cancelled = false;
      final statuses = <String>[];

      await f.repository.updateVectorsFromMirror(
        mirror: mirror(),
        onStatus: (message, _) {
          statuses.add(message);
          if (message == LibraryMessages.mirrorSemanticVerifying) {
            cancelled = true;
          }
        },
        isCancelled: () => cancelled,
      );

      expect(statuses, [LibraryMessages.mirrorSemanticVerifying]);
      expect(f.backend.installRequests, isEmpty);
      expect(f.backend.vectors, installedV30);
    });

    test('ביטול בזמן ההתקנה: המנוע מקבל את הביטול, בלי כשל', () async {
      final backend = _CancellableInstallBackend();
      final f = subject(backend: backend);
      var cancelled = false;

      final update = f.repository.updateVectorsFromMirror(
        mirror: mirror(),
        isCancelled: () => cancelled,
      );
      await backend.installing.future;
      cancelled = true;
      await update;

      expect(backend.sawCancel, isTrue);
      expect(f.backend.vectors, installedV30);
      expect(f.settings.lastVectorsUpdate, isNull);
    });
  });

  group('עבודה שנכשלה אינה מכשילה את מי שמחכה לה', () {
    test('כונן שנשלף בזמן שההסרה מחכה לעבודה', () async {
      final started = Completer<void>();
      final pulled = Completer<void>();
      final f = subject(
        release: release31(parts: 2),
        download:
            ({
              required String url,
              required String destPath,
              required String resumeIdentity,
              int? expectedSize,
              String? expectedSha256,
              void Function(int received, int? total)? onProgress,
              bool Function()? isCancelled,
            }) async {
              if (!started.isCompleted) started.complete();
              await pulled.future;
              throw const LibraryMirrorException('drive pulled');
            },
      );

      final update = f.repository.updateVectorsFromMirror(mirror: mirror());
      final updateResult = expectLater(
        update,
        throwsA(isA<CompanionSourceUnreadable>()),
      );
      await started.future;
      final removal = f.repository.removeData();
      pulled.complete();

      await removal;
      await updateResult;
      await f.repository.pendingJob;
      expect(f.settings.dataEnabled, isFalse);
    });

    test('pendingJob מסתיים בלי כשל גם כשהעדכון מהכונן נכשל', () async {
      final f = subject();
      File(segmentOnDrive()).writeAsBytesSync(segment.sublist(0, 10));

      final update = f.repository.updateVectorsFromMirror(mirror: mirror());
      final pending = f.repository.pendingJob;

      await expectLater(update, throwsA(isA<CompanionSourceUnreadable>()));
      await expectLater(pending, completes);
    });
  });

  group('אימות הקובץ שבכונן', () {
    test('תוכן שונה באותו גודל נדחה, ושום דבר לא מותקן', () async {
      final f = subject();
      File(segmentOnDrive()).writeAsBytesSync(
        List<int>.filled(segment.length, 7),
      );

      await expectLater(
        f.repository.updateVectorsFromMirror(mirror: mirror()),
        throwsA(isA<CompanionSourceUnreadable>()),
      );

      expect(f.backend.installRequests, isEmpty);
      expect(f.backend.vectors, installedV30);
    });

    test('קובץ קטוע בכונן נדחה', () async {
      final f = subject();
      File(segmentOnDrive()).writeAsBytesSync(segment.sublist(0, 10));

      await expectLater(
        f.repository.updateVectorsFromMirror(mirror: mirror()),
        throwsA(isA<CompanionSourceUnreadable>()),
      );

      expect(f.backend.installRequests, isEmpty);
    });

    test('קובץ שחסר בכונן: כונן שנשלף', () async {
      final f = subject();
      File(segmentOnDrive()).deleteSync();

      await expectLater(
        f.repository.updateVectorsFromMirror(mirror: mirror()),
        throwsA(isA<CompanionSourceUnreadable>()),
      );

      expect(f.backend.installRequests, isEmpty);
    });

    test('כונן שנשלף באמצע ההתקנה: מדווח כלא נקרא, והסט הישן שלם', () async {
      final f = subject(backend: _DrivePullingBackend(File(segmentOnDrive())));

      await expectLater(
        f.repository.updateVectorsFromMirror(mirror: mirror()),
        throwsA(isA<CompanionSourceUnreadable>()),
      );

      expect(f.backend.installRequests, hasLength(1));
      expect(f.backend.vectors, installedV30);
    });
  });

  group('segment מפוצל', () {
    test('יורד דרך לקוח המראה אל vectors-download ומותקן משם', () async {
      final f = subject(release: release31(parts: 2));
      final progress = <(int, int?)>[];

      await f.repository.updateVectorsFromMirror(
        mirror: mirror(),
        onProgress: (received, total) => progress.add((received, total)),
      );

      // התקדמות כוללת לכל הקבצים, ולא מאפס בכל קובץ.
      expect(progress, isNotEmpty);
      expect(progress.map((e) => e.$2).toSet(), {segment.length * 2});
      for (var i = 1; i < progress.length; i++) {
        expect(progress[i].$1, greaterThanOrEqualTo(progress[i - 1].$1));
      }
      expect(progress.last.$1, segment.length * 2);

      expect(f.downloads.urls, [
        'https://github.test/vectors/0',
        'https://github.test/vectors/1',
      ]);
      final paths = SemanticPaths(p.join(root.path, 'otzaria'));
      expect(f.backend.installRequests, hasLength(1));
      expect(
        p.dirname(f.backend.installRequests.single.segmentPath),
        paths.vectorsDownloadDirectory,
      );
      expect(f.backend.vectors.libraryVersion, 31);
    });
  });

  group('מודל חסר', () {
    test('קבצי המודל יורדים דרך לקוח המראה לפני ההתקנה', () async {
      final f = subject();
      File(
        SemanticPaths(p.join(root.path, 'otzaria')).tokenizerFile,
      ).deleteSync();

      await f.repository.updateVectorsFromMirror(
        mirror: mirror(modelUrls: [tokenizerUrl()]),
      );

      expect(f.downloads.urls, [tokenizerUrl()]);
      expect(f.backend.installRequests, hasLength(1));
    });

    test('מודל שאינו בכונן: הוקטורים מותקנים, והמשתמש שומע על כך', () async {
      final f = subject();
      File(
        SemanticPaths(p.join(root.path, 'otzaria')).tokenizerFile,
      ).deleteSync();

      await expectLater(
        f.repository.updateVectorsFromMirror(mirror: mirror()),
        throwsA(_failedWith(LibraryMessages.mirrorSemanticModelMissing)),
      );

      expect(f.downloads.urls, isEmpty);
      expect(f.backend.installRequests, hasLength(1));
      expect(f.backend.vectors.libraryVersion, 31);
    });
  });

  group('סיומת הקובץ בכונן', () {
    test('segment דחוס בשם .zst בכונן: מותקן במקום', () async {
      final f = subject();

      await f.repository.updateVectorsFromMirror(mirror: mirror());

      expect(f.backend.installRequests.single.segmentPath, segmentOnDrive());
      expect(f.downloads.urls, isEmpty);
    });

    test('segment לא דחוס בשם בלי .zst: מותקן במקום', () async {
      File(segmentOnDrive()).renameSync(
        p.join(driveDir.path, 'vectors', 'seg.oxv'),
      );
      final f = subject(release: release31(name: 'seg.oxv'));

      await f.repository.updateVectorsFromMirror(
        mirror: mirror(segmentPath: 'vectors/seg.oxv'),
      );

      expect(
        f.backend.installRequests.single.segmentPath,
        p.join(driveRoot(), 'vectors', 'seg.oxv'),
      );
    });

    test('הכונן שמר את הנכס הדחוס בלי .zst: מועתק בשם הנכס', () async {
      File(segmentOnDrive()).renameSync(
        p.join(driveDir.path, 'vectors', 'blob'),
      );
      final f = subject();

      await f.repository.updateVectorsFromMirror(
        mirror: mirror(segmentPath: 'vectors/blob'),
      );

      expect(f.downloads.urls, ['https://github.test/vectors/0']);
      expect(
        p.basename(f.backend.installRequests.single.segmentPath),
        'seg.zst',
      );
    });
  });

  test('ללא פעולה כשעבודה אחרת רצה', () async {
    final f = subject();
    final running = f.repository.updateVectorsFromMirror(mirror: mirror());

    await f.repository.updateVectorsFromMirror(mirror: mirror());
    await running;

    expect(f.backend.installRequests, hasLength(1));
  });

  group('SemanticSearchMirrorVectors', () {
    test('חיפוש חכם שלא הופעל: המאגר אינו נוצר כלל', () async {
      var created = 0;
      final vectors = SemanticSearchMirrorVectors(
        mirror(),
        dataEnabled: () => false,
        repository: () {
          created++;
          return subject().repository;
        },
      );

      expect(await vectors.onMirror(), isNull);
      expect(created, 0);
    });

    test('הופעל: הסימונים והעדכון עוברים למאגר עם הכונן', () async {
      final f = subject();
      final drive = mirror();
      final vectors = SemanticSearchMirrorVectors(
        drive,
        dataEnabled: () => true,
        repository: () => f.repository,
      );
      final statuses = <String>[];

      expect(await vectors.onMirror(), (
        tag: _releaseTag,
        digest: _manifestSha,
      ));
      expect(await vectors.installed(), 'vectors-qa491-v30-20260930165019');
      await vectors.update(
        onStatus: (message, _) => statuses.add(message),
        isCancelled: () => false,
      );

      expect(f.backend.installRequests.single.segmentPath, segmentOnDrive());
      expect(statuses, contains(LibraryMessages.mirrorSemanticInstalling));
      expect(await vectors.installed(), _releaseTag);
    });
  });
}

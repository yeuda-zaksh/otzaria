import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:otzaria/core/messages/library_messages.dart';
import 'package:otzaria/external_catalog/repository/external_catalog_repository.dart';
import 'package:otzaria/library_update/mirror/library_mirror.dart';
import 'package:otzaria/library_update/mirror/library_mirror_companions.dart';
import 'package:otzaria/library_update/mirror/library_mirror_http_client.dart';
import 'package:otzaria/library_update/mirror/mirror_companion_delivery_store.dart';
import 'package:otzaria/library_update/mirror/mirror_semantic_vectors.dart';
import 'package:otzaria/library_update/services/companion_assets_service.dart';
import 'package:otzaria/search/magic_dictionary_downloader.dart';
import 'package:otzaria/tools/biographies/data/biographies_downloader.dart';
import 'package:path/path.dart' as p;

/// הקטלוג מוכן ומעודכן: הבדיקות כאן נוגעות רק בוקטורים.
class _QuietCatalog extends ExternalCatalogRepository {
  _QuietCatalog(http.Client client) : super(httpClient: client);

  @override
  Future<bool> databaseExists() async => true;

  @override
  Future<bool> updateDatabaseIfNeeded({
    void Function()? onUpdateAvailable,
    bool Function()? isCancelled,
    void Function(int received, int? total)? onDownloadProgress,
    void Function(double)? onExtractionProgress,
    void Function()? onWaitingForWifi,
  }) async => false;
}

class _FakeVectors implements MirrorSemanticVectors {
  _FakeVectors({this.marker, this.installedMarker});

  MirrorVectorsMarker? marker;
  String? installedMarker;
  Object? markerError;
  Object? updateError;

  /// מה [installed] מחזיר אחרי עדכון שהצליח.
  String? installedAfterUpdate;
  Completer<void>? gate;
  final started = Completer<void>();
  var updates = 0;
  bool Function()? lastIsCancelled;

  @override
  Future<MirrorVectorsMarker?> onMirror() async {
    final error = markerError;
    if (error != null) throw error;
    return marker;
  }

  @override
  Future<String?> installed() async => installedMarker;

  @override
  Future<void> update({
    CompanionAssetStatusCallback? onStatus,
    void Function(int received, int? total)? onDownloadProgress,
    required bool Function() isCancelled,
  }) async {
    updates++;
    lastIsCancelled = isCancelled;
    if (!started.isCompleted) started.complete();
    onStatus?.call('מתקין חיפוש חכם', CompanionAssetPhase.applying);
    onDownloadProgress?.call(1, 2);
    await gate?.future;
    final error = updateError;
    if (error != null) throw error;
    installedMarker = installedAfterUpdate ?? installedMarker;
  }
}

class _QuietDictionary extends MagicDictionaryDownloader {
  _QuietDictionary() : super(destinationProvider: () async => 'unused');

  @override
  Future<bool> ensureLatest({
    void Function(double progress)? onProgress,
    bool force = false,
    void Function()? checkCancelled,
    void Function()? onWaitingForWifi,
  }) async => false;
}

/// מבטל את הריצה בזמן קישורי המחברים, הפריט האחרון לפני הוקטורים.
class _CancellingBiographies extends BiographiesDownloader {
  _CancellingBiographies(this.cancel)
    : super(destinationProvider: () async => 'unused');

  final void Function() cancel;

  @override
  Future<bool> ensureLatest({
    bool force = false,
    void Function()? checkCancelled,
    void Function()? onWaitingForWifi,
  }) async => false;

  @override
  Future<void> refreshAuthorLinks({
    void Function()? checkCancelled,
    void Function()? onWaitingForWifi,
  }) async => cancel();
}

void main() {
  late Directory work;

  setUp(() => work = Directory.systemTemp.createTempSync('mirror_semantic_'));
  tearDown(() => work.deleteSync(recursive: true));

  MirrorCompanionDeliveryStore deliveries() => MirrorCompanionDeliveryStore(
    dataRootProvider: () async => p.join(work.path, 'data'),
  );

  CompanionAssetsService service(MirrorSemanticVectors? vectors) {
    final client = LibraryMirrorHttpClient(
      LibraryMirror.parse(work.path, {
        'formatVersion': 1,
        'repositories': <String, Object?>{},
        'files': <String, Object?>{},
      }),
    );
    return libraryMirrorCompanionAssets(
      client,
      deliveries: deliveries(),
      catalogRepository: _QuietCatalog.new,
      dictionaryFactory: (c) => MagicDictionaryDownloader(
        client: c,
        destinationProvider: () async => p.join(work.path, 'lexical.db'),
      ),
      biographiesFactory: (c) => BiographiesDownloader(
        client: c,
        destinationProvider: () async => p.join(work.path, 'bio.json.gz'),
      ),
      invalidateExternalBooksCache: () {},
      semanticVectors: vectors,
    );
  }

  const mirrorMarker = (tag: 'vectors-qa491-v31', digest: 'digest-31');

  group('שער המראה על וקטורי החיפוש הסמנטי', () {
    test('המראה שונה מהמותקן: מתעדכן, והעדכון נרשם כנמסר', () async {
      final vectors = _FakeVectors(
        marker: mirrorMarker,
        installedMarker: 'vectors-qa491-v30',
      )..installedAfterUpdate = 'vectors-qa491-v31';

      await service(vectors).verifyAndUpdate();

      expect(vectors.updates, 1);
      expect(await deliveries().read(CompanionItem.semanticVectors), [
        'digest-31',
      ]);
    });

    test('המראה זהה למותקן: אין עדכון, והסימון נרשם', () async {
      final vectors = _FakeVectors(
        marker: mirrorMarker,
        installedMarker: 'vectors-qa491-v31',
      );

      await service(vectors).verifyAndUpdate();

      expect(vectors.updates, 0);
      expect(await deliveries().read(CompanionItem.semanticVectors), [
        'digest-31',
      ]);
    });

    test(
      'כונן ישן שכבר נמסר ממנו, מול סט חדש מהרשת: אין הורדה אחורה',
      () async {
        await deliveries().record(CompanionItem.semanticVectors, 'digest-31');
        final vectors = _FakeVectors(
          marker: mirrorMarker,
          installedMarker: 'vectors-qa491-v32-from-network',
        );

        await service(vectors).verifyAndUpdate();

        expect(vectors.updates, 0);
      },
    );

    test('אין סט מתאים בכונן, או שאין מה לעדכן: שום דבר', () async {
      final vectors = _FakeVectors(installedMarker: 'vectors-qa491-v30');

      await service(vectors).verifyAndUpdate();

      expect(vectors.updates, 0);
      expect(await deliveries().read(CompanionItem.semanticVectors), isEmpty);
    });

    test('בלי MirrorSemanticVectors הפריט אינו קיים בריצה', () async {
      await service(null).verifyAndUpdate();

      expect(await deliveries().read(CompanionItem.semanticVectors), isEmpty);
    });

    test('כונן שאינו נקרא: מדווח, בלי עדכון', () async {
      final vectors = _FakeVectors(marker: mirrorMarker)
        ..markerError = const CompanionSourceUnreadable('drive gone');
      var unreadable = 0;

      await service(
        vectors,
      ).verifyAndUpdate(onSourceUnreadable: () => unreadable++);

      expect(unreadable, 1);
      expect(vectors.updates, 0);
    });

    test('כונן שאינו תואם לגרסה: הודעה סופית, בלי עדכון וכשל קריאה', () async {
      final vectors = _FakeVectors(marker: mirrorMarker)
        ..markerError = const CompanionItemFailed(
          LibraryMessages.mirrorSemanticIncompatible,
          'unknown prefix',
        );
      final failures = <String>[];
      var unreadable = 0;

      await service(vectors).verifyAndUpdate(
        onItemFailed: failures.add,
        onSourceUnreadable: () => unreadable++,
      );

      expect(failures, [LibraryMessages.mirrorSemanticIncompatible]);
      expect(unreadable, 0);
      expect(vectors.updates, 0);
    });

    test('כשל בעדכון עצמו: הודעה סופית, ואינו נרשם כנמסר', () async {
      final vectors =
          _FakeVectors(
              marker: mirrorMarker,
              installedMarker: 'vectors-qa491-v30',
            )
            ..updateError = const CompanionItemFailed(
              LibraryMessages.mirrorSemanticNoDiskSpace,
              'no space',
            );
      final failures = <String>[];

      await service(vectors).verifyAndUpdate(onItemFailed: failures.add);

      expect(failures, [LibraryMessages.mirrorSemanticNoDiskSpace]);
      expect(await deliveries().read(CompanionItem.semanticVectors), isEmpty);
    });

    test('כונן שנשלף באמצע העדכון: מדווח ואינו נרשם כנמסר', () async {
      final vectors = _FakeVectors(
        marker: mirrorMarker,
        installedMarker: 'vectors-qa491-v30',
      )..updateError = const CompanionSourceUnreadable('drive pulled');
      var unreadable = 0;

      await service(
        vectors,
      ).verifyAndUpdate(onSourceUnreadable: () => unreadable++);

      expect(vectors.updates, 1);
      expect(unreadable, 1);
      expect(await deliveries().read(CompanionItem.semanticVectors), isEmpty);
    });

    test('כשל אחר בעדכון אינו זורק ואינו נרשם כנמסר', () async {
      final vectors = _FakeVectors(
        marker: mirrorMarker,
        installedMarker: 'vectors-qa491-v30',
      )..updateError = StateError('install failed');

      await service(vectors).verifyAndUpdate();

      expect(vectors.updates, 1);
      expect(await deliveries().read(CompanionItem.semanticVectors), isEmpty);
    });

    test('ההתקדמות, ההודעות והביטול עוברים לעדכון', () async {
      final vectors = _FakeVectors(
        marker: mirrorMarker,
        installedMarker: 'vectors-qa491-v30',
      );
      final messages = <String>[];
      final progress = <(int, int?)>[];
      var cancelled = false;

      await service(vectors).verifyAndUpdate(
        onStatus: (message, _) => messages.add(message),
        onDownloadProgress: (received, total) =>
            progress.add((received, total)),
        isCancelled: () => cancelled,
      );
      cancelled = true;

      expect(messages, contains('מתקין חיפוש חכם'));
      expect(progress, [(1, 2)]);
      expect(vectors.lastIsCancelled!(), isTrue);
    });

    test('ביטול לפני הפריט: אין עדכון', () async {
      final vectors = _FakeVectors(
        marker: mirrorMarker,
        installedMarker: 'vectors-qa491-v30',
      );

      await service(vectors).verifyAndUpdate(isCancelled: () => true);

      expect(vectors.updates, 0);
    });

    test('verifyAndUpdate מחכה לסיום העדכון לפני שהוא חוזר', () async {
      final gate = Completer<void>();
      final vectors = _FakeVectors(
        marker: mirrorMarker,
        installedMarker: 'vectors-qa491-v30',
      )..gate = gate;
      var finished = false;

      final done = service(vectors).verifyAndUpdate().then((_) {
        finished = true;
      });
      await vectors.started.future;
      await pumpEventQueue();

      expect(vectors.updates, 1);
      expect(finished, isFalse);

      gate.complete();
      await done;

      expect(finished, isTrue);
    });
  });

  group('נתיב הרשת, בלי שער ובלי עדכון מהכונן', () {
    test('ביטול בזמן קישורי המחברים עדיין מתזמן את הוקטורים', () async {
      var cancelled = false;
      final scheduled = <String?>[];
      final service = CompanionAssetsService(
        catalogRepository: () => _QuietCatalog(http.Client()),
        dictionaryFactory: _QuietDictionary.new,
        biographiesFactory: () => _CancellingBiographies(() {
          cancelled = true;
        }),
        invalidateExternalBooksCache: () {},
        scheduleSemanticVectorsUpdate: scheduled.add,
      );

      await service.verifyAndUpdate(
        libraryReleaseTag: 'v31',
        isCancelled: () => cancelled,
      );

      expect(cancelled, isTrue);
      expect(scheduled, ['v31']);
    });

    test('בלי שער, ריצה רגילה מתזמנת את הוקטורים מהרשת', () async {
      final scheduled = <String?>[];
      final service = CompanionAssetsService(
        catalogRepository: () => _QuietCatalog(http.Client()),
        dictionaryFactory: _QuietDictionary.new,
        biographiesFactory: () => _CancellingBiographies(() {}),
        invalidateExternalBooksCache: () {},
        scheduleSemanticVectorsUpdate: scheduled.add,
      );

      await service.verifyAndUpdate(libraryReleaseTag: 'v31');

      expect(scheduled, ['v31']);
    });
  });
}

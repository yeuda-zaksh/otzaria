import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:otzaria/data/constants/database_constants.dart';
import 'package:otzaria/external_catalog/repository/external_catalog_repository.dart';
import 'package:otzaria/library_update/mirror/library_mirror.dart';
import 'package:otzaria/library_update/mirror/library_mirror_companions.dart';
import 'package:otzaria/library_update/mirror/library_mirror_http_client.dart';
import 'package:otzaria/library_update/mirror/mirror_companion_delivery_store.dart';
import 'package:otzaria/library_update/services/companion_assets_service.dart';
import 'package:otzaria/search/magic_dictionary_downloader.dart';
import 'package:otzaria/tools/biographies/data/author_biography_links.dart';
import 'package:otzaria/tools/biographies/data/biographies_downloader.dart';
import 'package:path/path.dart' as p;

const _talmudUrl =
    'https://github.com/Otzaria/otzaria-library/releases/download/v10/'
    '${DatabaseConstants.talmudBavliArchiveFileName}';
final _dictionaryName = DatabaseConstants.lexicalReleaseAssetFileNames.first;
final _dictionaryUrl =
    'https://github.com/Otzaria/SeforimMagicIndexer/releases/download/v1/'
    '$_dictionaryName';
const _biographiesUrl =
    'https://github.com/Otzaria/toldot-gedolei-yisrael/releases/download/v1/'
    'biographies-app.json.gz';

/// כל פנייה לרשת האמיתית נכשלת: ריצת מראה נשארת על הכונן.
class _NoNetwork extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      throw StateError('בקשת רשת בריצת מראה');
}

class _RecordingClient extends http.BaseClient {
  _RecordingClient(this._inner);

  final http.Client _inner;
  final urls = <Uri>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    urls.add(request.url);
    return _inner.send(request);
  }
}

/// הקטלוג נבדק דרך הלקוח שהוזרק אליו, בלי להוריד מסד אמיתי.
class _CatalogProbe extends ExternalCatalogRepository {
  _CatalogProbe(this.client) : super(httpClient: client);

  final http.Client client;
  final statuses = <int>[];

  @override
  Future<bool> databaseExists() async => true;

  @override
  Future<bool> updateDatabaseIfNeeded({
    void Function()? onUpdateAvailable,
    bool Function()? isCancelled,
    void Function(int received, int? total)? onDownloadProgress,
    void Function(double)? onExtractionProgress,
    void Function()? onWaitingForWifi,
  }) async {
    final response = await client.get(
      Uri.parse(ExternalCatalogRepository.releaseApiUrl),
    );
    statuses.add(response.statusCode);
    return false;
  }
}

/// מראה בתיקיית temp, כפי שהמעדכן הלא-מקוון כותב אותו.
class _Drive {
  _Drive() : root = Directory.systemTemp.createTempSync('mirror_companions');

  final Directory root;
  final _repositories = <String, String>{};
  final _files = <String, Map<String, Object?>>{};
  var _count = 0;

  /// מחזיר את ה-digest בצורת GitHub.
  String addFile(String url, List<int> bytes) {
    final relative = 'files/${_count++}';
    File(p.join(root.path, relative))
      ..createSync(recursive: true)
      ..writeAsBytesSync(bytes);
    final hex = sha256.convert(bytes).toString();
    _files[url] = {'path': relative, 'size': bytes.length, 'sha256': hex};
    return 'sha256:$hex';
  }

  void addReleases(String repository, List<Map<String, Object?>> releases) {
    final relative = 'api/${repository.replaceAll('/', '_')}.json';
    File(p.join(root.path, relative))
      ..createSync(recursive: true)
      ..writeAsStringSync(jsonEncode(releases));
    _repositories[repository] = relative;
  }

  LibraryMirror build() => LibraryMirror.parse(root.path, {
    'formatVersion': 1,
    'repositories': {
      for (final MapEntry(:key, :value) in _repositories.entries)
        key: {'releases': value},
    },
    'files': _files,
  });
}

Map<String, Object?> _release(String tag, List<Map<String, Object?>> assets) =>
    {'tag_name': tag, 'draft': false, 'prerelease': false, 'assets': assets};

Map<String, Object?> _asset(
  String name,
  String url,
  List<int> bytes,
  String digest,
) => {
  'name': name,
  'browser_download_url': url,
  'size': bytes.length,
  'id': 1,
  'updated_at': '2026-01-01T00:00:00Z',
  'digest': digest,
};

String _hex(String digest) => digest.substring('sha256:'.length);

void main() {
  late Directory work;
  late _Drive drive;
  late HttpOverrides? previousOverrides;

  setUp(() {
    work = Directory.systemTemp.createTempSync('mirror_companions_work');
    drive = _Drive();
    previousOverrides = HttpOverrides.current;
    HttpOverrides.global = _NoNetwork();
  });

  tearDown(() {
    HttpOverrides.global = previousOverrides;
    work.deleteSync(recursive: true);
    drive.root.deleteSync(recursive: true);
  });

  final talmudBytes = utf8.encode('talmud archive');
  final dictionaryBytes = utf8.encode('lexical database');
  final biographiesBytes = utf8.encode('biographies bundle');

  String talmudDir() =>
      p.join(work.path, DatabaseConstants.talmudBavliFolderName);
  String dictionaryPath() => p.join(work.path, 'lexical.db');
  String biographiesPath() => p.join(work.path, 'biographies-app.json.gz');
  MirrorCompanionDeliveryStore deliveries() => MirrorCompanionDeliveryStore(
    dataRootProvider: () async => p.join(work.path, 'data'),
  );

  String? readFile(String path) {
    final file = File(path);
    return file.existsSync() ? file.readAsStringSync().trim() : null;
  }

  void installTalmud(String marker) {
    final dir = Directory(talmudDir())..createSync(recursive: true);
    File(p.join(dir.path, 'ברכות.pdf')).writeAsStringSync('old');
    File(p.join(dir.path, CompanionAssetsService.talmudVersionFileName))
        .writeAsStringSync(marker);
  }

  String addTalmud() {
    final digest = drive.addFile(_talmudUrl, talmudBytes);
    drive.addReleases('Otzaria/otzaria-library', [
      _release('v10', [
        _asset(
          DatabaseConstants.talmudBavliArchiveFileName,
          _talmudUrl,
          talmudBytes,
          digest,
        ),
      ]),
    ]);
    return _hex(digest);
  }

  String addDictionary() {
    final digest = drive.addFile(_dictionaryUrl, dictionaryBytes);
    drive.addReleases('Otzaria/SeforimMagicIndexer', [
      _release('v1', [
        _asset(_dictionaryName, _dictionaryUrl, dictionaryBytes, digest),
      ]),
    ]);
    return _hex(digest);
  }

  void addBiographies({bool links = true}) {
    final digest = drive.addFile(_biographiesUrl, biographiesBytes);
    drive.addReleases('Otzaria/toldot-gedolei-yisrael', [
      _release('v1', [
        _asset(
          'biographies-app.json.gz',
          _biographiesUrl,
          biographiesBytes,
          digest,
        ),
      ]),
    ]);
    if (!links) return;
    drive.addFile(
      AuthorBiographyLinks.downloadUrl,
      utf8.encode(
        jsonEncode({
          'version': 1,
          'authors': {'אבן עזרא': 'b1'},
        }),
      ),
    );
  }

  void addCatalog() =>
      drive.addReleases('Otzaria/otzar-HB_catalog', [_release('v7', const [])]);

  late _RecordingClient client;
  late _CatalogProbe catalog;
  late List<String> extractions;

  CompanionAssetsService service({Object? extractionError}) {
    client = _RecordingClient(LibraryMirrorHttpClient(drive.build()));
    extractions = [];
    return libraryMirrorCompanionAssets(
      client,
      deliveries: deliveries(),
      catalogRepository: (c) => catalog = _CatalogProbe(c),
      dictionaryFactory: (c) => MagicDictionaryDownloader(
        client: c,
        destinationProvider: () async => dictionaryPath(),
      ),
      biographiesFactory: (c) => BiographiesDownloader(
        client: c,
        destinationProvider: () async => biographiesPath(),
      ),
      talmudDirsProvider: () => [talmudDir()],
      extractTarArchive:
          (
            archive,
            outputDir,
            onProgress, {
            required maxOutputBytes,
            isCancelled,
          }) async {
            if (extractionError != null) throw extractionError;
            extractions.add(archive);
            final dir = Directory(
              p.join(outputDir, DatabaseConstants.talmudBavliFolderName),
            )..createSync(recursive: true);
            File(p.join(dir.path, 'ברכות.pdf')).writeAsStringSync('new');
          },
      invalidateExternalBooksCache: () {},
      invalidateLibraryCaches: () {},
    );
  }

  group('כל הנלווים דרך המראה', () {
    test('מותקנים מהכונן, ושום בקשה אינה מגיעה לרשת', () async {
      final talmud = addTalmud();
      final dictionary = addDictionary();
      addBiographies();
      addCatalog();
      final mirror = drive.build();

      final changed = await service().verifyAndUpdate();

      expect(changed, isTrue);
      expect(extractions, hasLength(1));
      expect(readFile(p.join(talmudDir(), '.version')), talmud);
      expect(readFile(dictionaryPath()), 'lexical database');
      expect(readFile('${dictionaryPath()}.version'), dictionary);
      expect(readFile(biographiesPath()), 'biographies bundle');
      expect(readFile('${biographiesPath()}.version'), 'v1');
      expect(
        File(p.join(work.path, AuthorBiographyLinks.fileName)).existsSync(),
        isTrue,
      );
      expect(catalog.statuses, [200]);
      expect(
        client.urls.every(
          (u) => u.host == 'api.github.com' || mirror.file(u) != null,
        ),
        isTrue,
        reason: client.urls.join('\n'),
      );
      final store = deliveries();
      expect(await store.read(CompanionItem.talmud), [talmud]);
      expect(await store.read(CompanionItem.dictionary), [dictionary]);
      expect(await store.read(CompanionItem.biographies), ['v1']);
      expect(await store.read(CompanionItem.authorLinks), hasLength(1));
      expect(await store.read(CompanionItem.catalog), isEmpty);
    });

    test('כונן בלי הפריטים: מדלגים בשקט ולא נוגעים בהתקנה', () async {
      installTalmud('current');
      addCatalog();

      final changed = await service().verifyAndUpdate();

      expect(changed, isFalse);
      expect(extractions, isEmpty);
      expect(readFile(p.join(talmudDir(), '.version')), 'current');
      expect(File(dictionaryPath()).existsSync(), isFalse);
      expect(File(biographiesPath()).existsSync(), isFalse);
    });
  });

  group('תלמוד', () {
    test('סימון שווה ל-digest של המראה: בלי חילוץ ובלי הורדה', () async {
      final talmud = addTalmud();
      installTalmud(talmud);

      await service().verifyAndUpdate();

      expect(extractions, isEmpty);
      expect(client.urls.where((u) => u.host == 'github.com'), isEmpty);
    });

    test('הרצה שנייה אחרי התקנה מהכונן אינה מחלצת שוב', () async {
      addTalmud();
      await service().verifyAndUpdate();
      expect(extractions, hasLength(1));

      await service().verifyAndUpdate();
      expect(extractions, isEmpty);
    });

    test('חדש ממה שבכונן ושהכונן כבר נמסר: לא יורד אחורה', () async {
      final talmud = addTalmud();
      installTalmud('newer-digest-from-network');
      await deliveries().record(CompanionItem.talmud, talmud);

      await service().verifyAndUpdate();

      expect(extractions, isEmpty);
      expect(
        readFile(p.join(talmudDir(), '.version')),
        'newer-digest-from-network',
      );
    });

    test('ישן ממה שבכונן ולא נמסר: מוחלף וההחלפה נרשמת', () async {
      final talmud = addTalmud();
      installTalmud('older-digest');

      await service().verifyAndUpdate();

      expect(extractions, hasLength(1));
      expect(readFile(p.join(talmudDir(), '.version')), talmud);
      expect(await deliveries().read(CompanionItem.talmud), [talmud]);
    });

    test('סימון שווה למראה נרשם כנמסר, וקידום מהרשת לא מציע אותו שוב', () async {
      final talmud = addTalmud();
      installTalmud(talmud);

      await service().verifyAndUpdate();
      expect(await deliveries().read(CompanionItem.talmud), [talmud]);

      installTalmud('newer-digest-from-network');
      await service().verifyAndUpdate();

      expect(extractions, isEmpty);
      expect(
        readFile(p.join(talmudDir(), '.version')),
        'newer-digest-from-network',
      );
    });

    test('כונן ישן אחרי כונן חדש שנמסר: לא יורד אחורה', () async {
      final older = addTalmud();
      await deliveries().record(CompanionItem.talmud, older);
      await deliveries().record(CompanionItem.talmud, 'newer-drive-digest');
      installTalmud('newer-drive-digest');

      await service().verifyAndUpdate();

      expect(extractions, isEmpty);
      expect(readFile(p.join(talmudDir(), '.version')), 'newer-drive-digest');
    });

    test('כשל בקריאת הכונן מדווח ואינו נחשב כפריט שחסר בכונן', () async {
      addTalmud();
      installTalmud('current');
      File(
        p.join(drive.root.path, 'api', 'Otzaria_otzaria-library.json'),
      ).deleteSync();
      var unreadable = 0;

      await service().verifyAndUpdate(onSourceUnreadable: () => unreadable++);

      expect(unreadable, isPositive);
      expect(extractions, isEmpty);
      expect(readFile(p.join(talmudDir(), '.version')), 'current');
    });

    test('פריט שחסר בכונן אינו מדווח ככשל קריאה', () async {
      installTalmud('current');
      addCatalog();
      var unreadable = 0;

      await service().verifyAndUpdate(onSourceUnreadable: () => unreadable++);

      expect(unreadable, 0);
    });

    test('נמחק לגמרי: חוזר גם אם כבר נמסר', () async {
      final talmud = addTalmud();
      await deliveries().record(CompanionItem.talmud, talmud);

      await service().verifyAndUpdate();

      expect(extractions, hasLength(1));
      expect(readFile(p.join(talmudDir(), '.version')), talmud);
    });

    test('התקנה שנקטעה (installing) חוזרת להצעה', () async {
      final talmud = addTalmud();
      installTalmud(CompanionAssetsService.talmudInstallingMarker);
      await deliveries().record(CompanionItem.talmud, talmud);

      await service().verifyAndUpdate();

      expect(extractions, hasLength(1));
    });

    test('חילוץ שנכשל: לא נרשם כנמסר', () async {
      addTalmud();

      await service(extractionError: const FormatException('פגום'))
          .verifyAndUpdate();

      expect(await deliveries().read(CompanionItem.talmud), isEmpty);
    });
  });

  group('מילון וביוגרפיות', () {
    test('מילון חדש ממה שבכונן ושנמסר: הקובץ לא נוגע', () async {
      final dictionary = addDictionary();
      File(dictionaryPath()).writeAsStringSync('newer');
      File('${dictionaryPath()}.version').writeAsStringSync('newer-digest');
      await deliveries().record(CompanionItem.dictionary, dictionary);

      await service().verifyAndUpdate();

      expect(readFile(dictionaryPath()), 'newer');
      expect(readFile('${dictionaryPath()}.version'), 'newer-digest');
    });

    test('מילון שהסימון שלו תג שווה ל-release: אינו מוצע', () async {
      addDictionary();
      File(dictionaryPath()).writeAsStringSync('same');
      File('${dictionaryPath()}.version').writeAsStringSync('v1');

      await service().verifyAndUpdate();

      expect(readFile(dictionaryPath()), 'same');
    });

    test('קישורי מחברים שאינם בכונן: הביוגרפיות מותקנות בלי שגיאה', () async {
      addBiographies(links: false);

      await service().verifyAndUpdate();

      expect(readFile(biographiesPath()), 'biographies bundle');
      expect(
        File(p.join(work.path, AuthorBiographyLinks.fileName)).existsSync(),
        isFalse,
      );
    });

    test('ביוגרפיות חדשות ממה שבכונן ושנמסר: הקובץ לא נוגע', () async {
      addBiographies();
      File(biographiesPath()).writeAsStringSync('newer');
      File('${biographiesPath()}.version').writeAsStringSync('v9');
      await deliveries().record(CompanionItem.biographies, 'v1');

      await service().verifyAndUpdate();

      expect(readFile(biographiesPath()), 'newer');
    });

    test('ביוגרפיות מעודכנות וקישורי מחברים חדשים: רק הקישורים מותקנים', () async {
      addBiographies();
      File(biographiesPath()).writeAsStringSync('current');
      File('${biographiesPath()}.version').writeAsStringSync('v1');

      await service().verifyAndUpdate();

      expect(readFile(biographiesPath()), 'current');
      expect(
        File(p.join(work.path, AuthorBiographyLinks.fileName)).existsSync(),
        isTrue,
      );
    });

    test('קישורי מחברים זהים למותקנים: אינם נכתבים שוב', () async {
      addBiographies();
      final links = File(p.join(work.path, AuthorBiographyLinks.fileName))
        ..writeAsStringSync(
          jsonEncode({
            'version': 1,
            'authors': {'אבן עזרא': 'b1'},
          }),
        );
      final before = links.statSync().modified;
      File(biographiesPath()).writeAsStringSync('current');
      File('${biographiesPath()}.version').writeAsStringSync('v1');

      await service().verifyAndUpdate();

      expect(links.statSync().modified, before);
      expect(await deliveries().read(CompanionItem.authorLinks), hasLength(1));
    });
  });

  group('MirrorCompanionGate.shouldOffer', () {
    const marker = CompanionMarker(tag: 'v10', digest: 'D');

    // (מותקן, נמסר) → מוצע
    final table = <(String?, List<String>, bool)>[
      ('D', [], false),
      ('D', ['D'], false),
      ('D', ['other'], false),
      ('v10', [], false),
      ('old', [], true),
      ('newer', [], true),
      ('old', ['D'], false),
      ('newer', ['D'], false),
      ('old', ['v10'], false),
      ('old', ['other'], true),
      ('old', ['other', 'D'], false),
      ('old', ['D', 'other'], false),
      (null, [], true),
      (null, ['D'], true),
    ];

    for (final (installed, delivered, offered) in table) {
      test('מותקן=$installed נמסר=$delivered → ${offered ? "מוצע" : "לא"}', () {
        expect(
          MirrorCompanionGate.shouldOffer(
            mirror: marker,
            installed: installed,
            delivered: delivered,
          ),
          offered,
        );
      });
    }

    test('בלי digest: התג הוא הסימון', () {
      const tagOnly = CompanionMarker(tag: 'v3');
      expect(tagOnly.record, 'v3');
      expect(tagOnly.matches('v3'), isTrue);
      expect(tagOnly.matches('v2'), isFalse);
      expect(tagOnly.matches(''), isFalse);
    });
  });

  group('MirrorCompanionDeliveryStore', () {
    test('צובר סימונים לפי פריט, ושומר את האחרים', () async {
      final store = deliveries();
      expect(await store.read(CompanionItem.talmud), isEmpty);

      await store.record(CompanionItem.talmud, 'a');
      await store.record(CompanionItem.dictionary, 'b');
      await store.record(CompanionItem.talmud, 'c');
      await store.record(CompanionItem.talmud, 'a');

      expect(await store.read(CompanionItem.talmud), ['a', 'c']);
      expect(await store.read(CompanionItem.dictionary), ['b']);
    });

    test('שומר רק את הסימונים האחרונים', () async {
      final store = deliveries();
      const max = MirrorCompanionDeliveryStore.maxMarkersPerItem;

      for (var i = 0; i < max + 5; i++) {
        await store.record(CompanionItem.talmud, 'm$i');
      }

      final kept = await store.read(CompanionItem.talmud);
      expect(kept, hasLength(max));
      expect(kept.first, 'm5');
      expect(kept.last, 'm${max + 4}');
    });

    test('קובץ בפורמט הישן (סימון בודד) נקרא ונשמר בכתיבה הבאה', () async {
      File(
        p.join(
          work.path,
          'data',
          MirrorCompanionDeliveryStore.deliveredFileName,
        ),
      )
        ..createSync(recursive: true)
        ..writeAsStringSync(jsonEncode({'talmud': 'old', 'catalog': ''}));
      final store = deliveries();

      expect(await store.read(CompanionItem.talmud), ['old']);
      expect(await store.read(CompanionItem.catalog), isEmpty);
      await store.record(CompanionItem.talmud, 'new');
      expect(await store.read(CompanionItem.talmud), ['old', 'new']);
    });

    test('קובץ פגום נקרא כריק ונדרס בכתיבה הבאה', () async {
      final file = File(
        p.join(
          work.path,
          'data',
          MirrorCompanionDeliveryStore.deliveredFileName,
        ),
      )..createSync(recursive: true);
      file.writeAsStringSync('{not json');
      final store = deliveries();

      expect(await store.read(CompanionItem.talmud), isEmpty);
      await store.record(CompanionItem.talmud, 'a');
      expect(await store.read(CompanionItem.talmud), ['a']);
    });
  });
}

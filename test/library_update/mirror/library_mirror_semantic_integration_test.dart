import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:otzaria/core/messages/library_messages.dart';
import 'package:otzaria/external_catalog/repository/external_catalog_repository.dart';
import 'package:otzaria/library_update/mirror/library_mirror.dart';
import 'package:otzaria/library_update/mirror/library_mirror_companions.dart';
import 'package:otzaria/library_update/mirror/library_mirror_http_client.dart';
import 'package:otzaria/library_update/mirror/mirror_companion_delivery_store.dart';
import 'package:otzaria/library_update/services/companion_assets_service.dart';
import 'package:otzaria/semantic_search/models/semantic_engine_models.dart';
import 'package:otzaria/semantic_search/models/semantic_model_identity.dart';
import 'package:otzaria/semantic_search/models/semantic_paths.dart';
import 'package:otzaria/semantic_search/repository/semantic_mirror_vectors.dart';
import 'package:otzaria/semantic_search/repository/semantic_search_repository.dart';
import 'package:otzaria/semantic_search/services/semantic_data_failure_log.dart';
import 'package:path/path.dart' as p;

import '../../semantic_search/semantic_test_support.dart';

const _libraryTag = 'v31-20260930165019';
const _vectorsTag = 'vectors-qa491-$_libraryTag';
const _manifestName = 'otzaria-vectors-qa491-v31-base.manifest.json';
const _download = 'https://github.com/Otzaria/SeforimLibrary/releases/download';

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

/// כונן מראה כפי שהמשגר כותב אותו: אינדקס, רשימת releases בצורת ה-API של
/// GitHub, וכל נכס בנתיב יחסי עם הגודל וה-SHA-256 שלו.
class _Drive {
  _Drive(this.root);

  final Directory root;
  final Map<String, Object?> _files = {};

  String _put(String tag, String name, List<int> bytes) {
    final relative = p.posix.join('github', 'SeforimLibrary', tag, name);
    File(p.join(root.path, relative))
      ..createSync(recursive: true)
      ..writeAsBytesSync(bytes);
    final url = '$_download/$tag/$name';
    _files[url] = {
      'path': relative,
      'size': bytes.length,
      'sha256': sha256.convert(bytes).toString(),
    };
    return url;
  }

  /// סט וקטורים של v31 ב-[parts] חלקים, כמו שהמפרסם מעלה אותו.
  Future<LibraryMirror> write(
    List<int> segment, {
    required SemanticModelIdentity identity,
    int parts = 1,
  }) async {
    const segmentName = 'otzaria-vectors-qa491-v31-base.oxv.zst';
    final chunk = (segment.length / parts).ceil();
    final files = [
      for (var i = 0; i < parts; i++)
        (
          name: parts == 1
              ? segmentName
              : '$segmentName.part-${'$i'.padLeft(3, '0')}',
          bytes: segment.sublist(
            i * chunk,
            (i + 1) * chunk > segment.length ? segment.length : (i + 1) * chunk,
          ),
        ),
    ];
    final manifest = utf8.encode(
      jsonEncode({
        'format': 'otzaria-vectors-release',
        'formatVersion': 1,
        'kind': 'base',
        'identity': {
          'model': {
            'family_id': identity.familyId,
            'chunking_identity': identity.chunkingIdentity,
          },
        },
        'identityDigest': 'ef' * 32,
        'fromLibraryVersion': 0,
        'toLibraryVersion': 31,
        'libraryReleaseTag': _libraryTag,
        'segment': {'sha256': 'cd' * 32, 'size': segment.length},
        'files': [
          for (final file in files)
            {
              'file': file.name,
              'sha256': sha256.convert(file.bytes).toString(),
              'size': file.bytes.length,
            },
        ],
      }),
    );
    final manifestSha = sha256.convert(manifest).toString();
    final assets = [
      {
        'id': 1,
        'name': _manifestName,
        'browser_download_url': _put(_vectorsTag, _manifestName, manifest),
        'digest': 'sha256:$manifestSha',
      },
      for (final (index, file) in files.indexed)
        {
          'id': 10 + index,
          'name': file.name,
          'browser_download_url': _put(_vectorsTag, file.name, file.bytes),
        },
    ];
    File(p.join(root.path, 'api', 'SeforimLibrary.json'))
      ..createSync(recursive: true)
      ..writeAsStringSync(
        jsonEncode([
          {
            'tag_name': _vectorsTag,
            'body': 'Manifest: `$_manifestName`, SHA-256 `$manifestSha`',
            'assets': assets,
          },
          {'tag_name': _libraryTag, 'assets': <Object?>[]},
        ]),
      );
    File(p.join(root.path, LibraryMirror.indexFileName)).writeAsStringSync(
      jsonEncode({
        'formatVersion': LibraryMirror.formatVersion,
        'repositories': {
          'Otzaria/SeforimLibrary': {'releases': 'api/SeforimLibrary.json'},
        },
        'files': _files,
      }),
    );
    return LibraryMirror.open(root.path);
  }

  String pathOf(String name) =>
      p.join(root.path, 'github', 'SeforimLibrary', _vectorsTag, name);
}

void main() {
  late Directory data;
  late Directory drive;
  final segment = List<int>.generate(300 * 1024, (i) => (i * 31) % 251);

  setUp(() {
    data = Directory.systemTemp.createTempSync('mirror_semantic_data_');
    drive = Directory.systemTemp.createTempSync('mirror_semantic_drive_');
  });

  tearDown(() {
    data.deleteSync(recursive: true);
    drive.deleteSync(recursive: true);
  });

  final identity = SemanticModelIdentity.parse(bundledModelJson());

  ({SemanticSearchRepository repository, FakeBackend backend}) subject() {
    installModelFiles(data);
    final backend = FakeBackend()
      ..vectors = installedV30
      ..installResults.add(
        const SemanticInstallSummary(
          kind: 'base',
          libraryVersion: 31,
          segments: 1,
          bytesOnDisk: 10,
          needsCompaction: false,
          alreadyApplied: false,
        ),
      );
    final repository = buildRepository(
      root: data,
      backend: backend,
      settings: FakeSettingsStore()..dataEnabled = true,
      libraryVersion: 31,
    )..failureLog = SemanticDataFailureLog(write: (failure, details) {});
    return (repository: repository, backend: backend);
  }

  CompanionAssetsService companions(
    LibraryMirror mirror,
    SemanticSearchRepository repository,
  ) => libraryMirrorCompanionAssets(
    LibraryMirrorHttpClient(mirror),
    deliveries: MirrorCompanionDeliveryStore(
      dataRootProvider: () async => p.join(data.path, 'delivered'),
    ),
    catalogRepository: _QuietCatalog.new,
    invalidateExternalBooksCache: () {},
    semanticVectors: SemanticSearchMirrorVectors(
      mirror,
      dataEnabled: () => true,
      repository: () => repository,
    ),
  );

  test('segment יחיד: מאומת ומותקן מהכונן במקום, ונרשם כנמסר', () async {
    final f = subject();
    final mirror = await _Drive(drive).write(segment, identity: identity);
    final statuses = <String>[];
    final failures = <String>[];

    await companions(mirror, f.repository).verifyAndUpdate(
      onStatus: (message, _) => statuses.add(message),
      onItemFailed: failures.add,
    );

    final request = f.backend.installRequests.single;
    expect(
      request.segmentPath,
      _Drive(drive).pathOf('otzaria-vectors-qa491-v31-base.oxv.zst'),
    );
    expect(jsonDecode(request.manifestJson)['toLibraryVersion'], 31);
    expect(request.publishedManifestSha256, hasLength(64));
    expect(f.backend.vectors.libraryVersion, 31);
    expect(failures, isEmpty);
    expect(statuses, contains(LibraryMessages.mirrorSemanticVerifying));
    final delivered = await MirrorCompanionDeliveryStore(
      dataRootProvider: () async => p.join(data.path, 'delivered'),
    ).read(CompanionItem.semanticVectors);
    expect(delivered, [request.publishedManifestSha256]);
  });

  test('segment מפוצל: מועתק דרך לקוח המראה, מחובר ומותקן', () async {
    final f = subject();
    final mirror = await _Drive(
      drive,
    ).write(segment, identity: identity, parts: 3);

    await companions(mirror, f.repository).verifyAndUpdate();

    final request = f.backend.installRequests.single;
    final paths = SemanticPaths(p.join(data.path, 'otzaria'));
    expect(p.dirname(request.segmentPath), paths.vectorsDownloadDirectory);
    expect(f.backend.vectors.libraryVersion, 31);
    expect(Directory(paths.vectorsDownloadDirectory).existsSync(), isFalse);
  });

  test('segment שהשתנה בכונן: הכונן אינו נקרא, ושום דבר לא מותקן', () async {
    final f = subject();
    final writer = _Drive(drive);
    final mirror = await writer.write(segment, identity: identity);
    File(
      writer.pathOf('otzaria-vectors-qa491-v31-base.oxv.zst'),
    ).writeAsBytesSync(List<int>.filled(segment.length, 0));
    var unreadable = 0;

    await companions(
      mirror,
      f.repository,
    ).verifyAndUpdate(onSourceUnreadable: () => unreadable++);

    expect(unreadable, 1);
    expect(f.backend.installRequests, isEmpty);
    expect(f.backend.vectors, installedV30);
  });

  test('חלק שחסר בכונן המפוצל: הכונן אינו נקרא, והסט הישן נשאר', () async {
    final f = subject();
    final writer = _Drive(drive);
    final mirror = await writer.write(segment, identity: identity, parts: 3);
    File(
      writer.pathOf('otzaria-vectors-qa491-v31-base.oxv.zst.part-001'),
    ).deleteSync();
    var unreadable = 0;

    await companions(
      mirror,
      f.repository,
    ).verifyAndUpdate(onSourceUnreadable: () => unreadable++);

    expect(unreadable, 1);
    expect(f.backend.installRequests, isEmpty);
    expect(f.backend.vectors, installedV30);
  });
}

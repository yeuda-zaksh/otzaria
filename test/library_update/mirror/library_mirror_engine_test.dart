import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/library_update/mirror/library_mirror.dart';
import 'package:otzaria/library_update/mirror/library_mirror_http_client.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';

const _manifestUrl =
    'https://github.com/Otzaria/SeforimLibrary/releases/download/v2/'
    'patch-v1-v2.db.zst.manifest.json';

void main() {
  late Directory root;

  setUp(() => root = Directory.systemTemp.createTempSync('mirror_engine'));
  tearDown(() => root.deleteSync(recursive: true));

  test('מנוע העדכון האמיתי קורא releases ו-manifest מהמראה', () async {
    final manifest = {
      'fromVersion': 1,
      'toVersion': 2,
      'fromSchemaVersion': 5,
      'toSchemaVersion': 5,
      'patchFormatVersion': 1,
      'fromContentHash': 'aaa',
      'toContentHash': 'bbb',
      'patchFiles': [
        {
          'file': 'patch-v1-v2.db.zst',
          'compression': 'zstd',
          'sha256': 'c' * 64,
          'size': 10,
          'uncompressedSha256': 'd' * 64,
          'uncompressedSize': 20,
        },
      ],
    };
    final manifestText = jsonEncode(manifest);
    final releases = [
      {
        'tag_name': 'v2',
        'draft': false,
        'prerelease': false,
        'published_at': '2026-01-02T00:00:00Z',
        'assets': [
          {
            'name': 'patch-v1-v2.db.zst.manifest.json',
            'browser_download_url': _manifestUrl,
            'size': utf8.encode(manifestText).length,
            'state': 'uploaded',
          },
        ],
      },
      {
        'tag_name': 'v1',
        'draft': false,
        'prerelease': true,
        'published_at': '2026-01-01T00:00:00Z',
        'assets': <Object?>[],
      },
    ];
    File(p.join(root.path, 'releases.json')).writeAsStringSync(
      jsonEncode(releases),
    );
    File(p.join(root.path, 'm.json')).writeAsStringSync(manifestText);

    final mirror = LibraryMirror.parse(root.path, {
      'formatVersion': 1,
      'repositories': {
        'Otzaria/SeforimLibrary': {'releases': 'releases.json'},
      },
      'files': {
        _manifestUrl: {
          'path': 'm.json',
          'size': utf8.encode(manifestText).length,
        },
      },
    });
    final client = GithubLibraryReleaseClient(
      httpClient: LibraryMirrorHttpClient(mirror),
    );

    final fetched = await client.fetchReleases();
    expect(fetched.map((r) => r.tag), ['v2', 'v1']);
    expect(fetched[1].isPrerelease, isTrue);
    final asset = fetched.first.assets.single;
    expect(asset.isDeltaManifest, isTrue);
    expect(asset.downloadUrl, _manifestUrl);

    final fetchedManifest = await client.fetchManifest(asset.downloadUrl);
    expect(fetchedManifest.fromVersion, 1);
    expect(fetchedManifest.toVersion, 2);
    expect(fetchedManifest.patchFiles.single.file, 'patch-v1-v2.db.zst');
  });
}

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:otzaria/data/constants/database_constants.dart';
import 'package:otzaria/data/data_providers/tantivy_data_provider.dart';
import 'package:otzaria/external_catalog/repository/external_catalog_repository.dart';
import 'package:otzaria/library_update/services/companion_assets_service.dart';
import 'package:otzaria/search/magic_dictionary_downloader.dart';
import 'package:otzaria/tools/biographies/data/biographies_downloader.dart';
import 'package:path/path.dart' as p;

import 'mirror_companion_delivery_store.dart';

/// סימון הגרסה של פריט נלווה במראה: ה-digest של הנכס, ובהיעדרו תג ה-release.
class CompanionMarker {
  const CompanionMarker({required this.tag, this.digest});

  final String tag;
  final String? digest;

  /// מה נרשם כנמסר.
  String get record => digest ?? tag;

  /// הסימון המותקן יכול להיות תג (התקנות ישנות) או digest, ושניהם זהים.
  bool matches(String? marker) =>
      marker != null &&
      marker.isNotEmpty &&
      (marker == digest || marker == tag);
}

/// איך שער המראה קורא פריט אחד: מה במראה, ומה מותקן.
class MirrorCompanionProbe {
  const MirrorCompanionProbe({required this.onMirror, required this.installed});

  /// זורק כשהפריט אינו במראה או שאי אפשר לקרוא אותו.
  final Future<CompanionMarker> Function() onMirror;

  /// `null` כשהפריט חסר או לא שלם.
  final Future<String?> Function() installed;
}

/// מונע הורדה אחורה מכונן ישן. השוואת סימונים נכונה ברשת, שם "העדכני" הוא
/// תמיד החדש ביותר, אבל כונן עלול להיות ישן ממה שאוצריא כבר רעננה מהרשת, וסימון
/// שונה אינו סימון ישן.
///
/// פריט מוצע מהמראה רק כשהוא חסר או לא שלם, או כשהמראה שונה גם ממה שמותקן וגם
/// ממה שכבר נמסר מהכונן. הקטלוג משווה מספר גרסה סדור בעצמו, ולכן אין לו probe
/// והוא תמיד מוצע.
class MirrorCompanionGate implements CompanionItemGate {
  MirrorCompanionGate({
    required this.deliveries,
    required Map<CompanionItem, MirrorCompanionProbe> probes,
  }) : _probes = probes;

  final MirrorCompanionDeliveryStore deliveries;
  final Map<CompanionItem, MirrorCompanionProbe> _probes;
  final _offered = <CompanionItem, CompanionMarker>{};

  static bool shouldOffer({
    required CompanionMarker mirror,
    required String? installed,
    required String? delivered,
  }) =>
      installed == null ||
      !(mirror.matches(installed) || mirror.matches(delivered));

  @override
  Future<bool> offers(CompanionItem item) async {
    final probe = _probes[item];
    if (probe == null) return true;
    final CompanionMarker mirror;
    try {
      mirror = await probe.onMirror();
    } on Exception catch (e) {
      debugPrint('[MirrorCompanions] $item is not on the drive: $e');
      return false;
    }
    final offer = shouldOffer(
      mirror: mirror,
      installed: await probe.installed(),
      delivered: await deliveries.read(item),
    );
    if (offer) _offered[item] = mirror;
    return offer;
  }

  @override
  Future<void> settle(CompanionItem item) async {
    final mirror = _offered.remove(item);
    if (mirror == null) return;
    try {
      if (mirror.matches(await _probes[item]!.installed())) {
        await deliveries.record(item, mirror.record);
      }
    } on Exception catch (e) {
      debugPrint('[MirrorCompanions] recording $item failed: $e');
    }
  }
}

/// השירות לריצת עדכון מהמראה: אותם מורידים של אוצריא, כשכל בקשה עוברת ב-
/// [client], מאחורי [MirrorCompanionGate]. וקטורי החיפוש הסמנטי אינם נכללים —
/// הם יורדים מהרשת.
CompanionAssetsService libraryMirrorCompanionAssets(
  http.Client client, {
  MirrorCompanionDeliveryStore? deliveries,
  ExternalCatalogRepository Function(http.Client client)? catalogRepository,
  MagicDictionaryDownloader Function(http.Client client)? dictionaryFactory,
  BiographiesDownloader Function(http.Client client)? biographiesFactory,
  List<String> Function()? talmudDirsProvider,
  CompanionTarExtractor? extractTarArchive,
  VoidCallback? invalidateExternalBooksCache,
  VoidCallback? invalidateLibraryCaches,
}) {
  final catalog =
      catalogRepository?.call(client) ??
      ExternalCatalogRepository(httpClient: client);
  MagicDictionaryDownloader dictionary() =>
      dictionaryFactory?.call(client) ??
      MagicDictionaryDownloader(
        client: client,
        aroundReplace:
            TantivyDataProvider.instance.replaceMagicDictionaryDetached,
      );
  BiographiesDownloader biographies() =>
      biographiesFactory?.call(client) ?? BiographiesDownloader(client: client);
  final talmudDirs =
      talmudDirsProvider ?? DatabaseConstants.getTalmudBavliDirectoryPaths;

  return CompanionAssetsService(
    clientFactory: () => client,
    catalogRepository: () => catalog,
    dictionaryFactory: dictionary,
    biographiesFactory: biographies,
    talmudDirsProvider: talmudDirs,
    extractTarArchive: extractTarArchive,
    invalidateExternalBooksCache: invalidateExternalBooksCache,
    invalidateLibraryCaches: invalidateLibraryCaches,
    itemGate: MirrorCompanionGate(
      deliveries: deliveries ?? MirrorCompanionDeliveryStore(),
      probes: {
        CompanionItem.talmud: MirrorCompanionProbe(
          onMirror: () async {
            final release =
                await CompanionAssetsService.findLatestTalmudRelease(client);
            return CompanionMarker(tag: release.tag, digest: release.sha256);
          },
          installed: () => _installedTalmudMarker(talmudDirs()),
        ),
        CompanionItem.dictionary: MirrorCompanionProbe(
          onMirror: () async {
            final downloader = dictionary();
            try {
              final release = await downloader.fetchLatestRelease();
              return CompanionMarker(tag: release.tag, digest: release.sha256);
            } finally {
              downloader.dispose();
            }
          },
          installed: () async {
            final downloader = dictionary();
            try {
              return await downloader.usableInstalledVersion();
            } finally {
              downloader.dispose();
            }
          },
        ),
        CompanionItem.biographies: MirrorCompanionProbe(
          onMirror: () async {
            final downloader = biographies();
            try {
              return CompanionMarker(
                tag: (await downloader.fetchLatestRelease()).tag,
              );
            } finally {
              downloader.dispose();
            }
          },
          installed: () async {
            final downloader = biographies();
            try {
              return await downloader.usableInstalledTag();
            } finally {
              downloader.dispose();
            }
          },
        ),
      },
    ),
  );
}

/// סימון התלמוד בתיקייה הראשונה שיש בה PDF, כמו שהשירות בוחר את ההתקנה
/// הקיימת; סימון התקנה שנקטעה נחשב כחסר.
Future<String?> _installedTalmudMarker(List<String> dirs) async {
  for (final path in dirs) {
    try {
      final dir = Directory(path);
      if (!await dir.exists() ||
          !await dir.list().any(
            (e) => e is File && p.extension(e.path).toLowerCase() == '.pdf',
          )) {
        continue;
      }
      final marker = File(
        p.join(path, CompanionAssetsService.talmudVersionFileName),
      );
      final text = await marker.exists()
          ? (await marker.readAsString()).trim()
          : '';
      return text.isEmpty ||
              text == CompanionAssetsService.talmudInstallingMarker
          ? null
          : text;
    } on FileSystemException {
      continue;
    }
  }
  return null;
}

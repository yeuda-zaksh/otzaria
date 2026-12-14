import 'package:http/http.dart' as http;
import 'package:otzaria/core/messages/library_messages.dart';
import 'package:otzaria/library_update/mirror/library_mirror.dart';
import 'package:otzaria/library_update/services/companion_assets_service.dart';
import 'package:otzaria/semantic_search/models/semantic_failure.dart';
import 'package:otzaria/semantic_search/models/semantic_vectors_release.dart';
import 'package:otzaria/semantic_search/repository/semantic_release_locator.dart';
import 'package:otzaria/semantic_search/repository/semantic_search_repository.dart'
    show SemanticFileDownloader;

/// הכונן שמהמראה שלו מעדכנים את הוקטורים: [locator] ו-[download] קוראים רק
/// דרך לקוח המראה, ו-[mirror] מצביע על קובץ שמותקן במקומו.
class SemanticMirrorSource {
  const SemanticMirrorSource({
    required this.mirror,
    required this.locator,
    required this.download,
  });

  /// קורא ומוריד רק דרך [client], לקוח המראה שמאחורי שער הנלווים.
  factory SemanticMirrorSource.viaClient(
    LibraryMirror mirror,
    http.Client client,
  ) => SemanticMirrorSource(
    mirror: mirror,
    locator: SemanticVectorsReleaseLocator(clientFactory: () => client),
    download: CompanionAssetsService(
      clientFactory: () => client,
    ).downloadVerifiedFile,
  );

  final LibraryMirror mirror;
  final SemanticVectorsReleaseLocator locator;
  final SemanticFileDownloader download;

  /// הקובץ בכונן שמחליף את [url], או `null` כשהכונן אינו מחזיק אותו.
  LibraryMirrorFile? fileOf(String url) {
    final uri = Uri.tryParse(url);
    return uri == null ? null : mirror.file(uri);
  }

  /// segment יחיד בכונן מותקן במקומו, בלי העתקה. המנוע מזהה segment דחוס לפי
  /// הסיומת `.zst`, ולכן קובץ בסיומת אחרת משם הנכס מועתק בשם הנכס.
  LibraryMirrorFile? inPlaceSegment(SemanticVectorsRelease release) {
    if (release.files.length != 1) return null;
    final file = release.files.single;
    final entry = fileOf(file.downloadUrl);
    if (entry == null ||
        entry.path.endsWith('.zst') != file.name.endsWith('.zst')) {
      return null;
    }
    return entry;
  }
}

/// כשל מהכונן: פגם בכונן הוא [CompanionSourceUnreadable], וכל השאר
/// [CompanionItemFailed] עם הודעה למשתמש. ביטול נשאר כמו שהוא.
Exception mirrorFailureOf(SemanticFailure failure) => switch (failure.kind) {
  SemanticFailureKind.cancelled => failure,
  SemanticFailureKind.releaseMalformed ||
  SemanticFailureKind.artifactNotPublished ||
  SemanticFailureKind.releaseUnverified ||
  SemanticFailureKind.unsupportedRelease ||
  SemanticFailureKind.checksumMismatch ||
  SemanticFailureKind.artifactMissing => CompanionSourceUnreadable(failure),
  SemanticFailureKind.artifactIncompatible => CompanionItemFailed(
    LibraryMessages.mirrorSemanticIncompatible,
    failure,
  ),
  SemanticFailureKind.insufficientDiskSpace => CompanionItemFailed(
    LibraryMessages.mirrorSemanticNoDiskSpace,
    failure,
  ),
  _ => CompanionItemFailed(LibraryMessages.mirrorSemanticFailed, failure),
};

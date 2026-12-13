import 'package:otzaria/library_update/services/companion_assets_service.dart';

/// הסימון של סט הוקטורים שבכונן: תג ה-release ו-SHA-256 של המניפסט שלו.
typedef MirrorVectorsMarker = ({String tag, String digest});

/// עדכון החיפוש הסמנטי המותקן מכונן המראה, מאחורי שער הנלווים.
abstract interface class MirrorSemanticVectors {
  /// `null` כשאין מה לעדכן (לא מותקן, לא מופעל או שאין סט חדש בכונן). זורק
  /// [CompanionSourceUnreadable] או [CompanionItemFailed].
  Future<MirrorVectorsMarker?> onMirror();

  /// הסימון של הסט המותקן, או `null` כשאין סט תקין.
  Future<String?> installed();

  /// מתקין את סט הכונן במקום הסט המותקן ומחכה לסיום ההתקנה. זורק
  /// [CompanionSourceUnreadable] או [CompanionItemFailed].
  Future<void> update({
    CompanionAssetStatusCallback? onStatus,
    void Function(int received, int? total)? onDownloadProgress,
    required bool Function() isCancelled,
  });
}

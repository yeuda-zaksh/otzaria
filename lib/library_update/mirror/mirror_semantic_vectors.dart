import 'package:otzaria/library_update/services/companion_assets_service.dart';

import 'mirror_companion_gate.dart';

/// עדכון החיפוש הסמנטי המותקן מכונן המראה, מאחורי שער הנלווים.
abstract interface class MirrorSemanticVectors {
  /// סימון הסט שבכונן כשהוא חדש באופן מוכח מהמותקן; `null` כשאין מה לעדכן
  /// (לא מופעל, לא מותקן או בלי סט חדש). זורק [CompanionSourceUnreadable] או
  /// [CompanionItemFailed].
  Future<CompanionMarker?> offer();

  /// מתקין את סט הכונן במקום המותקן ומחכה לסיום. זורק כמו [offer].
  Future<void> update({
    CompanionAssetStatusCallback? onStatus,
    void Function(int received, int? total)? onDownloadProgress,
    required bool Function() isCancelled,
  });
}

import 'dart:convert';
import 'dart:io';
import 'dart:math';

/// כותב [text] ל-[target] דרך קובץ זמני ושינוי שם, כך שקריסה באמצע אינה
/// משאירה קובץ חלקי. השם הזמני ייחודי, ולכן כותבים מקבילים אינם מתנגשים.
Future<void> writeTextAtomically(File target, String text) async {
  final suffix =
      '$pid-${DateTime.now().microsecondsSinceEpoch}-'
      '${Random().nextInt(1 << 32)}';
  final temporary = File('${target.path}.$suffix.tmp');
  try {
    await temporary.writeAsString(text, encoding: utf8, flush: true);
    await temporary.rename(target.path);
  } catch (_) {
    try {
      if (await temporary.exists()) await temporary.delete();
    } catch (_) {}
    rethrow;
  }
}

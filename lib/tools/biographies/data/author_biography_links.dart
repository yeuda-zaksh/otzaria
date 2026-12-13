import 'dart:convert';

/// The editorial crosswalk from exact catalog author names to biography IDs.
abstract final class AuthorBiographyLinks {
  static const fileName = 'author_biographies.json';
  static const assetKey = 'assets/bio/$fileName';
  static const downloadUrl =
      'https://raw.githubusercontent.com/Otzaria/otzaria-library/main/$fileName';

  /// Marks a copy installed from a drive: the biographies release tag it came
  /// with, and the sha256 of the bundled copy it was newer than. A network copy
  /// has no marker.
  static const markerFileName = '$fileName.version';

  static String encodeMarker(String tag, String? bundledSha256) =>
      '$tag\n${bundledSha256 ?? ''}\n';

  static ({String tag, String? bundledSha256})? decodeMarker(String text) {
    final lines = text.split('\n');
    final tag = lines.first.trim();
    if (tag.isEmpty) return null;
    final bundled = lines.length > 1 ? lines[1].trim() : '';
    return (tag: tag, bundledSha256: bundled.isEmpty ? null : bundled);
  }

  static Map<String, String> decode(String text) {
    final json = jsonDecode(text);
    if (json is! Map<String, dynamic> ||
        json['version'] != 1 ||
        json['authors'] is! Map<String, dynamic>) {
      throw const FormatException('Unsupported author biography mapping');
    }
    final authors = json['authors'] as Map<String, dynamic>;
    return Map.unmodifiable(
      authors.map((name, id) {
        if (name.isEmpty ||
            name != name.trim() ||
            id is! String ||
            id.isEmpty ||
            id != id.trim()) {
          throw const FormatException('Invalid author biography mapping');
        }
        return MapEntry(name, id);
      }),
    );
  }
}

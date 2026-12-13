import 'dart:convert';

/// The editorial crosswalk from exact catalog author names to biography IDs.
abstract final class AuthorBiographyLinks {
  static const fileName = 'author_biographies.json';
  static const assetKey = 'assets/bio/$fileName';
  static const downloadUrl =
      'https://raw.githubusercontent.com/Otzaria/otzaria-library/main/$fileName';

  /// Larger content is rejected rather than read into memory.
  static const maxBytes = 16 << 20;

  /// Marks a drive copy: its biographies tag, the bundled copy it was newer
  /// than, and its own sha256, so a marker of other content is not trusted.
  static const markerFileName = '$fileName.version';

  static String encodeMarker(
    String tag,
    String? bundledSha256,
    String contentSha256,
  ) => '$tag\n${bundledSha256 ?? ''}\n$contentSha256\n';

  static ({String tag, String? bundledSha256, String contentSha256})?
  decodeMarker(String text) {
    final lines = text.split('\n');
    final tag = lines.first.trim();
    final content = lines.length > 2 ? lines[2].trim() : '';
    if (tag.isEmpty || content.isEmpty) return null;
    final bundled = lines[1].trim();
    return (
      tag: tag,
      bundledSha256: bundled.isEmpty ? null : bundled,
      contentSha256: content,
    );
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

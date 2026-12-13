import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:otzaria/semantic_search/models/semantic_failure.dart';
import 'package:seforim_library_updater/seforim_library_updater.dart'
    show PatchDownloadCancelled;

const int _progressStep = 16 * 1024 * 1024;

/// האם [path] בגודל [size] וב-SHA-256 [sha256], בקריאה בזרם ב-isolate.
/// ביטול זורק [PatchDownloadCancelled], וכונן שנשלף [FileSystemException].
/// isolate שלא עלה זורק [SemanticFailure] פנימי, כי אינו פגם בכונן.
Future<bool> semanticFileMatches(
  String path, {
  required int size,
  required String sha256,
  void Function(int read)? onProgress,
  bool Function()? isCancelled,
}) async {
  void checkCancelled() {
    if (isCancelled?.call() ?? false) throw const PatchDownloadCancelled();
  }

  checkCancelled();
  final before = await File(path).stat();
  if (before.type != FileSystemEntityType.file || before.size != size) {
    return false;
  }
  final port = ReceivePort();
  final Isolate isolate;
  try {
    isolate = await Isolate.spawn(
      _hashFile,
      (port.sendPort, path),
      onExit: port.sendPort,
    );
  } catch (error, stackTrace) {
    port.close();
    Error.throwWithStackTrace(
      SemanticFailure(SemanticFailureKind.internal, 'hash worker: $error'),
      stackTrace,
    );
  }
  final result = Completer<String>();
  final subscription = port.listen((Object? message) {
    if (result.isCompleted) return;
    switch (message) {
      case final int read:
        onProgress?.call(read);
      case final String hex:
        result.complete(hex);
      case [final String reason, final String? failedPath]:
        result.completeError(FileSystemException(reason, failedPath));
      case null:
        result.completeError(FileSystemException('hash worker stopped', path));
    }
  });
  final watchdog = Timer.periodic(const Duration(milliseconds: 100), (_) {
    if (!result.isCompleted && (isCancelled?.call() ?? false)) {
      result.completeError(const PatchDownloadCancelled());
    }
  });
  final String digest;
  try {
    digest = await result.future;
  } finally {
    watchdog.cancel();
    await subscription.cancel();
    port.close();
    isolate.kill(priority: Isolate.immediate);
  }
  checkCancelled();
  final after = await File(path).stat();
  return digest == sha256.toLowerCase() &&
      after.size == before.size &&
      after.modified == before.modified;
}

class _DigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

Future<void> _hashFile((SendPort, String) args) async {
  final (port, path) = args;
  try {
    final output = _DigestSink();
    final input = sha256.startChunkedConversion(output);
    var read = 0;
    var reported = 0;
    await for (final chunk in File(path).openRead()) {
      input.add(chunk);
      read += chunk.length;
      if (read - reported >= _progressStep) {
        reported = read;
        port.send(read);
      }
    }
    input.close();
    port.send(output.value.toString());
  } on FileSystemException catch (error) {
    port.send([error.message, error.path]);
  } catch (error) {
    port.send([error.toString(), path]);
  }
}

/// תג release שנראה כסט וקטורים של תג הספרייה [libraryTag] בתחילית שאינה
/// ב-[knownPrefixes], או `null`: כונן שהוכן לגרסת אוצריא אחרת.
String? unrecognizedVectorsTag(
  List<dynamic> releases,
  String libraryTag,
  Iterable<String> knownPrefixes,
) {
  for (final release in releases) {
    final tag = release is Map<String, dynamic> ? release['tag_name'] : null;
    if (tag is String &&
        tag.startsWith('vectors-') &&
        tag.endsWith('-$libraryTag') &&
        !knownPrefixes.any(tag.startsWith)) {
      return tag;
    }
  }
  return null;
}

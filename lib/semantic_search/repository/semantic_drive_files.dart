import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:otzaria/semantic_search/models/semantic_failure.dart';
import 'package:otzaria/utils/file/native_sha256.dart';
import 'package:seforim_library_updater/seforim_library_updater.dart'
    show PatchDownloadCancelled;

/// האם [path] בגודל [size] וב-SHA-256 [sha256], בחישוב ב-isolate שנהרג בביטול.
/// ביטול זורק [PatchDownloadCancelled], וכונן שנשלף [FileSystemException].
/// קובץ שהשתנה בזמן החישוב אינו תואם. isolate שלא עלה זורק [SemanticFailure].
Future<bool> semanticFileMatches(
  String path, {
  required int size,
  required String sha256,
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
  final digest = await _hashInIsolate(path, isCancelled);
  checkCancelled();
  final after = await File(path).stat();
  return digest == sha256.toLowerCase() &&
      after.size == before.size &&
      after.modified == before.modified;
}

Future<String> _hashInIsolate(String path, bool Function()? isCancelled) async {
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
    // כשל פנימי בהרצה אינו פגם בכונן.
    Error.throwWithStackTrace(
      SemanticFailure(SemanticFailureKind.internal, 'hash worker: $error'),
      stackTrace,
    );
  }
  final result = Completer<String>();
  final subscription = port.listen((Object? message) {
    if (result.isCompleted) return;
    switch (message) {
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
  try {
    return await result.future;
  } finally {
    watchdog.cancel();
    await subscription.cancel();
    port.close();
    isolate.kill(priority: Isolate.immediate);
  }
}

Future<void> _hashFile((SendPort, String) args) async {
  final (port, path) = args;
  try {
    port.send(await sha256OfFileFast(path));
  } on FileSystemException catch (error) {
    port.send([error.message, error.path]);
  } catch (error) {
    port.send([error.toString(), path]);
  }
}

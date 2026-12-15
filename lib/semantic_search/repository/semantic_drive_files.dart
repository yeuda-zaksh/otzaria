import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart' show visibleForTesting;
import 'package:otzaria/library_update/services/update_error_log.dart';
import 'package:otzaria/semantic_search/models/semantic_engine_models.dart';
import 'package:otzaria/semantic_search/models/semantic_failure.dart';
import 'package:seforim_library_updater/seforim_library_updater.dart'
    show PatchDownloadCancelled;

/// כמה בתים נקראים בין שני דיווחי התקדמות מה-isolate.
const int _progressStep = 1024 * 1024;

/// כמה זמן מחכים לסיום ה-isolate אחרי שנהרג, כדי שהקובץ ישוחרר לפני החזרה.
const Duration _exitWait = Duration(seconds: 5);

/// נקודת הכניסה של ה-isolate: שולח התקדמות (`int`), ולבסוף את ה-SHA-256.
typedef SemanticFileHasher = Future<void> Function((SendPort, String));

/// האם [path] תואם בגודל וב-SHA-256 (ב-isolate). זורק [PatchDownloadCancelled],
/// [FileSystemException] או [TimeoutException] (כונן תקוע); מחכה לסיום ה-isolate.
Future<bool> semanticFileMatches(
  String path, {
  required int size,
  required String sha256,
  required SemanticCancelHandle cancel,
  Duration stallTimeout = const Duration(minutes: 2),
  @visibleForTesting SemanticFileHasher? hasher,
}) async {
  void checkCancelled() {
    if (cancel.isCancelled) throw const PatchDownloadCancelled();
  }

  checkCancelled();
  final before = await File(path).stat();
  if (before.type != FileSystemEntityType.file || before.size != size) {
    return false;
  }
  final digest = await _hashInIsolate(
    path,
    cancel,
    stallTimeout,
    hasher ?? _hashFile,
  );
  checkCancelled();
  final after = await File(path).stat();
  return digest == sha256.toLowerCase() &&
      after.size == before.size &&
      after.modified == before.modified;
}

Future<String> _hashInIsolate(
  String path,
  SemanticCancelHandle cancel,
  Duration stallTimeout,
  SemanticFileHasher hasher,
) async {
  final port = ReceivePort();
  final exitPort = ReceivePort();
  final Isolate isolate;
  try {
    isolate = await Isolate.spawn(
      hasher,
      (port.sendPort, path),
      onExit: exitPort.sendPort,
    );
  } catch (error, stackTrace) {
    port.close();
    exitPort.close();
    // כשל פנימי בהרצה אינו פגם בכונן.
    Error.throwWithStackTrace(
      SemanticFailure(SemanticFailureKind.internal, 'hash worker: $error'),
      stackTrace,
    );
  }
  final result = Completer<String>();
  Timer? stall;
  void armStall() {
    stall?.cancel();
    stall = Timer(stallTimeout, () {
      if (result.isCompleted) return;
      result.completeError(
        TimeoutException('hashing stalled: $path', stallTimeout),
      );
    });
  }

  armStall();
  final subscription = port.listen((Object? message) {
    if (result.isCompleted) return;
    switch (message) {
      case int _:
        armStall();
      case final String hex:
        result.complete(hex);
      case [final String reason, final String? failedPath]:
        result.completeError(FileSystemException(reason, failedPath));
    }
  });
  final exited = exitPort.first;
  final unregister = cancel.onCancel(() {
    if (result.isCompleted) return;
    result.completeError(const PatchDownloadCancelled());
  });
  try {
    return await result.future;
  } finally {
    unregister();
    stall?.cancel();
    await subscription.cancel();
    port.close();
    isolate.kill(priority: Isolate.immediate);
    await exited.timeout(
      _exitWait,
      onTimeout: () {
        logUpdateIssue('Mirror companions: hash worker', 'no exit: $path');
        return null;
      },
    );
    exitPort.close();
  }
}

Future<void> _hashFile((SendPort, String) args) async {
  final (port, path) = args;
  try {
    final digest = _DigestSink();
    final input = sha256.startChunkedConversion(digest);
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
    port.send(digest.value.toString());
  } on FileSystemException catch (error) {
    port.send([error.message, error.path]);
  } catch (error) {
    port.send([error.toString(), path]);
  }
}

class _DigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

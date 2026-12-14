import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:otzaria/core/download_http_client.dart';
import 'package:otzaria/data/data_providers/tantivy_data_provider.dart';
import 'package:otzaria/external_catalog/repository/external_catalog_repository.dart';
import 'package:otzaria/library_update/services/companion_assets_service.dart';
import 'package:otzaria/search/magic_dictionary_downloader.dart';
import 'package:otzaria/tools/biographies/data/biographies_downloader.dart';

import 'library_mirror.dart';

/// סימון הגרסה של פריט נלווה במראה: ה-digest של הנכס, ובהיעדרו תג ה-release.
class CompanionMarker {
  const CompanionMarker({
    required this.tag,
    this.digest,
    this.assetDigests = const {},
    this.publishedAt,
  });

  final String tag;
  final String? digest;

  /// `published_at` של ה-release, או `null` כשחסר או פגום.
  final DateTime? publishedAt;

  /// ה-digest של כל נכסי הפריט ב-release, כדי לשייך אליו גם נכס חלופי.
  final Set<String> assetDigests;

  /// הסימון המותקן יכול להיות תג (התקנות ישנות) או digest, ושניהם זהים.
  bool matches(String? marker) =>
      marker != null &&
      marker.isNotEmpty &&
      (marker == digest || marker == tag);

  bool _identifies(String marker) =>
      matches(marker) || assetDigests.contains(marker);
}

/// מה מותקן בפועל מפריט נלווה.
sealed class InstalledCompanion {
  const InstalledCompanion();
}

/// אין קובץ שמיש.
final class AbsentCompanion extends InstalledCompanion {
  const AbsentCompanion();
}

/// יש קובץ שמיש עם סימון גרסה תקין: תג או digest. כשיש [contentDigest] הוא
/// מזהה את העותק במקום הסימון, שאולי לא עודכן אחרי החלפת הקובץ.
final class MarkedCompanion extends InstalledCompanion {
  const MarkedCompanion(this.marker, [this.contentDigest]);

  final String marker;
  final Future<String?> Function()? contentDigest;
}

/// יש קובץ שמיש בלי סימון תקין (למשל עותק פרופיל או חבילה באפליקציה).
/// [contentDigest] מחשב את ה-sha256 של תוכנו, או `null` כשאי אפשר לקרוא.
final class UnmarkedCompanion extends InstalledCompanion {
  const UnmarkedCompanion(this.contentDigest);

  final Future<String?> Function() contentDigest;
}

/// איך שער המראה קורא פריט אחד: מה במראה, ומה מותקן.
class MirrorCompanionProbe {
  const MirrorCompanionProbe({
    required this.onMirror,
    required this.installed,
    this.releases,
    this.staged,
    this.followsItem,
    this.baseline,
    this.followedBaseline,
  });

  /// זורק כשהפריט אינו במראה או שאי אפשר לקרוא אותו.
  final Future<CompanionMarker> Function() onMirror;

  final Future<InstalledCompanion> Function() installed;

  /// כל ה-releases שבמראה, לשיוך digest מותקן לתג שלו.
  final Future<List<CompanionMarker>> Function()? releases;

  /// עותק שהורד וממתין להחלפה; גם הוא אינו יכול להידרס בגרסה ישנה.
  final Future<InstalledCompanion> Function()? staged;

  /// פריט בלי תגים משלו: הגרסה שלו היא התג של הפריט הזה שאיתו הגיע.
  final CompanionItem? followsItem;

  /// ה-sha256 של העותק שארוז באפליקציה, או `null` כשאין.
  final Future<String?> Function()? baseline;

  /// ה-sha256 של [followsItem] שארוז באפליקציה, שאיתו באה החבילה של הפריט.
  final Future<String?> Function()? followedBaseline;
}

class _AbsentOnMirror implements Exception {
  const _AbsentOnMirror();
}

/// המקור היחיד לאמת על קריאות הכונן: מה בתהליך, הכשל הראשון (גם כשהמוריד
/// בולע אותו), וביטול שעוצר כל קריאה פתוחה.
class MirrorReadMonitor {
  MirrorReadMonitor({
    this.cancelPollInterval = const Duration(milliseconds: 100),
  });

  final Duration cancelPollInterval;

  // לפי זהות הבקשה ([_requestKey]); הכשל והמספור בזמן שנרשם.
  final _failures = <String, (Object, int)>{};
  int _started = 0;
  // כונן שנתקע לא יתאושש באותו פריט: הקריאות הבאות נכשלות מיד ולא ממתינות שוב.
  TimeoutException? _stalled;
  final _active = <_DriveRead>{};
  Completer<void>? _idle;
  bool Function()? _isCancelled;
  Timer? _cancelPoll;

  /// מספר הקריאות שעוד קוראות מהכונן.
  @visibleForTesting
  int get activeReads => _active.length;

  /// [isCancelled] נבדק בזמן שיש קריאות פתוחות; כשהוא `true` כולן נקטעות.
  void watchCancellation(bool Function()? isCancelled) {
    _isCancelled = isCancelled;
    _syncCancelPoll();
  }

  /// מסתיים כשאין קריאה פתוחה מהכונן: כל אחת הסתיימה, נחתכה או בוטלה.
  Future<void> settled() {
    if (_active.isEmpty) return Future.value();
    return (_idle ??= Completer<void>()).future;
  }

  /// קוטע כל קריאה פתוחה ב-[http.RequestAbortedException], שאינו כשל כונן.
  void abortAll() {
    for (final read in _active.toList()) {
      read.abort();
    }
  }

  void clear() {
    _failures.clear();
    _stalled = null;
  }

  /// הכשל הראשון שעוד לא נוקה, או `null`.
  Object? take() {
    final failure = _failures.values.firstOrNull?.$1;
    clear();
    return failure;
  }

  void note(Object error, [http.BaseRequest? request]) {
    if (!isDriveFailure(error)) return;
    if (error is TimeoutException) _stalled ??= error;
    _failures.putIfAbsent(_requestKey(request), () => (error, _started));
  }

  /// בקשה חוזרת לאותו טווח, שהחלה אחרי הכשל והסתיימה במלואה, מבטלת את הכשל
  /// שלו. הצלחה של טווח אחר אינה מוכיחה דבר על הטווח שנכשל.
  void _completed(http.BaseRequest request, int ticket) {
    final key = _requestKey(request);
    final failure = _failures[key];
    if (failure != null && ticket > failure.$2) _failures.remove(key);
  }

  /// הכתובת וסוף הטווח: המשך הורדה מבקש את אותו טווח מנקודת ההתקדמות.
  static String _requestKey(http.BaseRequest? request) {
    if (request == null) return '';
    final range = RegExp(
      r'^bytes=\d*-(\d*)$',
    ).firstMatch(request.headers['range']?.trim() ?? '');
    return '${request.url} ${range?.group(1) ?? ''}';
  }

  bool get _cancelled => _isCancelled?.call() ?? false;

  _DriveRead _begin(http.BaseRequest request, Duration timeout) {
    if (_cancelled) throw http.RequestAbortedException(request.url);
    final stalled = _stalled;
    if (stalled != null) throw stalled;
    return _DriveRead(this, request, ++_started, timeout);
  }

  void _activate(_DriveRead read) {
    _active.add(read);
    _syncCancelPoll();
  }

  void _deactivate(_DriveRead read) {
    if (!_active.remove(read) || _active.isNotEmpty) return;
    _syncCancelPoll();
    final idle = _idle;
    _idle = null;
    idle?.complete();
  }

  void _syncCancelPoll() {
    if (_active.isEmpty || _isCancelled == null) {
      _cancelPoll?.cancel();
      _cancelPoll = null;
      return;
    }
    _cancelPoll ??= Timer.periodic(cancelPollInterval, (_) {
      if (_cancelled) abortAll();
    });
  }

  static bool isDriveFailure(Object error) =>
      error is LibraryMirrorException ||
      error is FileSystemException ||
      error is TimeoutException ||
      (error is http.ClientException && error is! http.RequestAbortedException);
}

/// קריאה אחת מהכונן, מהשליחה ועד סוף הגוף. פעילה בזמן השליחה ובזמן שהגוף
/// נקרא; נחתכת אחרי [timeout] בלי התקדמות, ומסתיימת פעם אחת בלבד.
class _DriveRead {
  _DriveRead(this._monitor, this.request, this.ticket, this.timeout);

  final MirrorReadMonitor _monitor;
  final http.BaseRequest request;
  Uri get url => request.url;
  final int ticket;
  final Duration timeout;
  void Function()? _abort;

  void abort() => _abort?.call();

  Future<http.StreamedResponse> send(Future<http.StreamedResponse> pending) {
    final result = Completer<http.StreamedResponse>();
    late final Timer stall;
    void end(Object error, [StackTrace? stackTrace]) {
      if (result.isCompleted) return;
      stall.cancel();
      _abort = null;
      _monitor.note(error, request);
      _monitor._deactivate(this);
      result.completeError(error, stackTrace);
    }

    stall = Timer(
      timeout,
      () => end(TimeoutException('mirror read stalled: $url', timeout)),
    );
    _abort = () => end(http.RequestAbortedException(url));
    _monitor._activate(this);
    pending.then(
      (response) {
        if (result.isCompleted) {
          unawaited(response.stream.listen(null).cancel());
          return;
        }
        stall.cancel();
        _abort = null;
        _monitor._deactivate(this);
        result.complete(response);
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!result.isCompleted) end(error, stackTrace);
      },
    );
    return result.future;
  }

  /// [complete] — תשובה מלאה (200/206), שסיומה מוכיח שהכונן התאושש.
  Stream<List<int>> body(Stream<List<int>> source, {required bool complete}) {
    late final StreamController<List<int>> out;
    StreamSubscription<List<int>>? input;
    Timer? stall;
    var ended = false;

    void end([Object? error, StackTrace? stackTrace]) {
      if (ended) return;
      ended = true;
      stall?.cancel();
      _abort = null;
      if (error == null) {
        if (complete) _monitor._completed(request, ticket);
      } else {
        unawaited(input?.cancel());
        _monitor.note(error, request);
        out.addError(error, stackTrace);
      }
      _monitor._deactivate(this);
      unawaited(out.close());
    }

    void arm() {
      stall?.cancel();
      stall = Timer(
        timeout,
        () => end(TimeoutException('mirror read stalled: $url', timeout)),
      );
    }

    out = StreamController<List<int>>(
      onListen: () {
        _abort = () => end(http.RequestAbortedException(url));
        _monitor._activate(this);
        arm();
        input = source.listen(
          (chunk) {
            arm();
            out.add(chunk);
          },
          onError: end,
          onDone: end,
          cancelOnError: true,
        );
      },
      // צרכן שעצר אינו כונן תקוע.
      onPause: () {
        stall?.cancel();
        input?.pause();
      },
      onResume: () {
        if (!ended) arm();
        input?.resume();
      },
      onCancel: () {
        if (ended) return null;
        ended = true;
        stall?.cancel();
        _abort = null;
        _monitor._deactivate(this);
        return input?.cancel();
      },
    );
    return out.stream;
  }
}

/// כל קריאה מהמראה נרשמת ב-[MirrorReadMonitor] ונחתכת אחרי [readTimeout] בלי
/// התקדמות; הקוראים אינם מוסיפים timeout משלהם ([callerTimeout]).
class MirrorReadClient extends http.BaseClient implements LocalSourceClient {
  MirrorReadClient(
    this._inner,
    this._monitor, {
    this.readTimeout = const Duration(seconds: 60),
  });

  final http.Client _inner;
  final MirrorReadMonitor _monitor;
  final Duration readTimeout;

  @override
  bool get isLocalSource => isLocalSourceClient(_inner);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final read = _monitor._begin(request, readTimeout);
    final response = await read.send(_inner.send(request));
    final complete = response.statusCode == 200 || response.statusCode == 206;
    return http.StreamedResponse(
      read.body(response.stream, complete: complete),
      response.statusCode,
      contentLength: response.contentLength,
      request: response.request,
      headers: response.headers,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }
}

/// מונע הורדה אחורה מכונן ישן בלי היסטוריית מסירות: פריט מוצע רק כשחסר או
/// כשהכונן חדש ממה שמותקן באופן מוכח. תג זהה עם תוכן שונה אינו מוצע.
class MirrorCompanionGate implements CompanionItemGate {
  MirrorCompanionGate({
    required this._probes,
    this._monitor,
    this._catalogReadable,
  });

  final Map<CompanionItem, MirrorCompanionProbe> _probes;
  final MirrorReadMonitor? _monitor;
  final Future<bool> Function()? _catalogReadable;
  final _offered = <CompanionItem, CompanionMarker>{};

  static final _hexDigest = RegExp(r'^[0-9a-fA-F]{64}$');
  static final _tagShape = RegExp(r'^\S+$');

  /// סימון תקין: digest של 64 תווים באותיות קטנות, או תג (מילה אחת). אחר `null`.
  @visibleForTesting
  static String? normalizeMarker(String? raw) {
    final marker = raw?.trim();
    if (marker == null || marker.isEmpty) return null;
    if (_hexDigest.hasMatch(marker)) return marker.toLowerCase();
    return _tagShape.hasMatch(marker) ? marker : null;
  }

  /// כלל הסדר היחיד: חיובי כש-[tag] חדש מכל release ש-[marker] מזהה. שני
  /// releases מושווים לפי published_at, ובלעדיו לפי המיקום, רק כשהתאריכים
  /// שברשימה קובעים את כיוונה. `null` כשאחד חסר או שאי אפשר להכריע.
  /// הנכס שהמוריד מתקין מזהה ראשון; נכס חלופי מזהה רק כשאין release שהוא הנכס
  /// שלו, כי נכס קפוא שחוזר בכמה releases אינו מוכיח שהמותקן מהאחרון.
  @visibleForTesting
  static int? compareOnDrive(
    List<CompanionMarker> releases,
    String tag,
    String marker,
  ) {
    final newer = releases.indexWhere((r) => r.tag == tag);
    if (newer < 0) return null;
    final direction = _newestFirst(releases);
    var holders = [
      for (var i = 0; i < releases.length; i++)
        if (releases[i].matches(marker)) i,
    ];
    if (holders.isEmpty) {
      holders = [
        for (var i = 0; i < releases.length; i++)
          if (releases[i]._identifies(marker)) i,
      ];
    }
    int? result;
    for (final older in holders) {
      final order = _order(releases, newer, older, direction);
      if (order == null) return null;
      result = result == null ? order : math.min(result, order);
    }
    return result;
  }

  static int? _order(
    List<CompanionMarker> releases,
    int newer,
    int older,
    bool? newestFirst,
  ) {
    if (newer == older) return 0;
    final a = releases[newer].publishedAt;
    final b = releases[older].publishedAt;
    if (a != null && b != null && a != b) return a.compareTo(b);
    if (newestFirst == null) return null;
    return newestFirst ? older - newer : newer - older;
  }

  /// כיוון הרשימה לפי התאריכים שבה: `true` מהחדש לישן, `false` להפך, `null`
  /// כשאין די תאריכים או שאינם מסודרים בכיוון אחד.
  static bool? _newestFirst(List<CompanionMarker> releases) {
    bool? direction;
    DateTime? previous;
    for (final date in releases.map((r) => r.publishedAt).nonNulls) {
      if (previous != null && date != previous) {
        final descending = date.isBefore(previous);
        if (direction != null && direction != descending) return null;
        direction = descending;
      }
      previous = date;
    }
    return direction;
  }

  /// האם [mirror] חדש ממה שמותקן באופן מוכח לפי [compareOnDrive]; כשהסדר
  /// אינו ידוע, או שתוכן הקובץ אינו נקרא, לא מציעים.
  @visibleForTesting
  static Future<bool> shouldOffer({
    required CompanionMarker mirror,
    required InstalledCompanion installed,
    required Future<List<CompanionMarker>> Function() releases,
  }) async {
    final identity = switch (installed) {
      AbsentCompanion() => null,
      MarkedCompanion(:final contentDigest?) => contentDigest,
      MarkedCompanion(:final marker) => () async => marker,
      UnmarkedCompanion(:final contentDigest) => contentDigest,
    };
    if (identity == null) return true;
    final known = await identity();
    if (known != null) {
      if (mirror.matches(known)) return false;
      final order = compareOnDrive(await releases(), mirror.tag, known);
      if (order != null) return order > 0;
    }
    debugPrint(
      '[MirrorCompanions] cannot order drive ${mirror.tag} against the '
      'installed copy, kept',
    );
    return false;
  }

  /// התג שאיתו הוצע [item] בריצה הזו, או `null`.
  String? offeredTag(CompanionItem item) => _offered[item]?.tag;

  @override
  Future<bool> offers(
    CompanionItem item, {
    bool Function()? isCancelled,
  }) async {
    _offered.remove(item);
    _monitor
      ?..watchCancellation(isCancelled)
      ..clear();
    var offer = false;
    try {
      offer = await _decide(item);
    } finally {
      await _monitor?.settled();
      // ביטול של ריצה שהסתיימה לא יקטע את קריאות הריצה הבאה.
      if (!offer) _monitor?.watchCancellation(null);
    }
    if (!offer) {
      final failure = _monitor?.take();
      if (failure != null) throw CompanionSourceUnreadable(failure);
    }
    return offer;
  }

  Future<bool> _decide(CompanionItem item) async {
    final probe = _probes[item];
    if (probe == null) {
      final readable = _catalogReadable;
      if (item != CompanionItem.catalog || readable == null) return true;
      if (await readable()) return true;
      debugPrint('[MirrorCompanions] catalog version unreadable, kept');
      return false;
    }
    final mirror = await _readDrive(item, probe.onMirror);
    if (mirror == null) return false;
    final InstalledCompanion installed;
    try {
      installed = await probe.installed();
    } on Exception catch (e) {
      debugPrint('[MirrorCompanions] reading installed $item failed: $e');
      return false;
    }
    final follows = probe.followsItem;
    final bool offer;
    if (follows != null) {
      offer = await _linkedOffer(probe, follows, mirror, installed);
    } else {
      List<CompanionMarker>? known;
      Future<List<CompanionMarker>> releases() async =>
          known ??= await _releasesOf(item, probe);
      offer =
          await shouldOffer(
            mirror: mirror,
            installed: installed,
            releases: releases,
          ) &&
          await _stagedAllows(item, probe, mirror, releases);
    }
    if (offer) _offered[item] = mirror;
    return offer;
  }

  Future<List<CompanionMarker>> _releasesOf(
    CompanionItem item,
    MirrorCompanionProbe probe,
  ) async {
    final read = probe.releases;
    return read == null ? const [] : await _readDrive(item, read) ?? const [];
  }

  Future<bool> _stagedAllows(
    CompanionItem item,
    MirrorCompanionProbe probe,
    CompanionMarker mirror,
    Future<List<CompanionMarker>> Function() releases,
  ) async {
    final staged = probe.staged;
    if (staged == null) return true;
    try {
      return await shouldOffer(
        mirror: mirror,
        installed: await staged(),
        releases: releases,
      );
    } on Exception catch (e) {
      debugPrint('[MirrorCompanions] reading staged $item failed: $e');
      return false;
    }
  }

  /// גרסת קישורי המחברים היא תג הביוגרפיות שאיתן הגיעו: מוצעים כשחדשים באופן
  /// מוכח מכל עותק קיים ואינם חדשים מהביוגרפיות המותקנות.
  Future<bool> _linkedOffer(
    MirrorCompanionProbe probe,
    CompanionItem follows,
    CompanionMarker mirror,
    InstalledCompanion installed,
  ) async {
    final followed = _probes[follows];
    if (followed == null) return false;
    final bundled = await probe.baseline?.call();
    if (installed is AbsentCompanion && bundled == null) return true;
    final versions = <String?>[];
    switch (installed) {
      case AbsentCompanion():
        break;
      case MarkedCompanion(:final marker):
        versions.add(marker);
      case UnmarkedCompanion(:final contentDigest):
        // עותק זהה לזה שבאפליקציה הוא אותה גרסה; אחר ירד מהרשת וגרסתו לא ידועה.
        if (await contentDigest() != bundled) return false;
    }
    if (bundled != null) versions.add(await probe.followedBaseline?.call());
    final releases = await _releasesOf(follows, followed);
    for (final version in versions) {
      final order = version == null
          ? null
          : compareOnDrive(releases, mirror.tag, version);
      if (order == null || order <= 0) return false;
    }
    try {
      final biographies = switch (await followed.installed()) {
        MarkedCompanion(:final marker) => marker,
        UnmarkedCompanion(:final contentDigest) => await contentDigest(),
        AbsentCompanion() => null,
      };
      final order = biographies == null
          ? null
          : compareOnDrive(releases, mirror.tag, biographies);
      return order != null && order <= 0;
    } on Exception {
      return false;
    }
  }

  /// בדיקה חוזרת ממש לפני ההחלפה: עותק חדש שהותקן בינתיים לא יידרס.
  Future<bool> stillOffered(CompanionItem item) async {
    final mirror = _offered[item];
    final probe = _probes[item];
    if (mirror == null || probe == null) return true;
    try {
      return await shouldOffer(
        mirror: mirror,
        installed: await probe.installed(),
        releases: () => _releasesOf(item, probe),
      );
    } on Exception {
      return false;
    }
  }

  @override
  Future<void> checkSource(CompanionItem item) async {
    await _monitor?.settled();
    _monitor?.watchCancellation(null);
    final failure = _monitor?.take();
    if (failure != null) throw CompanionSourceUnreadable(failure);
  }

  /// `null` כשהפריט אינו במראה; כשל בקריאת הכונן עצמו נזרק כ-
  /// [CompanionSourceUnreadable].
  Future<T?> _readDrive<T>(
    CompanionItem item,
    Future<T> Function() read,
  ) async {
    try {
      return await read();
    } on http.RequestAbortedException {
      rethrow;
    } on LibraryMirrorException catch (e) {
      throw CompanionSourceUnreadable(e);
    } on FileSystemException catch (e) {
      throw CompanionSourceUnreadable(e);
    } on TimeoutException catch (e) {
      throw CompanionSourceUnreadable(e);
    } on http.ClientException catch (e) {
      throw CompanionSourceUnreadable(e);
    } on TypeError catch (e) {
      debugPrint('[MirrorCompanions] $item is malformed on the drive: $e');
      return null;
    } on Exception catch (e) {
      debugPrint('[MirrorCompanions] $item is not on the drive: $e');
      return null;
    }
  }
}

/// הנלווים מהמראה דרך [mirrorClient] מאחורי [MirrorCompanionGate]; וקטורי
/// החיפוש יורדים מהרשת. [monitor] משותף לקוראים נוספים מאותו כונן.
CompanionAssetsService libraryMirrorCompanionAssets(
  http.Client mirrorClient, {
  MirrorReadMonitor? monitor,
  ExternalCatalogRepository Function(http.Client client)? catalogRepository,
  MagicDictionaryDownloader Function(http.Client client)? dictionaryFactory,
  BiographiesDownloader Function(
    http.Client client,
    Future<String?> Function() authorLinksTag,
  )?
  biographiesFactory,
  VoidCallback? invalidateExternalBooksCache,
  Duration readTimeout = const Duration(seconds: 60),
}) {
  final reads = monitor ?? MirrorReadMonitor();
  final client = MirrorReadClient(
    mirrorClient,
    reads,
    readTimeout: readTimeout,
  );
  final catalog =
      catalogRepository?.call(client) ??
      ExternalCatalogRepository(httpClient: client);
  late final MirrorCompanionGate gate;
  MagicDictionaryDownloader dictionary() =>
      dictionaryFactory?.call(client) ??
      MagicDictionaryDownloader(
        client: client,
        aroundReplace:
            TantivyDataProvider.instance.replaceMagicDictionaryDetached,
        mayInstall: () => gate.stillOffered(CompanionItem.dictionary),
      );
  Future<String?> authorLinksTag() async =>
      gate.offeredTag(CompanionItem.authorLinks);
  BiographiesDownloader biographies() =>
      biographiesFactory?.call(client, authorLinksTag) ??
      BiographiesDownloader(
        client: client,
        mayInstall: () => gate.stillOffered(CompanionItem.biographies),
        authorLinksTag: authorLinksTag,
      );

  Future<T> withDictionary<T>(
    Future<T> Function(MagicDictionaryDownloader) use,
  ) async {
    final downloader = dictionary();
    try {
      return await use(downloader);
    } finally {
      downloader.dispose();
    }
  }

  Future<T> withBiographies<T>(
    Future<T> Function(BiographiesDownloader) use,
  ) async {
    final downloader = biographies();
    try {
      return await use(downloader);
    } finally {
      downloader.dispose();
    }
  }

  InstalledCompanion marked(
    String? raw, [
    Future<String?> Function()? contentDigest,
  ]) {
    final marker = MirrorCompanionGate.normalizeMarker(raw);
    return marker == null
        ? UnmarkedCompanion(contentDigest ?? () async => null)
        : MarkedCompanion(marker, contentDigest);
  }

  Future<bool> catalogReadable() async {
    await catalog.recoverInterruptedInstall();
    if (!await catalog.databaseExists()) return true;
    final file = File(catalog.databasePath);
    if (!await file.exists() || await file.length() == 0) return true;
    return await catalog.getCurrentDatabaseVersion() != null;
  }

  gate = MirrorCompanionGate(
    monitor: reads,
    catalogReadable: catalogReadable,
    probes: {
      CompanionItem.dictionary: MirrorCompanionProbe(
        onMirror: () => withDictionary((d) async {
          final release = await d.fetchLatestRelease();
          return CompanionMarker(tag: release.tag, digest: release.sha256);
        }),
        releases: () => withDictionary(
          (d) async => [
            for (final r in await d.fetchReleases())
              CompanionMarker(
                tag: r.tag,
                digest: r.sha256,
                assetDigests: r.assetSha256s,
                publishedAt: r.publishedAt,
              ),
          ],
        ),
        installed: () => withDictionary<InstalledCompanion>((d) async {
          if (!await d.hasUsableFile()) return const AbsentCompanion();
          return marked(
            await d.installedVersion(),
            () => withDictionary((x) => x.installedContentSha256()),
          );
        }),
        staged: () => withDictionary<InstalledCompanion>((d) async {
          final raw = await d.stagedVersion();
          if (raw == null) return const AbsentCompanion();
          return marked(raw);
        }),
      ),
      CompanionItem.biographies: MirrorCompanionProbe(
        onMirror: () => withBiographies((b) async {
          final release = await b.fetchLatestRelease();
          return CompanionMarker(tag: release.tag, digest: release.sha256);
        }),
        releases: () => withBiographies(
          (b) async => [
            for (final r in await b.fetchReleases())
              CompanionMarker(
                tag: r.tag,
                digest: r.sha256,
                publishedAt: r.publishedAt,
              ),
          ],
        ),
        installed: () => withBiographies<InstalledCompanion>((b) async {
          if (await b.hasUsableFile()) {
            return marked(
              await b.installedTag(),
              () => withBiographies((x) => x.installedContentSha256()),
            );
          }
          final bundled = await b.bundledContentSha256();
          return bundled == null
              ? const AbsentCompanion()
              : UnmarkedCompanion(() async => bundled);
        }),
      ),
      CompanionItem.authorLinks: MirrorCompanionProbe(
        followsItem: CompanionItem.biographies,
        baseline: () => withBiographies((b) => b.bundledAuthorLinksSha256()),
        followedBaseline: () =>
            withBiographies((b) => b.bundledContentSha256()),
        onMirror: () => withBiographies((b) async {
          final sha256 = await b.fetchAuthorLinksSha256();
          if (sha256 == null) throw const _AbsentOnMirror();
          final release = await b.fetchLatestRelease();
          return CompanionMarker(tag: release.tag, digest: sha256);
        }),
        installed: () => withBiographies<InstalledCompanion>((b) async {
          final sha256 = await b.installedAuthorLinksSha256();
          if (sha256 == null) return const AbsentCompanion();
          return marked(await b.installedAuthorLinksTag(), () async => sha256);
        }),
      ),
    },
  );
  return CompanionAssetsService(
    clientFactory: () => client,
    catalogRepository: () => catalog,
    dictionaryFactory: dictionary,
    biographiesFactory: biographies,
    invalidateExternalBooksCache: invalidateExternalBooksCache,
    itemGate: gate,
  );
}

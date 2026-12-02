import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/library_update/bloc/library_update_bloc.dart';
import 'package:otzaria/library_update/mirror/library_mirror.dart';
import 'package:otzaria/library_update/repository/library_update_repository.dart';
import 'package:otzaria/library_update/repository/library_update_source.dart';
import 'package:otzaria/library_update/services/companion_assets_service.dart';
import 'package:seforim_library_updater/seforim_library_updater.dart';

final _mirror = LibraryMirror.parse('mirror-root', {
  'formatVersion': 1,
  'repositories': <String, Object?>{},
  'files': <String, Object?>{},
});

/// מדווח שחרור מקור בסוף שרשרת ה-DB, כמו הריפוזיטורי האמיתי.
class _ReleasingService implements LibraryUpdateService {
  _ReleasingService(this.plan);

  final LibraryUpdatePlan plan;

  @override
  Future<LibraryUpdatePlan> checkForUpdate({
    required bool allowPrerelease,
  }) async => plan;

  @override
  Future<LibraryDeltaApplyResult> applyDeltaPlan(
    LibraryUpdatePlan plan, {
    LibraryUpdateProgressCallback? onProgress,
    bool Function()? isCancelled,
  }) async {
    onProgress?.call(
      const LibraryUpdateProgress(
        phase: LibraryUpdatePhase.applying,
        totalSteps: 1,
        sourceReleased: true,
      ),
    );
    return const LibraryDeltaApplyResult(changedBookIds: {1});
  }

  @override
  Future<void> applyFullDownload(
    LibraryUpdatePlan plan, {
    LibraryUpdateProgressCallback? onProgress,
    FullDbReplacedCallback? onDbReplaced,
    bool Function()? isCancelled,
  }) async {
    onProgress?.call(
      const LibraryUpdateProgress(
        phase: LibraryUpdatePhase.applying,
        sourceReleased: true,
      ),
    );
  }

  @override
  Future<bool> hasResumableDownload(LibraryUpdatePlan plan) async => false;
}

/// נלווים שנעצרים עד ש-[proceed] מושלם, ורושמים אם המקור כבר שוחרר.
class _GatedCompanions extends CompanionAssetsService {
  _GatedCompanions(this.stateOf, this.proceed);

  final LibraryUpdateState Function() stateOf;
  final Completer<void> proceed;
  final started = Completer<void>();
  bool? releasedWhileReading;

  @override
  Future<bool> verifyAndUpdate({
    CompanionAssetStatusCallback? onStatus,
    void Function(int received, int? total)? onDownloadProgress,
    bool Function()? isCancelled,
    String? libraryReleaseTag,
  }) async {
    started.complete();
    // דיווחי ההתקדמות של השרשרת מגיעים ל-BLoC כאירועים נפרדים.
    await Future<void>.delayed(const Duration(milliseconds: 30));
    releasedWhileReading = stateOf().sourceReleased;
    await proceed.future;
    return false;
  }
}

void main() {
  final nonePlan = LibraryUpdatePlan.none(localVersion: 3, targetVersion: 3);
  final deltaPlan = LibraryUpdatePlan.delta(
    localVersion: 1,
    targetVersion: 3,
    steps: const [],
  );
  final fullPlan = LibraryUpdatePlan.fullDownload(
    localVersion: 1,
    targetVersion: 3,
    asset: const ReleaseAsset(
      name: 'seforim.db.zst',
      downloadUrl: 'https://x',
      size: 1200000000,
    ),
    releaseTag: 'v3',
  );

  LibraryUpdateBloc build(LibraryUpdateSource mirror) => LibraryUpdateBloc(
    repository: _ReleasingService(nonePlan),
    isOfflineMode: () => true,
    areUpdatesEnabled: () => false,
    allowPrerelease: () => false,
    hasInternet: () async => true,
    isSourceReachable: () async => true,
    mirrorSource: (_) => mirror,
  );

  Future<bool> startMirror(LibraryUpdateBloc bloc) {
    final started = Completer<bool>();
    bloc.add(StartLibraryMirrorUpdate(_mirror, started: started));
    return started.future;
  }

  Future<LibraryUpdateState> until(
    LibraryUpdateBloc bloc,
    LibraryUpdateStatus status,
  ) => bloc.stream
      .firstWhere((s) => s.status == status)
      .timeout(const Duration(seconds: 5));

  test('עם נלווים: השחרור אחרי שהנלווים נקראו, לפני completed', () async {
    final proceed = Completer<void>();
    late LibraryUpdateBloc bloc;
    final companions = _GatedCompanions(() => bloc.state, proceed);
    bloc = build(
      LibraryUpdateSource(
        library: _ReleasingService(deltaPlan),
        companions: companions,
        fromNetwork: false,
      ),
    );
    addTearDown(bloc.close);
    final states = <LibraryUpdateState>[];
    final subscription = bloc.stream.listen(states.add);
    addTearDown(subscription.cancel);

    final done = until(bloc, LibraryUpdateStatus.completed);
    await startMirror(bloc);
    await companions.started.future.timeout(const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(companions.releasedWhileReading, isFalse);
    expect(states.any((s) => s.sourceReleased), isFalse);

    proceed.complete();
    final completed = await done;

    expect(completed.sourceReleased, isTrue);
    expect(completed.hasUpdate, isTrue);
    final released = states.indexWhere((s) => s.sourceReleased);
    final finished = states.indexWhere(
      (s) => s.status == LibraryUpdateStatus.completed,
    );
    expect(released, isNonNegative);
    expect(released, lessThanOrEqualTo(finished));
    expect(
      states
          .where((s) => s.sourceReleased)
          .every((s) => s.status != LibraryUpdateStatus.idle),
      isTrue,
    );
  });

  test('בלי שינוי בספרייה: משוחרר אחרי הנלווים, לפני up-to-date', () async {
    final proceed = Completer<void>();
    late LibraryUpdateBloc bloc;
    final companions = _GatedCompanions(() => bloc.state, proceed);
    bloc = build(
      LibraryUpdateSource(
        library: _ReleasingService(nonePlan),
        companions: companions,
        fromNetwork: false,
      ),
    );
    addTearDown(bloc.close);

    final done = until(bloc, LibraryUpdateStatus.completed);
    await startMirror(bloc);
    await companions.started.future.timeout(const Duration(seconds: 5));
    proceed.complete();
    final completed = await done;

    expect(companions.releasedWhileReading, isFalse);
    expect(completed.sourceReleased, isTrue);
    expect(completed.hasUpdate, isFalse);
  });

  test('הורדה מלאה עם נלווים: ההערות יורדות לפני השחרור', () async {
    final proceed = Completer<void>()..complete();
    final fetched = <List<String>>[];
    late LibraryUpdateBloc bloc;
    bool? releasedWhenFetching;
    bloc = build(
      LibraryUpdateSource(
        library: _ReleasingService(fullPlan),
        companions: _GatedCompanions(() => bloc.state, proceed),
        fetchChangesNotes: (tags) async {
          releasedWhenFetching = bloc.state.sourceReleased;
          fetched.add(tags);
        },
        fromNetwork: false,
      ),
    );
    addTearDown(bloc.close);

    final waiting = until(bloc, LibraryUpdateStatus.needsFullConfirmation);
    await startMirror(bloc);
    await waiting;
    final done = until(bloc, LibraryUpdateStatus.completed);
    bloc.add(const ConfirmFullDownload());
    final completed = await done;

    expect(fetched, [
      ['v3'],
    ]);
    expect(releasedWhenFetching, isFalse);
    expect(completed.sourceReleased, isTrue);
  });

  test('כשל בהורדת ההערות אינו מונע את השחרור', () async {
    final proceed = Completer<void>()..complete();
    late LibraryUpdateBloc bloc;
    bloc = build(
      LibraryUpdateSource(
        library: _ReleasingService(fullPlan),
        companions: _GatedCompanions(() => bloc.state, proceed),
        fetchChangesNotes: (tags) async => throw StateError('drive gone'),
        fromNetwork: false,
      ),
    );
    addTearDown(bloc.close);

    final waiting = until(bloc, LibraryUpdateStatus.needsFullConfirmation);
    await startMirror(bloc);
    await waiting;
    final done = until(bloc, LibraryUpdateStatus.completed);
    bloc.add(const ConfirmFullDownload());

    expect((await done).sourceReleased, isTrue);
  });
}

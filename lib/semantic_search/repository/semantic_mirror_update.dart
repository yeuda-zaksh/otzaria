part of 'semantic_search_repository.dart';

/// הסט המותקן שמעדכנים מהכונן, והמועמד היחיד שמחפשים לו release.
typedef _MirrorTarget = ({
  SemanticPaths paths,
  SemanticVectorsSummary installed,
  SemanticVectorsCandidate candidate,
});

/// עדכון הוקטורים המותקנים מכונן המראה. מעדכנים רק התקנה קיימת שהמשתמש הפעיל
/// (התקנה ראשונה נשארת בהורדה מהרשת), ורק לגרסת ספרייה חדשה ממה שמותקן.
extension SemanticMirrorUpdate on SemanticSearchRepository {
  /// ה-release שבכונן שחדש באופן מוכח מהסט המותקן, או `null`. זורק
  /// [CompanionSourceUnreadable] או [CompanionItemFailed].
  Future<SemanticVectorsRelease?> mirrorVectorsOffer(
    SemanticMirrorSource source,
  ) async {
    final target = await _mirrorUpdateTarget();
    final release = target == null
        ? null
        : await _findMirrorVectors(source, target);
    if (release != null) _requireIdle();
    return release;
  }

  /// עבודה אחרת על הסט רצה: ההודעה מוצגת בסיכום, ולא "הספרייה מעודכנת".
  void _requireIdle() {
    if (_job != null) {
      throw const CompanionItemFailed(
        LibraryMessages.mirrorSemanticBusy,
        'another semantic vectors job is running',
      );
    }
  }

  /// מעדכן מהכונן ומחכה לסיום; התדירות ו"לא מקוון" אינן חלות. זורק
  /// [CompanionSourceUnreadable] או [CompanionItemFailed].
  Future<void> updateVectorsFromMirror({
    required SemanticMirrorSource source,
    CompanionAssetStatusCallback? onStatus,
    void Function(int received, int? total)? onProgress,
    bool Function()? isCancelled,
  }) {
    try {
      _requireIdle();
    } on CompanionItemFailed catch (error, stackTrace) {
      return Future.error(error, stackTrace);
    }
    _listenToConsent();
    final job = _mirrorJobBody(source, onStatus, onProgress, isCancelled);
    // רק הקורא מקבל את הכשל: הסרה, העברה וחימום מחכים ל-_job בלי לצפות לו.
    _job = job.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
      _job = null;
      if (_updateRequested) scheduleVectorsUpdate();
    });
    return job;
  }

  Future<_MirrorTarget?> _mirrorUpdateTarget() async {
    if (!_isPlatformSupported() ||
        !_settings.dataEnabled ||
        // עצירה ידנית של הורדות הסט חלה גם על עדכון מהכונן.
        _settings.downloadPaused ||
        _moveInProgress ||
        _removingData ||
        !_isConsentGranted() ||
        _onnxRuntimePath() == null ||
        (await _safeStatus()).state == SemanticBackendState.notInBuild) {
      return null;
    }
    final paths = await _paths(model: modelChoice);
    final SemanticVectorsSummary installed;
    try {
      installed = await _backend.vectorsInfo(paths.vectorsDirectory);
    } on SemanticFailure catch (failure, stackTrace) {
      logCompanionGateIssue('semantic vectors unreadable', failure, stackTrace);
      return null;
    }
    if (!await _isRoutineUpdate(installed)) return null;
    if (isCatalogSwitchPendingFor(installed)) return null;
    final family = await _installedFamily(installed);
    final identity = await _loadIdentity(family);
    return (
      paths: paths,
      installed: installed,
      candidate: (
        family: family,
        modelFamilyId: identity.familyId,
        chunkingIdentity: identity.chunkingIdentity,
      ),
    );
  }

  Future<SemanticVectorsRelease?> _findMirrorVectors(
    SemanticMirrorSource source,
    _MirrorTarget target,
  ) async {
    final version = await _libraryVersion();
    if (version == null) {
      logCompanionGateIssue('semantic vectors not offered', 'library version');
      return null;
    }
    final SemanticVectorsRelease? release;
    try {
      release = await source.locator.findForLibraryVersion(
        version,
        candidates: [target.candidate],
      );
    } on SemanticFailure catch (failure, stackTrace) {
      Error.throwWithStackTrace(mirrorFailureOf(failure), stackTrace);
    }
    if (release == null) {
      await _failOnUnrecognizedVectors(source, version);
      return null;
    }
    // ה-digest מגיע מאותו כונן: הוא מגן מפגם בהעתקה, לא מכונן זדוני.
    if (release.publishedManifestSha256 == null) {
      throw CompanionSourceUnreadable(
        SemanticFailure(
          SemanticFailureKind.releaseUnverified,
          'no published SHA-256 for ${release.releaseTag}',
        ),
      );
    }
    // גרסת ספרייה שווה אינה מוצעת גם כשהתוכן שונה: אין הוכחה שהכונן חדש.
    if (release.releaseTag == _settings.skippedVectorsRelease ||
        release.toLibraryVersion <= target.installed.libraryVersion) {
      return null;
    }
    return release;
  }

  /// בכונן יש סט וקטורים של הספרייה הנוכחית בתחילית שהגרסה הזו אינה מכירה:
  /// הכונן הוכן לקטלוג מודלים אחר.
  Future<void> _failOnUnrecognizedVectors(
    SemanticMirrorSource source,
    int version,
  ) async {
    final unknown = await source.locator.findUnrecognizedVectorsTag(version, [
      for (final family in [
        ...SemanticVectorsFamily.values,
        for (final profile in _catalog?.profiles ?? <SemanticCatalogProfile>[])
          profile.family,
      ]) ...[family.releaseTagPrefix, ?family.deltaReleaseTagPrefix],
    ]);
    if (unknown != null) {
      throw CompanionItemFailed(
        LibraryMessages.mirrorSemanticIncompatible,
        'vectors under an unknown release prefix: $unknown',
      );
    }
  }

  Future<void> _mirrorJobBody(
    SemanticMirrorSource source,
    CompanionAssetStatusCallback? onStatus,
    void Function(int received, int? total)? onProgress,
    bool Function()? isCancelled,
  ) async {
    _jobCancel = SemanticCancelHandle();
    void propagateCancel() {
      if (isCancelled?.call() ?? false) _jobCancel.cancel();
    }

    propagateCancel();
    final watchdog = Timer.periodic(
      const Duration(milliseconds: 200),
      (_) => propagateCancel(),
    );
    // כל מעבר שלב בודק ביטול מיד, בלי לחכות לסבב הבא של ה-watchdog.
    void status(String message, CompanionAssetPhase phase) {
      onStatus?.call(message, phase);
      propagateCancel();
    }

    try {
      await _performMirrorJob(source, status, onProgress);
    } on PatchDownloadCancelled {
      // ביטול אינו כשל.
    } catch (error, stackTrace) {
      if (isCompanionControlFlow(error)) rethrow;
      final failure = SemanticSearchRepository._failureOf(error);
      if (failure.kind == SemanticFailureKind.cancelled) return;
      Error.throwWithStackTrace(mirrorFailureOf(failure), stackTrace);
    } finally {
      watchdog.cancel();
      _resetJobState();
      await refresh();
    }
  }

  Future<void> _performMirrorJob(
    SemanticMirrorSource source,
    CompanionAssetStatusCallback? onStatus,
    void Function(int received, int? total)? onProgress,
  ) async {
    final target = await _mirrorUpdateTarget();
    if (target == null) return;
    final release = await _findMirrorVectors(source, target);
    if (release == null || _jobCancel.isCancelled) return;
    _vectors = target.installed;
    _jobModelBytes = 0;
    _jobTotalBytes = release.downloadSize;
    // מסומן כנתונים מוכנים: הממשק מציג "מתקין" ולא הורדה מהרשת.
    _jobFromStaged = true;
    _jobSteps = const [
      SemanticDownloadItem.vectors,
      SemanticDownloadItem.install,
    ];
    final inPlace = source.inPlaceSegment(release);
    if (inPlace != null) {
      await _installFromMirrorFile(target, release, inPlace, onStatus);
    } else {
      await _installSplitFromMirror(
        source,
        target,
        release,
        onStatus,
        onProgress,
      );
    }
    if (_jobCancel.isCancelled) return;
    // המנוע דחה את הסט כשדה שאינו נקרא, ו-_installStep סימן אותו כמדולג.
    if (_settings.skippedVectorsRelease == release.releaseTag) {
      throw CompanionItemFailed(
        LibraryMessages.mirrorSemanticIncompatible,
        'the engine skipped ${release.releaseTag}',
      );
    }
    _compactIfNeeded();
  }

  /// מעתיק את החלקים דרך לקוח המראה ומתקין. שאריות ההורדה נמחקות גם בכשל
  /// ובביטול: הכונן עלול להשתנות, ואין מה להמשיך ממנו.
  Future<void> _installSplitFromMirror(
    SemanticMirrorSource source,
    _MirrorTarget target,
    SemanticVectorsRelease release,
    CompanionAssetStatusCallback? onStatus,
    void Function(int received, int? total)? onProgress,
  ) async {
    onStatus?.call(
      LibraryMessages.mirrorSemanticCopying,
      CompanionAssetPhase.downloading,
    );
    try {
      await _installRelease(
        target.paths,
        release,
        vectorsStart: 0,
        download: _forwardingProgress(source.download, onProgress),
        mayInstall: (next) => _isStillNewer(target.paths, next),
      );
    } finally {
      try {
        await deleteSemanticOwnedDirectory(
          target.paths.vectorsDownloadDirectory,
        );
      } on FileSystemException catch (error, stackTrace) {
        SemanticSearchRepository._log('mirror cleanup', error, stackTrace);
      }
    }
  }

  /// [base] שמעביר גם ל-[report] את ההתקדמות הכוללת של העבודה.
  SemanticFileDownloader _forwardingProgress(
    SemanticFileDownloader base,
    void Function(int received, int? total)? report,
  ) =>
      ({
        required String url,
        required String destPath,
        required String resumeIdentity,
        int? expectedSize,
        String? expectedSha256,
        void Function(int received, int? total)? onProgress,
        bool Function()? isCancelled,
      }) => base(
        url: url,
        destPath: destPath,
        resumeIdentity: resumeIdentity,
        expectedSize: expectedSize,
        expectedSha256: expectedSha256,
        onProgress: (received, total) {
          onProgress?.call(received, total);
          final job = _jobProgress;
          if (job != null) report?.call(job.receivedBytes, job.totalBytes);
        },
        isCancelled: isCancelled,
      );

  /// מתקין את ה-segment היחיד ישירות מהכונן, אחרי אימות הגודל וה-SHA-256
  /// שלו: בלי העתקה, והסט המותקן נשאר שלם עד שההתקנה מצליחה.
  Future<void> _installFromMirrorFile(
    _MirrorTarget target,
    SemanticVectorsRelease release,
    LibraryMirrorFile entry,
    CompanionAssetStatusCallback? onStatus,
  ) async {
    final file = release.files.single;
    onStatus?.call(
      LibraryMessages.mirrorSemanticVerifying,
      CompanionAssetPhase.checking,
    );
    _reportProgress(SemanticDownloadItem.vectors, 0, force: true);
    final source = File(entry.path);
    try {
      final matches = await semanticFileMatches(
        entry.path,
        size: file.size,
        sha256: file.sha256,
        cancel: _jobCancel,
      );
      if (!matches) {
        throw SemanticFailure(
          SemanticFailureKind.checksumMismatch,
          '${file.name} on the drive does not match its manifest',
        );
      }
    } on FileSystemException catch (error, stackTrace) {
      Error.throwWithStackTrace(CompanionSourceUnreadable(error), stackTrace);
    } on TimeoutException catch (error, stackTrace) {
      Error.throwWithStackTrace(CompanionSourceUnreadable(error), stackTrace);
    }
    if (_jobCancel.isCancelled) return;
    onStatus?.call(
      LibraryMessages.mirrorSemanticInstalling,
      CompanionAssetPhase.applying,
    );
    await _stopCompaction();
    if (_jobCancel.isCancelled) return;
    await SemanticSearchRepository._ensureOwnedOrAbsent(
      target.paths.vectorsDirectory,
      allowEmpty: true,
    );
    await _requireRoomFor(target.paths, release);
    if (!await _isStillNewer(target.paths, release)) return;
    try {
      await _installStep(target.paths, release, entry.path, 0);
    } on SemanticFailure catch (failure, stackTrace) {
      // כונן שנשלף באמצע ההתקנה אינו כשל של הסט; הסט הישן נשאר שלם.
      if ((await source.stat()).type != FileSystemEntityType.file) {
        Error.throwWithStackTrace(
          CompanionSourceUnreadable(failure),
          stackTrace,
        );
      }
      rethrow;
    }
    if (_jobCancel.isCancelled) return;
    await _settings.setLastVectorsUpdate(DateTime.now());
  }

  Future<void> _requireRoomFor(
    SemanticPaths paths,
    SemanticVectorsRelease release,
  ) async {
    final space = await _diskSpace(paths.vectorsDirectory);
    if (space.freeBytes >= 0 &&
        space.freeBytes < release.segmentUncompressedSize) {
      throw SemanticFailure(
        SemanticFailureKind.insufficientDiskSpace,
        'needs ${release.segmentUncompressedSize} bytes, '
        '${space.freeBytes} free',
      );
    }
  }

  /// בדיקה חוזרת ממש לפני ההחלפה: סט חדש שהותקן בינתיים (גם מתהליך אחר) אינו
  /// נדרס בישן.
  Future<bool> _isStillNewer(
    SemanticPaths paths,
    SemanticVectorsRelease release,
  ) async {
    final installed = await _backend.vectorsInfo(paths.vectorsDirectory);
    return !installed.present ||
        installed.libraryVersion < release.toLibraryVersion;
  }
}

import 'package:otzaria/library_update/mirror/library_mirror.dart';
import 'package:otzaria/library_update/mirror/mirror_semantic_vectors.dart';
import 'package:otzaria/library_update/services/companion_assets_service.dart';
import 'package:otzaria/semantic_search/repository/semantic_search_repository.dart';
import 'package:otzaria/semantic_search/repository/semantic_settings_store.dart';

/// עדכון החיפוש הסמנטי של [SemanticSearchRepository] מכונן המראה [_mirror].
/// המאגר נוצר רק כשהחיפוש החכם הופעל, כדי שעדכון מהכונן לא ייצור אותו סתם.
class SemanticSearchMirrorVectors implements MirrorSemanticVectors {
  SemanticSearchMirrorVectors(
    this._mirror, {
    SemanticSearchRepository Function()? repository,
    bool Function()? dataEnabled,
  }) : _repository = repository ?? (() => SemanticSearchRepository.instance),
       _dataEnabled =
           dataEnabled ??
           (() => const SettingsSemanticSettingsStore().dataEnabled);

  final LibraryMirror _mirror;
  final SemanticSearchRepository Function() _repository;
  final bool Function() _dataEnabled;

  @override
  Future<MirrorVectorsMarker?> onMirror() async =>
      _dataEnabled() ? _repository().mirrorVectorsMarker(_mirror) : null;

  @override
  Future<String?> installed() => _repository().installedVectorsMarker();

  @override
  Future<void> update({
    CompanionAssetStatusCallback? onStatus,
    void Function(int received, int? total)? onDownloadProgress,
    required bool Function() isCancelled,
  }) => _repository().updateVectorsFromMirror(
    mirror: _mirror,
    onStatus: onStatus,
    onProgress: onDownloadProgress,
    isCancelled: isCancelled,
  );
}

import 'package:otzaria/library_update/mirror/library_mirror.dart';
import 'package:otzaria/library_update/mirror/mirror_semantic_vectors.dart';
import 'package:otzaria/library_update/services/companion_assets_service.dart';
import 'package:otzaria/semantic_search/repository/semantic_search_repository.dart';

/// עדכון החיפוש הסמנטי של [SemanticSearchRepository] מכונן המראה [_mirror].
/// המאגר נוצר רק בשימוש הראשון, כדי שעדכון מהכונן לא ייצור אותו סתם.
class SemanticSearchMirrorVectors implements MirrorSemanticVectors {
  SemanticSearchMirrorVectors(
    this._mirror, {
    SemanticSearchRepository Function()? repository,
  }) : _repository = repository ?? (() => SemanticSearchRepository.instance);

  final LibraryMirror _mirror;
  final SemanticSearchRepository Function() _repository;

  @override
  Future<MirrorVectorsMarker?> onMirror() =>
      _repository().mirrorVectorsMarker(_mirror);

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

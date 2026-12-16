import '../engine/game_resource_manager.dart';
import 'construction_model.dart';
import 'level_baker.dart';
import 'level_resources.dart';
import 'load_status.dart';

/// Kind of a [LevelLoadEvent].
enum LevelLoadEventKind { started, progress, finished }

/// Outcome of a level load: the baked level (null when building failed
/// catastrophically), the error list and the elapsed time. A non-empty error
/// list does NOT mean [baked] is null — the level is shown with placeholders.
class LevelLoadResult {
  const LevelLoadResult({
    required this.baked,
    required this.errors,
    required this.elapsed,
  });

  final LevelBakeResult? baked;
  final List<SceneLoadError> errors;
  final Duration elapsed;

  bool get hasErrors => errors.isNotEmpty;
}

/// A loader event: started / progress (phase, fraction, label) / finished.
class LevelLoadEvent {
  const LevelLoadEvent._(
      this.kind, this.phase, this.fraction, this.label, this.result);

  const LevelLoadEvent.started()
      : this._(LevelLoadEventKind.started, null, 0, '', null);

  const LevelLoadEvent.progress(
      SceneLoadPhase phase, double fraction, String label)
      : this._(LevelLoadEventKind.progress, phase, fraction, label, null);

  const LevelLoadEvent.finished(LevelLoadResult result)
      : this._(LevelLoadEventKind.finished, null, 1, '', result);

  final LevelLoadEventKind kind;

  /// Set for [LevelLoadEventKind.progress].
  final SceneLoadPhase? phase;

  /// Stage-local progress, 0..1.
  final double fraction;

  /// Short stage label (the resource being loaded or the stage name).
  final String label;

  /// Set for [LevelLoadEventKind.finished].
  final LevelLoadResult? result;
}

/// An extra resource the game must have ready by the time the level is shown
/// (sky image, grass/weather atlases, fog textures). [load] must complete
/// when the resource is fully ready; a thrown error lands in the result's
/// error list with [label] as the resource name.
class LevelExtraResource {
  const LevelExtraResource(this.label, this.load);

  final String label;
  final Future<void> Function() load;
}

/// Loads a level by the five stages and reports progress/errors (подшаг 5.3).
///
/// The loader preloads the whole resource closure of [model] (textures,
/// sprites, glTF, referenced models) plus the game's [extraResources] BEFORE
/// baking, so by the time [load] completes every material is ready and the
/// baked geometry never shows gray placeholders. With [openProject] the
/// loader also drives the `project`/`models` stages through
/// [GameResourceManager.openProject]/[openModels]; otherwise the manager is
/// expected to be open already and those stages complete immediately.
class LevelLoader {
  LevelLoader({
    required this.resources,
    required this.model,
    this.openProject = false,
    this.extraResources = const [],
    this.onEvent,
    this.collectStats = false,
    this.baker,
    this.onMaterial,
  });

  final GameResourceManager resources;
  final ConstructionModel model;

  /// Optional custom baker (a game may pre-configure one; tests inject a
  /// GPU-free fake). Null — the loader creates its own over the resources.
  final LevelBaker? baker;

  /// Material recipe hook forwarded to the baker ([LevelMaterialHook]): the
  /// game applies its wet look/tinting to every unique material after the
  /// geometry pass.
  final LevelMaterialHook? onMaterial;

  /// When true, the loader opens the project and re-reads the models itself
  /// (the game creates a fresh [GameResourceManager] per level). When false,
  /// [resources] must already be open.
  final bool openProject;

  final List<LevelExtraResource> extraResources;

  /// Progress/result listener (nullable — the load still works).
  final void Function(LevelLoadEvent event)? onEvent;

  /// Collect bake statistics (a measurement pass; off by default).
  final bool collectStats;

  void _emit(LevelLoadEvent event) => onEvent?.call(event);

  /// Runs the five stages and returns the result. Never throws: a catastrophic
  /// failure finishes with `baked == null` and the reason in the error list.
  Future<LevelLoadResult> load() async {
    final sw = Stopwatch()..start();
    final errors = <SceneLoadError>[];
    _emit(const LevelLoadEvent.started());

    try {
      // ── 1. проект ─────────────────────────────────────────────────────
      _emit(const LevelLoadEvent.progress(
          SceneLoadPhase.project, 0, 'Проект'));
      if (openProject) await resources.openProject();
      _emit(const LevelLoadEvent.progress(
          SceneLoadPhase.project, 1, 'Проект'));

      // ── 2. модели ─────────────────────────────────────────────────────
      _emit(const LevelLoadEvent.progress(
          SceneLoadPhase.models, 0, 'Модели'));
      if (openProject) await resources.openModels();
      for (final line in resources.loadErrors) {
        final sep = line.indexOf(': ');
        if (sep > 0) {
          errors.add(SceneLoadError(
              resource: line.substring(0, sep), reason: line.substring(sep + 2)));
        } else {
          errors.add(SceneLoadError(resource: 'models', reason: line));
        }
      }
      _emit(const LevelLoadEvent.progress(
          SceneLoadPhase.models, 1, 'Модели'));

      // ── 3. ресурсы ────────────────────────────────────────────────────
      final closure =
          collectModelResources(model.data, modelCatalog: resources.model);
      for (final id in closure.missingModelIds) {
        errors.add(SceneLoadError(
            resource: 'models/$id.json', reason: 'модель не найдена'));
      }
      final textureKeys = <String>{...closure.textureKeys};
      final spriteKeys = <String>{...closure.spriteKeys};
      final gltfNames = <String>{...closure.gltfNames};
      final total = textureKeys.length +
          spriteKeys.length +
          gltfNames.length +
          extraResources.length;
      var done = 0;
      void step(String label) {
        done++;
        _emit(LevelLoadEvent.progress(
            SceneLoadPhase.resources, total == 0 ? 1 : done / total, label));
      }

      _emit(const LevelLoadEvent.progress(
          SceneLoadPhase.resources, 0, 'Ресурсы'));
      final jobs = <Future<void> Function()>[];
      final jobErrors = <SceneLoadError?>[];
      SceneLoadError? slot(int index, SceneLoadError error) =>
          jobErrors[index] = error;
      for (final key in textureKeys) {
        final index = jobErrors.length;
        jobErrors.add(null);
        jobs.add(() async {
          final tex = await resources.textures.texture(key);
          if (tex == null) {
            slot(
                index,
                SceneLoadError(
                    resource: 'textures/$key',
                    reason: 'не найдено или не удалось декодировать'));
          }
          step('textures/$key');
        });
      }
      for (final key in spriteKeys) {
        final index = jobErrors.length;
        jobErrors.add(null);
        jobs.add(() async {
          final tex = await resources.textures.sprite(key);
          if (tex == null) {
            slot(
                index,
                SceneLoadError(
                    resource: 'sprites/$key',
                    reason: 'не найдено или не удалось декодировать'));
          }
          step('sprites/$key');
        });
      }
      for (final name in gltfNames) {
        final index = jobErrors.length;
        jobErrors.add(null);
        jobs.add(() async {
          final entry = resources.gltfEntry(name);
          if (entry == null) {
            slot(
                index,
                SceneLoadError(
                    resource: '3d_models/$name',
                    reason: 'модель не найдена в каталоге'));
          } else {
            try {
              await resources.gltfAssets.load(entry);
              if (resources.gltfAssets.failed(name)) {
                slot(
                    index,
                    SceneLoadError(
                        resource: '3d_models/$name', reason: 'ошибка импорта'));
              }
            } catch (e) {
              slot(index,
                  SceneLoadError(resource: '3d_models/$name', reason: '$e'));
            }
          }
          step('3d_models/$name');
        });
      }
      for (final resource in extraResources) {
        final index = jobErrors.length;
        jobErrors.add(null);
        jobs.add(() async {
          try {
            await resource.load();
          } catch (e) {
            slot(index, SceneLoadError(resource: resource.label, reason: '$e'));
          }
          step(resource.label);
        });
      }
      await _runResourcePool(jobs);
      for (final error in jobErrors) {
        if (error != null) errors.add(error);
      }
      _emit(const LevelLoadEvent.progress(
          SceneLoadPhase.resources, 1, 'Ресурсы'));

      // ── 4–5. геометрия и запекание ────────────────────────────────────
      _emit(const LevelLoadEvent.progress(
          SceneLoadPhase.geometry, 0, 'Геометрия'));
      final baker = this.baker ??
          LevelBaker(
            resources.textures,
            gltfAssets: resources.gltfAssets,
            modelCatalog: resources.model,
            gltfCatalog: resources.gltfEntry,
            gltfCatalogReady: () => resources.gltfCatalogReady,
          );
      var geometryReported = false;
      final baked = baker.bake(
        model,
        collectStats: collectStats,
        onMaterial: onMaterial,
        onGeometryBuilt: () {
          geometryReported = true;
          _emit(const LevelLoadEvent.progress(
              SceneLoadPhase.geometry, 1, 'Геометрия'));
          _emit(const LevelLoadEvent.progress(
              SceneLoadPhase.bake, 0, 'Запекание'));
        },
      );
      if (!geometryReported) {
        _emit(const LevelLoadEvent.progress(
            SceneLoadPhase.geometry, 1, 'Геометрия'));
        _emit(const LevelLoadEvent.progress(
            SceneLoadPhase.bake, 0, 'Запекание'));
      }
      _emit(const LevelLoadEvent.progress(
          SceneLoadPhase.bake, 1, 'Запекание'));

      sw.stop();
      final result = LevelLoadResult(
        baked: baked,
        errors: List.unmodifiable(errors),
        elapsed: sw.elapsed,
      );
      _emit(LevelLoadEvent.finished(result));
      return result;
    } catch (e) {
      sw.stop();
      final result = LevelLoadResult(
        baked: null,
        errors: List.unmodifiable(
            [...errors, SceneLoadError(resource: 'уровень', reason: '$e')]),
        elapsed: sw.elapsed,
      );
      _emit(LevelLoadEvent.finished(result));
      return result;
    }
  }
}

/// Runs independent async jobs with bounded concurrency while preserving the
/// caller's completion side effects (progress callbacks and indexed results).
Future<void> _runResourcePool(
  List<Future<void> Function()> jobs, {
  int concurrency = 8,
}) async {
  var next = 0;
  Future<void> worker() async {
    while (true) {
      final index = next++;
      if (index >= jobs.length) return;
      await jobs[index]();
    }
  }

  final workers = jobs.length < concurrency ? jobs.length : concurrency;
  if (workers > 0) {
    await Future.wait([for (var i = 0; i < workers; i++) worker()]);
  }
}

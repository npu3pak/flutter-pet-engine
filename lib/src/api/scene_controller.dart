import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show FilterQuality, Offset, Rect, Size;

import 'package:flutter/foundation.dart';
import 'package:flutter_scene/scene.dart' as fs;
import 'package:vector_math/vector_math.dart' as vm;

import '../engine/game_resource_manager.dart';
import '../engine/project_source.dart';
import '../engine_compat/coords.dart' show chunkWorld, screenParallelYaw;
import '../level/construction_model.dart';
import '../level/level_baker.dart';
import '../level/level_loader.dart';
import '../models/model_scene.dart';
import '../models/project_meta.dart';
import '../render/engine_node.dart';
import '../scene/model_renderer.dart';
import '../services/gltf_asset_store.dart';
import '../services/texture_cache.dart';
import 'controllers/camera_controller.dart';
import 'controllers/first_person_camera_controller.dart';
import 'controllers/fly_camera_controller.dart';
import 'controllers/orbit_camera_controller.dart';
import 'dynamics/dynamic_nodes.dart';
import 'geometry/line_geometry.dart';
import 'geometry/wireframe.dart';
import 'level_bake_options.dart';
import 'materials/scene_material.dart';
import 'materials/shader_material.dart';
import 'nodes/group_node.dart';
import 'nodes/gizmo.dart';
import 'nodes/light_node.dart';
import 'nodes/mechanisms.dart';
import 'nodes/model_node.dart';
import 'nodes/primitives.dart';
import 'nodes/scene_node.dart';
import 'nodes/skybox_node.dart';
import 'picking.dart';
import 'viewport/scene_view_spec.dart';
import 'quality/quality_controller.dart';
import 'quality/quality_settings.dart';
import 'resources/scene_resources.dart';
import 'scene_fog.dart';
import 'scene_layer.dart';
import 'scene_load_status.dart';

/// A frame callback: [elapsed] is the total time since the first frame,
/// [deltaSeconds] the time since the previous one.
typedef SceneFrameListener = void Function(
  Duration elapsed,
  double deltaSeconds,
);

/// The scene controller: owns the node registry, the resource session, the
/// document, the active camera and the frame loop.
///
/// Applications create one controller, `open` a project into it, add nodes
/// and place a `SceneViewport` in the widget tree. The controller is a
/// [ChangeNotifier] for interface updates.
class SceneController extends ChangeNotifier
    implements SceneNodeHost, SceneNodeStructureHost {
  SceneController({this.mergeStatic = true}) {
    cameraNode.attachToHost(this);
  }

  /// Whether static document geometry is merged by material when the scene is
  /// built (games) or kept per face (the editor).
  final bool mergeStatic;

  /// The node the camera is attached to; effect nodes may be parented to it.
  final GroupNode cameraNode = GroupNode(id: 'camera', name: 'camera');

  late final ShaderLibrary _shaders =
      ShaderLibrary(onLoaded: _onShaderLibraryChanged);

  /// The `.fmat` shader library of this controller.
  ShaderLibrary get shaders => _shaders;

  // ── session ──────────────────────────────────────────────────────────

  SceneResources? _resources;
  ProjectStore? _project;
  GameResourceManager? _manager;
  SceneLoadStatus _status = const SceneLoadStatus();
  ModelData? _model;
  String? _modelId;
  int _revision = 0;

  /// The current loading status (phase, progress, errors).
  SceneLoadStatus get status => _status;

  /// The opened resource session, or null before [open].
  SceneResources? get resources => _resources;

  /// Model write operations of the project (create, save, delete, rename).
  ProjectStore get project => _project ??= ProjectStore(_resources);

  /// The current document, or null when no model is loaded.
  ModelData? get model => _model;

  /// The id of the current document, or null.
  String? get modelId => _modelId;

  /// Grows on every [rebuild]; the editor uses it to know when to re-sync.
  int get revision => _revision;

  /// Opens a project: reads `project.json`, `models/*.json`, the resource
  /// catalogs and the glTF catalog. Errors are collected in [status].
  Future<void> open(ProjectSource source) async {
    _setStatus(SceneLoadPhase.project, 0.1, 'Проект');
    final manager = GameResourceManager(source);
    try {
      await manager.open();
      // The render scene and its renderer capture the previous manager's
      // TextureCache/glTF store when they are built. Drop them so the next
      // viewport build rebuilds both from [manager] — otherwise the new
      // project's textures resolve through the old source and every missing
      // key renders the magenta placeholder.
      _releaseRenderScene();
      _manager = manager;
      _resources = SceneResources(manager);
      _project = ProjectStore(_resources);
      await _project!.loadMeta();
      _shaders.dispose();
      _finishLoad();
    } catch (error) {
      _fail(source.label, error);
    }
  }

  /// Creates a `project_v1` folder at [directory] (writes `project.json`)
  /// and opens it. Returns true when the project opened successfully.
  Future<bool> createProject(
    Directory directory, {
    required String name,
  }) async {
    try {
      directory.createSync(recursive: true);
      final source = DirectoryProjectSource(directory);
      final clean = name.trim();
      final json = <String, Object?>{
        'format': projectFormatV1,
        'name': clean.isEmpty ? 'project' : clean,
        'created': DateTime.now().toUtc().toIso8601String(),
      };
      await source.writeText(
        'project.json',
        const JsonEncoder.withIndent('  ').convert(json),
      );
      await open(source);
      return _status.isReady;
    } catch (error) {
      _fail(directory.path, error);
      return false;
    }
  }

  /// Re-reads `project.json` and the resource catalogs of the opened project.
  Future<void> openProject() async {
    final manager = _manager;
    if (manager == null) return;
    _setStatus(SceneLoadPhase.project, 0.1, 'Проект');
    try {
      await manager.openProject();
      _finishLoad();
    } catch (error) {
      _fail(manager.source.label, error);
    }
  }

  /// Re-reads `models/*.json` of the opened project.
  Future<void> openModels() async {
    final manager = _manager;
    if (manager == null) return;
    _setStatus(SceneLoadPhase.models, 0.3, 'Модели');
    try {
      await manager.openModels();
      _finishLoad();
    } catch (error) {
      _fail(manager.source.label, error);
    }
  }

  /// Loads the model with [id] from the catalog into the document.
  Future<bool> loadModel(String id) async {
    final data = _resources?.model(id);
    if (data == null) return false;
    loadModelData(data, id: id);
    return true;
  }

  /// Loads an in-memory document. The scene rebuilds synchronously.
  void loadModelData(ModelData data, {String? id}) {
    _model = data;
    _modelId = id ?? data.id;
    rebuild();
  }

  /// Clears the current document.
  void unloadModel() {
    _model = null;
    _modelId = null;
    rebuild();
  }

  /// Drops cached textures and glTF imports and re-reads the model catalog.
  void reloadResources() {
    final resources = _resources;
    if (resources == null) return;
    resources.invalidate();
    unawaited(
      resources.manager.reloadModels().then((_) {
        if (!_disposed) rebuild();
      }),
    );
    rebuild();
  }

  /// Marks the scene content as rebuilt and bumps [revision]. Rebuilds the
  /// document renderer when the render scene exists; an unloaded document
  /// clears it (the previous model's geometry must not stay on screen).
  void rebuild() {
    if (_disposed) return;
    final model = _model;
    final renderer = _renderer;
    if (renderer != null) {
      if (model != null) {
        renderer.rebuild(model);
      } else {
        renderer.clear();
      }
    }
    _rebuildCount++;
    _billboardDirty = true;
    _linesDirty = true;
    _syncDocumentNodes();
    _refreshWireframes();
    _revision++;
    notifyListeners();
    scheduleWarmUp();
  }

  int _rebuildCount = 0;

  /// The number of full scene rebuilds since creation. Diagnostics for perf
  /// work: a translation-only drag must not grow it (see
  /// [refreshObjectTransforms]).
  int get rebuildCount => _rebuildCount;

  /// Refreshes the render transforms of the document's objects without
  /// rebuilding their geometry — the fast path for move/rotate drags. Solid
  /// objects recompute their base transform from the document; baked content
  /// (csg, rounded cuboids, model/gltf instances, sprites) needs an explicit
  /// step.
  ///
  /// [translated] maps element ids to a WORLD translation applied since the
  /// previous call (one drag step): the nodes of those elements move by the
  /// translation without any geometry/CSG/material work, so baked content
  /// (model instances, CSG results, gltf wrappers, sprites) can be dragged
  /// live. The caller passes the actual snapped step per element.
  ///
  /// [rotated] maps element ids to a MODEL-space rotation step (`R_new ·
  /// R_old⁻¹`, the change of `objectRotation` since the previous call) and
  /// rotates every node of those elements about the element anchor — the
  /// rotate-drag fast path for solids, model instances, gltf wrappers and
  /// rounded cuboids. Bumps [revision].
  void refreshObjectTransforms({
    Map<String, vm.Vector3>? translated,
    Map<String, vm.Matrix4>? rotated,
  }) {
    final model = _model;
    final renderer = _renderer;
    if (model == null || renderer == null) return;
    renderer.updateObjectTransforms(
      model,
      translated: translated,
      rotated: rotated,
    );
    // Wireframes are built in world space: they must follow the moved and
    // rotated objects too. Only the changed elements are refreshed.
    final changed = <String>{...?translated?.keys, ...?rotated?.keys};
    _billboardDirty = true;
    _refreshWireframes(only: changed.isEmpty ? null : changed);
    _revision++;
    notifyListeners();
  }

  /// Rebuilds ONLY the render nodes of one document object after its
  /// geometry, per-axis scale or face materials changed — the fast path for
  /// mesh editing drags (polyhedron vertices/faces) that must not rebuild
  /// the whole model. Falls back to a full [rebuild] for kinds whose content
  /// is mounted indirectly (model/glTF instances) or when static merging is
  /// enabled. Invalidates the object's cached pick parts.
  void refreshObjectGeometry(String objectId) {
    final model = _model;
    final renderer = _renderer;
    final obj = model?.objectById(objectId);
    if (model == null || renderer == null || obj == null) return;
    _documentNodes[objectId]?.invalidatePicking();
    if (!renderer.rebuildObject(model, obj)) {
      rebuild();
      return;
    }
    _refreshWireframes(only: {objectId});
    _revision++;
    notifyListeners();
  }

  /// The live `ModelNode` wrappers of the current document, keyed by object
  /// id. Document objects are rendered by the renderer, so their nodes are
  /// virtual: they take part in picking and `nodesOfType` but carry no
  /// engine content of their own.
  final Map<String, ModelNode> _documentNodes = {};

  /// Reconciles the document-object wrappers with the current model: keeps
  /// the node identity while the object instance stays, drops the rest.
  void _syncDocumentNodes() {
    final model = _model;
    if (model == null) {
      if (_documentNodes.isEmpty) return;
      final stale = _documentNodes.values.toList();
      _documentNodes.clear();
      _invalidateRegistry();
      _bumpVisual();
      for (final node in stale) {
        node.dispose();
      }
      return;
    }
    final alive = <String>{};
    var changed = false;
    for (final object in model.objects) {
      alive.add(object.id);
      final existing = _documentNodes[object.id];
      if (existing != null && identical(existing.object, object)) continue;
      existing?.dispose();
      _documentNodes[object.id] = ModelNode(this, model, object);
      changed = true;
    }
    _documentNodes.removeWhere((id, node) {
      if (alive.contains(id)) return false;
      node.dispose();
      changed = true;
      return true;
    });
    if (!changed) return;
    _invalidateRegistry();
    _bumpVisual();
  }

  void _setStatus(SceneLoadPhase phase, double fraction, String label) {
    _status = SceneLoadStatus(
      phase: phase,
      fraction: fraction,
      label: label,
      errors: _status.errors,
    );
    _bumpVisual();
    notifyListeners();
  }

  void _finishLoad() {
    final errors = <SceneLoadError>[
      for (final reason in _manager?.loadErrors ?? const <String>[])
        SceneLoadError(resource: 'models', reason: reason),
    ];
    _status = SceneLoadStatus(
      phase: SceneLoadPhase.ready,
      fraction: 1,
      label: 'Готово',
      errors: errors,
    );
    _bumpVisual();
    notifyListeners();
  }

  void _fail(String resource, Object error) {
    _status = SceneLoadStatus(
      phase: SceneLoadPhase.error,
      label: 'Ошибка загрузки',
      errors: [
        ..._status.errors,
        SceneLoadError(resource: resource, reason: '$error'),
      ],
    );
    _bumpVisual();
    notifyListeners();
  }

  // ── nodes ────────────────────────────────────────────────────────────

  final List<SceneNode> _roots = [];
  final Map<String, SceneNode> _byId = {};

  /// Cached results of [nodesOfType], keyed by the requested type. Cleared
  /// whenever the registry changes (attach/detach/dispose/document sync).
  final Map<Type, Object> _typeCache = {};

  /// Nodes that override [SceneNode.frameTick] (particles, glTF animation).
  final List<SceneNode> _tickables = [];

  /// Active skybox node, or null (kept in sync with the registry so the
  /// viewport does not scan every node on build).
  SkyboxNode? _skyboxNode;

  /// Bumped only when something the viewport widget tree depends on changed
  /// (load status, layer content, skybox, effective visibility, document
  /// nodes). Per-frame node/camera updates notify listeners but do not bump
  /// this, so the viewport does not rebuild every frame.
  /// Whether the controller automatically warms up render pipelines after
  /// content/material/settings changes (coalesced and sliced in the
  /// background). Applications can turn it off and call [warmUp] themselves.
  bool autoWarmUp = true;

  /// Slice budget used by automatic warm-ups (and the default of [warmUp]).
  Duration warmUpSliceBudget = const Duration(milliseconds: 50);

  int _visualRevision = 0;

  /// Monotonic counter bumped on changes that can alter the widget structure
  /// built by a viewport (load status, layer content, skybox, effective
  /// visibility, document nodes). Per-frame camera/node notifications do not
  /// bump it; apps and the viewport use it to skip redundant UI rebuilds.
  int get visualRevision => _visualRevision;

  void _bumpVisual() => _visualRevision++;

  void _invalidateRegistry() {
    _typeCache.clear();
  }

  int _layerContentRevision = -1;
  bool _hasOverlayCached = false;
  bool _hasTopCached = false;

  void _refreshLayerContent() {
    if (_layerContentRevision == _visualRevision) return;
    _layerContentRevision = _visualRevision;
    var overlay = false;
    var top = false;
    for (final node in _byId.values) {
      final layer = node.layer;
      if (!node.effectivelyVisible) continue;
      if (layer & SceneLayer.overlay != 0) overlay = true;
      if (layer & SceneLayer.top != 0) top = true;
      if (overlay && top) break;
    }
    _hasOverlayCached = overlay;
    _hasTopCached = top;
  }

  /// The root nodes of the controller.
  List<SceneNode> get nodes => List.unmodifiable(_roots);

  /// Whether any attached node renders on the [SceneLayer.overlay] layer.
  /// The viewport uses it to add a service view automatically.
  bool get hasOverlayContent => _hasLayerContent(SceneLayer.overlay);

  /// Whether any attached node renders on the [SceneLayer.top] layer (gizmos,
  /// wireframes). The viewport uses it to add a service view automatically.
  bool get hasTopContent => _hasLayerContent(SceneLayer.top);

  bool _hasLayerContent(int layer) {
    _refreshLayerContent();
    if (layer == SceneLayer.overlay) return _hasOverlayCached;
    if (layer == SceneLayer.top) return _hasTopCached;
    for (final node in _byId.values) {
      if (node.layer & layer != 0 && node.effectivelyVisible) return true;
    }
    return false;
  }

  // ── wireframe ────────────────────────────────────────────────────────

  WireframeStyle? _wireframeStyle;

  /// The scene-wide wireframe style, or null when it is off. Individual
  /// nodes override it with [SceneNode.wireframe]; document faces add their
  /// own edges through [ModelNode.setFaceWireframe].
  WireframeStyle? get wireframeStyle => _wireframeStyle;

  /// Shows or hides the whole-scene wireframe ([style] null turns it off).
  /// The lines render with a constant screen-pixel thickness on the top
  /// layer, so they stay visible through the scene.
  void setWireframe(WireframeStyle? style) {
    if (_wireframeStyle == style) return;
    _wireframeStyle = style;
    _refreshWireframes();
    notifyListeners();
  }

  static const String _wireframeNodePrefix = 'wireframe:';
  final Map<String, LineNode> _wireframeNodes = {};
  GroupNode? _wireframeRoot;

  bool _isWireframeNode(SceneNode node) =>
      node.id.startsWith(_wireframeNodePrefix);

  /// Refreshes the wireframe overlays. With [only] only those element ids are
  /// refreshed (the moved ones during a drag) — the full pass over every node
  /// stays for rebuilds. Pruning of stale ids always runs (cheap: an empty map
  /// in the common case).
  bool _wireframeDirty = false;

  /// Marks the wireframe overlay as needing a full rescan on the next
  /// rebuild (used by virtual document nodes whose wireframe state changed
  /// without a host notification).
  @internal
  void markWireframeChanged() => _wireframeDirty = true;

  void _refreshWireframes({Iterable<String>? only}) {
    if (only != null) {
      for (final id in only) {
        final node = byId(id);
        if (node == null || _isWireframeNode(node)) continue;
        _refreshNodeWireframe(node);
      }
      _pruneWireframeRoot();
      return;
    }
    // Fast path: no scene-wide wireframe, no live per-node overlays and no
    // document face/object wireframe changed since the last scan.
    if (_wireframeStyle == null &&
        _wireframeNodes.isEmpty &&
        !_wireframeDirty) {
      return;
    }
    _wireframeDirty = false;
    // Document `ModelNode`s are virtual (no host), so their disposal never
    // reaches `_dropNodeWireframe`; prune every tracked id that is not part
    // of the current scene here — otherwise wireframes of objects from
    // previous scenes stay on screen forever.
    final live = <String>{
      for (final node in nodesOfType<SceneNode>())
        if (!_isWireframeNode(node)) node.id,
    };
    for (final id in List.of(_wireframeNodes.keys)) {
      if (!live.contains(id)) {
        _wireframeNodes.remove(id)?.remove();
      }
    }
    for (final node in nodesOfType<SceneNode>()) {
      if (_isWireframeNode(node)) continue;
      _refreshNodeWireframe(node);
    }
    _pruneWireframeRoot();
  }

  /// Rebuilds the wireframe overlay of [node] from its current style and
  /// geometry. Plumbing for nodes and document edits.
  @internal
  void refreshWireframe(SceneNode node) => _refreshNodeWireframe(node);

  void _refreshNodeWireframe(SceneNode node) {
    final style = node.wireframe ?? _wireframeStyle;
    final segments = style == null && !node.hasWireframe
        ? const <vm.Vector3>[]
        : node.wireframeSegments(
            creaseAngleDegrees: style?.creaseAngle,
            all: style != null,
          );
    final existing = _wireframeNodes[node.id];
    if (segments.isEmpty) {
      if (existing != null) {
        _wireframeNodes.remove(node.id);
        existing.remove();
        _pruneWireframeRoot();
      }
      return;
    }
    final effective = style ?? const WireframeStyle();
    // World-space endpoints: document parts are already world-space, API
    // nodes carry their own transform.
    final transform = node.globalTransform;
    final world = <vm.Vector3>[
      for (final point in segments) transform.transform3(point),
    ];
    existing?.remove();
    final line = LineNode(
      id: '$_wireframeNodePrefix${node.id}',
      geometry: LineGeometry(world, widthPx: effective.thickness),
      color: effective.color,
    );
    line.layer = effective.throughGeometry
        ? SceneLayer.top
        : SceneLayer.base;
    _wireframeNodes[node.id] = line;
    _ensureWireframeRoot().add(line);
  }

  GroupNode _ensureWireframeRoot() {
    final existing = _wireframeRoot;
    if (existing != null) return existing;
    final root = GroupNode(id: 'wireframes', layer: SceneLayer.top);
    _wireframeRoot = root;
    add(root);
    return root;
  }

  void _pruneWireframeRoot() {
    if (_wireframeNodes.isNotEmpty) return;
    final root = _wireframeRoot;
    if (root == null) return;
    _wireframeRoot = null;
    root.remove();
  }

  void _dropNodeWireframe(SceneNode node) {
    final line = _wireframeNodes.remove(node.id);
    if (line == null) return;
    line.remove();
    _pruneWireframeRoot();
  }

  // ── gizmos ───────────────────────────────────────────────────────────

  final List<GizmoNode> _gizmos = [];
  GizmoNode? _activeGizmo;

  /// The gizmos attached to the scene.
  List<GizmoNode> get gizmos => List.unmodifiable(_gizmos);

  /// Adds [gizmo] to the scene (it draws on the top layer and is hit-tested
  /// before every scene object).
  T addGizmo<T extends GizmoNode>(T gizmo) {
    _gizmos.add(gizmo);
    return add(gizmo);
  }

  /// Removes and disposes [gizmo].
  void removeGizmo(GizmoNode gizmo) {
    _gizmos.remove(gizmo);
    if (identical(_activeGizmo, gizmo)) _activeGizmo = null;
    gizmo.remove();
  }

  /// The gizmo handle under [screenPoint], or null. Gizmos take priority
  /// over every scene object: the test is screen-space and depth-independent,
  /// so an object in front of the gizmo never steals the tap. Hidden gizmos
  /// never take the hit (the editor keeps the rotate gizmo mounted but
  /// invisible in the translate mode).
  GizmoHit? hitGizmo(Offset screenPoint) {
    for (final gizmo in _gizmos.reversed) {
      if (!gizmo.visible) continue;
      final hit = gizmo.hitTest(screenPoint);
      if (hit != null) return hit;
    }
    return null;
  }

  /// Starts dragging the gizmo handle under [screenPoint]; returns the hit
  /// (null when no handle is under the pointer).
  GizmoHit? beginGizmoDrag(Offset screenPoint) {
    final hit = hitGizmo(screenPoint);
    if (hit == null) return null;
    _activeGizmo = hit.gizmo;
    hit.gizmo.beginDrag(hit.axis, screenPoint);
    return hit;
  }

  /// Advances the active gizmo drag to [screenPoint].
  void updateGizmoDrag(Offset screenPoint) {
    _activeGizmo?.updateDrag(screenPoint);
  }

  /// Ends the active gizmo drag.
  void endGizmoDrag() {
    _activeGizmo?.endDrag();
    _activeGizmo = null;
  }

  /// Keeps every gizmo at its constant screen size for the current camera.
  void _updateGizmos() {
    if (_gizmos.isEmpty) return;
    final camera = _renderCamera;
    final size = _viewportSize;
    if (camera == null || size.isEmpty) return;
    final pixelScale = _screenPixelScale();
    final cameraPosition = camera.position;
    for (final gizmo in _gizmos) {
      gizmo.followTarget();
      final distance = (gizmo.anchor - cameraPosition).length;
      gizmo.applyScreenScale(
        gizmo.style.length * pixelScale * math.max(distance, 1e-3),
      );
    }
  }

  /// Adds [node] to the scene and returns it.
  T add<T extends SceneNode>(T node) {
    node.attachToHost(this);
    return node;
  }

  /// Removes and disposes [node].
  void remove(SceneNode node) => node.remove();

  /// The node with [id], or null. Document objects resolve to their
  /// `ModelNode` wrappers too.
  SceneNode? byId(String id) => _byId[id] ?? _documentNodes[id];

  /// Every attached node of type [T] (document `ModelNode`s included).
  /// Results are cached until the registry changes, so per-frame callers do
  /// not allocate a set/list on every query.
  Iterable<T> nodesOfType<T extends SceneNode>() {
    final cached = _typeCache[T];
    if (cached != null) return cached as Iterable<T>;
    final seen = <String>{};
    final result = <T>[];
    for (final node in _byId.values) {
      if (seen.add(node.id) && node is T) result.add(node);
    }
    for (final node in _documentNodes.values) {
      if (seen.add(node.id) && node is T) result.add(node as T);
    }
    _typeCache[T] = result;
    return result;
  }

  @override
  void onNodeAttached(SceneNode node) {
    // A feature's async build may attach nodes after the controller was
    // disposed (scene switch); the frame must not abort on it.
    if (_disposed) return;
    _byId[node.id] = node;
    _invalidateRegistry();
    _bumpVisual();
    if (node.parent == null && !_roots.contains(node)) {
      _roots.add(node);
    }
    if (node is SkyboxNode) _skyboxNode = node;
    if (node.tickable) _tickables.add(node);
    if (node is LineNode) _linesDirty = true;
    _markBillboardsDirty(node);
    if (node is LightNode) {
      node.applyShadowSettings(
        shadows: _settings.shadows,
        cascades: _settings.shadowCascades,
        distance: _settings.shadowDistance,
      );
    }
    final scene = _scene;
    if (scene != null) {
      node.syncToEngine();
      if (node.parent == null && !identical(node, cameraNode)) {
        scene.add(node.engine.raw);
      }
      if (node is LightNode) _applyLightBudget();
      scheduleWarmUp();
    }
    if (!_isWireframeNode(node) &&
        (node.hasWireframe || _wireframeStyle != null)) {
      _refreshNodeWireframe(node);
    }
    notifyListeners();
  }

  @override
  void onNodeDetached(SceneNode node) {
    if (_disposed) return;
    _byId.remove(node.id);
    _roots.remove(node);
    _invalidateRegistry();
    _bumpVisual();
    if (identical(_skyboxNode, node)) _skyboxNode = null;
    if (node.tickable) _tickables.remove(node);
    if (node is LineNode) _linesDirty = true;
    _markBillboardsDirty(node);
    _dropNodeWireframe(node);
    // Only the subtree root is mounted directly under the render scene;
    // descendants stay attached to their parent's engine node. Detaching
    // every descendant here would desync the engine mirror from the API
    // tree (the parent keeps the child in `children`) and the next
    // `unlinkChild` would throw «Child is not attached to this node».
    if (_scene != null &&
        node.parent == null &&
        node.engine.raw.parent != null) {
      node.engine.raw.detach();
    }
    notifyListeners();
  }

  bool _batchingNodeNotifications = false;
  bool _nodeNotificationPending = false;

  void _syncNodeChange(SceneNode node) {
    _markBillboardsDirty(node);
    if (!_isWireframeNode(node) && node is LineNode) _linesDirty = true;
    if (_scene != null) {
      node.syncToEngine();
      if (node is LightNode) _applyLightBudget();
    }
    if (!_isWireframeNode(node) &&
        (node.hasWireframe || _wireframeStyle != null)) {
      _refreshNodeWireframe(node);
    }
  }

  @override
  void onNodeChanged(SceneNode node) {
    if (_disposed) return;
    _syncNodeChange(node);
    if (_batchingNodeNotifications) {
      _nodeNotificationPending = true;
      return;
    }
    notifyListeners();
  }

  @override
  void onNodeStructureChanged(SceneNode node) {
    if (_disposed) return;
    _invalidateRegistry();
    _bumpVisual();
    _syncNodeChange(node);
    if (_batchingNodeNotifications) {
      _nodeNotificationPending = true;
      return;
    }
    notifyListeners();
  }

  @override
  void onNodeDisposed(SceneNode node) {
    if (_disposed) return;
    _byId.remove(node.id);
    _roots.remove(node);
    _invalidateRegistry();
    _bumpVisual();
    if (identical(_skyboxNode, node)) _skyboxNode = null;
    if (node.tickable) _tickables.remove(node);
    if (node is LineNode) _linesDirty = true;
    _markBillboardsDirty(node);
    _dropNodeWireframe(node);
    notifyListeners();
  }

  // ── document ─────────────────────────────────────────────────────────

  /// Adds [object] to the current document and the scene.
  ModelNode addObject(ModelObject object) {
    final model = _model;
    if (model == null) {
      throw StateError(
        'Документ не загружен: сначала вызовите loadModel/loadModelData.',
      );
    }
    model.objects.add(object);
    rebuild();
    return _documentNodes[object.id] ?? ModelNode(this, model, object);
  }

  /// Removes [object] from the document and the scene (cascading CSG
  /// operands are pruned).
  void removeObject(ModelObject object) {
    final model = _model;
    if (model == null) return;
    model.objects.remove(object);
    model.pruneCsgNodes();
    rebuild();
  }

  /// The live node of a document object, or null.
  ModelNode? objectNode(String objectId) {
    final model = _model;
    if (model == null) return null;
    final registered = _documentNodes[objectId];
    if (registered != null) return registered;
    final object = model.objectById(objectId);
    return object == null ? null : ModelNode(this, model, object);
  }

  /// Adds a markup meta-object to the document.
  ModelMeta? addMeta(ModelMeta meta) {
    final model = _model;
    if (model == null) return null;
    model.metas.add(meta);
    rebuild();
    return meta;
  }

  /// Removes a markup meta-object from the document.
  void removeMeta(ModelMeta meta) {
    final model = _model;
    if (model == null) return;
    model.metas.remove(meta);
    rebuild();
  }

  /// Adds a document light source.
  ModelLight? addDocumentLight(ModelLight light) {
    final model = _model;
    if (model == null) return null;
    model.lighting.lights.add(light);
    rebuild();
    return light;
  }

  /// Removes a document light source.
  void removeDocumentLight(ModelLight light) {
    final model = _model;
    if (model == null) return;
    model.lighting.lights.remove(light);
    rebuild();
  }

  /// Adds an object group to the document.
  ModelGroup? addGroup(ModelGroup group) {
    final model = _model;
    if (model == null) return null;
    model.groups.add(group);
    rebuild();
    return group;
  }

  /// Removes an object group from the document.
  void removeGroup(ModelGroup group) {
    final model = _model;
    if (model == null) return;
    model.groups.remove(group);
    model.pruneGroupMembers();
    rebuild();
  }

  // ── lighting ─────────────────────────────────────────────────────────

  final List<LightNode> _documentLights = [];

  /// The signature of the lighting config applied last (see [applyLighting]).
  String? _appliedLightingSignature;

  /// Builds the scene light from the document's `ModelLighting`: the authored
  /// sources, or the default engine rig (key sun + camera lamp) when the
  /// document has none. Replaces the light built by a previous call; lights
  /// added by the application are not touched. Idempotent: a call with the
  /// same document config while the lights are built is a no-op (the editor
  /// calls it on every scene revision).
  void applyLighting() {
    final model = _model;
    if (model == null) return;
    final signature = _lightingSignature(model.lighting);
    if (signature == _appliedLightingSignature && _documentLights.isNotEmpty) {
      return;
    }
    clearLighting();
    _appliedLightingSignature = signature;
    final cfg = model.lighting;
    if (!cfg.isDefault) {
      _environmentIntensity = cfg.ambient;
    }
    if (cfg.lights.isEmpty) {
      _documentLights.add(add(LightNode.defaultSun(castsShadow: true)));
      final lamp = LightNode.defaultCameraLamp();
      cameraNode.add(lamp);
      _documentLights.add(lamp);
    } else {
      for (final light in cfg.lights) {
        _documentLights.add(add(_lightFromDocument(light, model)));
      }
    }
    _applySettingsToScene();
    notifyListeners();
  }

  /// Removes the light built by [applyLighting].
  void clearLighting() {
    _appliedLightingSignature = null;
    if (_documentLights.isEmpty) return;
    final lights = List.of(_documentLights);
    _documentLights.clear();
    for (final light in lights) {
      light.remove();
    }
    notifyListeners();
  }

  LightNode _lightFromDocument(ModelLight light, ModelData model) {
    final anchor = chunkWorld(light.x, light.z, model.size.w, model.size.l);
    final color = _srgbToLinear(light.r, light.g, light.b);
    final name = light.name.isEmpty ? 'light:${light.id}' : light.name;
    if (light.isPoint) {
      final node = LightNode.pointLinear(
        id: 'light_${light.id}',
        name: name,
        color: color,
        intensity: light.intensity,
        range: light.range,
      );
      node.position = vm.Vector3(anchor.x, light.y, anchor.z);
      return node;
    }
    final node = LightNode.directionalLinear(
      id: 'light_${light.id}',
      name: name,
      color: color,
      direction: vm.Vector3(light.dirX, light.dirY, light.dirZ),
      intensity: light.intensity,
      castsShadow: true,
    );
    node.position = vm.Vector3(anchor.x, light.y, anchor.z);
    return node;
  }

  void _applyLightSettings() {
    for (final node in nodesOfType<LightNode>()) {
      node.applyShadowSettings(
        shadows: _settings.shadows,
        cascades: _settings.shadowCascades,
        distance: _settings.shadowDistance,
      );
    }
    _applyLightBudget();
  }

  void _applyLightBudget() {
    final points = [
      for (final node in nodesOfType<LightNode>())
        if (node.isPoint) node,
    ];
    final selected = LightNode.selectForBudget(
      points,
      _settings.maxPointLights,
    ).toSet();
    for (final node in points) {
      node.setBudgetEnabled(selected.contains(node));
    }
  }

  // ── render scene ─────────────────────────────────────────────────────

  fs.Scene? _scene;
  fs.NodeCamera? _renderCamera;

  /// The compiled render scene, or null before the first viewport attaches.
  /// Plumbing only.
  @internal
  fs.Scene? get renderScene => _scene;

  /// The compiled camera bound to [cameraNode], or null. Plumbing only.
  @internal
  fs.Camera? get renderCamera => _renderCamera;

  ModelRenderer? _renderer;

  /// The glTF store of the open project (listened to for import completion).
  GltfAssetStore? _gltfAssets;

  bool _disposed = false;

  bool _contentReadyScheduled = false;

  void _onContentReady() {
    if (_disposed) return;
    // Texture-ready callbacks fire once per unique key; coalesce all keys
    // that settle together into a single rebuild instead of rebuilding the
    // whole scene per texture.
    if (_contentReadyScheduled) return;
    _contentReadyScheduled = true;
    scheduleMicrotask(() {
      _contentReadyScheduled = false;
      if (!_disposed) rebuild();
    });
  }

  void _onGltfAssetsChanged() {
    if (_disposed) return;
    rebuild();
  }

  /// Caches the fitted footprint of a loaded gltf instance on its document
  /// object ([ModelObject.gltfBounds]), so the fuchsia placeholder and the
  /// footprint proxy survive a later catalog deletion.
  void _onGltfFootprint(String modelId, String objId, List<double> bounds) {
    final model = _model;
    if (model == null || model.id != modelId) return;
    final object = model.objectById(objId);
    if (object == null) return;
    object.gltfBounds = List<double>.from(bounds);
  }

  /// The document renderer (objects of the current `model_v1`), or null
  /// before the render scene exists. Plumbing only.
  @internal
  ModelRenderer? get renderer => _renderer;

  /// The live wrapper node of a loaded glTF object, or null. Plumbing.
  @internal
  EngineNode? liveNode(String objectId) {
    final node = _renderer?.gltfWrappers[objectId];
    return node == null ? null : EngineNode.wrap(node);
  }

  /// Drops the fork render scene and the renderer together with their
  /// bindings to the old resource manager: the renderer captures the
  /// manager's `TextureCache`/glTF store at creation, so after a project
  /// [open] it must be rebuilt from the new source. Called on every open and
  /// on dispose.
  void _releaseRenderScene() {
    _gltfAssets?.removeListener(_onGltfAssetsChanged);
    _gltfAssets = null;
    _renderer?.onTextureReady = null;
    _renderer?.onGltfFootprint = null;
    final scene = _scene;
    if (scene != null) {
      scene.removeAll();
      scene.dispose();
    }
    _scene = null;
    _renderCamera = null;
    _renderer = null;
  }

  /// Test seam: binds [renderer] as if [ensureRenderScene] had created it, so
  /// headless tests can assert that a project [open] drops the renderer
  /// captured for the previous source.
  @visibleForTesting
  void debugBindRenderer(ModelRenderer renderer) {
    _renderer = renderer;
  }

  /// Creates (once) the fork render scene, mounts every root node, the
  /// document root and binds the camera. Requires a rendering device;
  /// headless tests never call it.
  @internal
  fs.Scene ensureRenderScene() {
    final existing = _scene;
    if (existing != null) return existing;
    final scene = fs.Scene();
    _scene = scene;
    _applySettingsToScene();
    _rebuildRenderCamera();
    scene.add(cameraNode.engine.raw);
    _syncSubtree(cameraNode);

    final manager = _resources?.manager;
    final renderer = ModelRenderer(
      manager?.textures ?? TextureCache(),
      gltfAssets: manager?.gltfAssets ?? GltfAssetStore(),
      mergeStatic: mergeStatic,
    );
    if (manager != null) {
      renderer.modelCatalog = (id) => manager.models[id];
      renderer.gltfCatalog = manager.gltfEntry;
      renderer.gltfCatalogReady = () => manager.gltfCatalogReady;
      _gltfAssets = manager.gltfAssets;
      _gltfAssets!.addListener(_onGltfAssetsChanged);
    }
    renderer.onTextureReady = _onContentReady;
    renderer.onGltfFootprint = _onGltfFootprint;
    _renderer = renderer;
    scene.add(renderer.root);

    for (final node in _roots) {
      if (identical(node, cameraNode)) {
        continue;
      }
      _syncSubtree(node);
      scene.add(node.engine.raw);
    }
    if (_model != null) renderer.rebuild(_model!);
    _applyLightSettings();
    _updateScreenSpaceLines();
    scheduleWarmUp();
    return scene;
  }

  /// Syncs a node and its whole subtree to the render side: children attached
  /// before the render scene existed must build their engine content now.
  void _syncSubtree(SceneNode node) {
    node.syncToEngine();
    for (final child in node.children) {
      _syncSubtree(child);
    }
  }

  /// Rebuilds or updates the fork camera from the active camera controller.
  /// The fork camera/projection pair is reused when possible: only the
  /// projection fields change when the lens changes, and a new `NodeCamera`
  /// is created only when there is none yet (scene creation / project swap).
  void _rebuildRenderCamera() {
    final scene = _scene;
    if (scene == null) return;
    final projection = _camera.projection;
    _appliedFov = projection.fovY;
    _appliedNear = projection.near;
    _appliedFar = projection.far;
    final existing = _renderCamera;
    if (existing != null) {
      final p = existing.projection;
      if (p is fs.PerspectiveProjection &&
          identical(existing.node, cameraNode.engine.raw)) {
        if (p.fovRadiansY != projection.fovY ||
            p.near != projection.near ||
            p.far != projection.far) {
          p
            ..fovRadiansY = projection.fovY
            ..near = projection.near
            ..far = projection.far;
          _cameraRevision++;
          _linesDirty = true;
        }
        return;
      }
    }
    final camera = fs.NodeCamera(
      cameraNode.engine.raw,
      fs.PerspectiveProjection(
        fovRadiansY: projection.fovY,
        near: projection.near,
        far: projection.far,
      ),
    );
    _renderCamera = camera;
    scene.camera = camera;
    _cameraRevision++;
    _linesDirty = true;
  }

  // ── camera and viewport ──────────────────────────────────────────────

  CameraController _camera = MatrixCameraController();

  /// The active camera controller.
  CameraController get camera => _camera;
  set camera(CameraController value) {
    if (identical(_camera, value)) return;
    final old = _camera;
    old.removeListener(_onCameraChanged);
    _camera = value;
    _camera.addListener(_onCameraChanged);
    _appliedCameraMatrix = null;
    _appliedFov = null;
    _appliedNear = null;
    _appliedFar = null;
    _billboardDirty = true;
    _applyCamera();
    _rebuildRenderCamera();
    old.dispose();
    notifyListeners();
  }

  double? _appliedFov;
  double? _appliedNear;
  double? _appliedFar;

  void _onCameraChanged() {
    // Pose updates are read live by the renderer: do not rebuild the viewport
    // widget or the UI shell on every camera event. Explicit camera swaps and
    // projection (lens) changes still notify listeners.
    final projection = _camera.projection;
    final lensChanged = _appliedFov != projection.fovY ||
        _appliedNear != projection.near ||
        _appliedFar != projection.far;
    _applyCamera();
    _rebuildRenderCamera();
    if (lensChanged) notifyListeners();
  }

  /// The pose matrix of a built-in camera controller, or null for a custom
  /// implementation that does not expose one. Plumbing-only helper shared with
  /// the viewport's per-view camera.
  @internal
  static vm.Matrix4? cameraControllerMatrix(CameraController camera) {
    if (camera is MatrixCameraController) return camera.matrix;
    if (camera is FlyCameraController) return camera.matrix;
    if (camera is FirstPersonCameraController) return camera.matrix;
    if (camera is OrbitCameraController) return camera.matrix;
    return null;
  }

  vm.Matrix4? _appliedCameraMatrix;
  int _cameraRevision = 0;

  /// Bumped whenever the camera pose actually changed. Plumbing for per-frame
  /// passes that can be skipped while the camera is still.
  @internal
  int get cameraRevision => _cameraRevision;

  void _applyCamera() {
    final matrix = cameraControllerMatrix(_camera);
    if (matrix == null) return;
    final applied = _appliedCameraMatrix;
    if (applied != null && _sameMatrix(applied, matrix)) return;
    _appliedCameraMatrix = matrix.clone();
    _cameraRevision++;
    // Silent write: the camera node is an internal mirror; notifying the
    // controller/node listeners on every pose change is what used to rebuild
    // the viewport and the UI shell every frame.
    cameraNode.engine.transform = matrix.clone();
  }

  static bool _sameMatrix(vm.Matrix4 a, vm.Matrix4 b) {
    final as = a.storage;
    final bs = b.storage;
    for (var i = 0; i < 16; i++) {
      if (as[i] != bs[i]) return false;
    }
    return true;
  }

  Size _viewportSize = Size.zero;
  double _pixelRatio = 1.0;

  /// The last reported viewport size.
  Size get viewportSize => _viewportSize;

  /// The last reported viewport pixel ratio.
  double get pixelRatio => _pixelRatio;

  /// Reports the viewport geometry (called by the viewport widget).
  @internal
  void setViewport(Size size, double pixelRatio) {
    _viewportSize = size;
    _pixelRatio = pixelRatio;
  }

  // ── picture settings ─────────────────────────────────────────────────

  QualitySettings _settings = const QualitySettings();
  QualityController? _quality;
  SceneFog? _fog;
  double _environmentIntensity = 1.0;

  /// The current picture-quality settings (the source of truth for shadows
  /// and SSAO; the document's `ModelLighting` is only an art hint).
  QualitySettings get settings => _settings;

  /// The attached quality controller, or null.
  QualityController? get quality => _quality;

  /// Attaches a quality controller (called by `QualityController.attach`).
  @internal
  set quality(QualityController? value) => _quality = value;

  /// Applies [settings] to the scene (and to the renderer when it exists).
  void applySettings(QualitySettings settings) {
    _settings = settings;
    _applySettingsToScene();
    notifyListeners();
    scheduleWarmUp();
  }

  /// Toggles shadows through [QualitySettings] (the document is not touched).
  void setShadows(bool enabled) {
    if (_settings.shadows == enabled) return;
    applySettings(_settings.copyWith(shadows: enabled));
  }

  /// Toggles SSAO through [QualitySettings].
  void setSsao(bool enabled) {
    if (_settings.ssao == enabled) return;
    applySettings(_settings.copyWith(ssao: enabled));
  }

  /// Sets the number of shadow cascades.
  void setShadowCascades(int count) {
    if (_settings.shadowCascades == count) return;
    applySettings(_settings.copyWith(shadowCascades: count));
  }

  /// Sets the shadow distance.
  void setShadowDistance(double distance) {
    if (_settings.shadowDistance == distance) return;
    applySettings(_settings.copyWith(shadowDistance: distance));
  }

  /// Sets the render scale.
  void setRenderScale(double scale, {FilterQuality? filterQuality}) {
    if (_settings.renderScale == scale &&
        (filterQuality == null || _settings.filterQuality == filterQuality)) {
      return;
    }
    applySettings(
      _settings.copyWith(renderScale: scale, filterQuality: filterQuality),
    );
  }

  /// Sets the anti-aliasing mode.
  void setAntiAliasing(SceneAntiAliasing mode) {
    if (_settings.antiAliasing == mode) return;
    applySettings(_settings.copyWith(antiAliasing: mode));
  }

  /// Sets the environment (IBL) intensity.
  void setEnvironmentIntensity(double value) {
    if (_environmentIntensity == value) return;
    _environmentIntensity = value;
    _applySettingsToScene();
    notifyListeners();
    scheduleWarmUp();
  }

  /// Sets the distance fog (null disables it).
  void setFog(SceneFog? fog) {
    final current = _fog;
    if (fog == null ? current == null : _sameFog(current, fog)) return;
    _fog = fog;
    _applySettingsToScene();
    notifyListeners();
    scheduleWarmUp();
  }

  static bool _sameFog(SceneFog? a, SceneFog b) =>
      a != null &&
      a.color == b.color &&
      a.start == b.start &&
      a.end == b.end &&
      a.minOpacity == b.minOpacity &&
      a.maxOpacity == b.maxOpacity;

  /// The render scale of the current settings.
  double get renderScale => _settings.renderScale;

  /// The anti-aliasing that actually runs (resolved against the backend when
  /// the render scene exists).
  SceneAntiAliasing get effectiveAntiAliasing {
    final scene = _scene;
    if (scene != null) {
      return switch (scene.effectiveAntiAliasingMode) {
        fs.AntiAliasingMode.none => SceneAntiAliasing.none,
        fs.AntiAliasingMode.msaa => SceneAntiAliasing.msaa,
        fs.AntiAliasingMode.fxaa => SceneAntiAliasing.fxaa,
        fs.AntiAliasingMode.auto => SceneAntiAliasing.auto,
        _ => SceneAntiAliasing.auto,
      };
    }
    return _settings.antiAliasing;
  }

  /// The configured shadow cascade count.
  int? get shadowCascades => _settings.shadowCascades;

  /// The configured shadow distance.
  double? get shadowDistance => _settings.shadowDistance;

  /// The environment (IBL) intensity.
  double get environmentIntensity => _environmentIntensity;

  /// The distance fog, or null.
  SceneFog? get fog => _fog;

  void _applySettingsToScene() {
    _applyLightSettings();
    final scene = _scene;
    if (scene == null) return;
    scene.renderScale = _settings.renderScale;
    scene.filterQuality = _settings.filterQuality;
    scene.antiAliasingMode = switch (_settings.antiAliasing) {
      SceneAntiAliasing.none => fs.AntiAliasingMode.none,
      SceneAntiAliasing.msaa => fs.AntiAliasingMode.msaa,
      SceneAntiAliasing.fxaa => fs.AntiAliasingMode.fxaa,
      SceneAntiAliasing.auto => fs.AntiAliasingMode.auto,
    };
    scene.ambientOcclusion.enabled = _settings.ssao;
    scene.environmentIntensity = _environmentIntensity;
    final fog = _fog;
    final renderFog = scene.fog;
    if (fog == null) {
      renderFog.enabled = false;
    } else {
      renderFog
        ..enabled = true
        ..mode = fs.FogMode.linear
        ..color = vm.Vector3(
          math.pow(fog.color.r, 2.2).toDouble(),
          math.pow(fog.color.g, 2.2).toDouble(),
          math.pow(fog.color.b, 2.2).toDouble(),
        )
        ..start = fog.start
        ..end = fog.end
        ..minOpacity = fog.minOpacity
        ..maxOpacity = fog.maxOpacity
        ..skyColorInfluence = 0.0
        ..cutoffDistance = 0.0
        ..heightFalloff = 0.0
        ..sunInScatter = 0.0;
    }
  }

  // ── picking and projection ───────────────────────────────────────────

  /// The world ray from the camera through a viewport point.
  vm.Ray screenPointToRay(Offset screenPoint) {
    final size = _viewportSize;
    final cameraWorld = cameraNode.globalTransform;
    final origin = cameraWorld.getTranslation();
    if (size.width <= 0 || size.height <= 0) {
      return vm.Ray.originDirection(origin, _camera.forwardH);
    }
    final aspect = size.width / size.height;
    final ndcX = 2 * screenPoint.dx / size.width - 1;
    final ndcY = 1 - 2 * screenPoint.dy / size.height;
    final tanHalf = math.tan(_camera.projection.fovY / 2);
    // Camera-local direction (local +Z is the view direction), rotated into
    // the world by the camera's pose. `globalTransform` IS the pose — using
    // its inverse here mirrors the ray for every orientation whose rotation
    // is not self-inverse (yaw ≠ 0/π), so clicks miss after the camera turns.
    final direction = vm.Vector3(ndcX * tanHalf * aspect, ndcY * tanHalf, 1);
    cameraWorld.rotate3(direction);
    if (direction.length2 > 1e-18) direction.normalize();
    return vm.Ray.originDirection(origin, direction);
  }

  /// Projects a world point to viewport coordinates, or null when it is
  /// behind the camera.
  Offset? worldToScreen(vm.Vector3 worldPoint) {
    final size = _viewportSize;
    if (size.width <= 0 || size.height <= 0) return null;
    final view = cameraNode.globalTransform.clone()..invert();
    final local = view.transform3(worldPoint.clone());
    if (local.z <= _camera.projection.near) return null;
    final aspect = size.width / size.height;
    final tanHalf = math.tan(_camera.projection.fovY / 2);
    final ndcX = local.x / (local.z * tanHalf * aspect);
    final ndcY = local.y / (local.z * tanHalf);
    return Offset((ndcX + 1) / 2 * size.width, (1 - ndcY) / 2 * size.height);
  }

  /// The viewport rectangle covering world-space [worldBounds], or null when
  /// any corner is behind the camera.
  Rect? screenRect(vm.Aabb3 worldBounds) {
    var minX = double.infinity, minY = double.infinity;
    var maxX = double.negativeInfinity, maxY = double.negativeInfinity;
    for (var i = 0; i < 8; i++) {
      final corner = vm.Vector3(
        (i & 1) == 0 ? worldBounds.min.x : worldBounds.max.x,
        (i & 2) == 0 ? worldBounds.min.y : worldBounds.max.y,
        (i & 4) == 0 ? worldBounds.min.z : worldBounds.max.z,
      );
      final screen = worldToScreen(corner);
      if (screen == null) return null;
      if (screen.dx < minX) minX = screen.dx;
      if (screen.dy < minY) minY = screen.dy;
      if (screen.dx > maxX) maxX = screen.dx;
      if (screen.dy > maxY) maxY = screen.dy;
    }
    return Rect.fromLTRB(minX, minY, maxX, maxY);
  }

  /// Casts a ray through a viewport point and returns the nearest hit.
  SceneHit? raycast(
    Offset screenPoint, {
    RaycastOptions options = const RaycastOptions(),
  }) => raycastRay(screenPointToRay(screenPoint), options: options);

  /// Casts a world [ray] and returns the nearest hit.
  SceneHit? raycastRay(
    vm.Ray ray, {
    RaycastOptions options = const RaycastOptions(),
  }) {
    final hits = raycastAll(ray, options: options);
    return hits.isEmpty ? null : hits.first;
  }

  /// Casts a world [ray] and returns every hit, nearest first.
  List<SceneHit> raycastAll(
    vm.Ray ray, {
    RaycastOptions options = const RaycastOptions(),
  }) {
    final hits = <SceneHit>[];
    for (final node in _pickableNodes()) {
      if (!options.includeInvisible && !node.visible) continue;
      if (options.skipNodeIds.contains(node.id)) continue;
      if (options.where != null && !options.where!(node)) continue;
      final parts = node.pickParts;
      if (parts.isEmpty) continue;

      final world = node.globalTransform;
      final inverse = world.clone()..invert();
      final localOrigin = inverse.transform3(ray.origin.clone());
      final localDirection = inverse.rotate3(ray.direction.clone());
      if (localDirection.length2 > 1e-18) localDirection.normalize();

      for (final part in parts) {
        final hit = intersectGeometry(
          part.geometry,
          localOrigin,
          localDirection,
          side: options.respectCulling ? part.side : 'double',
        );
        if (hit == null) continue;
        final worldPoint = world.transform3(hit.point.clone());
        final worldNormal = world.rotate3(hit.normal.clone());
        if (worldNormal.length2 > 1e-18) worldNormal.normalize();
        final faceKey = part.faceKey;
        hits.add(
          SceneHit(
            node: node,
            face: faceKey == null
                ? null
                : FaceRef(
                    key: faceKey,
                    node: node,
                    material: node is ModelNode
                        ? node.object.faces[faceKey]
                        : null,
                  ),
            distance: (worldPoint - ray.origin).length,
            worldPoint: worldPoint,
            localPoint: hit.point,
            worldNormal: worldNormal,
          ),
        );
      }
    }
    hits.sort((a, b) => a.distance.compareTo(b.distance));
    return hits;
  }

  /// Every node that takes part in picking: attached API nodes plus the
  /// document-object wrappers (deduplicated by identity).
  Iterable<SceneNode> _pickableNodes() => nodesOfType<SceneNode>();

  /// The nearest node whose projected bounds center is within [maxDistance]
  /// viewport pixels of [screenPoint].
  SceneNode? nearestNode(Offset screenPoint, {double maxDistance = 140}) {
    SceneNode? best;
    var bestDistance = maxDistance;
    for (final node in _pickableNodes()) {
      if (!node.visible) continue;
      if (node is ModelNode && node.isCsgOperand) continue;
      final bounds = node.worldBounds;
      if (bounds == null) continue;
      final screen = worldToScreen(bounds.center);
      if (screen == null) continue;
      final distance = (screen - screenPoint).distance;
      if (distance < bestDistance) {
        bestDistance = distance;
        best = node;
      }
    }
    return best;
  }

  // ── dynamics and sky ─────────────────────────────────────────────────

  DynamicNodes? _dynamics;

  /// The dynamic-object registry (spawn/despawn/sync with lifetimes).
  DynamicNodes get dynamics => _dynamics ??= DynamicNodes(this);

  /// The active sky node, or null when the scene has none.
  SkyboxNode? get skybox => _skyboxNode;

  // ── levels ───────────────────────────────────────────────────────────

  LevelNode? _level;

  /// The mounted level, or null.
  LevelNode? get level => _level;

  /// Loads a level from [model]: preloads the resource closure, bakes the
  /// geometry and reports progress/errors through [status]. Never throws.
  ///
  /// [baker] is a plumbing seam for headless tests.
  Future<LevelLoadResult> loadLevel(
    ConstructionModel model, {
    List<LevelExtraResource> extraResources = const [],
    LevelBakeOptions? options,
    @internal LevelBaker? baker,
  }) async {
    final manager = _manager;
    if (manager == null) {
      return const LevelLoadResult(
        baked: null,
        errors: [
          SceneLoadError(resource: 'уровень', reason: 'проект не открыт'),
        ],
        elapsed: Duration.zero,
      );
    }
    final bakeOptions = options ?? const LevelBakeOptions();
    final hook = bakeOptions.onMaterial;
    final loader = LevelLoader(
      resources: manager,
      model: model,
      extraResources: extraResources,
      collectStats: bakeOptions.collectStats,
      baker: baker,
      onEvent: _onLevelEvent,
      onMaterial: hook == null
          ? null
          : (material, {required sprite, required tags}) {
              hook(
                SceneMaterial.fromEngine(material),
                sprite: sprite,
                tags: tags.toList(),
              );
            },
    );
    _setStatus(SceneLoadPhase.project, 0, 'Уровень');
    return loader.load();
  }

  /// Mounts a baked level, replacing the previous one. [offset] places the
  /// level in world space (the centered engine frame → game frame).
  LevelNode mountLevel(LevelBakeResult baked, {vm.Matrix4? offset}) {
    unmountLevel();
    final node = LevelNode(result: baked);
    if (offset != null) {
      node.engine.raw.localTransform = offset;
    }
    _level = add(node);
    return _level!;
  }

  /// Removes the mounted level; the baked result stays reusable.
  void unmountLevel() {
    final node = _level;
    if (node == null) return;
    _level = null;
    node.remove();
    notifyListeners();
  }

  void _onLevelEvent(LevelLoadEvent event) {
    // An async load may finish after the controller was disposed (scene
    // switch); touching a disposed ChangeNotifier would abort the frame.
    if (_disposed) return;
    switch (event.kind) {
      case LevelLoadEventKind.started:
        _setStatus(SceneLoadPhase.project, 0, 'Уровень');
      case LevelLoadEventKind.progress:
        _setStatus(
          event.phase ?? SceneLoadPhase.resources,
          event.fraction,
          event.label,
        );
      case LevelLoadEventKind.finished:
        final result = event.result;
        if (result == null) return;
        _status = SceneLoadStatus(
          phase: result.baked != null
              ? SceneLoadPhase.ready
              : SceneLoadPhase.error,
          fraction: 1,
          label: result.baked != null ? 'Готово' : 'Ошибка уровня',
          errors: result.errors,
        );
        _bumpVisual();
        notifyListeners();
    }
  }

  // ── pipeline warm-up ─────────────────────────────────────────────────

  bool _warmingUp = false;
  bool _warmUpScheduled = false;
  bool _warmUpAgain = false;
  final Map<CameraController, fs.Camera> _warmUpCameras = {};

  void _onShaderLibraryChanged() => scheduleWarmUp();

  /// Schedules a coalesced background warm-up of the current render scene.
  /// No-op before the render scene exists or when [autoWarmUp] is off.
  void scheduleWarmUp({bool allShadingTiers = true}) {
    if (_disposed || !autoWarmUp || _scene == null || _renderCamera == null) {
      return;
    }
    if (_warmUpScheduled || _warmingUp) {
      _warmUpAgain = true;
      return;
    }
    _warmUpScheduled = true;
    scheduleMicrotask(() {
      _warmUpScheduled = false;
      if (_disposed || !autoWarmUp || _scene == null) return;
      unawaited(warmUp(allShadingTiers: allShadingTiers));
    });
  }

  /// Compiles pipelines and uploads GPU resources for the current scene and
  /// views by rendering tiny offscreen frames (see `Scene.warmUp`), sliced
  /// with [sliceBudget] so the UI keeps responding.
  ///
  /// [views] defaults to the viewport's automatic views (main plus overlay/top
  /// service views when the scene has content on those layers). [extraNodes]
  /// are engine nodes to compile for without adding them to the scene.
  Future<void> warmUp({
    List<SceneViewSpec>? views,
    bool includeOffscreen = false,
    Duration? sliceBudget,
    bool allShadingTiers = false,
    List<SceneNode> extraNodes = const <SceneNode>[],
  }) async {
    final scene = _scene;
    final mainCamera = _renderCamera;
    if (_disposed || scene == null || mainCamera == null) return;
    if (_warmingUp) {
      _warmUpAgain = true;
      return;
    }
    _warmingUp = true;
    final budget = sliceBudget ?? warmUpSliceBudget;
    try {
      do {
        _warmUpAgain = false;
        final activeScene = _scene;
        final activeCamera = _renderCamera;
        if (_disposed || activeScene == null || activeCamera == null) return;
        final specs = views ??
            <SceneViewSpec>[
              SceneViewSpec.main(),
              if (hasOverlayContent) SceneViewSpec.overlay(),
              if (hasTopContent) SceneViewSpec.top(),
            ];
        final activeCustom = <CameraController>{
          for (final spec in specs)
            if (spec.camera != null) spec.camera!,
        };
        _warmUpCameras.removeWhere(
          (controller, _) => !activeCustom.contains(controller),
        );
        final renderViews = <fs.RenderView>[
          for (final spec in specs)
            fs.RenderView(
              camera: spec.camera == null
                  ? activeCamera
                  : _warmUpCameras.putIfAbsent(
                      spec.camera!,
                      () => _WarmUpViewCamera(spec.camera!),
                    ),
              layerMask: spec.layerMask,
              order: spec.order,
            ),
        ];
        final extra = <fs.Node>[
          for (final node in extraNodes)
            if (!identical(node, cameraNode)) node.engine.raw,
        ];
        await activeScene.warmUp(
          renderViews,
          includeOffscreen: includeOffscreen,
          sliceBudget: budget,
          allShadingTiers: allShadingTiers,
          extraNodes: extra,
        );
      } while (_warmUpAgain && !_disposed && _scene != null);
    } catch (error, stack) {
      // Warm-up is best-effort: never abort the frame/application on a
      // pipeline/raster error (headless or unusual backends).
      debugPrint('Warm-up skipped: $error');
      assert(() {
        debugPrint('$stack');
        return true;
      }());
    } finally {
      _warmingUp = false;
    }
  }

  // ── frame ────────────────────────────────────────────────────────────

  final List<SceneFrameListener> _frameListeners = [];
  Duration _elapsed = Duration.zero;

  /// The total time since the first frame.
  Duration get elapsed => _elapsed;

  /// Advances the scene by [dt] seconds: camera, billboards, then the frame
  /// listeners in registration order.
  void update(double dt) {
    // A disposed controller may still be ticked for a frame or two by a
    // viewport that is being replaced (project switch): touching its nodes
    // would notify disposed listenables and abort the frame.
    if (_disposed) return;
    _elapsed += Duration(microseconds: (dt * 1000000).round());
    _camera.update(dt);
    _applyCamera();
    _updateScreenSpaceLines();
    _updateGizmos();
    if (_dynamics != null) {
      // Batch controller notifications produced by moving dynamic objects:
      // one listener pass per frame instead of one per object.
      _batchingNodeNotifications = true;
      try {
        _dynamics!.update(dt);
      } finally {
        _batchingNodeNotifications = false;
      }
      if (_nodeNotificationPending) {
        _nodeNotificationPending = false;
        notifyListeners();
      }
    }
    if (_tickables.isNotEmpty) {
      final tickables = List.of(_tickables);
      for (final node in tickables) {
        node.frameTick(_elapsed, dt);
      }
    }
    reorientBillboards();
    if (_frameListeners.isNotEmpty) {
      final listeners = List.of(_frameListeners);
      for (final listener in listeners) {
        listener(_elapsed, dt);
      }
    }
  }

  /// Registers a frame callback (called after the engine update).
  void addFrameListener(SceneFrameListener listener) =>
      _frameListeners.add(listener);

  /// Removes a frame callback.
  void removeFrameListener(SceneFrameListener listener) =>
      _frameListeners.remove(listener);

  /// Refreshes one screen-pixel line node for the current camera: the CPU
  /// backend expands it, the shader backend updates its pixel scale.
  /// Plumbing for `LineNode`.
  @internal
  void refreshScreenSpaceLine(LineNode node) {
    final size = _viewportSize;
    if (size.isEmpty || node.geometry.widthPx == null) return;
    if (lineWidthBackend == LineWidthBackend.shader) {
      node.geometry.setPixelScale(_screenPixelScale());
      return;
    }
    final camera = _renderCamera;
    if (camera == null) return;
    node.geometry.updateForCamera(
      camera.getViewTransform(size),
      camera.position,
      size,
    );
  }

  /// The world size of one screen pixel at distance 1 for the active camera.
  double _screenPixelScale() => fs.LineSegmentsGeometry.pixelScaleFor(
    fovY: _camera.projection.fovY,
    viewportHeight: _viewportSize.height,
  );

  int _lastLineCameraRevision = -1;
  Size _lastLineSize = Size.zero;
  LineWidthBackend? _lastLineBackend;
  bool _linesDirty = true;

  /// Per-frame upkeep of screen-pixel line widths: the shader backend only
  /// needs the current pixel scale, the CPU backend re-expands its ribbons.
  /// Skipped entirely while the camera, viewport, backend and line set are
  /// unchanged (the per-line geometry cache covers direct callers too).
  void _updateScreenSpaceLines() {
    final size = _viewportSize;
    if (size.isEmpty) return;
    final lines = nodesOfType<LineNode>();
    if (lines.isEmpty) return;
    final backend = lineWidthBackend;
    if (!_linesDirty &&
        backend == _lastLineBackend &&
        size == _lastLineSize &&
        _cameraRevision == _lastLineCameraRevision) {
      return;
    }
    if (backend == LineWidthBackend.shader) {
      _linesDirty = false;
      _lastLineBackend = backend;
      _lastLineSize = size;
      _lastLineCameraRevision = _cameraRevision;
      final scale = _screenPixelScale();
      for (final node in lines) {
        if (node.geometry.widthPx != null) {
          node.geometry.setPixelScale(scale);
        }
      }
      return;
    }
    final camera = _renderCamera;
    if (camera == null) return;
    _linesDirty = false;
    _lastLineBackend = backend;
    _lastLineSize = size;
    _lastLineCameraRevision = _cameraRevision;
    final viewProjection = camera.getViewTransform(size);
    final position = camera.position;
    for (final node in lines) {
      node.geometry.updateForCamera(viewProjection, position, size);
    }
  }

  /// Reorients every billboard sprite towards the active camera. Skipped
  /// entirely while the camera yaw is unchanged and no sprite/node changed
  /// (per-frame camera stillness must not rewrite every billboard matrix).
  void reorientBillboards() {
    final forward = _camera.forwardH;
    final yaw = screenParallelYaw(forward.x, forward.z);
    final yawChanged = yaw != _lastBillboardYaw;
    if (!yawChanged && !_billboardDirty) return;
    _billboardDirty = false;
    for (final node in nodesOfType<SpriteNode>()) {
      if (node.billboard) node.reorientBillboard(yaw);
    }
    for (final node in nodesOfType<SpriteFieldNode>()) {
      node.reorientBillboards(yaw);
    }
    for (final node in nodesOfType<BillboardBatchNode>()) {
      node.reorientBillboards(yaw);
    }
    // Document sprites and sprites nested in model instances (the renderer
    // owns their nodes).
    _renderer?.reorientBillboards(forward.x, forward.z);
    _level?.result.reorientBillboards(forward.x, forward.z);
    if (yawChanged) {
      _lastBillboardYaw = yaw;
      _refreshBillboardWireframes();
    }
  }

  double? _lastBillboardYaw;
  bool _billboardDirty = true;

  void _markBillboardsDirty(SceneNode node) {
    if (node is SpriteNode ||
        node is SpriteFieldNode ||
        node is BillboardBatchNode ||
        node is ModelNode ||
        node is LevelNode) {
      _billboardDirty = true;
    }
  }

  /// Refreshes the wireframes of billboard sprites when the camera turns
  /// (their world-space frames follow the live yaw).
  void _refreshBillboardWireframes() {
    for (final node in nodesOfType<ModelNode>()) {
      if (node.object.kind != 'sprite') continue;
      if (node.wireframe != null || _wireframeStyle != null) {
        _refreshNodeWireframe(node);
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _releaseRenderScene();
    _level = null;
    _gizmos.clear();
    _activeGizmo = null;
    for (final node in List.of(_roots)) {
      node.remove();
    }
    _documentLights.clear();
    _dynamics?.dispose();
    _dynamics = null;
    _warmUpCameras.clear();
    _frameListeners.clear();
    _camera.removeListener(_onCameraChanged);
    _camera.dispose();
    _shaders.dispose();
    super.dispose();
  }
}

/// Stable value signature of the document lighting config — the same
/// information as `ModelLighting.toJson().toString()` without building JSON
/// maps on every editor revision.
String _lightingSignature(ModelLighting cfg) {
  final sb = StringBuffer()
    ..write(cfg.ambient)
    ..write('|')
    ..write(cfg.gizmos)
    ..write('|')
    ..write(cfg.shadows)
    ..write('|')
    ..write(cfg.ssao);
  for (final l in cfg.lights) {
    sb
      ..write(';')
      ..write(l.id)
      ..write(',')
      ..write(l.kind)
      ..write(',')
      ..write(l.name)
      ..write(',')
      ..write(l.x)
      ..write(',')
      ..write(l.y)
      ..write(',')
      ..write(l.z)
      ..write(',')
      ..write(l.r)
      ..write(',')
      ..write(l.g)
      ..write(',')
      ..write(l.b)
      ..write(',')
      ..write(l.intensity)
      ..write(',')
      ..write(l.range)
      ..write(',')
      ..write(l.dirX)
      ..write(',')
      ..write(l.dirY)
      ..write(',')
      ..write(l.dirZ);
  }
  return sb.toString();
}

/// A fork camera backed by an engine [CameraController] for warm-up views
/// with a custom camera (mirrors the viewport's per-view camera wrapper).
class _WarmUpViewCamera extends fs.Camera {
  _WarmUpViewCamera(this._controller)
      : _projection = _WarmUpViewProjection(_controller);

  final CameraController _controller;
  final _WarmUpViewProjection _projection;

  vm.Matrix4 get _matrix =>
      SceneController.cameraControllerMatrix(_controller) ??
      vm.Matrix4.identity();

  @override
  vm.Vector3 get position => _matrix.getTranslation();

  @override
  vm.Vector3 get forward => vm.Vector3(
        _matrix.storage[8],
        _matrix.storage[9],
        _matrix.storage[10],
      ).normalized();

  @override
  vm.Vector3 get up => vm.Vector3(
        _matrix.storage[4],
        _matrix.storage[5],
        _matrix.storage[6],
      ).normalized();

  @override
  fs.CameraProjection get projection => _projection;

  @override
  vm.Matrix4 getViewMatrix() {
    final view = vm.Matrix4.identity();
    view.copyInverse(_matrix);
    return view;
  }
}

class _WarmUpViewProjection extends fs.CameraProjection {
  _WarmUpViewProjection(this._controller);

  final CameraController _controller;

  @override
  vm.Matrix4 getProjectionMatrix(double aspectRatio, {vm.Vector2? jitter}) {
    final projection = _controller.projection;
    return fs.PerspectiveProjection(
      fovRadiansY: projection.fovY,
      near: projection.near,
      far: projection.far,
    ).getProjectionMatrix(aspectRatio, jitter: jitter);
  }
}

/// sRGB (0..1) → linear, for engine light colors.
vm.Vector3 _srgbToLinear(double r, double g, double b) {
  double x(double c) =>
      c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();
  return vm.Vector3(x(r), x(g), x(b));
}

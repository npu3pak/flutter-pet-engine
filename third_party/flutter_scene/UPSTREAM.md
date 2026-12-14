# Upstream и локальные наработки форка

- Upstream: `bdero/flutter_scene`, тег `flutter_scene-0.24.6`
  (коммит `2c5bddcd61b033e01e8b8739b3ece238b798641b`).
- Синхронизирован весь монорепозиторий; `.fvmrc` закрепляет Flutter 3.50.3.
- `third_party/flutter_scene` — обычный каталог без `.git`.

## Локальные патчи pet_engine

Перенесены с форка 0.20.0 и адаптированы к API/шейдерам 0.24.6:

1. `lib/src/gpu_capabilities.dart` + экспорт из `scene.dart`:
   `GpuCapabilities.supportsRenderToMipLevels` (определение Android
   Vulkan/GLES), прямой проброс флага `flutter_gpu`.
2. `scene.dart`: экспорт `PrimitiveArrays` и `build*Arrays`, а также
   `expandLineSegments`.
3. `lib/src/geometry/line_segments_geometry.dart` и
   `shaders/flutter_scene_line_segments.vert`: режим постоянной пиксельной
   толщины (`pixelWidth`, `pixelScale`, `pixelScaleFor`); параметры в
   `FrameInfo.params.yz`.
4. `lib/src/geometry/polyline_geometry.dart`: чистая функция
   `expandLineSegments` для CPU-разворота линий; CCW-намотка.
5. `lib/src/geometry/billboard_geometry.dart` и
   `shaders/flutter_scene_billboard.vert`: `BillboardFacing.screenParallel` и
   `screenParallelYaw` (yaw в `depth_offset.z`); стандартные varyings
   (`v_position`, `v_normal`, `v_viewvector`, `v_texture_coords`,
   `v_texture_coords_1`, `v_color`, `v_tangent`) объявлены первыми в порядке
   `material_varyings.glsl` ради depth/mask-проходов и Impeller.
6. `lib/src/fog.dart`, `lib/src/material/engine_lighting.dart`
   (`FogInfo` 28 floats), `shaders/fog.glsl`,
   `lib/src/material/physically_based_material.dart`,
   `shaders/material_lighting.glsl`, `shaders/material_scene_inputs.glsl`:
   `Fog.minOpacity` и `PBR.fogStartOverride` (в свободном слоте
   `model_scale.w`).
7. `lib/src/material/material.dart` и `lib/src/scene_encoder.dart`:
   `Material.blendOrder` — группы приоритета прозрачных объектов перед
   сортировкой по глубине.
8. `lib/src/material/unlit_material.dart` и
   `shaders/flutter_scene_unlit.frag`: `alphaCutoff`, `AlphaMode.mask` через
   coverage pre-draw (`depthAlphaMasked`/`bindDepthAlphaMask`), без discard в
   цветовом проходе.
9. `lib/src/material/sprite_material.dart` и
   `shaders/flutter_scene_sprite.frag`: `opaque` (alpha-test в opaque-проходе,
   `depthPrepassParticipates = false`), туман спрайтов (`fog.glsl` +
   `bindFog`/`bindViewInfo`), стандартные varyings билборда.
10. `lib/src/material/preprocessed_material.dart`: геттеры `metadata` и
    `vertexShaders` (нужны `ShaderMaterial` движка; синхронизируются при
    hot-reload).
11. `lib/src/importer/src/gltf/{types,parser}.dart` и
    `lib/src/runtime_importer/material_builder.dart`: fallback
    `KHR_materials_pbrSpecularGlossiness` → metallic-roughness.
12. Анализатор: `deprecated_member_use: ignore` из-за перехода Flutter 3.50
    на `package:material_ui`; код upstream ещё не мигрирован.

## Что уже есть в upstream (свои патчи не нужны)

- Одноканальные `r32Float` для depth prepass, теней и SSAO.
- Пропуск перезаливки текстур точечных/spot-светов при неизменных данных.
- 2D-раскладка теневого атласа (`ShadowAtlasLayout`, `SharedShadowAtlas`).
- CCW-намотка лицевых сторон и автоматический `windingFlipped` по
  геометрии/трансформу.

## Ещё не перенесено (кандидаты на следующий шаг)

- `ShadowAtlasRetainer`: межкадровый пропуск shadow pass при неизменных
  входах — требует переписывания под 2D-атлас.
- Удержание retired-текстур при resize (`Surface`/transient rings) — фикс
  падений Vulkan/Mali.
- `perf.log`-тайминги проходов рендер-графа.

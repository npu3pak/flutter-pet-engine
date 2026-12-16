# Аудит кода pet_engine: возможности оптимизации (декабрь 2026)

- Дата: 14.12.2026
- Ветка: `feature/2026_12_update`
- Область: `lib/src`, локальные патчи и горячие пути `third_party/flutter_scene/packages/flutter_scene`, `example/lib/src/scene_host.dart` как потребитель API
- Метод: субагент-аналитик, только чтение, без изменения файлов
- Фокус: Windows/ANGLE, сцены с большим числом объектов и эффектов

## 1. Возможности оптимизации (по убыванию «эффект / риск»)

### 1. Каждый кадр контроллер заново применяет камеру, уведомляет слушателей и пересобирает виджет вьюпорта

**Где:**  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\api\scene_controller.dart:1497-1515` (`update`), `:1038-1042` (`_onCameraChanged`), `:1004-1018` (`_rebuildRenderCamera`), `:1044-1055` (`_applyCamera`);  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\api\nodes\scene_node.dart:194-198`, `:456-459`;  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\api\viewport\scene_viewport.dart:297-308`, `:355-413`;  
`C:\Projects\pet_games\flutter-pet-engine\example\lib\src\scene_host.dart:341-348`.

**Что тратится впустую:**
- `SceneController.update(dt)` **каждый кадр** вызывает `_applyCamera()`, даже если камера не менялась. `_applyCamera()` присваивает `cameraNode.transform = camera.matrix`; сеттер `SceneNode.transform` не сравнивает матрицы, а сразу вызывает `_changed()` → `host.onNodeChanged()` → `notifyListeners()`. Дополнительно `notifyListeners()` вызывается у самого `cameraNode`.
- `_onCameraChanged()` делает `_applyCamera()` (то есть ещё одно уведомление через `_changed`), затем `_rebuildRenderCamera()` и ещё один `notifyListeners()`. При движении камеры (перетаскивание, `FirstPersonCameraController.update`, смена `Orbit`/`Fly`) на каждое событие создаются новый `fs.NodeCamera` и новый `fs.PerspectiveProjection`, после чего заменяется `scene.camera`.
- `SceneViewport` подписан на **любое** уведомление контроллера: `_onControllerChanged` ставит post-frame `setState`, то есть на каждый кадр (даже при неподвижной камере и статичной сцене) пересобирается `LayoutBuilder`, заново строится список views, вызывается `ensureRenderScene()`, читаются `controller.skybox` и `hasOverlayContent`/`hasTopContent` (сканирование всех нод), создаются новые `RenderView`-списки и `SceneView` с новым `viewsBuilder` (это дополнительно вызывает `_repaint.notify()` в `didUpdateWidget`).
- `DemoSceneHost._onControllerChanged()` на каждое уведомление контроллера планирует `notifyListeners()` всей оболочки приложения, поэтому UI примера перестраивается практически каждый кадр.

**Почему это важно:** это постоянный накладной расход на **любой** сцене, включая полностью статичную; при большом числе нод к нему добавляются линейные сканирования `_byId` в `build` вьюпорта. На Windows/ANGLE это ещё и лишняя нагрузка на UI/raster-поток.

**Направление оптимизации:**
- не присваивать трансформ камеры и не уведомлять хост, если матрица/поза не изменились (сравнение версии/значений камеры, отдельный «тихий» путь установки `engine.raw.localTransform` для камеры);
- пересобирать `NodeCamera`/`PerspectiveProjection` только при смене контроллера камеры или проекции; для `PerspectiveProjection` поля `fovRadiansY/near/far` изменяемые (`camera.dart:43-67`) — можно переиспользовать существующий `NodeCamera` и обновлять проекцию на месте;
- разделить «изменение позы камеры» и «изменение состояния UI»: поза не должна дергать `ChangeNotifier` контроллера (или должен быть отдельный лёгкий notifier камеры);
- в `SceneViewport` не пересобирать виджет по уведомлениям, не влияющим на структуру виджетов.

**Риск:** средний. Редакторские панели/тесты могут ожидать уведомление контроллера при движении камеры; нужно сохранить явное уведомление при программной смене `controller.camera`, изменении проекции и, возможно, дать отдельный camera-listener. Нужно проверить, что камера применяется до первого кадра и после смены контроллера.

**Метрика проверки:** число `build`/`setState` вьюпорта в секунду при неподвижной камере и при перетаскивании; число уведомлений контроллера за кадр; CPU-время `controller.update` и `SceneViewport.build`; аллокации на кадр; визуальная parity и `rebuildCount`.

---

### 2. Поиск спрайтов в `ModelRenderer` идёт перебором всех нод × всех объектов; билборды переписываются каждый кадр без проверки yaw

**Где:**  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\scene\model_renderer.dart:1647-1667` (`reorientBillboards`), `:957-974` (`billboards`);  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\level\level_baker.dart:127-142`;  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\api\scene_controller.dart:1575-1589`.

**Что тратится впустую:**
- `ModelRenderer.reorientBillboards()` каждый кадр делает:
  ```dart
  for (final entry in nodeObjectId.entries) {
    final obj = model.objects.where((o) => o.id == entry.value).firstOrNull;
    if (obj == null || obj.kind != 'sprite') continue;
    ...
  }
  ```
  `nodeObjectId` содержит **каждую грань каждого объекта** (для кубоида — 6 записей), а не только спрайты. Для каждой записи выполняется линейный перебор `model.objects` с замыканием `.where()`. Сложность — `O(число_граней × число_объектов)` **на каждый кадр**. На уровне со стресс-сцены (5200 элементов, ~31 200 граней) это порядка сотен миллионов сравнений в одном вызове.
- `ModelRenderer.billboards` (используется в `LevelBaker.bake`, строка 228) содержит тот же вложенный перебор `nodeObjectId.entries × model.objects`; это происходит при каждом запекании уровня, даже если спрайтов нет.
- Для найденных спрайтов `localTransform` присваивается безусловно, даже если yaw не изменился. Каждое присваивание помечает трансформ и bounds грязными, из-за чего на следующем кадре пересчитываются мировые матрицы и BVH/границы для спрайтов. `LevelBakeResult.reorientBillboards()` также переписывает матрицы всех билбордов каждый кадр независимо от того, менялся ли yaw.
- `SceneController.reorientBillboards()` дополнительно каждый кадр строит `nodesOfType<SpriteNode>()` (см. п. 12).

**Почему это важно:** это одновременно и загрузочная, и покадровая квадратичная стоимость; на сценах с большим числом спрайтов и граней она может доминировать над Dart-частью кадра.

**Направление оптимизации:**
- при сборке сцены поддерживать отдельный список спрайтов: `(Node, anchor/object, chain)` для `ModelRenderer` и `LevelBakeResult`; не смешивать спрайты с `nodeObjectId` всех граней;
- в `SceneController` и `LevelBakeResult` пропускать переориентацию, если yaw камеры не изменился и нет «грязного» флага после rebuild/перемещения объекта/добавления ноды; хранить `lastYaw` и явно инвалидировать при `rebuild`, `updateObjectTransforms`, изменении камеры;
- для `ModelRenderer.billboards` использовать тот же индекс, а не `model.objects.where` по каждой грани.

**Риск:** умеренный. Нужно не забыть переориентировать новые/пересозданные спрайты после `rebuild`, изменить их при `updateObjectTransforms` (там уже есть `_shiftInstanceBillboardChains`), а также при смене камеры/контроллера. Точное сравнение `yaw` с плавающей точкой безопасно использовать только как «не менялось», с принудительным обновлением по dirty-флагу. Wireframe-обновления при повороте камеры (`_refreshBillboardWireframes`) тоже завязаны на смену yaw.

**Метрика проверки:** время и число итераций `reorientBillboards`/`billboards` на сцене с 100–1000 спрайтов и 1000–5000 объектов; время `LevelBaker.bake` на стресс-уровне; число записей `localTransform` за кадр; сравнение скриншотов до/после.

---

### 3. Квадратичные линейные поиски объектов по id в сборке сцены, запекании и материальном хуке

**Где:**  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\models\model_scene.dart:1263-1268` (`objectById`), `:1281-1286` (`csgParentOf`), `:1293-1310` (`csgLeavesOf`), `:1320-1323` (`visibleObjects`);  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\scene\model_renderer.dart:903-923` (`_buildObjects` → `visibleObjects`), `:1023-1030` (`_buildNestedScene`);  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\level\level_baker.dart:186-205` (`plan`), `:249-255` (`groupKeyOf`), `:337-359` (`_emitMaterials`).

**Что тратится впустую:**
- `ModelData.visibleObjects()` для каждого объекта вызывает `csgParentOf(o.id)`, который снова перебирает все объекты. Итого `O(N²)` на каждый вызов. `visibleObjects()` вызывается в `ModelRenderer._buildObjects`, `_buildNestedScene`, `LevelBaker.plan`, `pick_geometry.dart` и т. п.
- `LevelBaker._emitMaterials` (вызывается, когда задан `onMaterial`-хук, а игры его используют для рецептов материалов) для **каждой ноды** (каждой грани) делает `model.byId(id)` → линейный `objectById`. Для 31 200 нод и 5200 объектов это порядка 160 млн сравнений строк на одно запекание.
- `LevelBaker.groupKeyOf` для `BakeMode.batch` тоже вызывает `model.byId(id)` на каждую ноду.
- `ModelRenderer.billboards` и `reorientBillboards` (п. 2) используют тот же паттерн `model.objects.where(...)`.

**Почему это важно:** это прямой вклад в 2.6 с запекания стресс-уровня из `perf_journal.md` и в стоимость любого полного `rebuild()` большой сцены; для интерактивных сцен с большим числом объектов это ещё и заметные аллокации замыканий/итераторов.

**Направление оптимизации:**
- в пределах одной операции (`rebuild`, `bake`, `band`) один раз строить `Map<String, ModelObject>` по `model.objects` (с сохранением семантики первого вхождения при дубликатах id — `putIfAbsent`) и передавать его в хелперы; так же один раз строить множество `csgOperandIds`, чтобы `visibleObjects()` стал `O(N)`;
- в `_emitMaterials` брать объект из готового id-map, а не вызывать `objectById` для каждой грани;
- в `csgLeavesOf` использовать map вместо повторных `objectById`.

**Риск:** низкий/умеренный. `ModelData.objects` — публичный изменяемый список, поэтому глобальный кэш id опасен без версии/инвалидации; локальный map внутри одной операции безопасен. Нужно сохранить поведение при дубликатах id и циклах CSG.

**Метрика проверки:** профиль `LevelBaker.bake` по стадиям (`geometry`/`bake`), счётчик/время `visibleObjects`, `_emitMaterials`, `groupKeyOf`; сравнение времени запекания 50×50-стресса до/после; проверка идентичности результата.

---

### 4. Пайплайн статического слияния и запекания: промежуточные GPU-загрузки каждой грани, многократные копии атрибутов и аллокации на каждую вершину

**Где:**  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\scene\model_renderer.dart:1462-1499` (`_buildObject`), `:1998-2028` (`_quadPart`), `:1966-1984` (`_discGeometry`), `:931-945` (`_mergeStaticNodes`);  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\render\static_merge.dart:28-61`, `:66-137`;  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\level\level_baker.dart:215-297`;  
форк:  
`C:\Projects\pet_games\flutter-pet-engine\third_party\flutter_scene\packages\flutter_scene\lib\src\geometry\mesh_geometry.dart:1139-1156` (`GeometryBuilder.build`), `:526-599` (`_uploadFixed`), `:725-777` (`_setCpuStreams`), `:631-647` (`_writeStream`);  
`...\lib\src\geometry\geometry.dart:863-940` (`extractMeshData`).

**Что тратится впустую:**
- `_quadPart`/`_discGeometry` строят `GeometryBuilder` и сразу вызывают `build()`. В форке `GeometryBuilder.build()` → `MeshGeometry.fromArrays` → `_uploadFixed` **создаёт GPU-буферы и загружает их для каждой грани каждого объекта**. Для стресс-уровня 5200 объектов × 6 граней — десятки тысяч промежуточных GPU-загрузок; после слияния исходные ноды удаляются, а их буферы становятся мусором.
- `_uploadFixed` при `retainCpuData: true` (по умолчанию) вызывает `_setCpuStreams`, который делает `Float32List.fromList` **для каждой из шести атрибутных колонок**, включая пустые `texCoords1`/`tangents` (они заполняются полными массивами нулей/единиц).
- Затем `mergeStaticNodes` для каждой ноды-кандидата вызывает `extractMeshData()`: форк снова копирует все SoA-массивы (`Float32List.fromList` для positions/normals/texCoords/colors/...), затем `appendNodeGeometry` на **каждую вершину** создаёт `Vector3`/`Vector2`/`Vector4`, вызывает `builder.normal()/texCoord()/color()`, которые ещё раз клонируют векторы, пишет в `List<double>` и только потом `builder.build()` снова копирует всё в `Float32List` и загружает итоговый меш. Для 124 800 вершин/62 400 треугольников это миллионы короткоживущих объектов и несколько полных копий геометрии.
- В форке `GeometryBuilder.addTriangle` (`mesh_geometry.dart:1104-1116`) на каждый треугольник создаёт список `[a, b, c]` и в цикле проверяет индексы; в движковом `GeometryBuilder._append` (`lib/src/api/geometry/geometry_builder.dart:70-76`) на каждую вершину создаются **четыре списка-литерала** для `addAll`.
- В `ModelRenderer._quadPart` и `_discGeometry` используется `GeometryBuilder()` с `deduplicate = true` по умолчанию (`mesh_geometry.dart:1020`), хотя дедупликация для 4-вершинного квада/диска не нужна; на каждую вершину строится огромная строковая строка-ключ из 16 чисел и пишется в `Map<String,int>`.

**Почему это важно:** это основной кандидат на объяснение стоимости `LevelBaker.bake` (2636 мс в журнале на 5200 элементах/124 800 вершинах) и загрузки больших уровней/сцен; кроме времени, это пиковое потребление памяти и мусор для GC.

**Направление оптимизации:**
- для merge/batch-режима не создавать промежуточные `Node`/`Mesh`/`Geometry` с GPU-загрузкой: группировать исходные части по материалу/ключу, писать позиции/нормали/UV/цвета сразу в типизированные массивы итогового меша (с учётом трансформа и flip winding), затем один `MeshGeometry.fromArrays`/`upload` на группу;
- для готовых отрисовываемых (не picking) merged-мешей рассмотреть `retainCpuData: false` и/или `GeometryBufferArena`, чтобы не держать и не копировать CPU-копии; для промежуточных данных использовать `MeshData`/сырые массивы без `extractMeshData`;
- в `ModelRenderer` не строить промежуточный GPU-меш для частей, которые заведомо будут слиты;
- в `GeometryBuilder` убрать списки-литералы в горячих `_append`/`addTriangle`, использовать прямые `add`/`addAll` без временных коллекций, а для однозначных квадов/дисков — `deduplicate: false`.

**Риск:** умеренный/высокий. Нужно сохранить священные конвенции: winding/mirror-X, нормали при масштабе, UV-маппинг, имена/карты `allNodes`/`elementNodes`/picking, поведение `collectStats` и `onMaterial`. Лучше делать параллельный CPU-путь для `mergeStatic`/`LevelBaker` и сверять вершины/индексы/скриншоты, а не менять общий путь для редактора.

**Метрика проверки:** `LevelBaker.bake` в мс по стадиям; число созданных GPU-буферов/байт и аллокаций на запекание; время `renderer.rebuild`; сравнение `vertices/triangles`, результатов тестов геометрии и визуальных скриншотов.

---

### 5. `DynamicNodes.update`: обратный разбор матрицы в Euler, аллокации и по 2 уведомления на каждый динамический объект каждый кадр

**Где:**  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\api\dynamics\dynamic_nodes.dart:242-259` (`update`), `:266-283` (`_acquire`);  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\api\nodes\scene_node.dart:200-224` (`position`, `rotation`), `:194-198`, `:456-459`.

**Что тратится впустую:** для каждого живого `DynamicObject` каждый кадр:
- `object.node.position` — копия `Vector3` из матрицы;
- `object.node.rotation.y` — полный разбор Euler из матрицы: копии колонок, нормализация, `determinant`, `asin`/`atan2` (`SceneNode.rotation` → `_rotationOf`), несмотря на то что используется только `rotationY`;
- `object.node.position = ...` — клон матрицы, `setTranslation`, `_changed()` → `onNodeChanged` → `syncToEngine` + `notifyListeners`;
- `object.node.rotation = Vector3(0, rotationY, 0)` — снова чтение трансформа, вычисление scale/determinant, построение и перемножение трёх матриц, `_changed()` → ещё одно уведомление.

То есть на один объект в кадре — несколько `Vector3`/`Matrix4`, разбор/сборка Euler и два полных прохода уведомлений (а с учётом п. 1 — ещё и перестройка вьюпорта/UI). В `_acquire` (`:266-283`) `builder()` вызывается **до** проверки пула, поэтому при каждом spawn/despawn пул не избавляет от создания новой ноды.

**Почему это важно:** для игр с десятками/сотнями динамических объектов (снаряды, предметы, враги) это заметная постоянная нагрузка на Dart-поток и GC.

**Направление оптимизации:**
- не гонять состояние туда-обратно через `SceneNode.position`/`rotation`: хранить yaw и позицию в `DynamicObject`, применять callback в конце, один раз собирать матрицу `T(pos) * R_y(yaw)` и писать её в `engine.raw` (или в `SceneNode` тихим путём без уведомления);
- если callback не менял трансформ, не пересобирать матрицу;
- уведомлять UI/хост не на каждый объект, а максимум один раз за кадр (или не уведомлять вовсе для чисто трансформационных изменений);
- в `_acquire` сначала проверять пул по типу, а не создавать ноду ради `runtimeType`.

**Риск:** умеренный. `onUpdate` может сам менять `node.position/rotation` и ожидать, что изменения подхватятся; нужно сохранить чтение состояния после callback и семантику `position`/`rotationY` для приложения. Пул должен учитывать тип ноды. Уведомления слушателей могут использоваться для синхронизации UI — нужно оставить явный механизм, но батчить.

**Метрика проверки:** CPU-время `DynamicNodes.update` и число аллокаций на 100/500/1000 объектах; число уведомлений контроллера за кадр; сравнение позиций/поворотов и скриншотов.

---

### 6. Покадровый путь эффектов: пересчёт RNG и сетки частиц, аллокации на каждый инстанс, пересчёт границ batch-геометрии

**Где:**  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\particles\particle_placement.dart:127-301`;  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\particles\particle_layer.dart:123-170`;  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\particles\particle_config.dart:157-182`;  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\render\ground_fog_layer.dart:112-137`;  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\render\sprite_field_layer.dart:179-217`;  
форк: `C:\Projects\pet_games\flutter-pet-engine\third_party\flutter_scene\packages\flutter_scene\lib\src\geometry\billboard_geometry.dart:196-223` (`setInstance`), `:228-268` (`commit`/`_recomputeBounds`), `:42-73` (`billboardLocalBounds`).

**Что тратится впустую:**
- `placeParticles` каждый кадр проходит **всю сетку** `rows × columns` (даже ячейки далеко за `viewRadius`), создаёт новый `math.Random` на каждую активную ячейку и заново разыгрывает jitter/выбор спрайта/скорость/фазу, хотя эти величины статичны для пары (ячейка, индекс частицы). На каждую частицу создаётся новый `ParticleInstance`.
- `ParticleNode.frameTick` каждый кадр получает `effectiveConfig` (`ParticleLayer.effectiveConfig` → `ParticleConfig.withIntensity`) — новый объект конфигурации; `ParticleLayer.update` на каждую частицу создаёт `vm.Vector3` для центра, `vm.Vector4` для цвета, `vm.Vector3` для скорости.
- `GroundFogLayer.update` на каждое облако создаёт `vm.Vector3` и `vm.Vector4`; `SpriteFieldLayer.update` — `vm.Vector3` на каждый инстанс. `GroundFogNode.update` вдобавок каждый кадр считает три `math.pow` для tint.
- `BillboardGeometry.commit(count)` каждый кадр вызывает `_recomputeBounds(count)`, который ещё раз обходит все инстансы (`billboardLocalBounds`) и создаёт `Aabb3`/`Vector3`/`Sphere`; даже если размеры/позиции не изменились или границы не нужны для culling.

**Почему это важно:** погодные слои и поля спрайтов — типовой сценарий «много эффектов»; при 1000–5000 инстансах это тысячи аллокаций и лишний полный проход на кадр.

**Направление оптимизации:**
- предвычислять статические параметры частиц (jitter, spriteKey/frame, speed, phase) один раз при изменении `config/field` (или лениво по ячейкам) и обновлять только зависящие от времени величины;
- итерировать только окно `[focus - viewRadius, focus + viewRadius]`, ограниченное размерами поля;
- кэшировать `effectiveConfig`/`totalWeight` и пересчитывать при изменении `intensity/config`;
- писать инстансы прямо в `Float32List` (`BillboardGeometry.instanceData` доступен публично) или добавить скалярный `setInstanceValues` в `BillboardBatch`, чтобы не создавать `Vector3`/`Vector4` на каждый инстанс;
- переиспользовать scratch-массивы/объекты в `expand`/bounds; в `commit` считать границы без аллокаций (общие scratch `Aabb3`/`Sphere`) и не пересчитывать их, если они не изменились или если batch не кullится.

**Риск:** средний. Детерминированность частиц (seed, порядок draw RNG, выбор спрайта, позиции) — часть контракта и тестов; любая оптимизация должна сохранять точные значения или явно обновить тесты. Для общих `BillboardGeometry` нужно сохранить корректность bounds для frustum culling. Для fog/particles нужно проверить, что общие scratch-векторы не утекают между слоями.

**Метрика проверки:** CPU-мс/кадр и число аллокаций для 1000/5000 частиц, тумана и поля спрайтов; сравнение буфера инстансов/позиций с эталоном; профиль GC; скриншоты и тесты `placeParticles`.

---

### 7. «Шторм» полных пересборок сцены при готовности каждой текстуры

**Где:**  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\scene\model_renderer.dart:2166-2185`, `:2208-2211`, `:694-730`, `:2080-2108`;  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\api\scene_controller.dart:894-897`, `:977`, `:218-233`.

**Что тратится впустую:** при первой сборке документа (путь `loadModel`/`loadModelData`, не `LevelLoader`, который предзагружает ресурсы) текстуры запускаются асинхронно. На каждый уникальный ключ регистрируется один callback (это уже исправлено), но при готовности **каждой** текстуры вызывается `onTextureReady` → `SceneController._onContentReady` → полный `rebuild()`:
- заново создаются все ноды/геометрии/material’ы;
- очищается `_materialCache`, хотя изменился только один ключ текстуры;
- заново загружаются/сливаются все меши, даже если изменилась только текстура;
- при 20–50 уникальных текстурах получаем 20–50 полных пересборок сцены, часто в соседних микротасках/кадрах.

**Почему это важно:** это основная стоимость загрузки документных сцен с большим числом текстур (не уровней через `LevelLoader`), и она же создаёт всплески GPU-загрузок на старте.

**Направление оптимизации:**
- коалесцировать вызовы `onTextureReady` (например, флаг + `scheduleMicrotask`/post-frame): одна пересборка на пакет готовых текстур;
- ещё лучше — при готовности текстуры обновлять только материал/ноды, использующие этот ключ, не пересоздавая геометрию; геометрию кэшировать независимо от состояния текстур;
- не очищать `_materialCache` целиком при каждой пересборке: хранить материалы с ключом, включающим фактическую текстуру/`missing`/opacity, и инвалидировать только затронутые записи;
- для `loadModelData`/`loadModel` использовать предзагрузку замыкания ресурсов (как в `LevelLoader`) или откладывать первый rebuild до готовности основных текстур.

**Риск:** умеренный. Нужно сохранить отображение серых/пурпурных placeholder’ов, поведение `onTextureReady` в тестах, идентичность материалов для merge-групп и логов `rebuild`. Возможны гонки, если текстура станет `missing` после уже построенного материала.

**Метрика проверки:** число `renderer.rebuild` и суммарное время при загрузке сцены с 10/30/50 уникальными текстурами; число GPU-загрузок; время до первого полностью текстурированного кадра; `rebuildCount`.

---

### 8. Windows: CPU-разворот wireframe-линий выполняется каждый кадр, даже если камера и сцена не менялись

**Где:**  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\api\scene_controller.dart:1553-1572`;  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\api\geometry\line_geometry.dart:33-38`, `:165-187`;  
форк: `...\flutter_scene\lib\src\geometry\polyline_geometry.dart:399-...` (`expandLineSegments`), `...\lib\src\geometry\mesh_geometry.dart:351-384` (`updatePositions`/`updateNormals`), `:627-647` (`_writeStream`), `:779-804` (`_recomputeBounds`).

**Что тратится впустую:**
- На Windows/Linux `defaultLineWidthBackend()` возвращает `LineWidthBackend.polyline` (комментарий: компиляция шейдера слишком медленная).
- `SceneController.update()` каждый кадр вызывает `_updateScreenSpaceLines()`, который для каждого `LineNode` вызывает `LineGeometry.updateForCamera(...)`. `expandLineSegments` заново разворачивает все сегменты в экранные ленты, создаёт два новых `Float32List` (positions/normals) и массу `Vector4`/`Vector3` на каждый сегмент.
- Далее `MeshGeometry.updatePositions` и `updateNormals` пишут каждый поток в кольцевой буфер (`_writeStream` копирует массив, делает `List.of(_streamViews)`, вызывает `setVertexStreams`, сбрасывает raycast/сериализационные кэши); `updatePositions` ещё и полностью пересчитывает bounds по всем вершинам (`_recomputeBounds`).
- Всё это происходит каждый кадр для всех LineNode, даже если камера/вьюпорт не менялись; при движении камеры — это и вовсе полный CPU-разворот + две загрузки буферов на кадр. Дополнительно `nodesOfType<LineNode>()` каждый кадр аллоцирует Set/List (п. 12).

**Почему это важно:** это главный Windows-специфичный покадровый тормоз для редакторского wireframe, отладочных линий и любых сцен, где включён wireframe; на macOS/мобильных используется shader-путь и такой стоимости нет.

**Направление оптимизации:**
- кэшировать последний `viewProjection`/`cameraPosition`/`viewportSize` (и версию камеры/вьюпорта) в `LineGeometry` или контроллере и пропускать `updateForCamera` при отсутствии изменений;
- переиспользовать выходные буферы `expandLineSegments` (писать в scratch-массивы) и передавать dirty-диапазоны, если меняется не всё;
- объединять несколько LineNode в один батч там, где это возможно;
- опционально дать пользователю включать shader-путь после прогрева, но сохранить CPU-путь по умолчанию на Windows.

**Риск:** низкий/умеренный. Главный риск — устаревшие ленты при изменении FOV/near/far, размера вьюпорта, DPR, `widthPx`, камеры или геометрии; нужно аккуратно включить все входы в ключ. Нужны визуальные тесты линий на Windows.

**Метрика проверки:** CPU-время `_updateScreenSpaceLines` и число загрузок буферов на кадр на Windows при статичной камере и при движении; FPS wireframe-сцены; сравнение картинки до/после.

---

### 9. Геометрия и материалы создаются заново для каждой ноды/инстанса, из-за чего не работает cross-node batching и дублируются GPU-ресурсы

**Где:**  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\scene\model_renderer.dart:619-622` (кэш материалов), `:1998-2028` (`_quadPart`), `:1237-1287` (`_emitInstanceObject`), `:1743-1753`;  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\api\nodes\primitives.dart:392-437` (`SpriteNode.geometry` создаётся на ноду);  
форк: `...\flutter_scene\lib\src\render\instance_batching.dart:26-70` (`opaqueBatchEnd`/`_canBatchOpaque`), `...\lib\src\scene_encoder.dart:2206-2270`.

**Что тратится впустую:**
- В `ModelRenderer` кэшируются материалы внутри rebuild, но **Geometry создаётся заново на каждую грань каждой ноды**; при `mergeStatic: false` (редактор, инструменты) или для API-нод (`BoxNode`, `SpriteNode`, `MeshNode`, динамические объекты) одинаковые объекты имеют разные экземпляры `Geometry`.
- Форк умеет аппаратно объединять одинаковые opaque-записи в один instanced draw, но `_canBatchOpaque` требует `identical(first.geometry, next.geometry)` и `identical(material, material)` (`instance_batching.dart:54-69`). Разная геометрия → cross-node batching не срабатывает; каждая одинаковая коробка/грань/спрайт остаётся отдельным draw call (и отдельным draw в depth prepass, где `depthBatchEnd` также требует identical geometry/material). В редакторских сценах и сценах из API-нод это может давать тысячи лишних draw call.
- Повторяющиеся `kind: model` инстансы в `_emitInstanceObject` каждый rebuild заново строят геометрию каждой части инстанса (и заново её загружают на GPU), хотя исходный объект один и тот же.
- API-ноды (`SpriteNode`, примитивы) создают и новую геометрию, и новый `SceneMaterial` на каждую ноду, даже если параметры совпадают.

**Почему это важно:** на Windows/ANGLE при большом числе одинаковых объектов это прежде всего draw-call/state-change нагрузка, а для модели с множеством инстансов — ещё и память/время загрузки.

**Направление оптимизации:**
- ввести кэш immutable `Geometry` по ключу «форма + размеры + UV/сегменты» (или использовать единичные примитивы с масштабом в трансформе, если удастся сохранить UV/нормали); переиспользовать геометрию между rebuild’ами и между инстансами одной модели;
- в `ModelRenderer` для `kind: model` строить геометрию частей исходной модели один раз и переиспользовать в инстансах (материалы уже общие);
- для API-нод дать возможность делить `SceneMaterial`/`SceneGeometry` между нодами по значению (или хотя бы не создавать новый `SceneMaterial` в конструкторе `SpriteNode`, если передан общий);
- проверить, что после этого `SceneEncoder` реально объединяет одинаковые записи (RenderStats `batches`/`draws`).

**Риск:** умеренный. Сейчас размеры/UV запечены в вершины, поэтому кэш по dims сохраняет семантику; перенос размеров в трансформ потребует пересчёта нормалей/UV/winding и может затронуть picking/визуал. Нужно учитывать dark-материалы, `opacity`, `blendOrder`, `doubleSided`, а также время жизни кэша при удалении/изменении объектов. Слияние статики в играх (`mergeStatic: true`) уже сокращает число draw call, поэтому эффект в основном для редактора, API-нод, динамики и инстансов.

**Метрика проверки:** `RenderStats`: `draws`, `batches`, `pipelineBinds` на сетке из одинаковых коробок/спрайтов/инстансов; FPS на Windows/ANGLE; число GPU-буферов и время rebuild.

---

### 10. Каждый дополнительный view (overlay/top) — это отдельный полноэкранный offscreen-проход; скрытые ноды всё равно включают лишний view

**Где:**  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\api\viewport\scene_viewport.dart:337-346` (`_effectiveViews`), `:380-391` (`_hasLayerContent`);  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\api\viewport\scene_view_spec.dart:13-24`;  
форк: `...\flutter_scene\lib\src\scene.dart:2463-2475` (`renderViews` делает по группе на view), `:3585-3697` (`_renderViewToCanvas`), `:4306-4351` (ShadowPass);  
`...\lib\src\render_view.dart:135-136` (комментарий: список views — это split-screen, по группе на view);  
`...\lib\src\widgets\scene_view.dart:993`.

**Что тратится впустую:**
- Если в сцене есть хоть одна нода на слое `overlay` или `top`, вьюпорт автоматически добавляет отдельный `SceneViewSpec`. Каждый view в `Scene.renderViews` получает собственную группу, собственный swapchain-таргет, свой transient pool, свой HDR/depth target, свой проход `ScenePass`, пост-обработку и финальный `drawImageRect` на canvas. При включённых направленных тенях `ShadowPass` для каждого view без group-shared atlases (`RenderViewGroup` не используется, потому что `SceneView` вызывает `renderViews`) снова строит свой shadow atlas; depth prepass/SSAO/AA также считаются на каждый view.
- `_hasLayerContent` проверяет только бит слоя у **всех** `_byId.values` и не учитывает `visible` (и видимость предков). Например, скрытый gizmo с `throughGeometry` на слое `top` (`gizmos.dart:166,228`) продолжает требовать полноценный top-view каждый кадр. В редакторе с тремя views (main + overlay + top) это три полных набора таргетов/пассов на кадр.
- Плюс каждый view заново создаёт и очищает полноэкранные transient-текстуры и рендерит слой, в котором может быть всего пара линий.

**Почему это важно:** на Windows/ANGLE это дополнительная пропускная способность fill-rate и память таргетов; для игр с overlay-элементами или отладочными линиями/гизмо это может стоить почти как второй рендер сцены.

**Направление оптимизации:**
- учитывать фактическую видимость поддерева/ноды в `_hasLayerContent`, чтобы скрытые gizmo/wireframes не включали сервисный view;
- для overlay/top рассмотреть рендер в тот же таргет/после основного прохода (если позволяет семантика «сквозь геометрию»), либо использовать `RenderViewGroup`/поддержку объединения слоёв в форке, чтобы шарить shadow atlas/каллинг;
- для сервисных views отключать ненужные пост-эффекты/AA или рендерить в уменьшенный регион/scissor;
- как минимум не создавать view, если в слое нет видимых нод.

**Риск:** умеренный/высокий. Overlay/top намеренно рисуются отдельными проходами, чтобы быть поверх/сквозь сцену; объединение слоёв может изменить порядок наложения/глубину. Нужны визуальные тесты редакторских сцен и проверка, что при появлении/скрытии нод список views обновляется.

**Метрика проверки:** `RenderStats` — число views/passes, размеры таргетов, CPU/GPU-время при 1/2/3 views; FPS редакторской сцены с тенями и SSAO; скриншоты.

---

### 11. На Windows/ANGLE нет интеграции прогрева пайплайнов: `warmUp` выключен, одноразовый и не покрывает новые материалы/настройки

**Где:**  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\api\viewport\scene_viewport.dart:152`, `:195`, `:90-115`;  
`C:\Projects\pet_games\flutter-pet-engine\example\lib\src\scene_host.dart:506`;  
форк: `...\flutter_scene\lib\src\widgets\scene_view.dart:545-554`, `:563-625`;  
`...\flutter_scene\lib\src\scene.dart:2309-2425` (`warmUp`, `sliceBudget`, `allShadingTiers`, `extraNodes`);  
`...\flutter_scene\lib\src\scene_encoder.dart:557-575`;  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\api\viewport\scene_viewport.dart:28-37` (`initializeEngine`);  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\api\materials\shader_material.dart:248-265` (`ShaderLibrary.load`).

**Что тратится впустую:**
- `SceneViewport.warmUp` по умолчанию `false`; пример явно передаёт `warmUp: false`. Форк вызывает `Scene.warmUp` внутри `_startRevealWatch` только при первичном reveal/смене gated-состояния/сцены; добавление нод после reveal (например, `.fmat`-спрайт в `fmat_effects.dart:135-148`, который добавляется асинхронно после загрузки материала) или смена настроек (тени/SSAO/тир освещения) не запускают прогрев.
- `SceneViewport` не пробрасывает `warmUpAllShadingTiers`, `extraNodes` и `sliceBudget`; движок не имеет публичного метода прогрева после загрузки модели/уровня/шейдера.
- `ShaderLibrary.load` только загружает shader bundle и материал, но не создаёт pipeline. На Windows/ANGLE (Flutter GPU OpenGL ES) создание pipeline на первом draw синхронное и блокирует — об этом прямо говорит комментарий в `scene.dart:2323-2328` и отладочное сообщение в `scene_encoder.dart:567-575` («pipeline build took …ms mid-frame»). В `perf_journal.md` зафиксировано, что `fmat_effects` в debug на Windows даёт ~3 FPS из-за холодной компиляции/отрисовки `.fmat`.
- Тумблеры теней/SSAO/качества переключают shader-варианты (shadow/no-shadow, lean/full tier), и первый кадр после переключения получает синхронную компиляцию посреди кадра.

**Почему это важно:** это главный источник фризов первого кадра/переключения фичи/настройки на Windows/ANGLE; `Scene.warmUp` в форке уже умеет компилировать пайплайны оффскрин и резать работу на слайсы, но движок этим не пользуется.

**Направление оптимизации:**
- добавить движковый API прогрева (обёртку над `Scene.warmUp`) с текущими views, `sliceBudget`, `allShadingTiers`, `extraNodes`/материалами; вызывать его после загрузки сцены/модели/уровня, после загрузки `.fmat`, после смены набора материалов и (опционально) после переключения качества;
- прогрев делать в фоне/слайсами, не блокируя reveal; для Windows/профильных сборок включать по умолчанию или рекомендовать приложению;
- заранее прогревать оба tier’а и shadow/no-shadow варианты, чтобы тумблеры не вызывали компиляцию в кадре;
- в примере/игре как минимум рассмотреть `warmUp: true` для статических фич (с учётом времени загрузки).

**Риск:** умеренный. Прогрев удлиняет загрузку/показ loading-экрана, на GLES компиляция всё равно происходит на raster-потоке (slice-бюджет помогает только размазать по времени); оффскрин-рендер может затронуть temporal-состояние и требует корректных views/камер. В тестах без GPU прогревать нельзя. Нужно не ломать `SceneView` gating и `initializeEngine` без блокировки `runApp`.

**Метрика проверки:** `activeRenderCounters.pipelineBuilds` по кадрам (должно быть 0 в установившемся режиме), сообщения «pipeline build took … mid-frame» в debug-логе; p95 времени кадра на первых кадрах и после переключения фичи/теней/SSAO на Windows; общее время загрузки.

---

### 12. Покадровые сканирования и копирования реестра нод в `SceneController.update`

**Где:**  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\api\scene_controller.dart:1497-1515`, `:606-614` (`nodesOfType`), `:1553-1570`, `:1575-1589`, `:1381-1386` (`skybox`), `:386-391` (`_hasLayerContent`);  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\api\nodes\scene_node.dart:448-450`.

**Что тратится впустую:**
- `update()` каждый кадр делает `List.of(_byId.values)` (копия всех нод) и вызывает `frameTick` у каждой ноды, хотя `frameTick` переопределён только несколькими типами (частицы, gltf-анимации и т. п.).
- `nodesOfType<T>()` каждый вызов создаёт `Set<String> seen`, два списка (`_byId.values`, `_documentNodes.values`), `where`/`whereType`-итераторы и заново дедуплицирует все id. Он вызывается каждый кадр в `_updateScreenSpaceLines` (даже если LineNode нет), в `reorientBillboards` для `SpriteNode`, в `_refreshWireframes` (дважды за rebuild) и т. д.
- При перестройке вьюпорта (п. 1) дополнительно `skybox` и `_hasLayerContent` сканируют все `_byId.values` на каждый build.

**Почему это важно:** после исправления п. 1 это остаётся основной постоянной Dart-нагрузкой холостого кадра на сценах с тысячами нод; на 10 000 нод копии/хеши дают заметные миллисекунды и мусор.

**Направление оптимизации:**
- поддерживать реестры по типам/назначению при attach/detach (`List<SpriteNode>`, `List<LineNode>`, `List<SceneNode> tickables`, `SkyboxNode?`) и флаги наличия слоёв;
- итерировать без `List.of`, если во время обхода запрещены мутации, либо использовать очередь отложенных add/remove для `frameTick`;
- `nodesOfType` оставить как API, но реализовать через кэшированные списки/индекс, а не собирать каждый раз;
- в `update` пропускать целые подпроходы, если соответствующих нод нет или камера не менялась.

**Риск:** умеренный. Нужно корректно обрабатывать добавление/удаление нод во время `frameTick`/listener’ов, дубликаты id, документные `ModelNode` (они не в `_byId`), смену типа/слоя и wireframe-ноды.

**Метрика проверки:** CPU-время и аллокации `SceneController.update` на 100/1000/10000 нод в покое и в движении; профиль `nodesOfType`; отсутствие пропущенных `frameTick` у частиц/gltf.

---

### 13. `ModelRenderer.updateObjectTransforms` при драге перебирает все элементы, ищет каждый объект линейно и переписывает трансформы всех обычных объектов

**Где:**  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\scene\model_renderer.dart:786-834`.

**Что тратится впустую:**
- даже если `translated`/`rotated` содержит один изменённый элемент, цикл идёт по всем `elementNodes.entries`;
- для каждого entry вызывается `model.objectById(entry.key)`, то есть снова линейный поиск по `model.objects` → `O(число_элементов²)` на один шаг драга;
- для всех элементов, не являющихся CSG/model/gltf/sprite/скруглённым кубом (то есть для **всех** обычных кубов/плоскостей и т. п.), заново вычисляется `_objTransform(obj)` и присваивается `node.localTransform` — даже если элемент не входит в `translated`/`rotated`. Каждое присваивание помечает трансформ и bounds грязными, из-за чего на кадре пересчитываются матрицы и BVH для всех нод.

**Почему это важно:** в больших сценах/уровнях с тысячами элементов драг одного объекта становится квадратичным по CPU и вызывает лишнюю нагрузку на кадр; в журнале быстрый путь проверялся на 24 объектах, где проблема не проявляется.

**Направление оптимизации:**
- при непустых `translated`/`rotated` обрабатывать только ключи из этих map (и, если нужно, явно перечисленные solid-элементы), а не весь `elementNodes`;
- один раз строить `Map<String, ModelObject>` или хранить ссылку на объект в записи `elementNodes`, чтобы не вызывать `objectById` в цикле;
- не присваивать `localTransform`, если матрица не изменилась;
- сохранить отдельный путь «обновить все solid-объекты из документа» для вызовов без карт (если на него есть внешние ожидания).

**Риск:** умеренный. Некоторые вызовы могут передавать карту только для «запечённых» элементов и полагаться на то, что обычные solid-объекты всё равно перечитают документ. Нужно проверить контракт `refreshObjectTransforms` и тесты драга/редактора; возможно, понадобится явный параметр/режим.

**Метрика проверки:** время и число присваиваний `localTransform` на шаг драга для 1000/5000 элементов; CPU-профиль `refreshObjectTransforms`; регрессионные тесты «драг не делает rebuild» и визуальная parity.

---

### 14. Полиэдры: линейный поиск грани и повторная триангуляция при каждой сборке/выборке

**Где:**  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\scene\polyhedron.dart:276-281` (`faceByKey`), `:795-845` (`triangulatePolyFace`/`triangulateLoops`);  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\scene\polyhedron_geometry.dart:20-101`;  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\scene\model_renderer.dart:486-537` (`faceCorners`/`faceLoops`), `:1743-1753` (`_polyhedronParts`).

**Что тратится впустую:**
- каждая сборка `ModelRenderer` для полиэдра вызывает `buildPolyFaceGeometry` по всем граням, которая каждый раз заново делает ear-clipping с отверстиями (`triangulatePolyFace`), создаёт промежуточные списки/`Vector2` и снова ищет грани через линейный `faceByKey`. Для карт с тысячами граней это заметная стоимость загрузки/rebuild’а.
- `faceCorners`/`faceLoops`/выборка/outline также используют `faceByKey` (линейный поиск) и могут повторно триангулировать.
- `PolyMesh` хранит изменяемые списки, поэтому инвалидация кэша должна быть аккуратной, но при этом сам рендер пересобирает всё при любом изменении.

**Направление оптимизации:** кэшировать результат триангуляции по грани (и map `faceKey → face`) с версией/ревизией меша, инвалидировать при изменении `vertices`/`faces`; переиспользовать триангуляцию между рендером и picking; убрать лишние копии `Vector2` в триангуляторе.

**Риск:** умеренный. `PolyMesh`/`PolyFace`/`PolyLoop` — изменяемые публичные структуры; без явной версии или безопасной инвалидации легко получить устаревшую геометрию. Нужны тесты на редактирование вершин/граней и дырки.

**Метрика проверки:** время rebuild/запекания и picking на полиэдре с 100/1000/5000 гранями; число вызовов триангуляции; визуальная parity.

---

### 15. Загрузка ресурсов и атласов: последовательные `await`, отсутствие общего кэша атласов у тумана и частиц

**Где:**  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\level\level_loader.dart:170-207`;  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\engine\game_resource_manager.dart:90-103`;  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\render\ground_fog_layer.dart:88-107`;  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\particles\particle_layer.dart:90-119`;  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\render\sprite_atlas.dart:102-111`;  
`C:\Projects\pet_games\flutter-pet-engine\lib\src\render\sprite_field_layer.dart:123-165`.

**Что тратится впустую:**
- `LevelLoader` загружает текстуры, спрайты, glTF и extra-resources строго последовательно: каждый `await` ждёт чтения/декодирования/загрузки предыдущего; аналогично `GameResourceManager._reloadModels` читает JSON-модели по одной.
- `composeSpriteAtlas` загружает изображения в цикле с `await` по одному, затем только собирает атлас.
- Общий кэш атласов (`_sharedAtlases`, LRU) есть только у `SpriteFieldLayer`. `GroundFogLayer` и `ParticleLayer` при каждом `prepare` после сброса/пересоздания слоя заново декодируют PNG, собирают атлас и загружают GPU-текстуру. При пересборке уровня/сцены это повторная работа.

**Почему это важно:** влияет на время загрузки уровня/переключения фичи, особенно на Windows с холодным диском и большим числом текстур/атласов; не на покадровый FPS, но на perceived latency.

**Направление оптимизации:**
- запускать независимые загрузки конкурентно (с ограничением параллелизма и сохранением порядка ошибок/прогресса по завершении);
- распространить общий LRU-кэш атласов на `GroundFogLayer` и `ParticleLayer` с корректным владением/освобождением GPU-текстур (сейчас `SpriteFieldLayer.clearSharedAtlasCache` очищает только ссылки);
- по возможности кэшировать декодированные `ui.Image`/атласы между пересборками слоёв.

**Риск:** умеренный. Конкурентная загрузка повышает пиковую память и может изменить порядок событий прогресса/ошибок; общий атлас должен переживать `dispose` одного слоя, пока используется другим. Нужны тесты на missing-ресурсы и повторный `prepare`.

**Метрика проверки:** время стадии `resources` в `LevelLoader`; время загрузки сцены с 20–50 текстурами; число `Texture2D.fromImage`/сборок атласа при повторном монтировании уровня; пиковая память.

---

## 2. Быстрые побеги (low risk / low effort)

1. **Ранний выход из `SceneController._refreshWireframes`**, когда wireframe выключен и нет нод с wireframe:  
   `C:\Projects\pet_games\flutter-pet-engine\lib\src\api\scene_controller.dart:423-451`. Сейчас при каждом `rebuild()` строятся `live`-множество через `nodesOfType<SceneNode>()` (дважды) и перебираются все ноды, даже если `_wireframeStyle == null` и `_wireframeNodes` пуст. Достаточно хранить счётчик нод с wireframe/флаг и выходить сразу.

2. **`LevelBaker.plan` в `bake`:** `C:\Projects\pet_games\flutter-pet-engine\lib\src\level\level_baker.dart:186-205`, `:222`. В `bake()` из плана используются только `modes`; `groupKeys`, `groupCounts` и `_materialKey` с `jsonEncode` для каждого элемента считаются впустую. Разделить «полный план» и «только режимы»; заодно не вызывать `jsonEncode` для `message`/`plan` без надобности.

3. **Убрать дедупликацию в форковых `GeometryBuilder` для квадов/дисков:**  
   `C:\Projects\pet_games\flutter-pet-engine\lib\src\scene\model_renderer.dart:1967`, `:2008` — передать `deduplicate: false` (как уже сделано для цилиндра и `_polyGroupMesh`). Сейчас для каждой вершины строится строковый ключ из 16 чисел и пишется в `Map<String,int>`; для 4-вершинных квадов и дисков это чистая потеря.

4. **Убрать списки-литералы в горячих `GeometryBuilder`:**  
   форк `...\geometry\mesh_geometry.dart:1104-1116` (`for (final index in [a,b,c])`, список `[a,b,c]` на каждый треугольник); движок `lib/src/api/geometry/geometry_builder.dart:70-76` (`addAll([x,y,z])` × 4 на каждую вершину) и `:82-85` (`addAll([a,c,b])`). Заменить прямыми `add`/проверкой без коллекций. Для полиэдров/статического слияния это миллионы лишних короткоживущих списков.

5. **Не копировать атрибуты дважды в `MeshGeometry`:**  
   форк `...\geometry\mesh_geometry.dart:761-776` (`_setCpuStreams` делает `Float32List.fromList` для всех шести потоков, включая пустые `texCoords1`/`tangents`), `:1139-1156` (`GeometryBuilder.build` уже создаёт свежие `Float32List`). Для заведомо свежих массивов можно забирать владение без копии (или ввести отдельный конструктор/флаг); для итоговых merged-мешей без fork-raycast/сериализации — `retainCpuData: false`. Риск: fork raycast/`extractMeshData`/debug-проверки требуют читаемой геометрии, поэтому включать выборочно (например, только для финальных merged-нод).

6. **Прямая упаковка инстансов без временных `Vector3`/`Vector4`:**  
   `ground_fog_layer.dart:125-133`, `sprite_field_layer.dart:204-213`, `particle_layer.dart:157-166`. `BillboardGeometry.instanceData` — публичный `Float32List` (`billboard_geometry.dart:189`); можно писать поля по смещениям или добавить скалярный `BillboardBatch.setInstanceValues(...)`, а также переиспользовать scratch-векторы. Это убирает 2–4 объекта на каждый инстанс каждый кадр.

7. **Исправить пул `DynamicNodes._acquire`:**  
   `lib/src/api/dynamics/dynamic_nodes.dart:266-283` — `builder()` вызывается до проверки пула, поэтому пул всегда создаёт новую ноду, а старую возвращает. Сначала искать пул по типу (например, по `entry.node?.runtimeType` или типу, известному из builder-контракта), и только при отсутствии создавать ноду.

8. **Дешёвый signature для `applyLighting`:**  
   `lib/src/api/scene_controller.dart:782-787` — сейчас `model.lighting.toJson().toString()` строит JSON-строку на каждый вызов (редактор вызывает на каждую ревизию). Достаточно сравнения полей/хеша конфигурации; плюс no-op проверки для `setShadowCascades`/`setShadowDistance`/`setRenderScale`/`setAntiAliasing`/`setFog` по значению, чтобы ползунки не дёргали `_applySettingsToScene` и `notifyListeners`.

9. **Не включать скрытые ноды слоёв в `_hasLayerContent`:**  
   `lib/src/api/scene_controller.dart:386-391`. Проверять `visible` с учётом предков (или эффективную видимость в движке); скрытый gizmo/wireframe на `top` сейчас заставляет вьюпорт держать лишний полноэкранный view (см. п. 10).

10. **Освобождение старых GPU-ресурсов при смене проекта (проверить отдельно):**  
    `SceneController._releaseRenderScene` (`scene_controller.dart:932-941`) отцепляет ноды и обнуляет ссылки, но не вызывает `_scene?.dispose()`; `TextureCache.invalidate` (`texture_cache.dart:62-67`) очищает карты, не освобождая `Texture2D`. При частых `open()`/`dispose()` возможен рост памяти/GPU-ресурсов. Нужно откладывать dispose старой сцены до конца кадра, чтобы не сломать ещё запланированный paint старого `SceneView`; это не покадровая оптимизация, а гигиена памяти.

11. **Для замеров в debug:** форк по умолчанию включает debug-проверку копланарных перекрытий (`scene.dart:3262-3301`): после 60 стабильных кадров она тратит до 2 мс на кадр. Для честных debug-замеров на Windows её стоит отключать (`debugCheckCoplanarOverlaps = false`) или мерить в profile/release; это не оптимизация продукта, а условие корректной диагностики.

---

## 3. Что проверено и уже устроено эффективно

- **Форк имеет развитый плоский render-слой:** `RenderScene.items` + BVH (`bvh.dart`), refit без пересборки при перемещении, кэши `identityHashCode` для сортировок, пулы записей `_OpaqueRecord`/`_TranslucentRecord`, пулы transient-буферов (`frame_transients.dart`), мемоизация bind’ов материалов и света, статические scratch-буферы для `FragInfo`/`ViewInfo`/`MaskInfo` (`physically_based_material.dart:1630-1700`, `preprocessed_material.dart:276-300, 577-608`). На покадровом горячем пути форка явных крупных лишних аллокаций не найдено.
- **Cross-node batching и общие shadow-атласы в форке уже есть** (`instance_batching.dart`, `scene_encoder.dart:2200-2373`, `shadow_pass.dart:214-219`), но для батчинга нужна одинаковая идентичность геометрии и материала — отсюда находка № 9.
- **`MeshComponent.refreshRenderItems` имеет быстрый путь без пересчёта матриц/bounds**, если версия мирового трансформа, геометрии и флаги не менялись (`mesh_component.dart:179-227`); `InstancedMeshComponent.refreshRenderItem` аналогично (`instanced_mesh_component.dart:58-145`). Это хороший образец для движковых объектов.
- **Кэш пайплайнов процесса уже есть** (`scene_encoder.dart:394-425`): pipeline ключуется парой шейдеров и layout, неудачные пары запоминаются; проблема не в кэше, а в отсутствии своевременного прогрева (№ 11).
- **В форке уже реализован `Scene.warmUp` с `sliceBudget`/`allShadingTiers`/`extraNodes`** (`scene.dart:2309-2425`); движку не хватает интеграции, а не механизма.
- **`SceneView` отделяет repaint от widget-дерева** через `_Repaint` (`scene_view.dart:351-355`), поэтому тик сцены сам по себе не обязан перестраивать Flutter-виджеты; перестройка возникает из-за уведомлений контроллера (№ 1).
- **Движок уже делает статическое слияние для игр** (`SceneController.mergeStatic = true`, `ModelRenderer._mergeStaticNodes`, `LevelBaker` merge/batch): это сокращает число нод и draw call в готовых уровнях; проблема в стоимости самого построения/слияния (№ 4) и в отсутствии переиспользования геометрии для остальных путей (№ 9).
- **Кэш материалов внутри одного rebuild** (`ModelRenderer._materialCache`) корректен и объединяет одинаковые материалы по идентичности; **готовность текстур дедуплицируется по ключу** (`_registered`), поэтому эффекта «rebuild на каждую часть» уже нет — остаётся «rebuild на каждый ключ» (№ 7).
- **Постоянные glTF-рантаймы** (`_gltfRuntimes`) переживают rebuild’ы, контент и клипы не переимпортируются; геометрия/материалы клона шарятся.
- **Текстуры моделей используют nearest и `mipmaps: false`** (`engine_compat/materials.dart:11-25`), что осознанно убирает дорогое построение mip-цепочек на CPU; `TextureCache` кэширует `Future<Texture2D?>` и готовые текстуры, glTF-ассеты кэшируются по имени.
- **`SceneGeometry.raw` загружает GPU-геометрию лениво** (`scene_geometry.dart:27-30`) — для API-геометрии без рендера GPU не трогается; `SpriteFieldLayer` имеет процессный LRU-кэш атласов и переживает `reset()`.
- **Быстрые пути редактора уже внедрены:** `updateObjectTransforms` (для небольших сцен), `rebuildObject`, идемпотентный `applyLighting`/`setShadows`/`setSsao`, `rebuildCount` для регрессий; `LevelLoader` предзагружает ресурсное замыкание перед запеканием, `collectStats` выключен по умолчанию; `initializeEngine` не блокирует `runApp`.
- **`QualityController`** не создаёт покадровую нагрузку: `reportFrame` в горячем цикле движка не вызывается; адаптация и `stats()` (сортировка истории) используются только по запросу/в тестах.

### Итоговый приоритет для Windows/ANGLE и сцен с большим числом объектов

1. Убрать покадровую пересборку вьюпорта и лишние уведомления от камеры (№ 1) — это выигрыш на всех сценах.
2. Убрать `O(F×N)` сканы спрайтов и `O(N²)` поиски по id (№ 2, № 3) — критично для загрузки и больших сцен.
3. Переписать CPU-путь статического слияния/запекания без промежуточных GPU-загрузок и копий (№ 4) — главный выигрыш времени загрузки уровней.
4. Перевести частицы/туман/спрайт-поля на предвычисление и прямую упаковку (№ 6).
5. На Windows отдельно: кэширование CPU-wireframe (№ 8) и интеграция `warmUp`/прогрева пайплайнов (№ 11).
6. Для многих одинаковых объектов — общая геометрия/материалы и включение штатного batching форка (№ 9).

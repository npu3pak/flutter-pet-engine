# example — приложение-пример pet_engine

Статус: фаза 3 выполнена (12 сентября 2026). Приложение-пример на
публичном API движка: каталог фич по группам, диплинки, снимки, визуальные
проверки и стресс-экран.

Назначение:

- показать все возможности движка (текущий каталог — 50 фич в девяти
  группах: сцены, камеры, динамика, размещение, уровни, погода, эффекты,
  проекция, многогранники);
- служить документацией кодом: код максимально нагляден и рассчитан на
  джунов и младших мидлов;
- служить стендом для отладки, визуального тестирования и измерений
  производительности.

Запуск (из каталога example):

```bash
fvm flutter run -d macos --enable-flutter-gpu --enable-impeller
fvm flutter run -d windows --enable-flutter-gpu --profile
```

На Windows Flutter GPU включается программно в `windows/runner/main.cpp`
(`project.set_enable_flutter_gpu(true)`), поэтому release-сборка тоже рисует
через Impeller/Flutter GPU.

Исходники проектов лежат в `assets/Pet/` и `assets/House/`, объявлены в
`pubspec.yaml` по подкаталогам и читаются из бандла через
`AssetProjectSource` — отдельный staging не нужен. Скомпилированные `.fmat`
и шейдерные бандлы хук кладёт в `flutter_scene_generated/` (каталог
генерируется при сборке и не коммитится).

Снимки фич на macOS:

```bash
./tool/deeplink.sh capture <фича> <имя> [delay=мс]
```

Снимки и smoke-паритет на Windows (без FIFO и протокол-хендлера, через
VM-service extension `ext.example.deeplink`):

```bash
fvm dart run tool/windows_parity.dart [--profile] <фича>[:<имя>]...
# снимки: ../temp/screenshots/windows/<имя>.png + .json

# быстрый регресс: все фичи (или список) в одном процессе, без паузы на фичу,
# компактные метрики content/fuchsia/gray; PNG — только для подозрительных
fvm dart run tool/windows_regress.dart [--profile] [--all] [--baseline report.json] [<фича>...]
# отчёт: ../temp/regress_report_<время>.json
```

Правила:

- в `lib/` нет импортов `package:flutter_scene/...`;
- фичи строятся на публичном API `SceneViewport`/`SceneController`/
  `SceneNode`;
- если фича не выражается через API — это повод доработать API, а не
  обойти его.

// Быстрый регресс-прогон example на Windows.
//
// Запускает приложение один раз в `--machine` режиме и одной командой
// `pet-engine-example://regress` проходит список фич внутри приложения:
// каждая фича открывается, снимается viewport и считаются метрики кадра
// (content/fuchsia/gray). PNG сохраняются только для подозрительных фич.
// Это заметно быстрее, чем поднимать отдельный процесс/снимок на фичу.
//
// Использование (из example/):
//   fvm dart run tool/windows_regress.dart [--profile|--release] [--all]
//                                          [--baseline <report.json>] [--strict]
//                                          [<feature>...]
//
// Без списка фич (или с `--all`) прогоняются все фичи каталога. Отчёт
// печатается в stdout и сохраняется в temp/regress_report_<timestamp>.json.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

const String _extension = 'ext.example.deeplink';

Future<void> main(List<String> args) async {
  final mode = args.contains('--profile')
      ? 'profile'
      : args.contains('--release')
      ? 'release'
      : 'debug';
  final strict = args.contains('--strict');
  var baselinePath = '';
  final specs = <String>[];
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg == '--baseline' && i + 1 < args.length) {
      baselinePath = args[++i];
    } else if (!arg.startsWith('--')) {
      specs.add(arg);
    }
  }

  final tempDir = Directory('../temp')..createSync(recursive: true);
  final stamp = DateTime.now().millisecondsSinceEpoch;
  final logFile = File('${tempDir.path}/windows_regress_$stamp.log');
  final logSink = logFile.openWrite();

  final process = await Process.start(
    'cmd',
    [
      '/c',
      'fvm',
      'flutter',
      'run',
      '-d',
      'windows',
      '--machine',
      '--$mode',
      '--enable-flutter-gpu',
      '--dart-define=pet.control=true',
    ],
    workingDirectory: Directory.current.path,
  );
  final lines = process.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .asBroadcastStream();
  final errSub = process.stderr
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen((line) {
        logSink.writeln('[stderr] $line');
        if (line.trim().isNotEmpty) stderr.writeln(line);
      });
  final logSub = lines.listen((line) {
    logSink.writeln(line);
    if (line.contains('Error') || line.contains('Exception')) {
      stdout.writeln(line.length > 300 ? line.substring(0, 300) : line);
    }
  });

  var nextId = 1;
  String? appId;
  final pending = <int, Completer<Map<String, Object?>>>{};
  final events = StreamController<Map<String, Object?>>.broadcast();

  void handleLine(String raw) {
    var text = raw.trim();
    if (text.startsWith('[') && text.endsWith(']')) {
      text = text.substring(1, text.length - 1).trim();
    }
    if (!text.startsWith('{')) return;
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map<String, dynamic>) return;
      final map = decoded.cast<String, Object?>();
      if (map['id'] is int && pending.containsKey(map['id'])) {
        pending.remove(map['id'])!.complete(map);
      }
      final event = map['event'];
      if (event == 'app.start') {
        final params = map['params'];
        if (params is Map && params['appId'] is String) {
          appId = params['appId'] as String;
          events.add(map);
        }
      } else if (event == 'app.started' || event == 'app.debugPort') {
        events.add(map);
      }
    } on FormatException {
      // Non-JSON tool output line.
    }
  }

  lines.listen(handleLine);
  process.stdin.encoding = utf8;
  void send(Map<String, Object?> command) {
    process.stdin.writeln(jsonEncode([command]));
    process.stdin.flush();
  }

  Future<Map<String, Object?>> call(
    String url, {
    Duration timeout = const Duration(minutes: 5),
  }) async {
    var id = nextId++;
    var completer = Completer<Map<String, Object?>>();
    pending[id] = completer;
    Map<String, Object?> request(int requestId) => {
          'method': 'app.callServiceExtension',
          'id': requestId,
          'params': {
            'appId': appId,
            'methodName': _extension,
            'params': {'url': url},
          },
        };
    send(request(id));
    var response = await completer.future.timeout(timeout);
    final start = DateTime.now();
    while ((response['error']?.toString() ?? '').contains(
      'method not available',
    )) {
      if (DateTime.now().difference(start) > const Duration(minutes: 5)) {
        throw StateError('service extension did not appear: $response');
      }
      await Future<void>.delayed(const Duration(seconds: 1));
      id = nextId++;
      completer = Completer<Map<String, Object?>>();
      pending[id] = completer;
      send(request(id));
      response = await completer.future.timeout(timeout);
    }
    return response;
  }

  Future<Map<String, Object?>> decodeResult(
    Map<String, Object?> response,
  ) async {
    if (response['error'] != null) {
      throw StateError('deeplink error: ${response['error']}');
    }
    var result = response['result'];
    if (result is String) result = jsonDecode(result);
    if (result is Map && result['data'] is String) {
      result = jsonDecode(result['data'] as String);
    } else if (result is Map && result['result'] is String) {
      result = jsonDecode(result['result'] as String);
    }
    final map = (result as Map).cast<String, Object?>();
    if (map['ok'] != true) throw StateError('deeplink failed: ${map['error']}');
    return map;
  }

  Future<void> waitForEvent(String event) async {
    final found = events.stream
        .firstWhere((e) => e['event'] == event)
        .timeout(const Duration(minutes: 3));
    final exited = process.exitCode.then<Object?>((code) {
      throw StateError('flutter run завершился до старта приложения (код $code)');
    });
    await Future.any<Object?>([found, exited]);
  }

  try {
    await waitForEvent('app.start');
    await waitForEvent('app.started');
    stdout.writeln('app started ($mode), running regress...');

    final query = StringBuffer('pet-engine-example://regress?save=1');
    if (specs.isNotEmpty) {
      query.write('&features=${Uri.encodeQueryComponent(specs.join(','))}');
    }
    final sw = Stopwatch()..start();
    final result = await decodeResult(await call(query.toString()));
    sw.stop();

    final features = (result['features'] as List? ?? const [])
        .whereType<Map>()
        .map((e) => e.cast<String, Object?>())
        .toList();
    final missing = (result['missing'] as List? ?? const []).cast<Object?>();

    stdout.writeln(
      '${'feature'.padRight(28)} ${'ms'.padLeft(6)} '
      '${'content'.padLeft(8)} ${'fuchsia'.padLeft(8)} '
      '${'gray'.padLeft(7)} flags',
    );
    for (final item in features) {
      final id = '${item['id']}';
      final ms = '${item['ms'] ?? '-'}';
      final content = item['content'];
      final contentText = content is num
          ? '${(content * 100).toStringAsFixed(2)}%'
          : '—';
      final flags = (item['flags'] as List? ?? const []).join(',');
      final error = item['error'];
      stdout.writeln(
        '${id.padRight(28)} ${ms.padLeft(6)} '
        '${contentText.padLeft(8)} '
        '${'${item['fuchsia'] ?? '-'}'.padLeft(8)} '
        '${'${item['gray'] ?? '-'}'.padLeft(7)} '
        '${flags.isEmpty ? 'ok' : flags}'
        '${error == null ? '' : ' error=$error'}',
      );
    }
    final suspectCount = result['suspectCount'] ?? 0;
    stdout.writeln(
      'done: ${features.length} features, suspect=$suspectCount, '
      'missing=${missing.join(',')}, wall=${sw.elapsedMilliseconds}ms',
    );

    var baselineDrops = 0;
    if (baselinePath.isNotEmpty) {
      final file = File(baselinePath);
      if (file.existsSync()) {
        final baseline =
            (jsonDecode(file.readAsStringSync()) as Map).cast<String, Object?>();
        final baseById = <String, Map<String, Object?>>{
          for (final f in (baseline['features'] as List? ?? const []))
            if (f is Map && f['id'] is String)
              f['id'] as String: f.cast<String, Object?>(),
        };
        for (final item in features) {
          final base = baseById['${item['id']}'];
          if (base == null) continue;
          final a = item['content'];
          final b = base['content'];
          if (a is num && b is num && b > 0) {
            final drop = b - a;
            if (drop > 0.005 && drop > b * 0.15) {
              baselineDrops++;
              stdout.writeln(
                'DROP ${item['id']}: content '
                '${(b * 100).toStringAsFixed(2)}% -> '
                '${(a * 100).toStringAsFixed(2)}%',
              );
            }
          }
        }
      }
    }

    final report = <String, Object?>{
      'createdAt': DateTime.now().toUtc().toIso8601String(),
      'mode': mode,
      'elapsedMs': sw.elapsedMilliseconds,
      'features': features,
      'missing': missing,
      'suspectCount': suspectCount,
      'baselineDrops': baselineDrops,
    };
    final reportFile = File('${tempDir.path}/regress_report_$stamp.json');
    reportFile.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(report));
    stdout.writeln('report: ${reportFile.path}');
    stdout.writeln('log: ${logFile.path}');

    final stopId = nextId++;
    final stop = Completer<Map<String, Object?>>();
    pending[stopId] = stop;
    send({
      'method': 'app.stop',
      'id': stopId,
      'params': {'appId': appId},
    });
    await stop.future.timeout(const Duration(seconds: 30), onTimeout: () => {});

    final hardFailure = features.any(
      (item) =>
          item['ok'] != true ||
          item['ready'] != true ||
          item['error'] != null ||
          item['content'] == null,
    );
    final softFailure = suspectCount is int
        ? suspectCount > 0
        : true;
    if (hardFailure ||
        baselineDrops > 0 ||
        (strict && softFailure) ||
        missing.isNotEmpty) {
      exitCode = 1;
    }
  } catch (error) {
    stderr.writeln('regress failed: $error');
    stdout.writeln('log: ${logFile.path}');
    exitCode = 1;
  } finally {
    await logSub.cancel();
    await errSub.cancel();
    await logSink.close();
    process.kill();
  }
}

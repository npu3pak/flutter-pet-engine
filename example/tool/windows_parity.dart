// Windows parity runner for the example app.
//
// Starts `fvm flutter run -d windows --machine`, opens features through the
// app's VM-service deeplink extension and saves built-in viewport captures to
// temp/screenshots/windows. Works without a custom protocol handler or FIFO.
//
// Usage (from example/):
//   fvm dart run tool/windows_parity.dart [--profile] <feature>[:<name>]...
//
// Each argument opens <feature>, waits for its scene, captures it through the
// app's `capture` command and writes <name>.png/<name>.json (name defaults to
// the feature id). A run log with startup/warm-up lines is saved beside the
// screenshots as run.log.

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
  final specs = args.where((a) => !a.startsWith('--')).toList();
  if (specs.isEmpty) {
    stderr.writeln('usage: windows_parity.dart [--profile] <feature>[:<name>]...');
    exit(1);
  }
  final shotsDir = Directory('../temp/screenshots/windows');
  shotsDir.createSync(recursive: true);
  final logFile = File('../temp/windows_parity_${DateTime.now().millisecondsSinceEpoch}.log');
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
    if (line.contains('D3DCompile') ||
        line.contains('[perf') ||
        line.contains('Error') ||
        line.contains('Exception')) {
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
    Duration timeout = const Duration(seconds: 120),
  }) async {
    final id = nextId++;
    final completer = Completer<Map<String, Object?>>();
    pending[id] = completer;
    send({
      'method': 'app.callServiceExtension',
      'id': id,
      'params': {
        'appId': appId,
        'methodName': _extension,
        'params': {'url': url},
      },
    });
    var response = await completer.future.timeout(timeout);
    // The Dart isolate registers its service extensions after
    // initializeEngine(); on Windows the first shader warm-up can take a
    // while, so wait for the extension instead of failing on the first try.
    final start = DateTime.now();
    while ((response['error']?.toString() ?? '').contains(
      'method not available',
    )) {
      if (DateTime.now().difference(start) > const Duration(minutes: 5)) {
        throw StateError('service extension did not appear: $response');
      }
      await Future<void>.delayed(const Duration(seconds: 2));
      final retryId = nextId++;
      final retry = Completer<Map<String, Object?>>();
      pending[retryId] = retry;
      send({
        'method': 'app.callServiceExtension',
        'id': retryId,
        'params': {
          'appId': appId,
          'methodName': _extension,
          'params': {'url': url},
        },
      });
      response = await retry.future.timeout(timeout);
    }
    return response;
  }

  Future<Map<String, Object?>> decodeResult(Map<String, Object?> response) async {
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

  try {
    await events.stream
        .firstWhere((e) => e['event'] == 'app.start')
        .timeout(const Duration(minutes: 5));
    stdout.writeln('app.start ($mode), appId=$appId; waiting for app.started...');
    await events.stream
        .firstWhere((e) => e['event'] == 'app.started')
        .timeout(const Duration(minutes: 5));
    stdout.writeln('app.started; settling first frame');
    // Let the first frame and the app's extension handler settle.
    await Future<void>.delayed(const Duration(seconds: 6));
    for (final spec in specs) {
      final parts = spec.split(':');
      final feature = parts[0];
      final name = parts.length > 1 ? parts[1] : feature;
      final result = await decodeResult(
        await call('pet-engine-example://capture?id=$feature&name=$name&region=viewport'),
      );
      final png = result['png'] as String;
      await File('${shotsDir.path}/$name.png').writeAsBytes(base64Decode(png));
      final meta = result['meta'];
      await File('${shotsDir.path}/$name.json').writeAsString(
        const JsonEncoder.withIndent('  ').convert(meta),
      );
      stdout.writeln('captured ${shotsDir.path}/$name.png ${meta ?? ''}');
    }
    final stopId = nextId++;
    final stop = Completer<Map<String, Object?>>();
    pending[stopId] = stop;
    send({
      'method': 'app.stop',
      'id': stopId,
      'params': {'appId': appId},
    });
    await stop.future.timeout(const Duration(seconds: 30), onTimeout: () => {});
  } finally {
    await logSub.cancel();
    await errSub.cancel();
    await logSink.close();
    process.kill();
    stdout.writeln('log: ${logFile.path}');
  }
}

/// Build-hook helpers for games on pet_engine.
///
/// Games call [petBuildMaterials] from their `hook/build.dart` so their
/// `.fmat` shaders compile through the engine's vendored pipeline without the
/// game depending on the fork directly:
///
/// ```dart
/// import 'package:hooks/hooks.dart';
/// import 'package:pet_engine/build_hooks.dart';
///
/// void main(List<String> args) {
///   build(args, (input, output) async {
///     await petBuildMaterials(buildInput: input, buildOutput: output);
///   });
/// }
/// ```
///
/// Compiled materials and their sidecars land in the app's
/// `flutter_scene_generated/` tree and load by source path.
library;

import 'package:flutter_scene/build_hooks.dart' as fork;
import 'package:hooks/hooks.dart';

/// Compiles the package's `.fmat` materials into the generated asset tree.
Future<void> petBuildMaterials({
  required BuildInput buildInput,
  required BuildOutputBuilder buildOutput,
}) {
  return fork.buildMaterials(
    buildInput: buildInput,
    buildOutput: buildOutput,
  );
}

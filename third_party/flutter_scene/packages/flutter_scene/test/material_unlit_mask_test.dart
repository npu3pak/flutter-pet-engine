import 'package:flutter_scene/scene.dart';
import 'package:flutter_scene/src/gpu/gpu.dart' as gpu;
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' show Vector4;

// Coverage for the fork's unlit MASK alpha mode and the two-sided culling it
// enables. Cutout walls (gates, open doors, fences) stay in the opaque pass
// with a coverage pre-draw, so `doubleSided` is honored.

void main() {
  group('UnlitMaterial MASK alpha mode', () {
    test('defaults to opaque with a 0.5 cutoff', () {
      final material = UnlitMaterial();
      expect(material.alphaMode, AlphaMode.opaque);
      expect(material.alphaCutoff, 0.5);
      expect(material.isOpaque(), isTrue);
      expect(material.depthAlphaMasked, isFalse);
    });

    test('mask is drawn in the opaque pass and depth-masked', () {
      final material = UnlitMaterial()..alphaMode = AlphaMode.mask;
      expect(material.isOpaque(), isTrue);
      expect(material.depthAlphaMasked, isTrue);
    });

    test('mask with sub-1 base alpha stays opaque', () {
      final material = UnlitMaterial()
        ..alphaMode = AlphaMode.mask
        ..baseColorFactor = Vector4(1, 1, 1, 0.5);
      expect(material.isOpaque(), isTrue);
      expect(material.depthAlphaMasked, isTrue);
    });

    test('blend is translucent and never depth-masked', () {
      final material = UnlitMaterial()..alphaMode = AlphaMode.blend;
      expect(material.isOpaque(), isFalse);
      expect(material.depthAlphaMasked, isFalse);
    });

    test('double-sided mask disables back-face culling', () {
      final oneSided = UnlitMaterial()..alphaMode = AlphaMode.mask;
      final twoSided = UnlitMaterial()
        ..alphaMode = AlphaMode.mask
        ..doubleSided = true;
      expect(oneSided.renderCullMode, gpu.CullMode.backFace);
      expect(twoSided.renderCullMode, gpu.CullMode.none);
    });

    test('double-sided opaque still disables back-face culling', () {
      final material = UnlitMaterial()..doubleSided = true;
      expect(material.renderCullMode, gpu.CullMode.none);
    });

    test('blend respects doubleSided (0.24 double-sided translucent)', () {
      final material = UnlitMaterial()
        ..alphaMode = AlphaMode.blend
        ..doubleSided = true;
      expect(material.renderCullMode, gpu.CullMode.none);
    });
  });
}

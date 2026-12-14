import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pet_engine/models.dart';
import 'package:pet_engine/src/scene/model_renderer.dart' show ModelRenderer;
import 'package:pet_engine/src/services/texture_cache.dart';
import 'package:vector_math/vector_math.dart' as vm;

ModelObject _cylinder() => ModelObject(
  id: 'tube',
  name: 'tube',
  kind: 'cylinder',
  dims: const {
    'bottomR': 1.0,
    'topR': 1.0,
    'h': 2.0,
    'segments': 8,
  },
);

// Fork interleaved layout (18 floats per vertex): position, normal, uv0, uv1,
// color, tangent.
const int _floatsPerVertex = 18;

class _Packed {
  _Packed(this.floats, this.indices);
  final List<double> floats;
  final List<int> indices;

  vm.Vector3 position(int index) {
    final base = index * _floatsPerVertex;
    return vm.Vector3(
      floats[base],
      floats[base + 1],
      floats[base + 2],
    );
  }

  vm.Vector3 normal(int index) {
    final base = index * _floatsPerVertex + 3;
    return vm.Vector3(
      floats[base],
      floats[base + 1],
      floats[base + 2],
    );
  }

  int get vertexCount => floats.length ~/ _floatsPerVertex;
}

_Packed _packed(Uint8List bytes, List<int> indices) {
  final data = ByteData.sublistView(bytes);
  final floats = <double>[
    for (var i = 0; i < bytes.length ~/ 4; i++)
      data.getFloat32(i * 4, Endian.host),
  ];
  return _Packed(floats, indices);
}

void _expectCcwMatchesNormals(_Packed data) {
  for (var t = 0; t + 2 < data.indices.length; t += 3) {
    final a = data.indices[t];
    final b = data.indices[t + 1];
    final c = data.indices[t + 2];
    final cross =
        (data.position(b) - data.position(a)).cross(
          data.position(c) - data.position(a),
        );
    expect(cross.length, greaterThan(1e-9));
    expect(cross.dot(data.normal(a)), greaterThan(0));
  }
}

void main() {
  test('cylinder side normals point outward', () {
    final renderer = ModelRenderer(TextureCache());
    final raw = renderer.debugCylinderSideData(_cylinder());
    final data = _packed(raw.vertices, raw.indices);
    expect(data.vertexCount, greaterThan(0));
    for (var i = 0; i < data.vertexCount; i++) {
      final p = data.position(i);
      final radial = vm.Vector3(p.x, 0, p.z).normalized();
      expect(data.normal(i).dot(radial), greaterThan(0.5));
    }
    _expectCcwMatchesNormals(data);
  });

  test('cylinder cap normals use the semantic outward direction', () {
    final renderer = ModelRenderer(TextureCache());
    final obj = _cylinder();
    final bottom = _packed(
      renderer.debugCylinderCapData(obj, top: false).vertices,
      renderer.debugCylinderCapData(obj, top: false).indices,
    );
    final topRaw = renderer.debugCylinderCapData(obj, top: true);
    final top = _packed(topRaw.vertices, topRaw.indices);
    expect(bottom.normal(0).y, closeTo(-1, 1e-9));
    expect(top.normal(0).y, closeTo(1, 1e-9));
    for (var i = 0; i < bottom.vertexCount; i++) {
      expect(bottom.normal(i).y, closeTo(-1, 1e-9));
    }
    for (var i = 0; i < top.vertexCount; i++) {
      expect(top.normal(i).y, closeTo(1, 1e-9));
    }
    _expectCcwMatchesNormals(bottom);
    _expectCcwMatchesNormals(top);
  });
}

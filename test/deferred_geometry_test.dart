import 'dart:typed_data';

import 'package:flutter_scene/scene.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pet_engine/src/render/static_merge.dart';
import 'package:vector_math/vector_math.dart' as vm;

Geometry _deferredQuad() => (GeometryBuilder()
      ..normal(vm.Vector3(0, 0, 1))
      ..texCoord(vm.Vector2(0, 0))
      ..addVertex(vm.Vector3(0, 0, 0))
      ..texCoord(vm.Vector2(1, 0))
      ..addVertex(vm.Vector3(1, 0, 0))
      ..texCoord(vm.Vector2(1, 1))
      ..addVertex(vm.Vector3(1, 1, 0))
      ..texCoord(vm.Vector2(0, 1))
      ..addVertex(vm.Vector3(0, 1, 0))
      ..addTriangle(0, 1, 2)
      ..addTriangle(0, 2, 3))
    .build(deferUpload: true);

Node _node(String name, Geometry geometry, Material material,
    {vm.Matrix4? transform}) {
  return Node(
    name: name,
    mesh: Mesh(geometry, material),
    localTransform: transform,
  );
}

void main() {
  test('deferred geometry exposes its CPU data before GPU upload', () {
    final geometry = _deferredQuad();
    expect(geometry.isReadable, isTrue);
    final peek = geometry.peekMeshData();
    expect(peek, isNotNull);
    expect(peek!.vertexCount, 4);
    expect(peek.positions.length, 12);
    expect(peek.indices, isNotNull);
    expect(peek.indices!.length, 6);

    final extracted = geometry.extractMeshData();
    expect(extracted.vertexCount, 4);
    expect(extracted.positions.length, 12);
    expect(extracted.indices!.length, 6);
  });

  test('mergeStaticNodes merges fresh deferred geometries', () {
    final material = PhysicallyBasedMaterial();
    final a = _node('a', _deferredQuad(), material);
    final b = _node(
      'b',
      _deferredQuad(),
      material,
      transform: vm.Matrix4.translation(vm.Vector3(2, 0, 0)),
    );

    final result = mergeStaticNodes([a, b]);
    expect(result.merged, hasLength(1));
    expect(result.consumed, [a, b]);

    final merged = result.merged.single.mesh!.primitives.first.geometry;
    final data = merged.peekMeshData();
    expect(data, isNotNull);
    expect(data!.vertexCount, 8);
    expect(data.positions.length, 24);
    expect(data.indices!.length, 12);
    // Second quad's local transform was baked into its vertices.
    expect(data.positions[12], closeTo(2, 1e-5));
  });

  test('non-readable nodes are not consumed by a merge group', () {
    final material = PhysicallyBasedMaterial();
    final readableA = _node('a', _deferredQuad(), material);
    final readableB = _node('b', _deferredQuad(), material);
    final unreadable = _node(
      'u',
      MeshGeometry.fromArrays(
        positions: Float32List.fromList(const [0, 0, 0, 1, 0, 0, 0, 1, 0]),
        normals: Float32List.fromList(const [0, 0, 1, 0, 0, 1, 0, 0, 1]),
        texCoords: Float32List.fromList(const [0, 0, 1, 0, 0, 1]),
        indices: const [0, 1, 2],
        retainCpuData: false,
        deferUpload: true,
      ),
      material,
    );
    expect(unreadable.mesh!.primitives.first.geometry.isReadable, isFalse);

    final result = mergeStaticNodes([readableA, readableB, unreadable]);
    expect(result.merged, hasLength(1));
    expect(result.consumed, [readableA, readableB]);
    expect(result.consumed, isNot(contains(unreadable)));
  });
}

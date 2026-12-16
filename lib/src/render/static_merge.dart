import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_scene/scene.dart';
import 'package:vector_math/vector_math.dart' as vm;

/// The result of [mergeStaticNodes]: the new merged nodes and the source
/// nodes they consumed.
class StaticMergeResult {
  const StaticMergeResult(this.merged, this.consumed);

  /// New one-mesh nodes (one per merged group).
  final List<Node> merged;

  /// Source nodes whose geometry was baked into [merged] — the caller must
  /// detach/forget them.
  final List<Node> consumed;
}

/// Merges single-primitive readable [nodes] into one mesh per group, baking
/// each node's local transform into the vertices (and reversing triangle
/// winding for negative-determinant transforms, matching the renderer's
/// per-node winding parity). Groups with fewer than two nodes stay as they
/// are. The group key defaults to the material identity; the level baker
/// passes a shape+material key for its `batch` mode.
///
/// Shared by `ModelRenderer`'s `mergeStatic` and the level baker — one
/// implementation of the merge invariant (global index rebasing + winding).
StaticMergeResult mergeStaticNodes(
  List<Node> nodes, {
  Object Function(Node node, Material material)? groupKey,
}) {
  final groups = <Object, List<Node>>{};
  for (final node in nodes) {
    final mesh = node.mesh;
    if (mesh == null || mesh.primitives.length != 1) continue;
    final primitive = mesh.primitives.first;
    if (!primitive.geometry.isReadable) continue;
    final key = groupKey?.call(node, primitive.material) ?? primitive.material;
    groups.putIfAbsent(key, () => []).add(node);
  }
  final merged = <Node>[];
  final consumed = <Node>[];
  for (final entry in groups.entries) {
    final group = entry.value;
    if (group.length < 2) continue;
    final result = _mergeGroupGeometry(group);
    if (result == null) continue;
    final material = group.first.mesh!.primitives.first.material;
    merged.add(
      Node(
        name: 'merged:${identityHashCode(entry.key)}',
        mesh: Mesh(result.geometry, material),
      )..shadowStatic = true,
    );
    consumed.addAll(result.consumed);
  }
  return StaticMergeResult(merged, consumed);
}

/// Merges a group's readable node geometry straight into typed output arrays:
/// positions/normals/texCoords/colors are transformed and packed directly with
/// no intermediate [GeometryBuilder], no [MeshData] copies and no GPU upload
/// until the merged mesh is first drawn (deferred upload). Returns null when
/// the group has no triangles.
({MeshGeometry geometry, List<Node> consumed})? _mergeGroupGeometry(
  List<Node> group,
) {
  final sources = <(Node, MeshData)>[];
  var totalVertices = 0;
  var totalIndices = 0;
  for (final node in group) {
    final geometry = node.mesh!.primitives.first.geometry;
    final data = geometry.peekMeshData() ?? geometry.extractMeshData();
    if (data.vertexCount == 0) {
      // An empty geometry contributes nothing; a non-empty position/index
      // array with a zero vertex count is inconsistent — reject the whole
      // group rather than silently dropping geometry or consuming nodes.
      if (data.positions.isNotEmpty || (data.indices?.isNotEmpty ?? false)) {
        return null;
      }
      continue;
    }
    if (data.positions.length < data.vertexCount * 3) return null;
    sources.add((node, data));
    totalVertices += data.vertexCount;
    final indices = data.indices;
    totalIndices += indices != null
        ? (indices.length ~/ 3) * 3
        : (data.vertexCount ~/ 3) * 3;
  }
  if (sources.isEmpty || totalIndices == 0) return null;

  final outPositions = Float32List(totalVertices * 3);
  final outNormals = Float32List(totalVertices * 3);
  final outTexCoords = Float32List(totalVertices * 2);
  final outColors = Float32List(totalVertices * 4);
  final List<int> outIndices = totalVertices <= 0x10000
      ? Uint16List(totalIndices)
      : Uint32List(totalIndices);

  // Sticky attribute state across vertices (matches GeometryBuilder's sticky
  // normal/texCoord/color semantics across nodes).
  var nX = 0.0, nY = 0.0, nZ = 1.0;
  var u = 0.0, v = 0.0;
  var cR = 1.0, cG = 1.0, cB = 1.0, cA = 1.0;
  var vertexOut = 0;
  var indexOut = 0;

  for (final (node, data) in sources) {
    final transform = node.localTransform;
    final s = transform.storage;
    final flip = transform.determinant() < 0;
    final base = vertexOut;
    final positions = data.positions;
    final normals = data.normals;
    final texCoords = data.texCoords;
    final colors = data.colors;
    final vertexCount = data.vertexCount;
    for (var i = 0; i < vertexCount; i++) {
      final pi = i * 3;
      final x = positions[pi];
      final y = positions[pi + 1];
      final z = positions[pi + 2];
      final po = vertexOut * 3;
      outPositions[po] = s[0] * x + s[4] * y + s[8] * z + s[12];
      outPositions[po + 1] = s[1] * x + s[5] * y + s[9] * z + s[13];
      outPositions[po + 2] = s[2] * x + s[6] * y + s[10] * z + s[14];
      if (normals != null) {
        final nx = normals[pi];
        final ny = normals[pi + 1];
        final nz = normals[pi + 2];
        final tx = s[0] * nx + s[4] * ny + s[8] * nz;
        final ty = s[1] * nx + s[5] * ny + s[9] * nz;
        final tz = s[2] * nx + s[6] * ny + s[10] * nz;
        final len = math.sqrt(tx * tx + ty * ty + tz * tz);
        if (len > 1e-12) {
          nX = tx / len;
          nY = ty / len;
          nZ = tz / len;
        } else {
          nX = 0.0;
          nY = 0.0;
          nZ = 1.0;
        }
      }
      outNormals[po] = nX;
      outNormals[po + 1] = nY;
      outNormals[po + 2] = nZ;
      if (texCoords != null) {
        u = texCoords[i * 2];
        v = texCoords[i * 2 + 1];
      }
      final to = vertexOut * 2;
      outTexCoords[to] = u;
      outTexCoords[to + 1] = v;
      if (colors != null) {
        final ci = i * 4;
        cR = colors[ci];
        cG = colors[ci + 1];
        cB = colors[ci + 2];
        cA = colors[ci + 3];
      } else {
        cR = 1.0;
        cG = 1.0;
        cB = 1.0;
        cA = 1.0;
      }
      final co = vertexOut * 4;
      outColors[co] = cR;
      outColors[co + 1] = cG;
      outColors[co + 2] = cB;
      outColors[co + 3] = cA;
      vertexOut++;
    }
    final indices = data.indices;
    if (indices != null) {
      for (var t = 0; t + 2 < indices.length; t += 3) {
        final a = base + indices[t];
        var b = base + indices[t + 1];
        var c = base + indices[t + 2];
        if (flip) {
          final swap = b;
          b = c;
          c = swap;
        }
        outIndices[indexOut++] = a;
        outIndices[indexOut++] = b;
        outIndices[indexOut++] = c;
      }
    } else {
      for (var t = 0; t + 2 < vertexCount; t += 3) {
        final a = base + t;
        var b = base + t + 1;
        var c = base + t + 2;
        if (flip) {
          final swap = b;
          b = c;
          c = swap;
        }
        outIndices[indexOut++] = a;
        outIndices[indexOut++] = b;
        outIndices[indexOut++] = c;
      }
    }
  }
  if (indexOut == 0) return null;
  final indices = indexOut == outIndices.length
      ? outIndices
      : (outIndices is Uint16List
          ? Uint16List.sublistView(outIndices, 0, indexOut)
          : Uint32List.sublistView(outIndices as Uint32List, 0, indexOut));
  return (
    geometry: MeshGeometry.fromArrays(
      positions: outPositions,
      normals: outNormals,
      texCoords: outTexCoords,
      colors: outColors,
      indices: indices,
      deferUpload: true,
      takeCpuOwnership: true,
    ),
    // Every node of the group was either included in the merged mesh or had
    // a genuinely empty geometry, so all of them can be replaced safely.
    consumed: group,
  );
}

/// Appends [node]'s single-primitive geometry to [builder] with its local
/// transform baked into positions and normals. Triangle indices are rebased
/// on the builder's current vertex count (the global-index trap).
void appendNodeGeometry(GeometryBuilder builder, Node node) {
  final geometry = node.mesh!.primitives.first.geometry;
  final data = geometry.extractMeshData();
  final transform = node.localTransform;
  final s = transform.storage;
  // The renderer flips cull winding for negative-determinant transforms;
  // baking the transform into vertices drops that compensation, so the
  // triangle order is reversed here instead.
  final flip = transform.determinant() < 0;
  final positions = data.positions;
  final normals = data.normals;
  final texCoords = data.texCoords;
  final colors = data.colors;
  final base = builder.vertexCount;
  for (var i = 0; i < data.vertexCount; i++) {
    final x = positions[i * 3];
    final y = positions[i * 3 + 1];
    final z = positions[i * 3 + 2];
    if (normals != null) {
      final nx = normals[i * 3];
      final ny = normals[i * 3 + 1];
      final nz = normals[i * 3 + 2];
      final tx = s[0] * nx + s[4] * ny + s[8] * nz;
      final ty = s[1] * nx + s[5] * ny + s[9] * nz;
      final tz = s[2] * nx + s[6] * ny + s[10] * nz;
      final len = math.sqrt(tx * tx + ty * ty + tz * tz);
      builder.normal(len > 1e-12
          ? vm.Vector3(tx / len, ty / len, tz / len)
          : vm.Vector3(0, 0, 1));
    }
    if (texCoords != null) {
      builder.texCoord(vm.Vector2(texCoords[i * 2], texCoords[i * 2 + 1]));
    }
    if (colors != null) {
      builder.color(vm.Vector4(
          colors[i * 4], colors[i * 4 + 1], colors[i * 4 + 2], colors[i * 4 + 3]));
    } else {
      builder.color(vm.Vector4(1, 1, 1, 1));
    }
    builder.addVertex(vm.Vector3(
      s[0] * x + s[4] * y + s[8] * z + s[12],
      s[1] * x + s[5] * y + s[9] * z + s[13],
      s[2] * x + s[6] * y + s[10] * z + s[14],
    ));
  }
  final indices = data.indices;
  if (indices != null) {
    for (var t = 0; t + 2 < indices.length; t += 3) {
      final a = base + indices[t];
      var b = base + indices[t + 1];
      var c = base + indices[t + 2];
      if (flip) {
        final swap = b;
        b = c;
        c = swap;
      }
      builder.addTriangle(a, b, c);
    }
  } else {
    for (var t = 0; t + 2 < data.vertexCount; t += 3) {
      final a = base + t;
      var b = base + t + 1;
      var c = base + t + 2;
      if (flip) {
        final swap = b;
        b = c;
        c = swap;
      }
      builder.addTriangle(a, b, c);
    }
  }
}

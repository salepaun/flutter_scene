// Covers Geometry.releaseCpuData: a geometry can drop the CPU-side copy it
// retained at upload, after which it is not readable (no extract, no
// raycast data) and a later retain makes it readable again. Uses stub
// geometry so no Flutter GPU context is needed.

import 'dart:typed_data';

import 'package:flutter_scene/scene.dart';
import 'package:flutter_scene/src/gpu/gpu.dart' as gpu;
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart';

class _StubGeometry extends Geometry {
  _StubGeometry(Float32List positions) {
    retain(positions);
  }

  void retain(Float32List positions) {
    setRaycastAttributes(positions: positions);
    setVertexStreams(const [], positions.length ~/ 3);
  }

  @override
  void bind(
    gpu.RenderPass pass,
    TransientWriter transientsBuffer,
    Matrix4 modelTransform,
    Matrix4 cameraTransform,
    Vector3 cameraPosition, {
    gpu.Shader? shaderOverride,
    double depthBias = 0.0,
  }) {
    throw UnsupportedError('Stub geometry is not renderable');
  }
}

void main() {
  final triangle = Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]);

  test('a retained geometry is readable and extracts its mesh', () {
    final g = _StubGeometry(triangle);
    expect(g.isReadable, isTrue);
    expect(g.extractMeshData().vertexCount, 3);
  });

  test('releasing drops the CPU copy: not readable, nothing to raycast', () {
    final g = _StubGeometry(triangle)..releaseCpuData();
    expect(g.isReadable, isFalse);
    expect(g.extractMeshData, throwsStateError);
    // ignore: invalid_use_of_internal_member
    final data = g.cpuMeshData;
    expect(data.positions, isNull);
    expect(data.vertices, isNull);
    expect(data.indices, isNull);
    // What is drawn is untouched.
    expect(data.vertexCount, 3);
  });

  test('releasing twice is harmless, and retaining again reads again', () {
    final g = _StubGeometry(triangle)
      ..releaseCpuData()
      ..releaseCpuData();
    g.retain(triangle);
    expect(g.isReadable, isTrue);
    expect(g.extractMeshData().vertexCount, 3);
  });
}

// Covers the parts of GpuMemory that need no GPU: the bytes a texel of each
// format takes, and the owner an allocation would be recorded under, which
// follows the zone across awaits.

import 'package:flutter_scene/scene.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('bytes a texel: by the format name, on any backend', () {
    expect(GpuMemory.bytesPerTexel('r8g8b8a8UNormInt'), 4);
    expect(GpuMemory.bytesPerTexel('r8g8b8a8UNormIntSRGB'), 4);
    expect(GpuMemory.bytesPerTexel('b8g8r8a8UNormInt'), 4);
    expect(GpuMemory.bytesPerTexel('r16g16b16a16Float'), 8);
    expect(GpuMemory.bytesPerTexel('r32g32b32a32Float'), 16);
    expect(GpuMemory.bytesPerTexel('r32Float'), 4);
    expect(GpuMemory.bytesPerTexel('d32FloatS8UInt'), 5);
    expect(GpuMemory.bytesPerTexel('r8UNormInt'), 1);
    expect(GpuMemory.bytesPerTexel('r8g8UNormInt'), 2);
  });

  test('block-compressed formats give their average', () {
    expect(GpuMemory.bytesPerTexel('astc4x4'), 1);
    expect(GpuMemory.bytesPerTexel('astc8x8'), 0.25);
    expect(GpuMemory.bytesPerTexel('bc1'), 0.5);
    expect(GpuMemory.bytesPerTexel('bc7'), 1);
  });

  test('the owner follows the zone, across an await, and nests', () async {
    expect(GpuMemory.currentOwner, isNull);
    await GpuMemory.runWithOwner('players', () async {
      expect(GpuMemory.currentOwner, 'players');
      await Future<void>.delayed(Duration.zero);
      expect(GpuMemory.currentOwner, 'players');
      GpuMemory.runWithOwner('faces', () {
        expect(GpuMemory.currentOwner, 'faces');
      });
      expect(GpuMemory.currentOwner, 'players');
    });
    expect(GpuMemory.currentOwner, isNull);
  });

  test('with nothing created, nothing is counted', () {
    expect(GpuMemory.totalBytes, 0);
    expect(GpuMemory.groups(), isEmpty);
  });
}

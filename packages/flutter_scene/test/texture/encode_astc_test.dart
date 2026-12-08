import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:scene_world_3d/src/texture/block/transcode_astc.dart';
import 'package:scene_world_3d/src/texture/block/universal_block.dart';
import 'package:flutter_test/flutter_test.dart';

double _psnrRgb(Uint8List a, Uint8List b) {
  var sum = 0.0;
  var count = 0;
  for (var i = 0; i < a.length; i += 4) {
    for (var c = 0; c < 3; c++) {
      final d = a[i + c] - b[i + c];
      sum += d * d;
      count++;
    }
  }
  final mse = sum / count;
  return mse == 0 ? double.infinity : 10 * (math.log(65025 / mse) / math.ln10);
}

int _blockCount(int w, int h) => ((w + 3) ~/ 4) * ((h + 3) ~/ 4);

Uint8List _viaTranscode(Uint8List rgba, int w, int h) => decodeAstc4x4ToRgba8(
  transcodeUniversalToAstc4x4(
    encodeUniversalBlocks(rgba, w, h),
    _blockCount(w, h),
  ),
  w,
  h,
);

Uint8List _viaDirect(Uint8List rgba, int w, int h) =>
    decodeAstc4x4ToRgba8Exact(encodeRgbaToAstc4x4(rgba, w, h), w, h);

/// A smooth skin-like field with fine detail and hard edges: the content
/// block compression struggles with.
Uint8List _natural(int w, int h, int seed) {
  final r = math.Random(seed);
  final out = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final i = (y * w + x) * 4;
      final s = math.sin(x / 9.0) * math.cos(y / 13.0);
      final edge = ((x ~/ 11) + (y ~/ 7)).isEven ? 40 : 0;
      out[i] = (150 + 60 * s + edge + r.nextInt(12)).round().clamp(0, 255);
      out[i + 1] = (110 + 40 * s + edge ~/ 2 + r.nextInt(12)).round().clamp(
        0,
        255,
      );
      out[i + 2] = (90 + 30 * s + r.nextInt(12)).round().clamp(0, 255);
      out[i + 3] = 255;
    }
  }
  return out;
}

void main() {
  group('direct RGBA -> ASTC 4x4', () {
    test('writes 16 bytes a block, the 16-level block mode, CEM 8', () {
      final rgba = _natural(16, 8, 1);
      final astc = encodeRgbaToAstc4x4(rgba, 16, 8);
      expect(astc.length, _blockCount(16, 8) * 16);
      expect(astc[0] | ((astc[1] & 0x7) << 8), 0x242);
      expect(((astc[1] | (astc[2] << 8)) >> 5) & 0xF, 8);
    });

    test('keeps a solid colour within the endpoint precision', () {
      const w = 8, h = 8;
      final rgba = Uint8List(w * h * 4);
      for (var i = 0; i < w * h; i++) {
        rgba.setAll(i * 4, [200, 120, 61, 255]);
      }
      expect(_psnrRgb(rgba, _viaDirect(rgba, w, h)), greaterThan(48));
    });

    // On face textures the gap is about 3 dB (49.6 against 46.8); this
    // pattern, noise over hard edges, is harder for any single-partition fit.
    test('beats the universal-block transcode on natural content', () {
      const w = 64, h = 64;
      final rgba = _natural(w, h, 7);
      final direct = _psnrRgb(rgba, _viaDirect(rgba, w, h));
      final transcode = _psnrRgb(rgba, _viaTranscode(rgba, w, h));
      expect(direct, greaterThan(transcode + 0.5));
    });

    test('a band of block rows is the same bytes as the whole', () {
      const w = 20, h = 24;
      final rgba = _natural(w, h, 3);
      final whole = encodeRgbaToAstc4x4(rgba, w, h);
      final band = encodeRgbaToAstc4x4(
        rgba,
        w,
        h,
        firstBlockRow: 2,
        blockRows: 3,
      );
      expect(band, whole.sublist(2 * 5 * 16, 5 * 5 * 16));
    });

    test('non-opaque blocks keep the RGBA endpoint mode', () {
      final rgba = _natural(4, 4, 2);
      rgba[3] = 10;
      final astc = encodeRgbaToAstc4x4(rgba, 4, 4);
      expect(((astc[1] | (astc[2] << 8)) >> 5) & 0xF, 12);
    });

    test('writes a sample for an outside decoder (ASTC_CHECK_DIR)', () {
      final dir = Platform.environment['ASTC_CHECK_DIR'];
      if (dir == null) return;
      const w = 64, h = 64;
      final rgba = _natural(w, h, 11);
      File('$dir/src.rgba').writeAsBytesSync(rgba);
      File('$dir/enc.astc').writeAsBytesSync(encodeRgbaToAstc4x4(rgba, w, h));
      File('$dir/ours.rgba').writeAsBytesSync(_viaDirect(rgba, w, h));
    });
  });
}

// Transcodes our 4x4 block format to ASTC 4x4 LDR (the Apple / modern-mobile
// family), plus a CPU decoder for testing.
//
// We emit ONE fixed ASTC configuration so the encoder stays tractable:
//   - 4x4 block footprint, 4x4 weight grid (16 weights, one per texel)
//   - single plane, single partition
//   - color endpoint mode 8 (LDR RGB direct), 6 endpoint integers
//   - 8-bit (QUANT_256) endpoints, 3-bit (range 7) weights, both pure-bit ISE
//
// Block layout (128 bits, byte 0 = bits 0..7):
//   bits [10:0]   block mode 0x53 (4x4 grid, range 7, single plane)
//   bits [12:11]  partition count - 1 = 0
//   bits [16:13]  CEM = 8
//   bits [64:17]  endpoints v0..v5, 8 bits each, LSB-first
//   bits [79:65]  unused
//   bits [127:80] weights, 16 x 3 bits, written reversed from bit 127 down
//
// Blocks whose alpha endpoints are not fully opaque switch to color endpoint
// mode 12 (LDR RGBA direct). CEM 12 needs 8 endpoint integers, which no
// longer fit at 8 bits in the 63 bits below the weights, so they encode at
// the quantization the decoder derives: range 0..191 (a trit plus 6 bits)
// via the trit integer sequence encoding. The trit packing and the range-191
// unquantization follow the reference implementations (ARM astc-encoder's
// sequence tables, google/astc-codec's unquantization), verified against
// their published tables.
//
// The exact A/B size-field bit positions, the weight bit-reversal, and the
// endpoint ordering are reconstructed from the ASTC spec and reference
// decoders; GPU acceptance of these bytes is confirmed by on-device rendering.
// TODO(texture-compression): widen beyond these configs (other ranges, dual
// plane for uncorrelated channels).

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:scene_world_3d/src/texture/block/universal_block.dart';

/// Bytes per ASTC 4x4 block.
const int kAstcBlockBytes = 16;

const int _astcBlockMode = 0x53; // 4x4 grid, weight range 7, single plane
const int _astcCem = 8; // LDR RGB direct
const int _astcCemRgba = 12; // LDR RGBA direct
const int _weightLevels = 8; // range 7 -> 0..7
const int _weightBits = 3;
const int _numWeights = 16;
const int _weightDataBits = _numWeights * _weightBits; // 48 (weights at 127:80)
const int _endpointStartBit = 17;

/// Transcodes packed universal blocks to packed ASTC 4x4 LDR blocks.
/// [blockCount] is the number of 4x4 blocks.
Uint8List transcodeUniversalToAstc4x4(Uint8List blocks, int blockCount) {
  final out = Uint8List(blockCount * kAstcBlockBytes);
  for (var b = 0; b < blockCount; b++) {
    _transcodeBlock(blocks, b * kBlockBytes, out, b * kAstcBlockBytes);
  }
  return out;
}

void _setBit(Uint8List blk, int base, int bit, int value) {
  if (value != 0) blk[base + (bit >> 3)] |= 1 << (bit & 7);
}

void _setBits(Uint8List blk, int base, int start, int count, int value) {
  for (var j = 0; j < count; j++) {
    _setBit(blk, base, start + j, (value >> j) & 1);
  }
}

int _round(double v) => (v + 0.5).floor();

void _transcodeBlock(Uint8List src, int si, Uint8List out, int oi) {
  if (src[si + 3] != 255 || src[si + 7] != 255) {
    _transcodeBlockRgba(src, si, out, oi);
    return;
  }
  final e0 = [src[si], src[si + 1], src[si + 2]];
  final e1 = [src[si + 4], src[si + 5], src[si + 6]];

  // Order endpoints so the higher-luma one is the odd (v1,v3,v5) endpoint; with
  // sum(odd) >= sum(even) the decoder takes the direct path (no blue contract).
  final sum0 = e0[0] + e0[1] + e0[2];
  final sum1 = e1[0] + e1[1] + e1[2];
  final low = sum1 >= sum0 ? e0 : e1;
  final high = sum1 >= sum0 ? e1 : e0;
  final flip = sum1 < sum0;

  // Config.
  _setBits(out, oi, 0, 11, _astcBlockMode);
  _setBits(out, oi, 11, 2, 0); // 1 partition
  _setBits(out, oi, 13, 4, _astcCem);

  // Endpoints v0..v5 = (low.r, high.r, low.g, high.g, low.b, high.b), 8 bits.
  final v = [low[0], high[0], low[1], high[1], low[2], high[2]];
  var pos = _endpointStartBit;
  for (final value in v) {
    _setBits(out, oi, pos, 8, value);
    pos += 8;
  }

  // Weights: build the ISE bitstream (LSB-first per weight, weights in raster
  // order), then place it reversed into the top of the block.
  final ws = Uint8List(_weightDataBits);
  for (var i = 0; i < _numWeights; i++) {
    final byte = src[si + 8 + (i >> 1)];
    final w16 = i.isEven ? byte & 0x0F : (byte >> 4) & 0x0F;
    final t = (flip ? (15 - w16) : w16) / 15.0;
    final w = _round(t * (_weightLevels - 1)).clamp(0, _weightLevels - 1);
    for (var b = 0; b < _weightBits; b++) {
      ws[i * _weightBits + b] = (w >> b) & 1;
    }
  }
  for (var k = 0; k < _weightDataBits; k++) {
    _setBit(out, oi, 127 - k, ws[k]);
  }
}

int _getBit(Uint8List blk, int base, int bit) =>
    (blk[base + (bit >> 3)] >> (bit & 7)) & 1;

int _getBits(Uint8List blk, int base, int start, int count) {
  var value = 0;
  for (var j = 0; j < count; j++) {
    value |= _getBit(blk, base, start + j) << j;
  }
  return value;
}

/// Decodes packed ASTC 4x4 blocks (our fixed configs only) to rgba8, for
/// tests. Handles the CEM 8 (RGB) and CEM 12 (RGBA, range-191 endpoints)
/// blocks the transcoder emits.
Uint8List decodeAstc4x4ToRgba8(Uint8List astc, int width, int height) {
  final blocksX = (width + kBlockDim - 1) ~/ kBlockDim;
  final blocksY = (height + kBlockDim - 1) ~/ kBlockDim;
  final out = Uint8List(width * height * 4);
  for (var by = 0; by < blocksY; by++) {
    for (var bx = 0; bx < blocksX; bx++) {
      final base = (by * blocksX + bx) * kAstcBlockBytes;
      final cem = _getBits(astc, base, 13, 4);

      final List<int> low, high;
      if (cem == _astcCemRgba) {
        final q = _readTritIse(astc, base, _endpointStartBit, 8);
        var e0 = [for (var k = 0; k < 8; k += 2) _unquant192(q[k])];
        var e1 = [for (var k = 1; k < 8; k += 2) _unquant192(q[k])];
        if (e1[0] + e1[1] + e1[2] < e0[0] + e0[1] + e0[2]) {
          // Swapped endpoints take the blue-contract path (the transcoder
          // always orders to avoid this; mirrored here for completeness).
          final t = e0;
          e0 = e1;
          e1 = t;
          for (final e in [e0, e1]) {
            e[0] = (e[0] + e[2]) >> 1;
            e[1] = (e[1] + e[2]) >> 1;
          }
        }
        low = e0;
        high = e1;
      } else {
        final v = List<int>.filled(6, 0);
        var pos = _endpointStartBit;
        for (var k = 0; k < 6; k++) {
          v[k] = _getBits(astc, base, pos, 8);
          pos += 8;
        }
        low = [v[0], v[2], v[4], 255];
        high = [v[1], v[3], v[5], 255];
      }

      // Weights (reverse the placement).
      final ws = Uint8List(_weightDataBits);
      for (var k = 0; k < _weightDataBits; k++) {
        ws[k] = _getBit(astc, base, 127 - k);
      }

      for (var i = 0; i < _numWeights; i++) {
        var w = 0;
        for (var b = 0; b < _weightBits; b++) {
          w |= ws[i * _weightBits + b] << b;
        }
        final y = i ~/ 4;
        final x = i % 4;
        final dy = by * 4 + y;
        final dx = bx * 4 + x;
        if (dy >= height || dx >= width) continue;
        final dst = (dy * width + dx) * 4;
        for (var c = 0; c < 4; c++) {
          out[dst + c] = low[c] + (high[c] - low[c]) * w ~/ (_weightLevels - 1);
        }
      }
    }
  }
  return out;
}

// ───── CEM 12 (RGBA) blocks ─────

/// Decodes the five trits packed into one ISE byte [t], per the spec's bit
/// manipulation (verified against the ARM reference tables).
List<int> _decodeTrits(int t) {
  int c;
  int t4, t3;
  if ((t >> 2) & 0x7 == 0x7) {
    c = (((t >> 5) & 0x7) << 2) | (t & 0x3);
    t4 = 2;
    t3 = 2;
  } else {
    c = t & 0x1F;
    if ((t >> 5) & 0x3 == 0x3) {
      t4 = 2;
      t3 = (t >> 7) & 1;
    } else {
      t4 = (t >> 7) & 1;
      t3 = (t >> 5) & 0x3;
    }
  }
  int t2, t1, t0;
  if (c & 0x3 == 0x3) {
    t2 = 2;
    t1 = (c >> 4) & 1;
    final c3 = (c >> 3) & 1;
    t0 = (c3 << 1) | (((c >> 2) & 1) & (1 - c3));
  } else if ((c >> 2) & 0x3 == 0x3) {
    t2 = 2;
    t1 = 2;
    t0 = c & 0x3;
  } else {
    t2 = (c >> 4) & 1;
    t1 = (c >> 2) & 0x3;
    final c1 = (c >> 1) & 1;
    t0 = (c1 << 1) | ((c & 1) & (1 - c1));
  }
  return [t0, t1, t2, t3, t4];
}

/// trit-quintuplet key (t0 + 3 t1 + 9 t2 + 27 t3 + 81 t4) -> packed ISE byte.
final Map<int, int> _integerOfTrits = () {
  final map = <int, int>{};
  for (var t = 0; t < 256; t++) {
    final trits = _decodeTrits(t);
    final key =
        trits[0] + 3 * trits[1] + 9 * trits[2] + 27 * trits[3] + 81 * trits[4];
    map.putIfAbsent(key, () => t);
  }
  return map;
}();

/// Unquantizes a range-191 value (trit * 64 + 6-bit mantissa) to 8 bits.
int _unquant192(int v) {
  final trit = v ~/ 64;
  final m = v & 0x3F;
  final a = (m & 1) != 0 ? 0x1FF : 0;
  final x = (m >> 1) & 0x1F;
  final b = (x >> 4) | (x << 4);
  var t = trit * 5 + b;
  t ^= a;
  return (a & 0x80) | (t >> 2);
}

/// 8-bit target -> nearest range-191 quantized value.
final List<int> _quant192 = () {
  final lookup = List<int>.filled(256, 0);
  for (var target = 0; target < 256; target++) {
    var best = 0;
    var bestError = 1 << 30;
    for (var v = 0; v < 192; v++) {
      final error = (_unquant192(v) - target).abs();
      if (error < bestError) {
        bestError = error;
        best = v;
      }
    }
    lookup[target] = best;
  }
  return lookup;
}();

// Per-element trit-bit widths and shifts within a five-value ISE block.
const List<int> _tritBitCounts = [2, 2, 1, 2, 1];
const List<int> _tritBitShifts = [0, 2, 4, 5, 7];

/// Writes [values] (range-191 quantized) as a trit ISE stream at [startBit].
void _writeTritIse(Uint8List out, int oi, int startBit, List<int> values) {
  var pos = startBit;
  for (var blockStart = 0; blockStart < values.length; blockStart += 5) {
    final n = values.length - blockStart < 5 ? values.length - blockStart : 5;
    var key = 0;
    var scale = 1;
    for (var k = 0; k < n; k++) {
      key += (values[blockStart + k] ~/ 64) * scale;
      scale *= 3;
    }
    final t = _integerOfTrits[key]!;
    for (var k = 0; k < n; k++) {
      _setBits(out, oi, pos, 6, values[blockStart + k] & 0x3F);
      pos += 6;
      _setBits(
        out,
        oi,
        pos,
        _tritBitCounts[k],
        (t >> _tritBitShifts[k]) & ((1 << _tritBitCounts[k]) - 1),
      );
      pos += _tritBitCounts[k];
    }
  }
}

/// Reads [count] range-191 values from a trit ISE stream at [startBit].
List<int> _readTritIse(Uint8List blk, int base, int startBit, int count) {
  final values = List<int>.filled(count, 0);
  var pos = startBit;
  for (var blockStart = 0; blockStart < count; blockStart += 5) {
    final n = count - blockStart < 5 ? count - blockStart : 5;
    final mantissas = List<int>.filled(n, 0);
    var t = 0;
    for (var k = 0; k < n; k++) {
      mantissas[k] = _getBits(blk, base, pos, 6);
      pos += 6;
      t |= _getBits(blk, base, pos, _tritBitCounts[k]) << _tritBitShifts[k];
      pos += _tritBitCounts[k];
    }
    final trits = _decodeTrits(t);
    for (var k = 0; k < n; k++) {
      values[blockStart + k] = trits[k] * 64 + mantissas[k];
    }
  }
  return values;
}

void _transcodeBlockRgba(Uint8List src, int si, Uint8List out, int oi) {
  final q0 = [for (var c = 0; c < 4; c++) _quant192[src[si + c]]];
  final q1 = [for (var c = 0; c < 4; c++) _quant192[src[si + 4 + c]]];

  // The decoder takes the direct (no blue-contract) path when the unquantized
  // sum of the odd (v1, v3, v5) endpoints is >= the even sum; order the
  // higher-luma endpoint odd and flip the weights to match.
  int lumaSum(List<int> q) =>
      _unquant192(q[0]) + _unquant192(q[1]) + _unquant192(q[2]);
  final flip = lumaSum(q1) < lumaSum(q0);
  final low = flip ? q1 : q0;
  final high = flip ? q0 : q1;

  _setBits(out, oi, 0, 11, _astcBlockMode);
  _setBits(out, oi, 11, 2, 0); // 1 partition
  _setBits(out, oi, 13, 4, _astcCemRgba);
  _writeTritIse(out, oi, _endpointStartBit, [
    low[0],
    high[0],
    low[1],
    high[1],
    low[2],
    high[2],
    low[3],
    high[3],
  ]);
  _writeWeights(out, oi, src, si, flip);
}

/// Writes the 16 x 3-bit weight grid (shared by the CEM 8 and CEM 12 paths).
void _writeWeights(Uint8List out, int oi, Uint8List src, int si, bool flip) {
  final ws = Uint8List(_weightDataBits);
  for (var i = 0; i < _numWeights; i++) {
    final byte = src[si + 8 + (i >> 1)];
    final w16 = i.isEven ? byte & 0x0F : (byte >> 4) & 0x0F;
    final t = (flip ? (15 - w16) : w16) / 15.0;
    final w = _round(t * (_weightLevels - 1)).clamp(0, _weightLevels - 1);
    for (var b = 0; b < _weightBits; b++) {
      ws[i * _weightBits + b] = (w >> b) & 1;
    }
  }
  for (var k = 0; k < _weightDataBits; k++) {
    _setBit(out, oi, 127 - k, ws[k]);
  }
}

// ───── Direct RGBA -> ASTC 4x4 encoder ─────
//
// The transcoder above starts from a universal block (one endpoint line,
// 4-bit weights) and re-quantizes it to 3-bit weights: precision is lost
// twice. This encoder fits each block from the pixels themselves, in a
// configuration that spends ASTC's 128 bits better for opaque blocks:
//   - block mode 0x242: 4x4 grid, weight range 15 (16 levels, 64 bits)
//   - color endpoint mode 8 (LDR RGB direct); the 47 bits left after the
//     weights and the 17-bit header hold the six endpoints at range 191
//     (a trit plus 6 bits each, 46 bits), the range the decoder derives
// Each block's endpoints start on its principal axis and are refined by
// least squares against the quantized weights, judged by the decoder's exact
// integer interpolation. Non-opaque blocks keep the transcoder's CEM 12
// configuration (weights range 7, RGBA endpoints at range 191).

const int _directBlockMode = 0x242; // 4x4 grid, weight range 15, single plane
const int _directWeightBits = 4;

/// ASTC's unquantized weight (0..64) of each 4-bit weight.
final List<int> _weight16To64 = [
  for (var w = 0; w < 16; w++)
    (() {
      final v = (w << 2) | (w >> 2);
      return v > 32 ? v + 1 : v;
    })(),
];

/// The decoder's LDR interpolation of one 8-bit channel (UNORM8 output).
int _lerpLdr(int e0, int e1, int w64) {
  final c0 = (e0 << 8) | e0;
  final c1 = (e1 << 8) | e1;
  return ((c0 * (64 - w64) + c1 * w64 + 32) >> 6) >> 8;
}

/// Encodes [width] x [height] rgba8 pixels straight to packed ASTC 4x4 LDR
/// blocks. Dimensions need not be multiples of four (edge texels are
/// replicated). [firstBlockRow] and [blockRows] encode a horizontal band of
/// block rows only, for splitting the work across isolates.
Uint8List encodeRgbaToAstc4x4(
  Uint8List rgba,
  int width,
  int height, {
  int firstBlockRow = 0,
  int? blockRows,
}) {
  if (rgba.length < width * height * 4) {
    throw ArgumentError('rgba is too small for ${width}x$height');
  }
  final blocksX = (width + 3) ~/ 4;
  final blocksY = (height + 3) ~/ 4;
  final rows = blockRows ?? (blocksY - firstBlockRow);
  final out = Uint8List(blocksX * rows * kAstcBlockBytes);
  final texel = Int32List(64);
  final scratch = _DirectScratch();
  for (var by = 0; by < rows; by++) {
    for (var bx = 0; bx < blocksX; bx++) {
      var opaque = true;
      for (var i = 0; i < 16; i++) {
        final y = math.min((firstBlockRow + by) * 4 + (i >> 2), height - 1);
        final x = math.min(bx * 4 + (i & 3), width - 1);
        final s = (y * width + x) * 4;
        for (var c = 0; c < 4; c++) {
          texel[i * 4 + c] = rgba[s + c];
        }
        if (rgba[s + 3] != 255) opaque = false;
      }
      final oi = (by * blocksX + bx) * kAstcBlockBytes;
      if (opaque) {
        _encodeDirectBlock(texel, out, oi, scratch);
      } else {
        final px = Uint8List(64);
        for (var i = 0; i < 64; i++) {
          px[i] = texel[i];
        }
        _transcodeBlockRgba(encodeUniversalBlocks(px, 4, 4), 0, out, oi);
      }
    }
  }
  return out;
}

class _DirectScratch {
  final Float64List p = Float64List(48);
  final Int32List w = Int32List(16);
  final Int32List bestW = Int32List(16);
  final Int32List q = Int32List(6);
  final Int32List bestQ = Int32List(6);
}

/// Squared error of the block decoded with endpoints [u0], [u1] (8-bit,
/// unquantized) and choosing each texel's best weight into [w].
int _fitWeights(Float64List p, List<int> u0, List<int> u1, Int32List w) {
  final dr = u1[0] - u0[0], dg = u1[1] - u0[1], db = u1[2] - u0[2];
  final len2 = dr * dr + dg * dg + db * db;
  var err = 0;
  for (var i = 0; i < 16; i++) {
    final pr = p[i * 3], pg = p[i * 3 + 1], pb = p[i * 3 + 2];
    var guess = 0;
    if (len2 > 0) {
      final t =
          ((pr - u0[0]) * dr + (pg - u0[1]) * dg + (pb - u0[2]) * db) / len2;
      guess = (t * 15).round().clamp(0, 15);
    }
    // the projection is close; the decoder's rounding decides between neighbours
    var best = guess, bestE = 1 << 30;
    for (var c = math.max(0, guess - 1); c <= math.min(15, guess + 1); c++) {
      final w64 = _weight16To64[c];
      final er = _lerpLdr(u0[0], u1[0], w64) - pr;
      final eg = _lerpLdr(u0[1], u1[1], w64) - pg;
      final eb = _lerpLdr(u0[2], u1[2], w64) - pb;
      final e = (er * er + eg * eg + eb * eb).toInt();
      if (e < bestE) {
        bestE = e;
        best = c;
      }
    }
    w[i] = best;
    err += bestE;
  }
  return err;
}

void _encodeDirectBlock(
  Int32List texel,
  Uint8List out,
  int oi,
  _DirectScratch s,
) {
  final p = s.p;
  var mr = 0.0, mg = 0.0, mb = 0.0;
  for (var i = 0; i < 16; i++) {
    p[i * 3] = texel[i * 4].toDouble();
    p[i * 3 + 1] = texel[i * 4 + 1].toDouble();
    p[i * 3 + 2] = texel[i * 4 + 2].toDouble();
    mr += p[i * 3];
    mg += p[i * 3 + 1];
    mb += p[i * 3 + 2];
  }
  mr /= 16;
  mg /= 16;
  mb /= 16;
  // the principal axis: covariance, a few power iterations
  var crr = 0.0, crg = 0.0, crb = 0.0, cgg = 0.0, cgb = 0.0, cbb = 0.0;
  for (var i = 0; i < 16; i++) {
    final r = p[i * 3] - mr, g = p[i * 3 + 1] - mg, b = p[i * 3 + 2] - mb;
    crr += r * r;
    crg += r * g;
    crb += r * b;
    cgg += g * g;
    cgb += g * b;
    cbb += b * b;
  }
  var ar = 1.0, ag = 1.0, ab = 1.0;
  for (var k = 0; k < 6; k++) {
    final nr = crr * ar + crg * ag + crb * ab;
    final ng = crg * ar + cgg * ag + cgb * ab;
    final nb = crb * ar + cgb * ag + cbb * ab;
    final n = math.sqrt(nr * nr + ng * ng + nb * nb);
    if (n < 1e-9) break;
    ar = nr / n;
    ag = ng / n;
    ab = nb / n;
  }
  var tmin = 0.0, tmax = 0.0;
  for (var i = 0; i < 16; i++) {
    final t =
        (p[i * 3] - mr) * ar +
        (p[i * 3 + 1] - mg) * ag +
        (p[i * 3 + 2] - mb) * ab;
    if (t < tmin) tmin = t;
    if (t > tmax) tmax = t;
  }
  var e0 = [mr + tmin * ar, mg + tmin * ag, mb + tmin * ab];
  var e1 = [mr + tmax * ar, mg + tmax * ag, mb + tmax * ab];

  var bestErr = 1 << 62;
  final w = s.w;
  for (var iter = 0; iter < 3; iter++) {
    // quantize, order (the odd endpoint brighter: no blue contraction)
    final q0 = [
      for (var c = 0; c < 3; c++) _quant192[e0[c].round().clamp(0, 255)],
    ];
    final q1 = [
      for (var c = 0; c < 3; c++) _quant192[e1[c].round().clamp(0, 255)],
    ];
    var u0 = [for (final v in q0) _unquant192(v)];
    var u1 = [for (final v in q1) _unquant192(v)];
    var lo = q0, hi = q1;
    if (u1[0] + u1[1] + u1[2] < u0[0] + u0[1] + u0[2]) {
      lo = q1;
      hi = q0;
      final t = u0;
      u0 = u1;
      u1 = t;
    }
    final err = _fitWeights(p, u0, u1, w);
    if (err < bestErr) {
      bestErr = err;
      s.bestW.setAll(0, w);
      s.bestQ.setAll(0, [lo[0], hi[0], lo[1], hi[1], lo[2], hi[2]]);
    }
    if (err == 0) break;
    // least squares endpoints for these weights
    var aa = 0.0, ab2 = 0.0, bb = 0.0;
    final ax = [0.0, 0.0, 0.0], bx = [0.0, 0.0, 0.0];
    for (var i = 0; i < 16; i++) {
      final a = _weight16To64[w[i]] / 64.0, b = 1 - a;
      bb += b * b;
      ab2 += a * b;
      aa += a * a;
      for (var c = 0; c < 3; c++) {
        bx[c] += b * p[i * 3 + c];
        ax[c] += a * p[i * 3 + c];
      }
    }
    final det = aa * bb - ab2 * ab2;
    if (det.abs() < 1e-9) break;
    // endpoints in the order the weights were fitted (u0 low, u1 high)
    e0 = [for (var c = 0; c < 3; c++) (aa * bx[c] - ab2 * ax[c]) / det];
    e1 = [for (var c = 0; c < 3; c++) (bb * ax[c] - ab2 * bx[c]) / det];
  }

  _setBits(out, oi, 0, 11, _directBlockMode);
  _setBits(out, oi, 11, 2, 0);
  _setBits(out, oi, 13, 4, _astcCem);
  _writeTritIse(out, oi, _endpointStartBit, s.bestQ);
  for (var i = 0; i < 16; i++) {
    final v = s.bestW[i];
    for (var b = 0; b < _directWeightBits; b++) {
      _setBit(out, oi, 127 - (i * _directWeightBits + b), (v >> b) & 1);
    }
  }
}

/// Decodes the direct encoder's opaque blocks (block mode 0x242) exactly as
/// the ASTC decoder does, for tests; other blocks fall back to
/// [decodeAstc4x4ToRgba8]'s handling.
Uint8List decodeAstc4x4ToRgba8Exact(Uint8List astc, int width, int height) {
  final out = decodeAstc4x4ToRgba8(astc, width, height);
  final blocksX = (width + 3) ~/ 4;
  final blocksY = (height + 3) ~/ 4;
  for (var by = 0; by < blocksY; by++) {
    for (var bx = 0; bx < blocksX; bx++) {
      final base = (by * blocksX + bx) * kAstcBlockBytes;
      if (_getBits(astc, base, 0, 11) != _directBlockMode) continue;
      final v = [
        for (final q in _readTritIse(astc, base, _endpointStartBit, 6))
          _unquant192(q),
      ];
      var lo = [v[0], v[2], v[4]], hi = [v[1], v[3], v[5]];
      if (hi[0] + hi[1] + hi[2] < lo[0] + lo[1] + lo[2]) {
        final t = lo;
        lo = hi;
        hi = t;
        for (final e in [lo, hi]) {
          e[0] = (e[0] + e[2]) >> 1;
          e[1] = (e[1] + e[2]) >> 1;
        }
      }
      for (var i = 0; i < 16; i++) {
        var wq = 0;
        for (var b = 0; b < _directWeightBits; b++) {
          wq |= _getBit(astc, base, 127 - (i * _directWeightBits + b)) << b;
        }
        final w64 = _weight16To64[wq];
        final dy = by * 4 + (i >> 2), dx = bx * 4 + (i & 3);
        if (dy >= height || dx >= width) continue;
        final d = (dy * width + dx) * 4;
        for (var c = 0; c < 3; c++) {
          out[d + c] = _lerpLdr(lo[c], hi[c], w64);
        }
        out[d + 3] = 255;
      }
    }
  }
  return out;
}

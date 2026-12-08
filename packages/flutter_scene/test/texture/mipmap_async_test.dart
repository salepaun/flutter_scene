// The background-isolate mip chain (Texture2D.fromPixelsAsync and the
// compressed path) is the synchronous chain, built elsewhere.

import 'dart:typed_data';

import 'package:scene_world_3d/src/texture/mipmap.dart';
import 'package:scene_world_3d/src/texture/mipmap_async.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _pixels(int w, int h, {int alphaAt = -1}) {
  final p = Uint8List(w * h * 4);
  for (var i = 0; i < w * h; i++) {
    p[i * 4] = (i * 7) & 255;
    p[i * 4 + 1] = (i * 13) & 255;
    p[i * 4 + 2] = (i * 29) & 255;
    p[i * 4 + 3] = i == alphaAt ? 128 : 255;
  }
  return p;
}

void main() {
  test('the async chain is the sync chain, level for level', () async {
    final px = _pixels(64, 32);
    final want = generateMipChain(px, 64, 32, TextureContent.color);
    final got = await generateMipChainAsync(px, 64, 32, TextureContent.color);
    expect(got.length, want.length);
    for (var i = 0; i < want.length; i++) {
      expect([got[i].width, got[i].height], [want[i].width, want[i].height]);
      expect(got[i].pixels, want[i].pixels);
    }
  });

  test('with alpha: the chain, and whether any base pixel is not opaque', () async {
    final opaque = await generateMipChainWithAlphaAsync(_pixels(16, 16), 16, 16, TextureContent.color);
    expect(opaque.alpha, isFalse);
    expect(opaque.levels.length, generateMipChain(_pixels(16, 16), 16, 16, TextureContent.color).length);
    final holed = await generateMipChainWithAlphaAsync(_pixels(16, 16, alphaAt: 255), 16, 16, TextureContent.color);
    expect(holed.alpha, isTrue);
    final flat = await generateMipChainWithAlphaAsync(_pixels(16, 16), 16, 16, TextureContent.color, mipmaps: false);
    expect(flat.levels, hasLength(1));
    expect(flat.levels.first.width, 16);
  });
}

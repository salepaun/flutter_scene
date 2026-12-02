// The off-thread mip chain build. Split from mipmap.dart because that file is
// re-exported by `build_hooks.dart`, and a build hook runs on the plain Dart
// VM where `package:flutter` (and so `dart:ui`) cannot be resolved.

import 'dart:typed_data';

import 'mipmap.dart';
import 'web_time_slicer.dart';

/// Builds the mip chain for [pixels] on a background isolate (in time slices on
/// the web), so a large texture does not block the caller while it
/// downsamples.
///
/// The synchronous [generateMipChain] stays for the sync realize path, which
/// cannot await.
Future<List<MipLevel>> generateMipChainAsync(
  Uint8List pixels,
  int width,
  int height,
  TextureContent content,
) => computeOrSlice(_generateMipChain, (
  pixels: pixels,
  width: width,
  height: height,
  content: content,
));

/// Isolate entry point. Pure Dart, no GPU.
List<MipLevel> _generateMipChain(
  ({Uint8List pixels, int width, int height, TextureContent content}) input,
) => generateMipChain(input.pixels, input.width, input.height, input.content);

/// [generateMipChainAsync], and whether any base pixel is not opaque (the
/// compressed path picks its block format by it), in the one isolate trip.
Future<({List<MipLevel> levels, bool alpha})> generateMipChainWithAlphaAsync(
  Uint8List pixels,
  int width,
  int height,
  TextureContent content, {
  bool mipmaps = true,
}) => computeOrSlice(_generateMipChainWithAlpha, (
  pixels: pixels,
  width: width,
  height: height,
  content: content,
  mipmaps: mipmaps,
));

({List<MipLevel> levels, bool alpha}) _generateMipChainWithAlpha(
  ({
    Uint8List pixels,
    int width,
    int height,
    TextureContent content,
    bool mipmaps,
  })
  input,
) {
  final pixels = input.pixels;
  var alpha = false;
  for (var i = 3; i < pixels.length && !alpha; i += 4) {
    alpha = pixels[i] != 255;
  }
  return (
    levels: input.mipmaps
        ? generateMipChain(pixels, input.width, input.height, input.content)
        : <MipLevel>[MipLevel(input.width, input.height, pixels)],
    alpha: alpha,
  );
}

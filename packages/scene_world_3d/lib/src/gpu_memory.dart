import 'dart:async';

import 'package:scene_core/src/gpu/gpu.dart' as gpu;

/// What a tracked GPU allocation is.
/// {@category Diagnostics}
enum GpuResourceKind {
  /// A texture that is sampled: an image, an atlas, a lookup table.
  texture,

  /// A texture that is drawn into: a frame's color or depth, a shadow map, a
  /// pass's intermediate.
  renderTarget,

  /// A vertex, index, instance or uniform buffer.
  buffer,
}

/// One live GPU allocation the engine made.
/// {@category Diagnostics}
class GpuMemoryItem {
  GpuMemoryItem._(
    this.kind,
    this.site,
    this.owner,
    this.bytes,
    this.detail, {
    this.transient = false,
  });

  /// Texture, render target or buffer.
  final GpuResourceKind kind;

  /// The part of the engine that created it: a source file's name
  /// (`shadow_pass`, `texture2d`, `geometry`).
  final String site;

  /// What the application said it was loading when this was created (see
  /// [GpuMemory.runWithOwner]), or null.
  final String? owner;

  /// The bytes it holds on the GPU, estimated from its description: texels
  /// times bytes a texel, every mip level, slice and sample.
  final int bytes;

  /// A texture's `width x height format, mips, samples`; a buffer's size.
  final String detail;

  /// A target the engine asked for as transient: it lives only within a
  /// render pass. A tile-based GPU (every phone, Apple silicon) backs it with
  /// tile memory and it takes no bytes; elsewhere it is a real texture. Its
  /// [bytes] are what it takes where it is real, and [GpuMemory.totalBytes]
  /// leaves it out.
  final bool transient;
}

/// Allocations with the same kind, site and owner, totalled.
/// {@category Diagnostics}
class GpuMemoryGroup {
  GpuMemoryGroup._(this.kind, this.site, this.owner);

  final GpuResourceKind kind;
  final String site;
  final String? owner;

  /// How many live allocations are in the group.
  int count = 0;

  /// Their bytes together.
  int bytes = 0;

  /// Whether the group's allocations are transient targets (see
  /// [GpuMemoryItem.transient]); transient and lasting ones never share a
  /// group.
  bool transient = false;

  /// The largest one's [GpuMemoryItem.detail].
  String largest = '';
  int _largestBytes = 0;
}

/// A count of what the engine holds on the GPU, by what made it.
///
/// Every texture and buffer the engine creates is recorded with its size, the
/// part of the engine that created it and, where the application said so, what
/// it belongs to. An allocation leaves the count when it is collected. Sizes
/// are computed from each allocation's description, so the total tracks what
/// the device reports without matching it byte for byte: drivers pad, and
/// the window's own surfaces are not the engine's.
///
/// Tracking is a map insert per allocation; set [enabled] false to skip it.
/// {@category Diagnostics}
abstract final class GpuMemory {
  /// Whether new allocations are recorded.
  static bool enabled = true;

  static const Symbol _ownerKey = #flutter_scene.gpuMemoryOwner;
  static int _nextId = 0;
  static final Map<int, GpuMemoryItem> _live = {};
  static final Finalizer<int> _finalizer = Finalizer<int>(_live.remove);

  /// Runs [body] with every GPU allocation made inside it, across its awaits,
  /// recorded as belonging to [owner] (`'players'`, `'stadium'`).
  static T runWithOwner<T>(String owner, T Function() body) =>
      runZoned(body, zoneValues: {_ownerKey: owner});

  /// The owner allocations made right now are recorded under, or null.
  static String? get currentOwner => Zone.current[_ownerKey] as String?;

  /// The bytes of every live tracked allocation that lasts beyond a pass.
  static int get totalBytes =>
      _live.values.fold(0, (a, e) => a + (e.transient ? 0 : e.bytes));

  /// The bytes the transient targets take where the GPU has no tile memory
  /// to back them with (see [GpuMemoryItem.transient]).
  static int get transientBytes =>
      _live.values.fold(0, (a, e) => a + (e.transient ? e.bytes : 0));

  /// Every live tracked allocation, largest first.
  static List<GpuMemoryItem> items() =>
      _live.values.toList()..sort((a, b) => b.bytes.compareTo(a.bytes));

  /// The live allocations grouped by kind, site and owner, largest first.
  ///
  /// With [byShape], allocations of different descriptions are separate
  /// groups too, so a row reads as "3 of 2048x1024 depth": the textures of
  /// one pass, or the copies kept for the frames in flight.
  static List<GpuMemoryGroup> groups({bool byShape = false}) {
    final groups =
        <(GpuResourceKind, String, String?, String, bool), GpuMemoryGroup>{};
    for (final e in _live.values) {
      final g = groups.putIfAbsent(
        (e.kind, e.site, e.owner, byShape ? e.detail : '', e.transient),
        () =>
            GpuMemoryGroup._(e.kind, e.site, e.owner)..transient = e.transient,
      );
      g.count++;
      g.bytes += e.bytes;
      if (e.bytes > g._largestBytes) {
        g._largestBytes = e.bytes;
        g.largest = e.detail;
      }
    }
    return groups.values.toList()..sort((a, b) => b.bytes.compareTo(a.bytes));
  }

  static void _record(Object resource, GpuMemoryItem item) {
    final id = _nextId++;
    _live[id] = item;
    _finalizer.attach(resource, id);
  }

  /// Bytes a texel of [format] takes, by the format's name so every backend's
  /// enum reads the same. Block-compressed formats give their average.
  static double bytesPerTexel(String format) {
    final f = format.toLowerCase();
    if (f.contains('astc')) {
      final m = RegExp(r'(\d+)x(\d+)').firstMatch(f);
      if (m != null) {
        return 16 / (int.parse(m.group(1)!) * int.parse(m.group(2)!));
      }
      return 1;
    }
    if (f.contains('bc1') || f.contains('etc2rgb8') || f.contains('bc4')) {
      return 0.5;
    }
    if (f.contains('bc') || f.contains('etc2')) return 1;
    if (f.contains('32') && f.contains('r32g32b32a32')) return 16;
    if (f.contains('r16g16b16a16')) return 8;
    if (f.contains('r32g32')) return 8;
    if (f.contains('d32floats8') || f.contains('d24')) return 5;
    if (f.contains('r32') || f.contains('d32')) return 4;
    if (f.contains('r16g16')) return 4;
    if (f.contains('r8g8b8a8') ||
        f.contains('b8g8r8a8') ||
        f.contains('b10g10r10')) {
      return 4;
    }
    if (f.contains('r16')) return 2;
    if (f.contains('r8g8')) return 2;
    if (f.contains('r8') || f.contains('a8') || f.contains('s8')) return 1;
    return 4;
  }
}

/// Records a texture the engine created in [GpuMemory].
extension GpuMemoryTexture on gpu.Texture {
  /// This texture, recorded as created at [site].
  gpu.Texture tracked(String site) {
    if (!GpuMemory.enabled) return this;
    var texels = 0;
    for (var mip = 0; mip < mipLevelCount; mip++) {
      final w = width >> mip, h = height >> mip;
      texels += (w > 0 ? w : 1) * (h > 0 ? h : 1);
    }
    final bytes =
        (texels *
                GpuMemory.bytesPerTexel(format.name) *
                sliceCount *
                sampleCount)
            .round();
    GpuMemory._record(
      this,
      GpuMemoryItem._(
        // Every texture may be drawn into by default, so that flag says
        // nothing. One the CPU can write is an upload (an image, an atlas);
        // one only the GPU touches is a pass's target.
        storageMode == gpu.StorageMode.hostVisible
            ? GpuResourceKind.texture
            : GpuResourceKind.renderTarget,
        site,
        GpuMemory.currentOwner,
        bytes,
        '${width}x$height ${format.name}'
        '${mipLevelCount > 1 ? ', $mipLevelCount mips' : ''}'
        '${sampleCount > 1 ? ', ${sampleCount}x samples' : ''}'
        '${sliceCount > 1 ? ', $sliceCount faces' : ''}',
        transient: storageMode == gpu.StorageMode.deviceTransient,
      ),
    );
    return this;
  }
}

/// Records a buffer the engine created in [GpuMemory].
extension GpuMemoryBuffer on gpu.DeviceBuffer {
  /// This buffer, recorded as created at [site].
  gpu.DeviceBuffer tracked(String site) {
    if (!GpuMemory.enabled) return this;
    GpuMemory._record(
      this,
      GpuMemoryItem._(
        GpuResourceKind.buffer,
        site,
        GpuMemory.currentOwner,
        sizeInBytes,
        '$sizeInBytes bytes',
      ),
    );
    return this;
  }
}

/// Sampling a timeline with many keys (the key at or after a time, found by
/// bisection) and a player that holds clips at weight 0.
library;

import 'package:flutter_scene/scene.dart';
// The channel/resolver data model is internal; tests reach it directly.
// ignore: implementation_imports
import 'package:scene_world_3d/src/animation.dart'
    show AnimationChannel, AnimationPlayer, BindKey, PropertyResolver;
import 'package:test/test.dart';
import 'package:vector_math/vector_math.dart';

Animation _ramp(String name, String nodeName, int keys, double slope) => Animation(
  name: name,
  channels: [
    AnimationChannel(
      bindTarget: BindKey(nodeName: nodeName),
      resolver: PropertyResolver.makeTranslationTimeline(
        [for (var i = 0; i < keys; i++) i * 0.1],
        [for (var i = 0; i < keys; i++) Vector3(i * 0.1 * slope, 0, 0)],
      ),
    ),
  ],
);

void main() {
  test('a time between any two keys of a long timeline is interpolated', () {
    for (final keys in [2, 3, 7, 64, 301]) {
      final node = Node(name: 'n');
      final player = AnimationPlayer();
      final clip = player.createAnimationClip(_ramp('ramp', 'n', keys, 2), node);
      final end = (keys - 1) * 0.1;
      for (var k = 0; k <= 400; k++) {
        final t = end * k / 400;
        clip.seek(t);
        player.update(0);
        expect(node.localTransform.getTranslation().x, closeTo(2 * t, 1e-4), reason: '$keys keys at $t');
      }
      // On a key, before the first and past the last.
      clip.seek(0.1);
      player.update(0);
      expect(node.localTransform.getTranslation().x, closeTo(0.2, 1e-5));
      clip.seek(end + 5);
      player.update(0);
      expect(node.localTransform.getTranslation().x, closeTo(2 * end, 1e-4));
    }
  });

  test('a clip at weight 0 leaves the pose to the clips that show', () {
    final node = Node(name: 'n');
    final player = AnimationPlayer();
    final shown = player.createAnimationClip(_ramp('shown', 'n', 11, 1), node);
    final idle = player.createAnimationClip(_ramp('idle', 'n', 11, 50), node);
    shown.seek(0.5);
    idle
      ..seek(0.9)
      ..weight = 0;
    player.update(0);
    expect(node.localTransform.getTranslation().x, closeTo(0.5, 1e-5));
    // Back in, it blends again.
    shown.weight = 0.5;
    idle.weight = 0.5;
    player.update(0);
    expect(node.localTransform.getTranslation().x, closeTo(0.5 * 0.5 + 0.5 * 45, 1e-3));
  });
}

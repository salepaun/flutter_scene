// The keyframe lookup of the timeline resolvers: bisection must pick the same
// keyframe and blend a scan from the start did, at every time, including on a
// keyframe, between two, before the first and after the last, and with
// repeated times.

import 'package:scene_world_3d/src/animation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart';

/// What the scan gave: the first keyframe at or after [time], and how far
/// between the one before and it.
({int index, double lerp}) scan(List<double> times, double time) {
  if (times.length <= 1 || time <= times.first) return (index: 0, lerp: 1);
  if (time >= times.last) return (index: times.length - 1, lerp: 1);
  final next = times.indexWhere((t) => t >= time);
  return (
    index: next,
    lerp: (time - times[next - 1]) / (times[next] - times[next - 1]),
  );
}

void main() {
  void check(List<double> times) {
    // A value per keyframe that names it: x is the keyframe's index.
    final resolver = PropertyResolver.makeTranslationTimeline(times, [
      for (var i = 0; i < times.length; i++) Vector3(i.toDouble(), 0, 0),
    ]);
    final probes = <double>{
      -1,
      times.last + 1,
      for (final t in times) ...[t, t - 1e-4, t + 1e-4],
      for (var i = 0; i < 200; i++)
        times.first + (times.last - times.first) * i / 199,
    };
    for (final time in probes) {
      final want = scan(times, time);
      final expected = want.lerp < 1
          ? (want.index - 1) + want.lerp
          : want.index.toDouble();
      final target = AnimationTransforms(
        bindPose: DecomposedTransform(
          translation: Vector3.zero(),
          rotation: Quaternion.identity(),
          scale: Vector3.all(1),
        ),
      );
      resolver.apply(target, time, 1);
      expect(
        target.animatedPose.translation.x,
        closeTo(expected, 1e-4),
        reason: 'time $time in $times',
      );
    }
  }

  test('even keyframes', () => check([for (var i = 0; i <= 40; i++) i / 30]));
  test('uneven keyframes', () => check([0, 0.01, 0.5, 0.51, 0.52, 2, 7, 7.5]));
  test('two keyframes', () => check([0, 1]));
  test('one keyframe', () => check([0.5]));
  test('repeated times', () => check([0, 1, 1, 1, 2, 3, 3, 4]));
}

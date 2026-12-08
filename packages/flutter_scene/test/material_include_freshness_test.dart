/// A material that `#include`s a file from one of the consumer's
/// `includeDirectories` must recompile when that file changes. The hook reran
/// on such an edit (the file is a declared dependency), but the build stamp
/// hashed only the `.fmat` files and the framework GLSL, so it still matched
/// and the stale bundle shipped.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:scene_world_3d/src/fmat/build_materials.dart';
import 'package:scene_core/src/generated_assets/generated_assets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks/hooks.dart';

BuildInput _input(Uri packageRoot, Uri buildRoot) {
  final builder = BuildInputBuilder()
    ..setupShared(
      packageRoot: packageRoot,
      packageName: 'app',
      outputDirectoryShared: buildRoot.resolve('shared/'),
      outputFile: buildRoot.resolve('output.json'),
    )
    ..setupBuildInput();
  builder.config.setupBuild(linkingEnabled: false);
  CodeAssetExtension(
    targetArchitecture: Architecture.arm64,
    targetOS: OS.iOS,
    linkModePreference: LinkModePreference.dynamic,
    iOS: IOSCodeConfig(targetSdk: IOSSdk.iPhoneOS, targetVersion: 13),
  ).setupBuildInput(builder);
  return builder.build();
}

const _material = '''
material {
  name: "Tinted",
  shading_model: unlit,
}

fragment {

#include <nested/tint.glsl>

  void Surface(inout MaterialInputs material) {
    material.base_color = vec4(Tint(), 1.0);
    PrepareMaterial(material);
  }
}
''';

String _tint(String rgb) => 'vec3 Tint() { return vec3($rgb); }\n';

void _write(Directory root, String path, String contents) => (File.fromUri(
  root.uri.resolve(path),
)..parent.createSync(recursive: true)).writeAsStringSync(contents);

void main() {
  late Directory package;
  late Directory build;
  late Uri includeRoot;

  setUp(() {
    package = Directory.systemTemp.createTempSync('fs_include_package');
    build = Directory.systemTemp.createTempSync('fs_include_build');
    _write(
      package,
      'pubspec.yaml',
      'name: app\nflutter:\n  assets:\n    - $generatedAssetsEntry\n',
    );
    _write(package, 'assets/tinted.fmat', _material);
    // In a subfolder, so a scan of the root's direct children misses it.
    _write(package, 'glsl/nested/tint.glsl', _tint('1.0, 0.5, 0.25'));
    _write(
      package,
      '.dart_tool/package_config.json',
      jsonEncode({
        'configVersion': 2,
        'packages': [
          {
            'name': 'scene_world_3d',
            'rootUri': Directory.current.absolute.uri
                .resolve('../scene_world_3d/')
                .toString(),
            'packageUri': 'lib/',
          },
        ],
      }),
    );
    includeRoot = package.uri.resolve('glsl/');
  });
  tearDown(() {
    package.deleteSync(recursive: true);
    build.deleteSync(recursive: true);
  });

  Future<BuildOutput> run() async {
    final output = BuildOutputBuilder();
    await buildMaterials(
      buildInput: _input(package.uri, build.uri),
      buildOutput: output,
      includeDirectories: [includeRoot],
    );
    return output.build();
  }

  File shippedBundle() =>
      Directory.fromUri(package.uri.resolve('$generatedAssetsDirectory/'))
          .listSync(recursive: true)
          .whereType<File>()
          .singleWhere((file) => file.path.endsWith('.shaderbundle'));

  test('lists include files recursively, sorted', () {
    _write(package, 'glsl/a.glsl', '');
    _write(package, 'glsl/notes.txt', '');
    expect(
      includeDirectoryFiles(includeRoot).map(
        (file) =>
            file.path.substring(Directory.fromUri(includeRoot).path.length),
      ),
      ['a.glsl', 'nested/tint.glsl'],
    );
    expect(includeDirectoryFiles(package.uri.resolve('missing/')), isEmpty);
  });

  test('an edit to an included file recompiles the bundle', () async {
    final output = await run();
    expect(
      output.dependencies,
      contains(includeRoot.resolve('nested/tint.glsl')),
    );
    final first = shippedBundle().readAsBytesSync();
    final firstWritten = shippedBundle().statSync().modified;

    // Unchanged inputs: the cache holds and the bundle is not rewritten.
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    await run();
    expect(shippedBundle().statSync().modified, firstWritten);

    _write(package, 'glsl/nested/tint.glsl', _tint('0.0, 1.0, 0.0'));
    await run();
    expect(shippedBundle().readAsBytesSync(), isNot(equals(first)));
  }, timeout: const Timeout(Duration(minutes: 5)));
}

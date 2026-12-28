import 'dart:io';

import 'package:test/test.dart';

// Use only a throwaway clone of the source downloaded by the real build.
// A cache test must never patch the developer's own checkout.
void main() {
  test('upgrades an AV cache once and refuses partial or stale sources', () {
    final source = Directory('../build/monero_c').absolute;
    expect(
      source.existsSync(),
      isTrue,
      reason: 'Run prepare_monero_c.dart first',
    );
    final project = Directory('../build').createTempSync('prepare-').absolute;
    addTearDown(() => project.deleteSync(recursive: true));
    final target = Directory('${project.path}/build/monero_c');
    const script = 'tools/dart/bin/prepare_monero_c.dart';
    for (final path in [
      script,
      'tools/dart/env.dart',
      'tools/dart/util.dart',
      ...Directory('../patches').listSync().whereType<File>().map(
            (file) => 'patches/${file.uri.pathSegments.last}',
          ),
    ]) {
      final output = File('${project.path}/$path');
      output.parent.createSync(recursive: true);
      File('../$path').copySync(output.path);
    }

    String git(List<String> args) {
      final result =
          Process.runSync('git', args, workingDirectory: project.path);
      expect(result.exitCode, 0, reason: result.stderr as String);
      return result.stdout as String;
    }

    String run(List<String> args) => git(['-C', target.path, ...args]);
    void prepare({bool fails = false}) {
      final result = Process.runSync(
        Platform.resolvedExecutable,
        [script],
        workingDirectory: project.path,
      );
      expect(
        result.exitCode,
        fails ? isNonZero : isZero,
        reason: result.stderr as String,
      );
    }

    git(['clone', '--local', source.path, target.path]);
    final marker = File('${target.path}/monero/.patch-applied');
    marker.createSync(recursive: true);
    run([
      'apply',
      '--whitespace=nowarn',
      '${project.path}/patches/fix-monero-av.patch',
    ]);
    final before = run(['diff']);
    prepare();
    final patched = run(['diff']);
    expect(patched, isNot(before));
    run([
      'apply',
      '--check',
      '-R',
      '${project.path}/patches/fix-monero-nettype.patch',
    ]);
    prepare();
    expect(run(['diff']), patched);

    final cpp = File(
      '${target.path}/monero_libwallet2_api_c/src/main/cpp/wallet2_api_c.cpp',
    );
    final good = cpp.readAsStringSync();
    final partial = good.replaceFirst(
      'addressValid(std::string(str), static_cast<Monero::NetworkType>(nettype))',
      'addressValid(std::string(str), nettype)',
    );
    expect(partial, isNot(good));
    cpp.writeAsStringSync(partial);
    prepare(fails: true);
    expect(cpp.readAsStringSync(), partial);

    cpp.writeAsStringSync(good);
    marker.deleteSync();
    prepare(fails: true);
    marker.createSync();
    // Change only the disposable clone's HEAD. The marker and all patch
    // hunks still match, so the revision check is the only reason to fail.
    run(['update-ref', '--no-deref', 'HEAD', 'HEAD^']);
    final stale = run(['diff']);
    final head = run(['rev-parse', 'HEAD']);
    prepare(fails: true);
    expect(run(['rev-parse', 'HEAD']), head);
    expect(run(['diff']), stale);
  });
}

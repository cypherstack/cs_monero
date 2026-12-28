import 'dart:io';

import '../env.dart';
import '../util.dart';

void main() async {
  await createBuildDirs();

  final moneroCDir = Directory(envMoneroCDir);
  if (!moneroCDir.existsSync()) {
    Directory.current = envBuildDir;
    await runAsync('git', ['clone', kMoneroCRepo]);

    Directory.current = moneroCDir;
    await runAsync('git', ['checkout', kMoneroCHash]);
    await runAsync(
      'git',
      ['submodule', 'update', '--init', '--force', '--recursive'],
    );
    await runAsync('./apply_patches.sh', ['monero']);
  }

  Directory.current = moneroCDir;
  final head = await Process.run('git', ['rev-parse', 'HEAD']);
  if (head.exitCode != 0 ||
      head.stdout.toString().trim() != kMoneroCHash ||
      !File('monero/.patch-applied').existsSync()) {
    throw StateError(
      'Expected a prepared monero_c checkout at $kMoneroCHash. '
      'Move $envMoneroCDir aside and rerun to prepare a clean checkout.',
    );
  }

  for (final name in [
    'fix-monero-av.patch',
    'fix-monero-nettype.patch',
    'monero-dispose-transaction.patch',
  ]) {
    final patch = '$envProjectDir/patches/$name';
    final applied = await Process.run('git', [
      'apply',
      '--reverse',
      '--check',
      patch,
    ]);
    if (applied.exitCode == 0) continue;

    // A normal git apply fails atomically on conflicting or partial patches.
    l('Applying $name to monero_c...');
    await runAsync('git', ['apply', '--whitespace=nowarn', patch]);
  }
}

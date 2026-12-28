import 'package:cs_monero/cs_monero.dart';
import 'package:cs_monero/src/isolated/input_selection.dart';
import 'package:test/test.dart';

Output coin(
  String key,
  int account, {
  bool unlocked = true,
  bool spent = false,
}) =>
    Output(
      accountIndex: account,
      addressIndex: 2,
      address: 'address-$account',
      hash: 'hash-$key',
      keyImage: key,
      value: BigInt.from(40),
      height: 10,
      vout: 0,
      isFrozen: false,
      isUnlocked: unlocked,
      spent: spent,
      spentHeight: spent ? 11 : null,
      coinbase: false,
    );

void main() {
  final selected = coin('a', 1);
  final sibling = coin('b', 2);
  final frozen = coin('c', 1).copyWithFrozen(true);
  final locked = coin('d', 1, unlocked: false);
  final spent = coin('e', 1, spent: true);
  final unused = coin('f', 1);
  final all = [selected, sibling, frozen, locked, spent, unused];

  List<String> choose(List<Output>? inputs, int amount, {bool sweep = false}) =>
      selectInputs(
        accountIndex: 1,
        selected: inputs,
        live: all,
        sendAmount: BigInt.from(amount),
        sweep: sweep,
      );

  test('sweeps only the requested spendable outputs of the source account', () {
    expect(choose([selected], 40, sweep: true), ['a']);
    expect(choose(null, 80, sweep: true), ['a', 'f']);
    expect(choose(null, 0, sweep: true), ['a', 'f']);
    expect(choose([selected, unused], 45), ['a', 'f']);
    expect(choose([selected], 30), ['a']);
    expect(all.where((e) => e.isFrozen), [frozen]);
  });

  test('rejects mixed, stale, duplicate, unavailable or spoofed inputs', () {
    for (final bad in [
      <Output>[],
      [selected, sibling],
      [selected, selected],
      [coin('a', 2)],
      [coin('b', 1)],
      [coin('missing', 1)],
      [frozen.copyWithFrozen(false)],
      [locked],
      [spent],
    ]) {
      expect(() => choose(bad, 20), throwsStateError);
      expect(() => choose(bad, 40, sweep: true), throwsStateError);
    }
    expect(all.where((e) => e.isFrozen), [frozen]);
  });

  test('fails closed on accidental or mismatched sweeps', () {
    expect(() => choose([selected], 40), throwsStateError);
    expect(() => choose([selected], 41), throwsStateError);
    expect(() => choose([selected], 39, sweep: true), throwsStateError);
    expect(() => choose(null, 40, sweep: true), throwsStateError);
  });

  test('one pending row from a different account invalidates the whole draft',
      () {
    verifyPendingAccounts(1, 2, [1, 1]);
    expect(() => verifyPendingAccounts(1, 2, [1, 0]), throwsStateError);
    expect(() => verifyPendingAccounts(1, 2, [1]), throwsStateError);
    expect(() => verifyPendingAccounts(1, 0, []), throwsStateError);
  });
}

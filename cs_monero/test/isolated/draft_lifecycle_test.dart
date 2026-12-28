import 'package:cs_monero/cs_monero.dart';
import 'package:cs_monero/src/isolated/worker.dart';
import 'package:test/test.dart';

// A simulated handle, never sent to wallet2.
PendingTransaction draft() => PendingTransaction(
      amount: BigInt.one,
      fee: BigInt.one,
      txids: const ['test'],
      hexes: const ['test'],
      pointerAddress: 1,
      accountIndex: 1,
    );

void main() {
  for (final func in [
    FuncName.initWallet,
    FuncName.rescanBlockchainAsync,
    FuncName.importKeyImages,
    FuncName.freezeOutput,
    FuncName.thawOutput,
    FuncName.close,
  ]) {
    test('$func expires held and in-flight drafts before dispatch', () {
      final drafts = PendingDrafts();
      final first = draft();
      final epoch = drafts.epoch;
      drafts.register(first, epoch, 'old request');
      drafts.before(Task(func: func));
      expect(
        () => drafts.register(draft(), epoch, 'late response'),
        throwsStateError,
      );

      final next = draft(); // Same simulated address in a later request.
      drafts.register(next, drafts.epoch, 'new request');
      expect(() => drafts.take(first), throwsStateError);
      expect(() => drafts.take(draft()), throwsStateError);
      drafts.before(Task(func: FuncName.getAccounts));
      expect(drafts.take(next), 'new request');
      expect(() => drafts.take(next), throwsStateError);
    });
  }
}

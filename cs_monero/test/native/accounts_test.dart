import 'dart:async';
import 'dart:io';

import 'package:cs_monero/cs_monero.dart';
import 'package:test/test.dart';

/// Run with the packaged native library on the loader search path.
/// Every wallet is disposable and offline. No daemon or test funds required.
void main() {
  group(
    'native stagenet accounts',
    () {
      late Directory root;
      late MoneroWallet wallet;
      setUp(() async {
        root = await Directory.systemTemp.createTemp('accounts-');
        wallet = await MoneroWallet.create(
          path: '${root.path}/wallet',
          password: '',
          seedType: MoneroSeedType.twentyFive,
          networkType: Network.stagenet,
        );
      });

      tearDown(() async {
        await wallet.close();
        await root.delete(recursive: true);
      });

      test('registers empty accounts, overlapping minors and labels durably',
          () async {
        final primary = await wallet.getAddress();
        expect((await wallet.getAccounts()).single.index, 0);
        final created = await Future.wait([
          wallet.createAccount(label: 'One'),
          wallet.createAccount(),
        ]);
        expect(created.map((a) => a.index), [1, 2]);
        expect(created.first.label, 'One');
        await wallet.setAccountLabel(1, 'Café');
        final addresses = await Future.wait([
          wallet.createSubaddress(0),
          wallet.createSubaddress(1, label: 'initial'),
          wallet.createSubaddress(1),
          wallet.createSubaddress(2),
        ]);
        expect(
          addresses.map((a) => (a.account, a.index)),
          [(0, 1), (1, 1), (1, 2), (2, 1)],
        );
        expect(addresses.map((a) => a.value).toSet().length, 4);
        expect(addresses[1].label, 'initial');
        await wallet.setSubaddressLabel(1, 1, 'updated');
        await wallet.close(save: false);
        wallet = await MoneroWallet.loadWallet(
          path: '${root.path}/wallet',
          password: '',
          networkType: Network.stagenet,
        );
        final accounts = await wallet.getAccounts();
        expect(accounts.map((a) => a.addressCount), [2, 3, 2]);
        expect(accounts.first.primaryAddress == primary.value, isTrue);
        expect(accounts[1].label, 'Café');
        for (final a in accounts) {
          expect(a.balance, BigInt.zero);
          expect(a.unlockedBalance, BigInt.zero);
        }
        final saved = await wallet.getAddress(accountIndex: 1, addressIndex: 1);
        expect(saved.value == addresses[1].value, isTrue);
        expect(saved.label, 'updated');
        expect(await wallet.getAllTxs(refresh: true), isEmpty);
        expect(await wallet.getTxs(txids: {"absent"}, refresh: true), isEmpty);
        await expectLater(wallet.getTx("absent"), throwsStateError);
        expect(await wallet.getOutputs(refresh: true), isEmpty);
      });

      test('poll discovers a new empty account with unchanged totals',
          () async {
        final events = StreamController<(BigInt, BigInt)>();
        var notifications = 0;
        final listener = WalletListener(
          onBalancesChanged: ({
            required newBalance,
            required newUnlockedBalance,
          }) {
            notifications++;
            events.add((newBalance, newUnlockedBalance));
          },
          onError: (error, stack) => events.addError(error!, stack),
        );
        final values = StreamIterator(events.stream);
        wallet.pollingInterval = const Duration(seconds: 1);
        wallet.addListener(listener);
        try {
          await Future.wait([wallet.startListeners(), wallet.startListeners()]);
          expect(await values.moveNext(), isTrue);
          expect(values.current, (BigInt.zero, BigInt.zero));
          await Future<void>.delayed(Duration.zero);
          expect(notifications, 1);
          await wallet.createAccount();
          expect(await values.moveNext(), isTrue);
          expect(notifications, 2);
          expect(values.current, (BigInt.zero, BigInt.zero));
          await wallet.stopListeners();
        } finally {
          wallet.removeListener(listener);
          await values.cancel();
          await events.close();
        }
      });

      test('rejects bad indexes without mutation and handles close in flight',
          () async {
        await expectLater(
          wallet.getBalance(accountIndex: -1),
          throwsRangeError,
        );
        await expectLater(
          wallet.getUnlockedBalance(accountIndex: 1),
          throwsRangeError,
        );
        await expectLater(
          wallet.getAddress(addressIndex: 1 << 32),
          throwsRangeError,
        );
        await expectLater(wallet.createSubaddress(1), throwsRangeError);
        await expectLater(
          wallet.setSubaddressLabel(0, 1, 'invalid'),
          throwsRangeError,
        );
        await expectLater(
          wallet.createAccount(label: 'a\x00b'),
          throwsArgumentError,
        );
        final snapshot = wallet.getAccounts();
        final closing = wallet.close();
        expect((await snapshot).length, 1);
        await closing;
        await wallet.stopListeners();
        await expectLater(() => wallet.getAccounts(), throwsStateError);
      });

      test('rejects implicit sweeps, unowned inputs and foreign drafts',
          () async {
        final address = (await wallet.getAddress()).value;
        final destination = Recipient(address: address, amount: BigInt.one);
        await expectLater(
          wallet.createTx(
            output: Recipient(address: address, amount: BigInt.zero),
            priority: TransactionPriority.normal,
            accountIndex: 0,
          ),
          throwsArgumentError,
        );
        await expectLater(
          wallet.createTx(
            output: destination,
            priority: TransactionPriority.normal,
            accountIndex: 1,
          ),
          throwsRangeError,
        );
        await expectLater(
          wallet.createTxMultiDest(
            outputs: [destination, destination],
            priority: TransactionPriority.normal,
            accountIndex: 0,
            preferredInputs: [],
          ),
          throwsStateError,
        );
        await expectLater(
          wallet.createTx(
            output: destination,
            priority: TransactionPriority.normal,
            accountIndex: 0,
            sweep: true,
          ),
          throwsStateError,
        );

        await expectLater(wallet.freezeOutput('missing'), throwsStateError);
        await expectLater(wallet.thawOutput('missing'), throwsStateError);
        final foreign = PendingTransaction(
          amount: BigInt.one,
          fee: BigInt.one,
          accountIndex: 0,
          txids: ['synthetic'],
          hexes: ['synthetic'],
          pointerAddress: 1,
        );
        await expectLater(wallet.commitTx(foreign), throwsStateError);
        await expectLater(wallet.discardTx(foreign), throwsStateError);

        // Exercise disposal on failed native construction when supported.
        for (var i = 0; i < 3; i++) {
          await expectLater(
            wallet.createTx(
              output: Recipient(address: 'invalid', amount: BigInt.one),
              priority: TransactionPriority.normal,
              accountIndex: 0,
            ),
            throwsException,
          );
        }
        expect((await wallet.getAccounts()).single.balance, BigInt.zero);
      });

      test('serializes account mutations with refresh, reconnect and close',
          () async {
        Future<bool> reconnect() => wallet.connect(
              daemonAddress: '127.0.0.1:1',
              trusted: false,
            );
        await reconnect();
        await wallet.startSyncing();
        final account = wallet.createAccount(label: 'local');
        final connecting = reconnect();
        final address = wallet.createSubaddress(1);
        final snapshot = wallet.getAccounts();
        expect((await account).index, 1);
        await connecting;
        expect((await address).account, 1);
        expect((await snapshot)[1].addressCount, 2);
        await Future.wait([wallet.close(save: true), wallet.close()]);
        expect(wallet.isClosed(), isTrue);
      });

      test('a view-only wallet can register receive addresses but cannot send',
          () async {
        final primary = await wallet.getAddress();
        final view = await MoneroWallet.createViewOnlyWallet(
          path: '${root.path}/watch',
          password: '',
          address: primary.value,
          viewKey: await wallet.getPrivateViewKey(),
          networkType: Network.stagenet,
        );
        try {
          expect(await view.isViewOnly(), isTrue);
          expect(
            (await view.createAccount()).primaryAddress ==
                (await wallet.createAccount()).primaryAddress,
            isTrue,
          );
          expect(
            (await view.createSubaddress(1)).value ==
                (await wallet.createSubaddress(1)).value,
            isTrue,
          );
          await expectLater(
            view.createTx(
              output: Recipient(address: primary.value, amount: BigInt.one),
              priority: TransactionPriority.normal,
              accountIndex: 1,
            ),
            throwsStateError,
          );
        } finally {
          await view.close();
        }
      });
    },
    skip: Platform.environment['CS_MONERO_NATIVE_TESTS'] != '1'
        ? 'Set CS_MONERO_NATIVE_TESTS=1 with a packaged wallet library'
        : false,
  );
}

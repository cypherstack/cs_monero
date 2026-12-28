import 'dart:ffi';
import 'dart:io';

import 'package:cs_monero/src/enums/network.dart';
import 'package:cs_monero/src/ffi_bindings/monero_bindings_base.dart';
import 'package:cs_monero/src/ffi_bindings/monero_wallet_manager_bindings.dart';
import 'package:ffi/ffi.dart';
import 'package:test/test.dart';

// Exercise the loaded C library directly, without a daemon, fixtures or funds.
void main() {
  for (final network in Network.values) {
    test('${network.name} keys and addresses only work on their network', () {
      final root = (Directory('build')..createSync()).createTempSync('wallet-');
      addTearDown(() => root.deleteSync(recursive: true));
      final manager = getWalletManager();
      final wallet = createWallet(
        manager,
        path: '${root.absolute.path}/wallet',
        password: '',
        networkType: network.value,
      );
      expect(wallet, isNot(nullptr));
      addTearDown(() => expect(closeWallet(manager, wallet, false), isTrue));
      expect(bindings.MONERO_Wallet_status(wallet), 0);

      using((arena) {
        Pointer<Char> own(Pointer<Char> value) {
          arena.onReleaseAll(() => bindings.MONERO_free(value.cast()));
          return value;
        }

        const id = '0123456789abcdef';
        final address = own(bindings.MONERO_Wallet_address(wallet, 0, 0));
        final integrated = own(
          bindings.MONERO_Wallet_integratedAddress(
            wallet,
            id.toNativeUtf8(allocator: arena).cast(),
          ),
        );
        final view = own(bindings.MONERO_Wallet_secretViewKey(wallet));
        final spend = own(bindings.MONERO_Wallet_secretSpendKey(wallet));

        for (final candidate in Network.values) {
          final n = candidate.value;
          final valid = candidate == network;
          final reason = 'checked as ${candidate.name}';
          expect(
            bindings.MONERO_Wallet_addressValid(address, n),
            valid,
            reason: reason,
          );
          expect(
            bindings.MONERO_Wallet_addressValid(integrated, n),
            valid,
            reason: reason,
          );
          for (final isView in [true, false]) {
            final key = isView ? view : spend;
            expect(
              bindings.MONERO_Wallet_keyValid(key, address, isView, n),
              valid,
              reason: reason,
            );
            final error =
                bindings.MONERO_Wallet_keyValid_error(key, address, isView, n);
            expect(convertAndFree(error.cast()).isEmpty, valid, reason: reason);
          }
          final payment =
              bindings.MONERO_Wallet_paymentIdFromAddress(integrated, n);
          expect(
            convertAndFree(payment.cast()),
            valid ? id : '',
            reason: reason,
          );
        }
      });
    });
  }
}

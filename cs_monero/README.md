<p align="center">
  <a href="https://pub.dev/packages/cs_monero">
    <img src="https://img.shields.io/pub/v/cs_monero?label=pub.dev&labelColor=333940&logo=dart">
  </a>
  <a href="https://github.com/invertase/melos">
    <img src="https://img.shields.io/badge/maintained%20with-melos-f700ff.svg?style=flat-square">
  </a>
</p>

# About
- A simplified Flutter/Dart Monero (and Wownero) wallet library.
- Uses https://github.com/MrCyjaneK/monero_c/ for the compiled native libs.
- If you do not trust the binaries hosted on https://pub.dev you can build from
  source. Refer to [`cs_monero/README.md`](https://github.com/cypherstack/cs_monero/tree/main/cs_monero/README.md).

## Quickstart
1. Add to pubspec.yaml
    ```yaml
    dependencies:
      cs_monero: 0.0.1
      cs_monero_flutter_libs: 0.0.1 # Contains native libs required by cs_monero.
    ```
2. Create a wallet
   ```dart
   final wallet = await MoneroWallet.create(
     path: "somePath", // Path to wallet files will be saved,
     password: "SomeSecurePassword", // Your wallet files are only as secure as this password.  This cannot be recovered if lost!
     language: "English", // Seed language.
     seedType: MoneroSeedType.sixteen, // 16 word polyseed or MoneroSeedType.twentyFive for legacy seed format.
     networkType: 0, // Mainnet.
   );

    // Init a connection
    await wallet.connect(
      daemonAddress: "daemonAddress",
      trusted: true,
    );
    
    // get main wallet address for account 0
    final address = wallet.getAddress();
    
    // create a tx
    final pendingTx = await wallet.createTx(
      output: Recipient(
        address: "address",
        amount: BigInt.from(100000000),
      ),
      priority: TransactionPriority.normal,
      accountIndex: 0,
    );
    
    // broadcast/commit tx to network
    await wallet.commitTx(pendingTx);
   ```

## Accounts

All accounts share one wallet, sync lifecycle and recovery material.
`await wallet.getAccounts()` includes discovered accounts and empty accounts in
the wallet cache. Each account has an index, label, primary address, registered
address count, balance and unlocked balance in atomic units. The wallet root is
account 0, address 0. A seed alone cannot recover private labels or tell which
unused addresses were previously issued.

```dart
final account = await wallet.createAccount(label: 'Expenses');
final receiving = await wallet.createSubaddress(account.index, label: 'Trip');
await wallet.setAccountLabel(account.index, 'Travel');
final registered = await wallet.getAddress(
  accountIndex: account.index,
  addressIndex: receiving.index,
);
```

Use `createSubaddress` to issue and save a new address. `getAddress` also
supports legacy derivation without registration. `getBalance` and
`getUnlockedBalance` still default to account 0. Listener totals cover all
accounts and can remain unchanged across internal transfers. Read all rows of
a payment with `getTxs(txids: {id})`. A single hash can have both directions
and multiple receiving addresses.

Pass one source `accountIndex` to each payment, including sweeps. Prefer
`getOutputs(refresh: true)` for explicit coin selection. Keep the returned
draft object and call exactly one of `commitTx` or `discardTx` on the same
wallet. Discard a draft if the user changes sources. All split parts must
match the requested account. The 1.3.0 native libraries support account
operations but lack the optional `MONERO_Wallet_disposeTransaction` symbol.
On those versions discard invalidates the draft without freeing its C++
allocation. Updated libraries with the symbol release it automatically.

## Offline native tests

Run from the Dart package directory with the desired wallet library on the
loader search path. The native tests create disposable stagenet wallets,
require no funds, and use only loopback for the reconnect test.

```sh
dart pub get
dart analyze
dart test
LD_LIBRARY_PATH="$HOME/.pub-cache/hosted/pub.dev/cs_monero_flutter_libs_linux-1.3.0/linux/lib" \
  CS_MONERO_NATIVE_TESTS=1 dart test -r expanded
```

## Known Limitations
- No iOS simulator support
- No Android i686 support

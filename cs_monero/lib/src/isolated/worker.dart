import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';

import 'package:uuid/uuid.dart';

import '../ffi_bindings/monero_wallet_bindings.dart' as xmr_ffi;
import '../ffi_bindings/monero_wallet_manager_bindings.dart' as xmr_wm_ffi;
import '../logging.dart';
import '../models/account.dart';
import '../models/address.dart';
import '../models/output.dart';
import '../models/pending_transaction.dart';
import '../models/recipient.dart';
import 'input_selection.dart';
import 'account_history.dart';

enum FuncName {
  createPolySeedWallet,
  createWallet,
  recoverWalletFromPolyseed,
  recoverWallet,
  recoverWalletFromKeys,
  restoreDeterministicWalletFromSpendKey,
  loadWallet,
  refreshCoins,
  refreshTransactions,
  transactionCount,
  getWalletBlockChainHeight,
  initWallet,
  isViewOnly,
  isConnectedToDaemon,
  isSynchronized,
  getWalletPath,
  getSeed,
  getSeedLanguage,
  getPrivateSpendKey,
  getPrivateViewKey,
  getPublicSpendKey,
  getPublicViewKey,
  getAddress,
  getAccounts,
  createAccount,
  createSubaddress,
  setSubaddressLabel,
  getDaemonBlockChainHeight,
  getWalletRefreshFromBlockHeight,
  setWalletRefreshFromBlockHeight,
  startSyncing,
  stopSyncing,
  rescanBlockchainAsync,
  getBalance,
  getUnlockedBalance,
  getTxKey,
  getTx,
  getTxs,
  getAllTxs,
  getAllTxids,
  getOutputs,
  exportKeyImages,
  importKeyImages,
  freezeOutput,
  thawOutput,
  createTransaction,
  finishTx,
  signMessage,
  verifyMessage,
  validateAddress,
  amountFromString,
  getPassword,
  changePassword,
  save,
  close,
  startPolling,
  stopPolling,
}

class Task {
  final String id = const Uuid().v4();
  final FuncName func;
  final Map<String, dynamic> args;

  Task({required this.func, this.args = const {}});

  bool get invalidatesDrafts => switch (func) {
        FuncName.initWallet ||
        FuncName.rescanBlockchainAsync ||
        FuncName.importKeyImages ||
        FuncName.freezeOutput ||
        FuncName.thawOutput ||
        FuncName.close =>
          true,
        _ => false,
      };
}

class Result<T> {
  final bool success;
  final T? value;
  final Object? error;

  Result({required this.success, this.value, this.error});
}

/// Keep only capabilities returned to this wallet in the current session.
/// The worker may process a mutation before Dart sees a prepare response.
class PendingDrafts {
  final _requests = Map<PendingTransaction, String>.identity();
  int _epoch = 0;
  int get epoch => _epoch;

  void before(Task task) {
    if (!task.invalidatesDrafts) return;
    _epoch++;
    _requests.clear();
  }

  void register(PendingTransaction tx, int epoch, String request) {
    if (epoch != _epoch) {
      throw StateError('Wallet changed while preparing payment');
    }
    _requests[tx] = request;
  }

  String take(PendingTransaction tx) =>
      _requests.remove(tx) ??
      (throw StateError('Draft is foreign, expired or already consumed'));
}

class Worker {
  final drafts = PendingDrafts();

  final SendPort _commands;
  final ReceivePort _responses;
  final ReceivePort _events;
  final Map<String, Completer<dynamic>> _activeRequests = {};
  final StreamController<dynamic> _eventStream = StreamController.broadcast();
  Stream<dynamic> get eventStream => _eventStream.stream;

  Worker._(this._responses, this._commands, this._events) {
    _responses.listen(_handleResponsesFromIsolate);
    _events.listen((event) => _eventStream.add(event));
  }

  static Future<Worker> spawn() async {
    final initPort = ReceivePort();
    await Isolate.spawn(_startWorkerIsolate, initPort.sendPort);

    final commandPort = await initPort.first as SendPort;

    final receivePort = ReceivePort();
    final eventPort = ReceivePort();
    commandPort.send((receivePort.sendPort, eventPort.sendPort));

    return Worker._(receivePort, commandPort, eventPort);
  }

  Future<T> runTask<T>(Task task) async {
    drafts.before(task);
    final epoch = drafts.epoch;
    final completer = Completer<T>.sync();
    _activeRequests[task.id] = completer;
    _commands.send(task);

    final value = await completer.future;
    if (task.func == FuncName.createTransaction) {
      drafts.register(value as PendingTransaction, epoch, task.id);
    }
    return value;
  }

  void _handleResponsesFromIsolate(dynamic message) {
    final (String id, dynamic value, Object? error) =
        message as (String, dynamic, Object?);
    final completer = _activeRequests.remove(id);
    if (completer == null) return;

    if (error != null) {
      completer.completeError(error);
    } else {
      completer.complete(value);
    }
  }

  static void _startWorkerIsolate(SendPort mainSendPort) {
    final commandPort = ReceivePort();
    mainSendPort.send(commandPort.sendPort);

    late SendPort resultPort;
    late SendPort eventPort;

    Timer? pollingTimer;
    var syncing = false;
    var refreshMayBeRunning = false;
    int? lastDaemonHeight;
    int? lastSyncHeight;

    void startPolling(int wallet, int seconds) {
      pollingTimer?.cancel();

      final walletPointer = Pointer<Void>.fromAddress(wallet);

      final poll = AccountPoll();
      lastDaemonHeight = lastSyncHeight = null;
      pollingTimer = Timer.periodic(Duration(seconds: seconds), (_) {
        try {
          final accounts = List.generate(
            xmr_ffi.accountCount(walletPointer),
            (i) => (
              xmr_ffi.addressCount(walletPointer, i),
              xmr_ffi.getWalletBalance(walletPointer, accountIndex: i),
              xmr_ffi.getWalletUnlockedBalance(walletPointer, accountIndex: i),
            ),
          );
          final history = _historyRows<HistoryState>(
            walletPointer,
            refresh: true,
            decode: (row, hash) => (
              hash,
              xmr_ffi.getTransactionInfoAccount(row),
              xmr_ffi.getTransactionInfoAmount(row),
              xmr_ffi.getTransactionInfoIsSpend(row),
              xmr_ffi.getTransactionInfoBlockHeight(row),
              xmr_ffi.isPoolPending(row),
              xmr_ffi.isFailed(row),
            ),
          );
          final coins = xmr_ffi.getCoinsPointer(walletPointer);
          xmr_ffi.refreshCoins(coins);
          final outputs = List.generate(xmr_ffi.getCoinsCount(coins), (index) {
            final row = xmr_ffi.getCoinInfoPointer(coins, index);
            if (row == nullptr) throw StateError('Missing output row');
            return (
              xmr_ffi.getHashForCoinsInfo(row),
              xmr_ffi.getInternalOutputIndexForCoinsInfo(row),
              xmr_ffi.coinAccount(row),
              xmr_ffi.coinAddressIndex(row),
              xmr_ffi.getSpentHeightForCoinsInfo(row),
              xmr_ffi.isSpentCoinsInfo(row),
              xmr_ffi.isUnlockedCoinsInfo(row),
              xmr_ffi.isFrozenCoinsInfo(row),
            );
          });
          if (poll.changed(accounts, history, outputs)) {
            eventPort.send({
              "type": "onBalancesChanged",
              "full": accounts.fold<int>(0, (sum, a) => sum + a.$2),
              "unlocked": accounts.fold<int>(0, (sum, a) => sum + a.$3),
            });
          }

          final nodeHeight = xmr_ffi.getDaemonBlockChainHeight(walletPointer);
          final heightChanged = nodeHeight != lastDaemonHeight;
          if (heightChanged) {
            eventPort.send({
              "type": "onNewBlock",
              "nodeHeight": nodeHeight,
            });
          }
          lastDaemonHeight = nodeHeight;

          final currentSyncingHeight =
              xmr_ffi.getWalletBlockChainHeight(walletPointer);

          if (currentSyncingHeight >= 0 &&
              currentSyncingHeight <= nodeHeight &&
              (heightChanged || currentSyncingHeight != lastSyncHeight)) {
            eventPort.send({
              "type": "onSyncingUpdate",
              "syncHeight": currentSyncingHeight,
              "nodeHeight": nodeHeight,
            });
          }
          lastSyncHeight = currentSyncingHeight;
        } catch (error, stack) {
          eventPort.send({'type': 'onError', 'error': error, 'stack': stack});
        }
      });
    }

    // Stop polling
    void stopPolling() {
      pollingTimer?.cancel();
      pollingTimer = null;
    }

    commandPort.listen((message) {
      if (message is (SendPort, SendPort)) {
        (resultPort, eventPort) = message;
        return;
      }

      if (message is Task) {
        try {
          final dynamic result;

          // Retire the old native handles even if the requested change fails.
          // A request ID remains unique when wallet2 reuses a pointer address.
          if (message.invalidatesDrafts) {
            final wallet = Pointer<Void>.fromAddress(message.args['wp'] as int);
            for (final draft in _drafts.values) {
              xmr_ffi.disposeTransaction(wallet, draft.pointer);
            }
            _drafts.clear();
          }
          switch (message.func) {
            case FuncName.startPolling:
              startPolling(
                message.args["wallet"] as int,
                message.args["seconds"] as int,
              );
              result = true;
              break;
            case FuncName.stopPolling:
              stopPolling();
              result = true;
              break;

            case FuncName.startSyncing:
              result = _executeTask(message);
              syncing = refreshMayBeRunning = true;
              break;
            case FuncName.stopSyncing:
              result = _executeTask(message);
              syncing = false;
              break;
            case FuncName.initWallet:
            case FuncName.importKeyImages:
            case FuncName.rescanBlockchainAsync:
            case FuncName.createAccount:
            case FuncName.createSubaddress:
            case FuncName.setSubaddressLabel:
            case FuncName.createTransaction:
            case FuncName.finishTx when message.args['broadcast'] == true:
            case FuncName.freezeOutput:
            case FuncName.thawOutput:
              final wallet =
                  Pointer<Void>.fromAddress(message.args['wp'] as int);
              final transaction = message.func == FuncName.createTransaction ||
                  (message.func == FuncName.finishTx &&
                      message.args['broadcast'] == true);
              try {
                if (refreshMayBeRunning) {
                  // pauseRefresh alone does not join an active scan. In the
                  // pinned wallet2 build store() obtains both refresh locks
                  // and leaves the native refresh thread paused.
                  xmr_ffi.pauseWalletRefresh(wallet);
                  _save(message.args);
                  refreshMayBeRunning = false;
                }
                result = _executeTask(message);
                if (message.func == FuncName.initWallet) {
                  lastDaemonHeight = lastSyncHeight = null;
                }
              } finally {
                if (message.func == FuncName.finishTx) {
                  // A failed refresh barrier can prevent _finishTx from
                  // consuming the handle already surrendered by the caller.
                  final leftover = _drafts.remove(message.args['request']);
                  if (leftover != null) {
                    xmr_ffi.disposeTransaction(wallet, leftover.pointer);
                  }
                }
                if (syncing) {
                  xmr_ffi.startWalletRefresh(wallet);
                  refreshMayBeRunning = true;
                } else if (transaction) {
                  // wallet2 restarts refresh after create/commit, even for
                  // callers that had stopped it before preparing a payment.
                  xmr_ffi.pauseWalletRefresh(wallet);
                  refreshMayBeRunning = true;
                }
              }
              break;
            case FuncName.close:
              stopPolling();
              _stopSyncing(message.args);
              result = _executeTask(message);
              commandPort.close();
              break;
            default:
              result = _executeTask(message);
          }

          resultPort.send((message.id, result, null));
        } catch (e) {
          resultPort.send((message.id, null, e));
        }
      }
    });
  }

  void dispose() {
    _eventStream.close();
    _responses.close();
    _events.close();
  }

  static dynamic _executeTask(Task task) {
    final args = task.args;
    if (args['acc'] case final int account
        when task.func != FuncName.finishTx) {
      final wallet = Pointer<Void>.fromAddress(args['wp'] as int);
      RangeError.checkValueInInterval(
        account,
        0,
        xmr_ffi.accountCount(wallet) - 1,
        'accountIndex',
      );
    }
    if (task.func == FuncName.createTransaction) {
      if (_isViewOnly(args)) {
        throw StateError('Cannot spend from a view-only wallet');
      }
    }
    return switch (task.func) {
      FuncName.createPolySeedWallet => _createPolySeedWallet(args),
      FuncName.createWallet => _createWallet(args),
      FuncName.recoverWalletFromPolyseed => _recoverWalletFromPolyseed(args),
      FuncName.recoverWallet => _recoverWallet(args),
      FuncName.recoverWalletFromKeys => _restoreWalletFromKeys(args),
      FuncName.restoreDeterministicWalletFromSpendKey =>
        _restoreDeterministicWalletFromSpendKey(args),
      FuncName.loadWallet => _openWallet(args),
      FuncName.refreshCoins => _refreshCoins(args),
      FuncName.refreshTransactions => _refreshTransactions(args),
      FuncName.transactionCount => _transactionCount(args),
      FuncName.getWalletBlockChainHeight => _getWalletBlockChainHeight(args),
      FuncName.initWallet => _initWallet(args),
      FuncName.isViewOnly => _isViewOnly(args),
      FuncName.isConnectedToDaemon => _isConnectedToDaemon(args),
      FuncName.isSynchronized => _isSynchronized(args),
      FuncName.getWalletPath => _getWalletPath(args),
      FuncName.getSeed => _getSeed(args),
      FuncName.getSeedLanguage => _getSeedLanguage(args),
      FuncName.getPrivateSpendKey => _getPrivateSpendKey(args),
      FuncName.getPrivateViewKey => _getPrivateViewKey(args),
      FuncName.getPublicSpendKey => _getPublicSpendKey(args),
      FuncName.getPublicViewKey => _getPublicViewKey(args),
      FuncName.getAddress => _getAddress(args),
      FuncName.getAccounts => _getAccounts(args),
      FuncName.createAccount => _createAccount(args),
      FuncName.createSubaddress => _createSubaddress(args),
      FuncName.setSubaddressLabel => _setSubaddressLabel(args),
      FuncName.getDaemonBlockChainHeight => _getDaemonBlockChainHeight(args),
      FuncName.getWalletRefreshFromBlockHeight =>
        _getWalletRefreshFromBlockHeight(args),
      FuncName.setWalletRefreshFromBlockHeight =>
        _setRefreshFromBlockHeight(args),
      FuncName.startSyncing => _startSyncing(args),
      FuncName.stopSyncing => _stopSyncing(args),
      FuncName.rescanBlockchainAsync => _rescanWalletBlockchainAsync(args),
      FuncName.getBalance => _getBalance(args),
      FuncName.getUnlockedBalance => _getUnlockedBalance(args),
      FuncName.getTxKey => _getTxKey(args),
      FuncName.getTx => _getTx(args),
      FuncName.getTxs => _getTxs(args),
      FuncName.getAllTxs => _getTxs(args),
      FuncName.getAllTxids => _getAllTxids(args),
      FuncName.getOutputs => _getOutputs(args),
      FuncName.exportKeyImages => _exportKeyImages(args),
      FuncName.importKeyImages => _importKeyImages(args),
      FuncName.freezeOutput => _setFrozen(args, true),
      FuncName.thawOutput => _setFrozen(args, false),
      FuncName.createTransaction => _createTransaction(task.id, args),
      FuncName.finishTx => _finishTx(args),
      FuncName.signMessage => _signMessage(args),
      FuncName.verifyMessage => _verifyMessage(args),
      FuncName.validateAddress => _validateAddress(args),
      FuncName.amountFromString => _amountFromString(args),
      FuncName.getPassword => _getPassword(args),
      FuncName.changePassword => _changePassword(args),
      FuncName.save => _save(args),
      FuncName.close => _close(args),
      FuncName.startPolling =>
        throw ArgumentError("Start polling should not be run here"),
      FuncName.stopPolling =>
        throw ArgumentError("Stop polling should not be run here"),
    };
  }
}

int _createPolySeedWallet(Map<String, dynamic> args) {
  final wmPointer = Pointer<Void>.fromAddress(args["wm"] as int);
  final language = args["lang"] as String;
  final path = args["path"] as String;
  final password = args["pw"] as String;
  final seedOffset = args["offset"] as String;
  final networkType = args["net"] as int;

  final seed = xmr_ffi.createPolyseed(language: language);
  final walletPointer = xmr_wm_ffi.createWalletFromPolyseed(
    wmPointer,
    path: path,
    password: password,
    mnemonic: seed,
    seedOffset: seedOffset,
    newWallet: true,
    networkType: networkType,
    restoreHeight: 0, // ignored by core underlying code
    kdfRounds: 1,
  );

  xmr_ffi.checkWalletStatus(walletPointer);

  xmr_ffi.storeWallet(walletPointer, path: path);

  return walletPointer.address;
}

int _createWallet(Map<String, dynamic> args) {
  final wmPointer = Pointer<Void>.fromAddress(args["wm"] as int);
  final language = args["lang"] as String;
  final path = args["path"] as String;
  final password = args["pw"] as String;
  final networkType = args["net"] as int;

  final walletPointer = xmr_wm_ffi.createWallet(
    wmPointer,
    path: path,
    password: password,
    networkType: networkType,
    language: language,
  );

  xmr_ffi.checkWalletStatus(walletPointer);

  xmr_ffi.storeWallet(walletPointer, path: path);

  return walletPointer.address;
}

int _recoverWallet(Map<String, dynamic> args) {
  final wmPointer = Pointer<Void>.fromAddress(args["wm"] as int);
  final path = args["path"] as String;
  final password = args["pw"] as String;
  final networkType = args["net"] as int;
  final restoreHeight = args["height"] as int;
  final seed = args["seed"] as String;
  final seedOffset = args["offset"] as String;

  final walletPointer = xmr_wm_ffi.recoveryWallet(
    wmPointer,
    path: path,
    password: password,
    networkType: networkType,
    seedOffset: seedOffset,
    mnemonic: seed,
    restoreHeight: restoreHeight,
  );

  xmr_ffi.checkWalletStatus(walletPointer);

  xmr_ffi.storeWallet(walletPointer, path: path);

  return walletPointer.address;
}

int _recoverWalletFromPolyseed(Map<String, dynamic> args) {
  final wmPointer = Pointer<Void>.fromAddress(args["wm"] as int);
  final path = args["path"] as String;
  final seed = args["seed"] as String;
  final password = args["pw"] as String;
  final seedOffset = args["offset"] as String;
  final networkType = args["net"] as int;

  final walletPointer = xmr_wm_ffi.createWalletFromPolyseed(
    wmPointer,
    path: path,
    password: password,
    mnemonic: seed,
    seedOffset: seedOffset,
    newWallet: false,
    networkType: networkType,
    restoreHeight: 0, // ignored by core underlying code
    kdfRounds: 1,
  );

  xmr_ffi.checkWalletStatus(walletPointer);

  xmr_ffi.storeWallet(walletPointer, path: path);

  return walletPointer.address;
}

int _restoreWalletFromKeys(Map<String, dynamic> args) {
  final wmPointer = Pointer<Void>.fromAddress(args["wm"] as int);
  final path = args["path"] as String;
  final language = args["lang"] as String;
  final viewKey = args["vk"] as String;
  final password = args["pw"] as String;
  final spendKey = args["sp"] as String;
  final address = args["addr"] as String;
  final networkType = args["net"] as int;
  final restoreHeight = args["height"] as int;

  final walletPointer = xmr_wm_ffi.createWalletFromKeys(
    wmPointer,
    path: path,
    password: password,
    language: language,
    addressString: address,
    viewKeyString: viewKey,
    spendKeyString: spendKey,
    networkType: networkType,
    restoreHeight: restoreHeight,
  );

  xmr_ffi.checkWalletStatus(walletPointer);

  xmr_ffi.storeWallet(walletPointer, path: path);

  return walletPointer.address;
}

int _restoreDeterministicWalletFromSpendKey(Map<String, dynamic> args) {
  final wmPointer = Pointer<Void>.fromAddress(args["wm"] as int);
  final path = args["path"] as String;
  final language = args["lang"] as String;
  final password = args["pw"] as String;
  final spendKey = args["sp"] as String;
  final networkType = args["net"] as int;
  final restoreHeight = args["height"] as int;

  final walletPointer = xmr_wm_ffi.createDeterministicWalletFromSpendKey(
    wmPointer,
    path: path,
    password: password,
    language: language,
    newWallet: true,
    spendKeyString: spendKey,
    networkType: networkType,
    restoreHeight: restoreHeight,
    kdfRounds: 1,
  );

  xmr_ffi.checkWalletStatus(walletPointer);

  xmr_ffi.storeWallet(walletPointer, path: path);

  return walletPointer.address;
}

int _openWallet(Map<String, dynamic> args) {
  final wmPointer = Pointer<Void>.fromAddress(args["wm"] as int);
  final path = args["path"] as String;
  final password = args["pw"] as String;
  final networkType = args["net"] as int;

  final walletPointer = xmr_wm_ffi.openWallet(
    wmPointer,
    path: path,
    password: password,
    networkType: networkType,
  );

  xmr_ffi.checkWalletStatus(walletPointer);

  xmr_ffi.storeWallet(walletPointer, path: path);

  return walletPointer.address;
}

void _refreshCoins(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  final coinsPointer = xmr_ffi.getCoinsPointer(walletPointer);
  xmr_ffi.refreshCoins(coinsPointer);
}

void _refreshTransactions(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  final txHistoryPtr = xmr_ffi.getTransactionHistoryPointer(walletPointer);
  xmr_ffi.refreshTransactionHistory(txHistoryPtr);
}

int _transactionCount(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  final txHistoryPtr = xmr_ffi.getTransactionHistoryPointer(walletPointer);
  return xmr_ffi.getTransactionHistoryCount(txHistoryPtr);
}

int _getWalletBlockChainHeight(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  return xmr_ffi.getWalletBlockChainHeight(walletPointer);
}

bool _initWallet(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  final daemonAddress = args["addr"] as String;
  final daemonUsername = args["u"] as String;
  final daemonPassword = args["p"] as String;
  final socksProxyAddress = args["sock"] as String;
  final useSSL = args["ssl"] as bool;
  final isLightWallet = args["lite"] as bool;
  final trusted = args["trust"] as bool;

  final init = xmr_ffi.initWallet(
    walletPointer,
    daemonAddress: daemonAddress,
    daemonUsername: daemonUsername,
    daemonPassword: daemonPassword,
    proxyAddress: socksProxyAddress,
    useSsl: useSSL,
    lightWallet: isLightWallet,
  );

  xmr_ffi.checkWalletStatus(walletPointer);

  if (init) {
    xmr_ffi.setTrustedDaemon(walletPointer, arg: trusted);
  }

  return init;
}

bool _isViewOnly(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  return xmr_ffi.isWatchOnly(walletPointer);
}

int _isConnectedToDaemon(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  return xmr_ffi.isConnected(walletPointer);
}

bool _isSynchronized(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  return xmr_ffi.isSynchronized(walletPointer);
}

String _getWalletPath(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  return xmr_ffi.getWalletPath(walletPointer);
}

String _getSeed(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  final seedOffset = args["offset"] as String;
  final polySeed = xmr_ffi.getWalletPolyseed(
    walletPointer,
    passphrase: seedOffset,
  );
  if (polySeed != "") {
    return polySeed;
  }
  final legacy = xmr_ffi.getWalletSeed(
    walletPointer,
    seedOffset: seedOffset,
  );
  return legacy;
}

String _getSeedLanguage(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  return xmr_ffi.getWalletSeedLanguage(walletPointer);
}

String _getPrivateSpendKey(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  return xmr_ffi.getWalletSecretSpendKey(walletPointer);
}

String _getPrivateViewKey(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  return xmr_ffi.getWalletSecretViewKey(walletPointer);
}

String _getPublicSpendKey(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  return xmr_ffi.getWalletPublicSpendKey(walletPointer);
}

String _getPublicViewKey(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  return xmr_ffi.getWalletPublicViewKey(walletPointer);
}

Address _getAddress(Map<String, dynamic> args) {
  final wallet = Pointer<Void>.fromAddress(args['wp'] as int);
  final index = RangeError.checkValueInInterval(
    args['idx'] as int,
    0,
    0xffffffff,
    'addressIndex',
  );
  final account = args['acc'] as int;
  // Legacy callers may derive an unregistered minor. Never read its label.
  return Address(
    value: xmr_ffi.getWalletAddress(
      wallet,
      accountIndex: account,
      addressIndex: index,
    ),
    account: account,
    index: index,
    label: index < xmr_ffi.addressCount(wallet, account)
        ? xmr_ffi.addressLabel(wallet, account, index)
        : '',
  );
}

Account _readAccount(Pointer<Void> wallet, int index) => Account(
      index: index,
      label: xmr_ffi.addressLabel(wallet, index, 0),
      primaryAddress: xmr_ffi.getWalletAddress(wallet, accountIndex: index),
      addressCount: xmr_ffi.addressCount(wallet, index),
      balance:
          BigInt.from(xmr_ffi.getWalletBalance(wallet, accountIndex: index)),
      unlockedBalance: BigInt.from(
        xmr_ffi.getWalletUnlockedBalance(wallet, accountIndex: index),
      ),
    );

List<Account> _getAccounts(Map<String, dynamic> args) {
  final wallet = Pointer<Void>.fromAddress(args['wp'] as int);
  return List.generate(
    xmr_ffi.accountCount(wallet),
    (index) => _readAccount(wallet, index),
    growable: false,
  );
}

Account _createAccount(Map<String, dynamic> args) {
  final wallet = Pointer<Void>.fromAddress(args['wp'] as int);
  final index = xmr_ffi.accountCount(wallet);
  xmr_ffi.addAccount(wallet, args['label'] as String);
  xmr_ffi.checkWalletStatus(wallet);
  if (xmr_ffi.accountCount(wallet) != index + 1) {
    throw StateError('Unexpected account count after registration');
  }
  _save(args);
  return _readAccount(wallet, index);
}

Address _createSubaddress(Map<String, dynamic> args) {
  final wallet = Pointer<Void>.fromAddress(args['wp'] as int);
  final account = args['acc'] as int;
  final index = xmr_ffi.addressCount(wallet, account);
  xmr_ffi.addSubaddress(wallet, account, args['label'] as String);
  xmr_ffi.checkWalletStatus(wallet);
  if (xmr_ffi.addressCount(wallet, account) != index + 1) {
    throw StateError('Unexpected address count after registration');
  }
  _save(args);
  return _getAddress({...args, 'idx': index});
}

void _setSubaddressLabel(Map<String, dynamic> args) {
  final wallet = Pointer<Void>.fromAddress(args['wp'] as int);
  final account = args['acc'] as int;
  final index = RangeError.checkValueInInterval(
    args['idx'] as int,
    0,
    xmr_ffi.addressCount(wallet, account) - 1,
    'addressIndex',
  );
  xmr_ffi.setAddressLabel(wallet, account, index, args['label'] as String);
  xmr_ffi.checkWalletStatus(wallet);
  _save(args);
}

int _getDaemonBlockChainHeight(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  return xmr_ffi.getDaemonBlockChainHeight(walletPointer);
}

int _getWalletRefreshFromBlockHeight(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  return xmr_ffi.getWalletRefreshFromBlockHeight(walletPointer);
}

void _setRefreshFromBlockHeight(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  final refreshFromBlockHeight = args["height"] as int;
  xmr_ffi.setWalletRefreshFromBlockHeight(
    walletPointer,
    refreshFromBlockHeight: refreshFromBlockHeight,
  );
}

void _startSyncing(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  final millis = args["millis"] as int;
  xmr_ffi.setWalletAutoRefreshInterval(walletPointer, millis: millis);
  xmr_ffi.refreshWalletAsync(walletPointer);
  return xmr_ffi.startWalletRefresh(walletPointer);
}

void _stopSyncing(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  xmr_ffi.pauseWalletRefresh(walletPointer);
  xmr_ffi.stopWallet(walletPointer);
}

void _rescanWalletBlockchainAsync(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  final result = xmr_ffi.rescanWalletBlockchainAsync(walletPointer);
  return result;
}

int _getBalance(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  final accountIndex = args["acc"] as int;
  return xmr_ffi.getWalletBalance(walletPointer, accountIndex: accountIndex);
}

int _getUnlockedBalance(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  final accountIndex = args["acc"] as int;
  return xmr_ffi.getWalletUnlockedBalance(
    walletPointer,
    accountIndex: accountIndex,
  );
}

String _getTxKey(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  final txid = args["txid"] as String;
  return xmr_ffi.getTxKey(walletPointer, txid: txid);
}

List<T> _historyRows<T>(
  Pointer<Void> wallet, {
  required bool refresh,
  required T Function(Pointer<Void>, String) decode,
  Set<String>? txids,
}) {
  final history = xmr_ffi.getTransactionHistoryPointer(wallet);
  if (refresh) xmr_ffi.refreshTransactionHistory(history);
  return readHistoryRows(
    count: xmr_ffi.getTransactionHistoryCount(history),
    read: (index) {
      final row = xmr_ffi.getTransactionInfoPointer(history, index: index);
      if (row == nullptr) {
        throw StateError('History row is no longer available');
      }
      return row;
    },
    hash: xmr_ffi.getTransactionInfoHash,
    decode: decode,
    txids: txids,
  );
}

Map<String, dynamic> _getTx(Map<String, dynamic> args) {
  final results = _getTxs({
    ...args,
    'txids': [args['txid'] as String],
  });
  if (results.isEmpty) throw StateError('Transaction not found');
  return results.first;
}

List<Map<String, dynamic>> _getTxs(Map<String, dynamic> args) {
  final wallet = Pointer<Void>.fromAddress(args['wp'] as int);
  final keys = <String, String>{};
  return _historyRows(
    wallet,
    refresh: args['refresh'] as bool,
    txids: (args['txids'] as List<String>?)?.toSet(),
    decode: (row, id) => {
      'displayLabel': xmr_ffi.getTransactionInfoLabel(row),
      'description': xmr_ffi.getTransactionInfoDescription(row),
      'fee': xmr_ffi.getTransactionInfoFee(row).toString(),
      'confirmations': xmr_ffi.getTransactionInfoConfirmations(row),
      'blockHeight': xmr_ffi.getTransactionInfoBlockHeight(row),
      'accountIndex': xmr_ffi.getTransactionInfoAccount(row),
      'addressIndexes': xmr_ffi.getTransactionSubaddressIndexes(row).toList(),
      'paymentId': xmr_ffi.getTransactionInfoPaymentId(row),
      'amount': xmr_ffi.getTransactionInfoAmount(row).toString(),
      'isSpend': xmr_ffi.getTransactionInfoIsSpend(row),
      'isPoolPending': xmr_ffi.isPoolPending(row),
      'isFailed': xmr_ffi.isFailed(row),
      'transfers': xmr_ffi.transactionTransfers(row),
      'hash': id,
      'key': keys.putIfAbsent(id, () => xmr_ffi.getTxKey(wallet, txid: id)),
      'timeStamp': xmr_ffi.getTransactionInfoTimestamp(row),
    },
  );
}

List<String> _getAllTxids(Map<String, dynamic> args) => _historyRows(
      Pointer<Void>.fromAddress(args['wp'] as int),
      refresh: args['refresh'] as bool,
      decode: (_, id) => id,
    );

List<Map<String, dynamic>> _getOutputs(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  final refresh = args["refresh"] as bool;
  final includeSpent = args["includeSpent"] as bool;

  final coinsPointer = xmr_ffi.getCoinsPointer(walletPointer);

  if (refresh) {
    xmr_ffi.refreshCoins(coinsPointer);
  }

  final count = xmr_ffi.getCoinsCount(coinsPointer);

  final result = <Map<String, dynamic>>[];

  for (int i = 0; i < count; i++) {
    final coinInfoPointer = xmr_ffi.getCoinInfoPointer(coinsPointer, i);

    final hash = xmr_ffi.getHashForCoinsInfo(coinInfoPointer);

    if (hash.isNotEmpty) {
      final spent = xmr_ffi.isSpentCoinsInfo(coinInfoPointer);

      if (includeSpent || !spent) {
        final utxo = {
          "address": xmr_ffi.getAddressForCoinsInfo(coinInfoPointer),
          "accountIndex": xmr_ffi.coinAccount(coinInfoPointer),
          "addressIndex": xmr_ffi.coinAddressIndex(coinInfoPointer),
          "hash": hash,
          "keyImage": xmr_ffi.getKeyImageForCoinsInfo(coinInfoPointer),
          "value": xmr_ffi.getAmountForCoinsInfo(coinInfoPointer),
          "isFrozen": xmr_ffi.isFrozenCoinsInfo(coinInfoPointer),
          "isUnlocked": xmr_ffi.isUnlockedCoinsInfo(coinInfoPointer),
          "vout": xmr_ffi.getInternalOutputIndexForCoinsInfo(coinInfoPointer),
          "spent": spent,
          "spentHeight": spent
              ? xmr_ffi.getSpentHeightForCoinsInfo(coinInfoPointer)
              : null,
          "height": xmr_ffi.getBlockHeightForCoinsInfo(coinInfoPointer),
          "coinbase": xmr_ffi.isCoinbaseCoinsInfo(coinInfoPointer),
        };

        result.add(utxo);
      }
    } else {
      Logging.log?.w("Found empty hash in monero utxo?!");
    }
  }

  return result;
}

bool _exportKeyImages(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  final filename = args["fname"] as String;
  final all = args["all"] as bool;
  return xmr_ffi.exportWalletKeyImages(walletPointer, filename, all: all);
}

bool _importKeyImages(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  final filename = args["fname"] as String;
  return xmr_ffi.importWalletKeyImages(walletPointer, filename);
}

void _setFrozen(Map<String, dynamic> args, bool frozen) {
  final image = args['ki'] as String;
  if (image.isEmpty) throw ArgumentError('Empty key image');
  final wallet = Pointer<Void>.fromAddress(args['wp'] as int);
  final coins = xmr_ffi.getCoinsPointer(wallet);
  // An old coin ordinal can point at another output after a reorg. Resolve
  // the key image again while refresh is paused, then verify the result.
  xmr_ffi.refreshCoins(coins);
  final count = xmr_ffi.getCoinsCount(coins);
  int? index;
  for (var i = 0; i < count; i++) {
    final info = xmr_ffi.getCoinInfoPointer(coins, i);
    if (image != xmr_ffi.getKeyImageForCoinsInfo(info)) continue;
    if (index != null) throw StateError('Ambiguous key image');
    index = i;
  }
  if (index == null) throw StateError('No matching output');
  if (frozen) {
    xmr_ffi.freezeCoin(coins, index: index);
  } else {
    xmr_ffi.thawCoin(coins, index: index);
  }
  final updated = xmr_ffi.getCoinInfoPointer(coins, index);
  if (updated == nullptr ||
      xmr_ffi.getKeyImageForCoinsInfo(updated) != image ||
      xmr_ffi.isFrozenCoinsInfo(updated) != frozen) {
    throw StateError('Could not update output freeze state');
  }
}

// Every worker isolate owns exactly one wallet. Keep its live native drafts
// here until commit, cancellation, or close, including a close during prepare.
final _drafts = <String, ({Pointer<Void> pointer, int account})>{};

PendingTransaction _createTransaction(String id, Map<String, dynamic> args) {
  final wallet = Pointer<Void>.fromAddress(args['wp'] as int);
  final outputs = args['outputs'] as List<Recipient>;
  final account = args['acc'] as int;
  final priority = args['prio'] as int;
  final paymentId = args['pid'] as String;
  final sweep = args['sweep'] as bool;
  final selected = args['inputs'] as List<Output>?;
  final amount = outputs.fold<BigInt>(BigInt.zero, (sum, e) => sum + e.amount);
  final inputs = selected != null || sweep
      ? selectInputs(
          accountIndex: account,
          selected: selected,
          live: _getOutputs({
            'wp': wallet.address,
            'refresh': true,
            'includeSpent': false,
          }).map(Output.fromRawMap).toList(growable: false),
          sendAmount: amount,
          sweep: sweep,
        )
      : const <String>[];

  final ptr = outputs.length == 1
      ? xmr_ffi.createTransaction(
          wallet,
          address: outputs.single.address,
          paymentId: paymentId,
          amount: sweep ? 0 : amount.toInt(),
          pendingTransactionPriority: priority,
          subaddressAccount: account,
          preferredInputs: inputs,
        )
      : xmr_ffi.createTransactionMultiDest(
          wallet,
          addresses: outputs.map((o) => o.address).toList(),
          paymentId: paymentId,
          amounts: outputs.map((o) => o.amount.toInt()).toList(),
          pendingTransactionPriority: priority,
          subaddressAccount: account,
          preferredInputs: inputs,
          isSweepAll: false,
        );

  if (ptr == nullptr) throw StateError('Payment preparation failed');
  try {
    xmr_ffi.checkPendingTransactionStatus(ptr);
    final count = xmr_ffi.pendingCount(ptr);
    verifyPendingAccounts(account, count, xmr_ffi.pendingAccounts(ptr));
    final tx = PendingTransaction(
      accountIndex: account,
      amount: BigInt.from(xmr_ffi.getPendingTransactionAmount(ptr)),
      fee: BigInt.from(xmr_ffi.getPendingTransactionFee(ptr)),
      txids: List.unmodifiable(xmr_ffi.getPendingTransactionTxids(ptr)),
      hexes: List.unmodifiable(xmr_ffi.getPendingTransactionHexes(ptr)),
      pointerAddress: ptr.address,
    );
    if (tx.txids.length != count || tx.hexes.length != count) {
      throw StateError('Missing part of split payment');
    }
    if (!sweep && tx.amount != amount) {
      throw StateError('Prepared payment differs from requested amount');
    }
    if (sweep && amount != BigInt.zero && tx.amount + tx.fee != amount) {
      throw StateError('Prepared sweep differs from requested amount');
    }
    _drafts[id] = (pointer: ptr, account: account);
    return tx;
  } catch (_) {
    xmr_ffi.disposeTransaction(wallet, ptr);
    rethrow;
  }
}

bool _finishTx(Map<String, dynamic> args) {
  final wallet = Pointer<Void>.fromAddress(args['wp'] as int);
  final draft = _drafts.remove(args['request']);
  if (draft == null) throw StateError('Draft is no longer available');
  final ptr = draft.pointer;
  final source = draft.account;
  try {
    if (!(args['broadcast'] as bool)) return false;
    if (source != args['acc'] || source >= xmr_ffi.accountCount(wallet)) {
      throw StateError('Draft source account is no longer available');
    }
    verifyPendingAccounts(
      source,
      xmr_ffi.pendingCount(ptr),
      xmr_ffi.pendingAccounts(ptr),
    );
    final result = xmr_ffi.commitPendingTransaction(ptr);
    xmr_ffi.checkPendingTransactionStatus(ptr);
    if (!result) throw StateError('Transaction broadcast failed');
    return true;
  } finally {
    xmr_ffi.disposeTransaction(wallet, ptr);
  }
}

String _signMessage(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  final address = args["addr"] as String;
  final message = args["msg"] as String;
  return xmr_ffi.signMessageWith(
    walletPointer,
    message: message,
    address: address,
  );
}

bool _verifyMessage(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  final address = args["addr"] as String;
  final message = args["msg"] as String;
  final signature = args["sig"] as String;

  return xmr_ffi.verifySignedMessageWithWallet(
    walletPointer,
    message: message,
    address: address,
    signature: signature,
  );
}

bool _validateAddress(Map<String, dynamic> args) {
  final address = args["addr"] as String;
  final networkType = args["net"] as int;
  return xmr_ffi.validateAddress(address, networkType);
}

int _amountFromString(Map<String, dynamic> args) {
  return xmr_ffi.amountFromString(args["amt"] as String);
}

String _getPassword(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);

  return xmr_ffi.getWalletPassword(walletPointer);
}

bool _changePassword(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  final newPassword = args["pw"] as String;

  return xmr_ffi.setWalletPassword(walletPointer, password: newPassword);
}

void _save(Map<String, dynamic> args) {
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  if (!xmr_ffi.storeWallet(walletPointer, path: "")) {
    throw StateError("Could not save wallet");
  }
}

void _close(Map<String, dynamic> args) {
  final wmPointer = Pointer<Void>.fromAddress(args["wm"] as int);
  final walletPointer = Pointer<Void>.fromAddress(args["wp"] as int);
  final save = args["save"] as bool;

  if (!xmr_wm_ffi.closeWallet(wmPointer, walletPointer, save)) {
    throw StateError("Could not close wallet");
  }
}

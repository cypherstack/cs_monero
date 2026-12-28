/// Each row denotes an owned credit or a debit. A hash can match several
/// rows, including both directions. Keep the native row throughout decoding.
List<T> readHistoryRows<R, T>({
  required int count,
  required R Function(int) read,
  required String Function(R) hash,
  required T Function(R, String) decode,
  Set<String>? txids,
}) {
  final rows = <T>[];
  for (var index = 0; index < count; index++) {
    final row = read(index);
    final id = hash(row);
    if (txids == null || txids.contains(id)) {
      rows.add(decode(row, id));
    }
  }
  return rows;
}

typedef AccountState = (int addresses, int balance, int unlocked);
typedef HistoryState = (
  String hash,
  int account,
  int amount,
  bool spend,
  int height,
  bool pending,
  bool failed
);

/// Compare the contents of each account even when wallet totals are unchanged.
class AccountPoll {
  List<AccountState>? _accounts;
  List<HistoryState>? _history;

  bool changed(List<AccountState> accounts, List<HistoryState> history) {
    final changed = !_same(accounts, _accounts) || !_same(history, _history);
    _accounts = accounts;
    _history = history;
    return changed;
  }

  bool _same<T>(List<T> next, List<T>? previous) {
    if (previous == null || next.length != previous.length) return false;
    for (var i = 0; i < next.length; i++) {
      if (next[i] != previous[i]) return false;
    }
    return true;
  }
}

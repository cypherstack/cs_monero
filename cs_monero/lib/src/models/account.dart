/// One wallet2 account. Its primary address has minor index zero.
class Account {
  const Account({
    required this.index,
    required this.label,
    required this.primaryAddress,
    required this.addressCount,
    required this.balance,
    required this.unlockedBalance,
  });

  final int index;
  final String label;
  final String primaryAddress;

  /// Number of registered addresses, including the primary address.
  final int addressCount;
  final BigInt balance;
  final BigInt unlockedBalance;
}

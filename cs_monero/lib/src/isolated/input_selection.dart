import '../models/output.dart';

/// The pinned monero_c coin-control patch filters by key image for both
/// create_transactions_2 and create_transactions_all. An empty list disables
/// that filter, so never send it for a sweep or an explicit selection.
List<String> selectInputs({
  required int accountIndex,
  required List<Output>? selected,
  required List<Output> live,
  required BigInt sendAmount,
  required bool sweep,
}) {
  final eligible = <String, Output>{};
  for (final output in live) {
    if (output.accountIndex != accountIndex ||
        output.isFrozen ||
        output.spent ||
        !output.isUnlocked) {
      continue;
    }
    if (output.keyImage.isEmpty || eligible.containsKey(output.keyImage)) {
      throw StateError('Missing or ambiguous input identity');
    }
    eligible[output.keyImage] = output;
  }

  final images = <String>{};
  var total = BigInt.zero;
  for (final input in selected ?? eligible.values) {
    final output = eligible[input.keyImage];
    if (output == null ||
        !images.add(input.keyImage) ||
        (input.accountIndex != -1 && input.accountIndex != accountIndex) ||
        (input.addressIndex != -1 &&
            input.addressIndex != output.addressIndex) ||
        input.address != output.address ||
        input.hash != output.hash ||
        input.vout != output.vout ||
        input.value != output.value) {
      throw StateError(
        'Input does not match a spendable source account output',
      );
    }
    total += output.value;
  }
  if (images.isEmpty) throw StateError('No spendable inputs selected');
  if (sweep) {
    if (sendAmount != total &&
        !(selected == null && sendAmount == BigInt.zero)) {
      throw StateError('Sweep amount differs from available inputs');
    }
  } else if (sendAmount >= total) {
    throw StateError('Selected inputs cannot cover the payment and fee');
  }
  return images.toList(growable: false);
}

void verifyPendingAccounts(int expected, int count, List<int> accounts) {
  if (count == 0 ||
      accounts.length != count ||
      accounts.any((i) => i != expected)) {
    throw StateError('Pending payment does not match the source account');
  }
}

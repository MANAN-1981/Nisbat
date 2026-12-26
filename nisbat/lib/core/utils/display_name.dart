const displayNameLimit = 5;
const unknownContact = 'Unknown contact';

final _letter = RegExp(r'\p{L}', unicode: true);
final _marks = RegExp(r'\p{M}', unicode: true);
final _allowed =
    RegExp(r'^[\p{L}\p{Nd}\p{P} ][\p{L}\p{M}\p{Nd}\p{P} ]*$', unicode: true);

String? validateDisplayName(String? input) {
  final name = input?.trim() ?? '';
  if (name.isEmpty) return 'Enter a display name.';
  if (!_letter.hasMatch(name)) return 'Include at least one letter.';
  if (!_allowed.hasMatch(name)) {
    return 'Use only letters, digits, spaces and punctuation.';
  }
  // ponytail: Count base characters as in firestore.rules. Full grapheme
  // segmentation would require a server validator beyond Firestore's regex.
  if (name.length > 64 ||
      name.replaceAll(_marks, '').runes.length > displayNameLimit) {
    return 'Use $displayNameLimit characters or fewer.';
  }
  return null;
}

String? displayNameFrom(Object? value) =>
    value is String && validateDisplayName(value) == null ? value.trim() : null;

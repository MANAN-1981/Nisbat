import 'package:flutter_test/flutter_test.dart';
import 'package:nisbat/core/utils/display_name.dart';

void main() {
  test('accepts letters in any script, digits, spaces and punctuation', () {
    for (final name in [
      'Alice',
      'A-2 B',
      'O’Nei',
      '李',
      'حسن',
      'लता',
      'Éva',
      'A\u0301lice',
      '𐐀test',
    ]) {
      expect(validateDisplayName(name), isNull, reason: name);
    }
    expect(displayNameFrom(' \t Alice \n'), 'Alice');
  });

  test('empty or whitespace-only names need input', () {
    for (final name in [null, '', '   ', '\t\n']) {
      expect(validateDisplayName(name), 'Enter a display name.');
    }
  });

  test('digits or symbols alone cannot substitute for letters', () {
    for (final name in ['123', '١٢٣', '!?.', '😀', '1-2', '\u0301']) {
      expect(validateDisplayName(name), 'Include at least one letter.');
    }
  });

  test('rejects invalid characters even when a letter is present', () {
    for (final name in ['A\nB', 'A😀', 'A\u202e', 'B\tC']) {
      expect(validateDisplayName(name), contains('punctuation'));
    }
    expect(displayNameFrom(42), isNull);
  });

  test('enforces the five-character limit after trimming', () {
    expect(validateDisplayName('  𐐀test  '), isNull);
    expect(validateDisplayName('  abcdef  '), 'Use 5 characters or fewer.');
    expect(displayNameFrom('名字名字名字'), isNull);
  });
}

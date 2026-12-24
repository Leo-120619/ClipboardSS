import 'dart:io';

/// Cleans names chosen on another device before they are stored or shown. Such
/// a name could otherwise carry line breaks or invisible characters, or use a
/// right-to-left override to make a program look like a document.
///
/// The Mac and Windows apps follow the same rule with the same test vectors.
abstract final class SafeName {
  static const unknownDevice = 'Unknown device';
  static const unnamedFile = 'file';

  /// Longest device name kept, in characters.
  static const maxDeviceLength = 64;

  /// Longest file name kept, in UTF-8 bytes. File systems allow 255; this
  /// leaves room for the " (2)" that avoids overwriting a file.
  static const maxFileBytes = 240;

  /// A device name on one line, without hidden characters.
  static String device(String name) {
    final kept = <int>[];
    var pendingSpace = false;
    for (final rune in name.runes) {
      if (_isWhitespace(rune)) {
        pendingSpace = true;
        continue;
      }
      if (_isHidden(rune)) continue;
      final space = pendingSpace && kept.isNotEmpty;
      if (kept.length + (space ? 1 : 0) >= maxDeviceLength) break;
      if (space) kept.add(0x20);
      pendingSpace = false;
      kept.add(rune);
    }
    final blank = kept.every((rune) => rune == 0x200C || rune == 0x200D);
    return blank ? unknownDevice : String.fromCharCodes(kept);
  }

  /// A file name without any folder part or hidden characters.
  ///
  /// [windows] also removes what Windows treats specially: `:` (an alternate
  /// data stream), trailing dots and reserved names such as `CON.txt`.
  static String file(String name, {bool? windows}) {
    var leaf = <int>[];
    for (final rune in name.runes) {
      if (rune == 0x2F || rune == 0x5C) {
        leaf = <int>[];
      } else if (_isLineBreak(rune)) {
        leaf.add(0x20);
      } else if (!_isHidden(rune)) {
        leaf.add(rune);
      }
    }
    var cleaned = String.fromCharCodes(leaf);
    if (windows ?? Platform.isWindows) {
      cleaned = _trimEnd(cleaned.replaceAll(RegExp(r'[<>:"|?*]'), ''));
      // Once more after shortening, which can cut the name right behind a dot.
      cleaned = _trimEnd(_shorten(cleaned));
      final stem = cleaned.split('.').first.trimRight().toUpperCase();
      if (_reservedWindowsName.hasMatch(stem)) cleaned = '_$cleaned';
    } else {
      cleaned = _shorten(cleaned);
    }
    if (cleaned.trim().isEmpty || cleaned == '.' || cleaned == '..') {
      return unnamedFile;
    }
    return cleaned;
  }

  /// [name] without the dots and spaces at its end, which Windows drops.
  static String _trimEnd(String name) {
    var end = name.length;
    while (end > 0 && (name[end - 1] == '.' || name[end - 1] == ' ')) {
      end--;
    }
    return name.substring(0, end);
  }

  static final _reservedWindowsName = RegExp(
    r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$',
  );

  /// Cuts the name before its extension until it fits [maxFileBytes].
  static String _shorten(String name) {
    final dot = name.lastIndexOf('.');
    final suffix = dot > 0 ? name.substring(dot) : '';
    final suffixBytes = _utf8Length(suffix);
    // An "extension" this long is just part of the name.
    final hasExtension = suffixBytes <= 32;
    final stem = hasExtension && dot > 0 ? name.substring(0, dot) : name;
    final reserved = hasExtension ? suffixBytes : 0;
    final kept = StringBuffer();
    var bytes = 0;
    for (final rune in stem.runes) {
      bytes += _runeBytes(rune);
      if (bytes + reserved > maxFileBytes) break;
      kept.writeCharCode(rune);
    }
    return hasExtension ? '$kept$suffix' : '$kept';
  }

  static int _utf8Length(String text) =>
      text.runes.fold(0, (total, rune) => total + _runeBytes(rune));

  static int _runeBytes(int rune) => rune < 0x80
      ? 1
      : rune < 0x800
      ? 2
      : rune < 0x10000
      ? 3
      : 4;

  static bool _isLineBreak(int rune) =>
      (rune >= 0x09 && rune <= 0x0D) ||
      rune == 0x85 ||
      rune == 0x2028 ||
      rune == 0x2029;

  static bool _isWhitespace(int rune) =>
      _isLineBreak(rune) ||
      rune == 0x20 ||
      rune == 0xA0 ||
      rune == 0x1680 ||
      (rune >= 0x2000 && rune <= 0x200A) ||
      rune == 0x202F ||
      rune == 0x205F ||
      rune == 0x3000;

  /// Control characters, direction overrides and characters with no width.
  /// Joiners (U+200C, U+200D) stay: emoji and several scripts need them.
  static bool _isHidden(int rune) =>
      rune < 0x20 ||
      (rune >= 0x7F && rune <= 0x9F) ||
      rune == 0xAD ||
      rune == 0x61C ||
      rune == 0x180E ||
      rune == 0x200B ||
      rune == 0x200E ||
      rune == 0x200F ||
      (rune >= 0x202A && rune <= 0x202E) ||
      (rune >= 0x2060 && rune <= 0x206F) ||
      (rune >= 0xD800 && rune <= 0xDFFF) || // unpaired surrogate
      rune == 0xFEFF ||
      (rune >= 0xFFF9 && rune <= 0xFFFB);
}

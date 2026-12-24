import 'dart:convert';

import 'package:clipboard_companion/core/models.dart';
import 'package:clipboard_companion/core/safe_name.dart';
import 'package:flutter_test/flutter_test.dart';

/// The same vectors are pinned in SafeNameTests.swift and SafeNameTests.cs.
const _deviceNames = {
  'Kitchen iPad': 'Kitchen iPad',
  '  Kitchen\t\r\n iPad  ': 'Kitchen iPad',
  'Phone\u0000\u0007\u009B!': 'Phone!',
  '\u202Egnp.exe\u202C': 'gnp.exe',
  'A\u200B\u2060\uFEFFB': 'AB',
  'Line\u2028Break\u00A0Here': 'Line Break Here',
  '\u{1F469}\u200D\u{1F4BB} Laptop': '\u{1F469}\u200D\u{1F4BB} Laptop',
  '': 'Unknown device',
  ' \u200D\u202E\n': 'Unknown device',
};

const _fileNames = {
  'report.pdf': 'report.pdf',
  // macOS puts a narrow no-break space in screenshot names: keep it.
  'Shot 3.45\u202FPM  (1).png': 'Shot 3.45\u202FPM  (1).png',
  '../../etc/passwd': 'passwd',
  r'C:\temp\a.txt': 'a.txt',
  'invoice\u202Efdp.exe': 'invoicefdp.exe',
  'two\nlines.txt': 'two lines.txt',
  '.gitignore': '.gitignore',
  '': 'file',
  '..': 'file',
  'folder/': 'file',
};

void main() {
  test('device names keep one readable line', () {
    _deviceNames.forEach((name, expected) {
      expect(SafeName.device(name), expected, reason: jsonEncode(name));
    });
    expect(SafeName.device('x' * 100), 'x' * 64);
    expect(SafeName.device('\u{1F600}' * 70), '\u{1F600}' * 64);
    expect(SafeName.device('${'x' * 63} y'), 'x' * 63);
  });

  test('file names lose folders and hidden characters', () {
    _fileNames.forEach((name, expected) {
      expect(
        SafeName.file(name, windows: false),
        expected,
        reason: jsonEncode(name),
      );
    });
  });

  test('long file names keep their extension and fit the file system', () {
    final name = SafeName.file('${'é' * 200}.pdf', windows: false);
    expect(name, '${'é' * 118}.pdf');
    expect(utf8.encode(name).length, 240);
    expect(SafeName.file('a.${'b' * 400}', windows: false), 'a.${'b' * 238}');
  });

  test('Windows file names cannot address a device or a stream', () {
    expect(SafeName.file('CON', windows: true), '_CON');
    expect(SafeName.file('nul.txt', windows: true), '_nul.txt');
    expect(SafeName.file('com1.tar.gz', windows: true), '_com1.tar.gz');
    expect(SafeName.file('console.txt', windows: true), 'console.txt');
    expect(SafeName.file('a.txt:evil.exe', windows: true), 'a.txtevil.exe');
    expect(SafeName.file('trailing. . ', windows: true), 'trailing');
    expect(SafeName.file('???', windows: true), 'file');
  });

  test('a name is still safe after it was cut', () {
    // Windows drops a dot at the end when it creates the file, but not when it
    // marks it as downloaded.
    final program = '${'a' * 235}.exe';
    expect(SafeName.file('$program.${'b' * 100}', windows: true), program);
    expect(SafeName.file('CON${' ' * 300}x', windows: true), '_CON');
    expect(SafeName.file('${' ' * 300}x', windows: true), 'file');
    expect(SafeName.file('${' ' * 300}x', windows: false), 'file');
  });

  test('an unpaired surrogate is dropped', () {
    expect(SafeName.device(jsonDecode(r'"Pho\ud800ne"') as String), 'Phone');
  });

  test('peers and paired devices always hold a clean name', () {
    const raw = 'Phone\n\u202Eevil';
    expect(
      Peer(id: 'p', name: raw, host: '10.0.0.2', port: 51888).name,
      'Phone evil',
    );
    expect(PairedDevice(id: 'p', name: raw).name, 'Phone evil');
    expect(PairedDevice.fromJson({'id': 'p', 'name': raw}).name, 'Phone evil');
  });
}

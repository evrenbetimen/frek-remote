import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:frek_app/src/app_version.dart';

const _plist = '''<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key>
	<string>org.frek.remote</string>
	<key>CFBundleShortVersionString</key>
	<string>1.2.3</string>
	<key>CFBundleVersion</key>
	<string>7</string>
</dict>
</plist>
''';

void main() {
  test('reads the short version string', () {
    expect(readBundleVersionFromPlist(_plist), '1.2.3');
  });

  test('ignores an unexpanded build setting or a missing key', () {
    expect(
      readBundleVersionFromPlist(
        '<key>CFBundleShortVersionString</key>\n<string>\$(FLUTTER_BUILD_NAME)</string>',
      ),
      isNull,
    );
    expect(readBundleVersionFromPlist('<key>CFBundleVersion</key><string>1</string>'), isNull);
  });

  test('reads the version from a bundle layout', () {
    final dir = Directory.systemTemp.createTempSync('frek-bundle');
    addTearDown(() => dir.deleteSync(recursive: true));
    final macos = Directory('${dir.path}/Contents/MacOS')..createSync(recursive: true);
    File('${dir.path}/Contents/Info.plist').writeAsStringSync(_plist);
    final exe = File('${macos.path}/frek_app')..writeAsStringSync('');

    expect(readBundleVersion(executablePath: exe.path), '1.2.3');
    expect(readBundleVersion(executablePath: '${dir.path}/missing/frek_app'), isNull);
  });
}

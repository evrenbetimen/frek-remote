/// The app's own version, read from the macOS bundle it is running from.
///
/// The agent reports its crate version (`ready` event) which is a different
/// fact; the shell shows the bundle version so a downloaded build always names
/// the release it came from.
library;

import 'dart:io';

/// Extracts `CFBundleShortVersionString` from an XML `Info.plist`.
///
/// Returns null when the key is absent, empty, or still contains an unexpanded
/// `$(BUILD_SETTING)` placeholder.
String? readBundleVersionFromPlist(String plist) {
  final key = plist.indexOf('<key>CFBundleShortVersionString</key>');
  if (key < 0) return null;
  final open = plist.indexOf('<string>', key);
  if (open < 0) return null;
  final close = plist.indexOf('</string>', open);
  if (close < 0) return null;
  final value = plist.substring(open + '<string>'.length, close).trim();
  if (value.isEmpty || value.contains(r'$(')) return null;
  return value;
}

/// The bundle version of the app containing [executablePath]
/// (`<bundle>/Contents/MacOS/frek_app` → `<bundle>/Contents/Info.plist`).
String? readBundleVersion({String? executablePath}) {
  final exe = executablePath ?? Platform.resolvedExecutable;
  final plist = File(File(exe).parent.parent.uri.resolve('Info.plist').toFilePath());
  if (!plist.existsSync()) return null;
  try {
    return readBundleVersionFromPlist(plist.readAsStringSync());
  } on FileSystemException {
    return null;
  }
}

/// Read once: the bundle does not change while the app runs.
final String? appVersion = readBundleVersion();

import 'package:unorm_dart/unorm_dart.dart' as unorm;

final _nonAscii = RegExp(r'[^\x00-\x7f]');

/// Returns a case-insensitive key for canonically equivalent search text.
String canonicalSearchKey(String value) {
  final normalized = _nonAscii.hasMatch(value) ? unorm.nfc(value) : value;
  return normalized.toLowerCase();
}

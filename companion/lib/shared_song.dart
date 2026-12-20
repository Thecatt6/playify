/// Android shares are external, untrusted text. Extract a web link when
/// present, or retain a short song title. Never read or upload shared files.
String? sharedSongQuery(String? text) {
  final clean = text?.trim() ?? '';
  if (clean.isEmpty || clean.length > 8192) return null;
  final matches = RegExp(r'https?://[^\s<>"\x27]+', caseSensitive: false).allMatches(clean);
  for (final match in matches) {
    final candidate = match.group(0)!.replaceFirst(RegExp(r'[.,;!?)\]]+$'), '');
    final uri = Uri.tryParse(candidate);
    if (uri != null && uri.host.isNotEmpty && uri.userInfo.isEmpty &&
        (uri.scheme == 'https' || uri.scheme == 'http')) return candidate;
  }
  if (RegExp(r'^[a-z][a-z0-9+.-]*://', caseSensitive: false).hasMatch(clean)) return null;
  final title = clean.replaceAll(RegExp(r'\s+'), ' ');
  return title.length <= 300 ? title : null;
}

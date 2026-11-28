// Pure utilities for normalizing, parsing, and masking QQ Music Cookie strings.

String normalizeQqMusicCookie(String raw) {
  var cleaned = raw.trim().replaceAll(RegExp(r'[\r\n]+'), ' ');
  if (cleaned.isEmpty) return '';
  if (cleaned.toLowerCase().startsWith('cookie:')) {
    cleaned = cleaned.substring('cookie:'.length).trim();
  }
  if (cleaned.isEmpty) return '';
  if (!cleaned.contains('=')) {
    return 'qm_keyst=$cleaned';
  }
  final parts = <String>[];
  for (final segment in cleaned.split(';')) {
    final trimmed = segment.trim();
    if (trimmed.isEmpty) continue;
    final eq = trimmed.indexOf('=');
    if (eq <= 0) continue;
    final key = trimmed.substring(0, eq).trim();
    final value = trimmed.substring(eq + 1).trim();
    if (key.isEmpty || value.isEmpty) continue;
    parts.add('$key=$value');
  }
  return parts.join('; ');
}

Map<String, String> _parseCookieMap(String cookie) {
  final map = <String, String>{};
  for (final segment in cookie.split(';')) {
    final trimmed = segment.trim();
    final eq = trimmed.indexOf('=');
    if (eq <= 0) continue;
    final key = trimmed.substring(0, eq).trim().toLowerCase();
    final value = trimmed.substring(eq + 1).trim();
    if (key.isNotEmpty && value.isNotEmpty) {
      map[key] = value;
    }
  }
  return map;
}

/// Extracts numeric QQ UIN from a normalized Cookie string (returns `'0'` if absent).
String extractQqMusicUin(String cookie) {
  final map = _parseCookieMap(normalizeQqMusicCookie(cookie));
  for (final key in const ['uin', 'p_uin', 'o_uin', 'wxuin']) {
    final raw = map[key];
    if (raw == null || raw.isEmpty) continue;
    final stripped = raw.replaceFirst(RegExp(r'^[oO]+'), '').replaceFirst(RegExp(r'^0+'), '');
    if (stripped.isNotEmpty && RegExp(r'^\d+$').hasMatch(stripped)) {
      return stripped;
    }
  }
  return '0';
}

/// Extracts the QQ Music session token (`qm_keyst`, `qqmusic_key`, `p_skey`, or `skey`).
String extractQqMusicKey(String cookie) {
  final map = _parseCookieMap(normalizeQqMusicCookie(cookie));
  for (final key in const ['qm_keyst', 'qqmusic_key', 'p_skey', 'skey']) {
    final raw = map[key];
    if (raw != null && raw.isNotEmpty) {
      return raw;
    }
  }
  return '';
}

String _maskToken(String token) {
  if (token.isEmpty) return '';
  if (token.length <= 6) return '***';
  if (token.length <= 10) {
    return '${token.substring(0, 2)}***${token.substring(token.length - 2)}';
  }
  return '${token.substring(0, 4)}***${token.substring(token.length - 4)}';
}

/// Produces a safe masked summary of a QQ Music Cookie for UI display.
String maskQqMusicCookie(String cookie) {
  final norm = normalizeQqMusicCookie(cookie);
  if (norm.isEmpty) return '';
  final uin = extractQqMusicUin(norm);
  final key = extractQqMusicKey(norm);
  if (uin != '0' && key.isNotEmpty) {
    return 'uin=${_maskToken(uin)} · key=${_maskToken(key)}';
  }
  if (key.isNotEmpty) {
    return 'qm_keyst=${_maskToken(key)}';
  }
  if (uin != '0') {
    return 'uin=${_maskToken(uin)}';
  }
  return _maskToken(norm);
}

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;

import '../models/callbook_models.dart';
import '../utils/lrc_ruby_parser.dart';
import '../utils/qqmusic_cookie_utils.dart';

/// Strict error/status classifications for QQ Music pure-Dart requests.
enum QqMusicErrorKind {
  noResults,
  networkOrServiceFailure,
  badPayloadOrBase64OrNonLrc,
  noLyrics,
  noTranslation,
  noAudio,
}

class QqMusicApiException implements Exception {
  const QqMusicApiException(this.kind, this.message, {this.retryable = false});

  final QqMusicErrorKind kind;
  final String message;
  final bool retryable;

  @override
  String toString() => message;
}

class QqMusicAccountProbe {
  const QqMusicAccountProbe({
    required this.reachable,
    required this.cookieConfigured,
    required this.cookieMasked,
    this.uin,
    required this.message,
  });

  final bool reachable;
  final bool cookieConfigured;
  final String cookieMasked;
  final String? uin;
  final String message;
}

class QqMusicAudioResolution {
  const QqMusicAudioResolution({
    required this.audioUrl,
    required this.playability,
  });

  final String audioUrl;
  final AudioPlayability playability;
}

/// Pure-Dart QQ Music client for explicitly requested song search, normal LRC
/// lyrics, and Chinese translation without preview clip audio pollution.
class QqMusicDirectClient {
  QqMusicDirectClient({
    String searchUrl = 'https://c.y.qq.com/soso/fcgi-bin/client_search_cp',
    String lyricUrl = 'https://u.y.qq.com/cgi-bin/musicu.fcg',
    String fallbackLyricUrl =
        'https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg',
    String vkeyUrl = 'https://u.y.qq.com/cgi-bin/musicu.fcg',
    http.Client? httpClient,
    int maxRetries = 2,
    Duration requestTimeout = const Duration(seconds: 8),
    Duration retryDelay = const Duration(milliseconds: 120),
  }) : _searchUrl = searchUrl.trim(),
       _lyricUrl = lyricUrl.trim(),
       _fallbackLyricUrl = fallbackLyricUrl.trim(),
       _vkeyUrl = vkeyUrl.trim(),
       _http = httpClient ?? http.Client(),
       _maxRetries = maxRetries < 0 ? 0 : maxRetries,
       _requestTimeout = requestTimeout,
       _retryDelay = retryDelay;

  static const String platformId = 'qqmusic';
  static const String providerId = 'qqmusic_direct';

  static const String _defaultUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

  static const Map<String, String> _defaultHeaders = <String, String>{
    'User-Agent': _defaultUserAgent,
    'Referer': 'https://y.qq.com/',
    'Origin': 'https://y.qq.com',
  };

  static final RegExp _lrcTimestampPattern = RegExp(
    r'\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]',
  );
  static final RegExp _qrcWordTimingPattern = RegExp(r'\[\d+,\d+\]');
  static final RegExp _jsonpPattern = RegExp(
    r'^[a-zA-Z0-9_$.]+\(([\s\S]*)\);?$',
  );
  static const Set<int> _transientUpstreamCodes = <int>{-1, 100001, 500001};
  static const Set<int> _noLyricsCodes = <int>{-1901, 1310};

  final String _searchUrl;
  final String _lyricUrl;
  final String _fallbackLyricUrl;
  final String _vkeyUrl;
  final http.Client _http;
  final int _maxRetries;
  final Duration _requestTimeout;
  final Duration _retryDelay;
  bool _disposed = false;

  /// Converts QQ Music interval duration in seconds to integer milliseconds.
  static int secondsToDurationMs(num? seconds) =>
      seconds == null ? 0 : math.max(0, (seconds * 1000).round());

  static String? _nonEmptyTrimmed(Object? raw) {
    final value = raw?.toString().trim() ?? '';
    return value.isEmpty ? null : value;
  }

  static String _decodeHtmlEntities(String input) {
    if (!input.contains('&')) return input;
    return input
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&apos;', "'");
  }

  static int? _parseInt(Object? raw) {
    if (raw is num) return raw.toInt();
    return int.tryParse(raw?.toString().trim() ?? '');
  }

  static Object? _decodeJsonOrJsonp(List<int> bodyBytes) {
    final rawText = utf8.decode(bodyBytes).trim();
    if (rawText.isEmpty) {
      throw const FormatException('Empty JSON payload');
    }
    try {
      return jsonDecode(rawText);
    } on FormatException {
      final match = _jsonpPattern.firstMatch(rawText);
      if (match != null) {
        return jsonDecode(match.group(1)!);
      }
      rethrow;
    }
  }

  Future<T> _executeWithRetry<T>(Future<T> Function() action) async {
    var attempt = 0;
    while (true) {
      try {
        return await action();
      } on QqMusicApiException catch (err) {
        if (err.retryable && attempt < _maxRetries && !_disposed) {
          attempt++;
          if (_retryDelay > Duration.zero) {
            await Future<void>.delayed(_retryDelay);
          }
          continue;
        }
        rethrow;
      } on TimeoutException {
        if (attempt < _maxRetries && !_disposed) {
          attempt++;
          if (_retryDelay > Duration.zero) {
            await Future<void>.delayed(_retryDelay);
          }
          continue;
        }
        throw const QqMusicApiException(
          QqMusicErrorKind.networkOrServiceFailure,
          'QQ 音乐请求超时',
        );
      } on http.ClientException catch (err) {
        if (attempt < _maxRetries && !_disposed) {
          attempt++;
          if (_retryDelay > Duration.zero) {
            await Future<void>.delayed(_retryDelay);
          }
          continue;
        }
        throw QqMusicApiException(
          QqMusicErrorKind.networkOrServiceFailure,
          'QQ 音乐网络连接失败：${err.message}',
        );
      }
    }
  }

  TrackSummary? _mapSongItemToSummary(Object? rawItem) {
    if (rawItem is! Map<dynamic, dynamic>) return null;
    final item = Map<String, dynamic>.from(rawItem);
    final songmid =
        _nonEmptyTrimmed(item['mid']) ?? _nonEmptyTrimmed(item['songmid']);
    final songid = _parseInt(item['id']) ?? _parseInt(item['songid']);
    final fileMap = item['file'] is Map
        ? Map<String, dynamic>.from(item['file'] as Map)
        : null;
    final mediaMid =
        _nonEmptyTrimmed(fileMap?['media_mid']) ??
        _nonEmptyTrimmed(item['media_mid']) ??
        _nonEmptyTrimmed(item['strMediaMid']);

    final primaryId = songmid ?? (songid?.toString() ?? '');
    if (primaryId.isEmpty) return null;

    final rawTitle =
        _nonEmptyTrimmed(item['title']) ??
        _nonEmptyTrimmed(item['name']) ??
        _nonEmptyTrimmed(item['songname']);
    final title = rawTitle == null ? 'Untitled' : _decodeHtmlEntities(rawTitle);

    final singerList = item['singer'];
    final artistNames = <String>[];
    if (singerList is List) {
      for (final s in singerList) {
        if (s is Map) {
          final name = _nonEmptyTrimmed(s['name']);
          if (name != null) artistNames.add(_decodeHtmlEntities(name));
        }
      }
    }
    final rawArtist = artistNames.isNotEmpty
        ? artistNames.join(' / ')
        : (_nonEmptyTrimmed(item['artist']) ?? 'Unknown Artist');
    final artist = _decodeHtmlEntities(rawArtist);

    final albumObj = item['album'];
    final rawAlbum = albumObj is Map
        ? (_nonEmptyTrimmed(albumObj['name']) ?? '')
        : (_nonEmptyTrimmed(item['albumname']) ?? '');
    final album = _decodeHtmlEntities(rawAlbum);

    final intervalNum =
        (item['interval'] as num?) ?? num.tryParse('${item['interval'] ?? ''}');
    final durationMs = secondsToDurationMs(intervalNum);

    final payObj = item['pay'];
    final payPlay = payObj is Map ? (_parseInt(payObj['payplay']) ?? 0) : 0;
    final explicitTryEnd = _parseInt(item['try_end']) ?? 0;
    final playability = explicitTryEnd > 0
        ? AudioPlayability.previewClip
        : (payPlay > 0 ? AudioPlayability.unknown : AudioPlayability.unknown);

    return TrackSummary(
      id: primaryId,
      platform: platformId,
      title: title,
      artist: artist,
      album: album,
      durationMs: durationMs,
      bpm: null,
      hasSyncedLyrics: true,
      hasAudioUrl: payPlay == 0 && explicitTryEnd <= 0,
      provider: providerId,
      songmid: songmid,
      songid: songid,
      mediaMid: mediaMid,
      audioPlayability: playability,
    );
  }

  Future<PlaylistSummary> fetchPlaylistTracks(
    String disstidOrUrl, {
    String cookie = '',
  }) async {
    final id = parsePlaylistId(disstidOrUrl, 'qqmusic');
    return _executeWithRetry(() async {
      final uri = Uri.https(
        'c.y.qq.com',
        '/qzone/fcg-bin/fcg_ucc_getcdinfo_byids_cp.fcg',
        {
          'disstid': id,
          'type': '1',
          'json': '1',
          'utf8': '1',
          'format': 'json',
          'onlysong': '0',
        },
      );
      final resp = await _http
          .get(
            uri,
            headers: {
              ..._defaultHeaders,
              if (cookie.trim().isNotEmpty) 'Cookie': cookie,
            },
          )
          .timeout(_requestTimeout);
      if (resp.statusCode != 200) {
        throw http.ClientException('歌单请求失败 HTTP ${resp.statusCode}', uri);
      }
      final data = _decodeJsonOrJsonp(resp.bodyBytes);
      final cd = data is Map ? (data['cdlist'] as List?)?.firstOrNull : null;
      if (cd is! Map || cd['songlist'] is! List) {
        throw const FormatException('QQ 音乐歌单不可用');
      }
      final tracks = (cd['songlist'] as List)
          .map(_mapSongItemToSummary)
          .whereType<TrackSummary>()
          .toList();
      final total = _parseInt(cd['songnum']) ?? tracks.length;
      while (tracks.length < total) {
        final page = await _http
            .post(
              Uri.parse(_lyricUrl),
              headers: {
                ..._defaultHeaders,
                'Content-Type': 'application/json',
                if (cookie.isNotEmpty) 'Cookie': normalizeQqMusicCookie(cookie),
              },
              body: jsonEncode({
                'playlist': {
                  'module': 'music.srfDissInfo.aiDissInfo',
                  'method': 'uniform_get_Dissinfo',
                  'param': {
                    'disstid': int.parse(id),
                    'song_begin': tracks.length,
                    'song_num': 100,
                    'onlysonglist': 1,
                  },
                },
              }),
            )
            .timeout(_requestTimeout);
        if (page.statusCode != 200) {
          throw http.ClientException('歌单分页请求失败 HTTP ${page.statusCode}');
        }
        final payload = _decodeJsonOrJsonp(page.bodyBytes);
        final group = payload is Map ? payload['playlist'] : null;
        final body = group is Map ? group['data'] : null;
        final rows = body is Map ? body['songlist'] : null;
        final seen = {for (final t in tracks) t.id};
        final next = rows is List
            ? rows
                  .map(_mapSongItemToSummary)
                  .whereType<TrackSummary>()
                  .where((t) => seen.add(t.id))
                  .toList()
            : <TrackSummary>[];
        if (next.isEmpty) {
          throw const FormatException('QQ 音乐返回了不完整的歌单');
        }
        tracks.addAll(next);
      }
      return PlaylistSummary(
        platformId,
        id,
        cd['dissname']?.toString() ?? 'QQ 音乐歌单',
        tracks,
      );
    });
  }

  /// Searches QQ Music catalog explicitly without triggering preview audio.
  Future<List<TrackSummary>> searchTracks(
    String query, {
    int limit = 20,
    int page = 1,
  }) async {
    final cleanQuery = query.trim();
    if (cleanQuery.isEmpty) return const [];
    final safePage = page < 1 ? 1 : page;

    return _executeWithRetry<List<TrackSummary>>(() async {
      final searchUri = Uri.parse(_searchUrl);
      final isMusicu = searchUri.path.contains('musicu.fcg');
      final http.Response resp;
      if (isMusicu) {
        final body = jsonEncode(<String, Object?>{
          'comm': const <String, Object?>{'ct': 24, 'cv': 0},
          'req': <String, Object?>{
            'module': 'music.search.SearchCgiService',
            'method': 'DoSearchForQQMusicDesktop',
            'param': <String, Object?>{
              'query': cleanQuery,
              'page_num': safePage,
              'num_per_page': limit,
              'search_type': 0,
            },
          },
        });
        resp = await _http
            .post(
              searchUri,
              headers: <String, String>{
                ..._defaultHeaders,
                'Content-Type': 'application/json; charset=utf-8',
              },
              body: body,
            )
            .timeout(_requestTimeout);
      } else {
        final uri = searchUri.replace(
          queryParameters: <String, String>{
            ...searchUri.queryParameters,
            'w': cleanQuery,
            'p': '$safePage',
            'n': '$limit',
            'format': 'json',
            'cr': '1',
            'inCharset': 'utf8',
            'outCharset': 'utf-8',
          },
        );
        resp = await _http
            .get(uri, headers: _defaultHeaders)
            .timeout(_requestTimeout);
      }

      if (resp.statusCode == 429 || resp.statusCode >= 500) {
        throw QqMusicApiException(
          QqMusicErrorKind.networkOrServiceFailure,
          'QQ 音乐搜索服务暂不可用 (HTTP ${resp.statusCode})',
          retryable: true,
        );
      }
      if (resp.statusCode != 200) {
        throw QqMusicApiException(
          QqMusicErrorKind.networkOrServiceFailure,
          'QQ 音乐搜索失败 (HTTP ${resp.statusCode})',
        );
      }

      final Object? decoded;
      try {
        decoded = _decodeJsonOrJsonp(resp.bodyBytes);
      } on FormatException {
        throw const QqMusicApiException(
          QqMusicErrorKind.badPayloadOrBase64OrNonLrc,
          'QQ 音乐搜索返回了无效 JSON',
        );
      }
      if (decoded is! Map<dynamic, dynamic>) {
        throw const QqMusicApiException(
          QqMusicErrorKind.badPayloadOrBase64OrNonLrc,
          'QQ 音乐搜索响应结构异常',
        );
      }

      final topCode = _parseInt(decoded['code']) ?? 0;
      if (topCode != 0) {
        throw QqMusicApiException(
          QqMusicErrorKind.networkOrServiceFailure,
          'QQ 音乐搜索接口错误 (code=$topCode)',
          retryable: _transientUpstreamCodes.contains(topCode),
        );
      }

      final reqNode = decoded['req'];
      List<dynamic>? songList;
      if (reqNode is Map) {
        final reqCode = _parseInt(reqNode['code']) ?? 0;
        if (reqCode != 0) {
          throw QqMusicApiException(
            QqMusicErrorKind.networkOrServiceFailure,
            'QQ 音乐搜索子请求错误 (code=$reqCode)',
            retryable: _transientUpstreamCodes.contains(reqCode),
          );
        }
        final dataNode = reqNode['data'];
        if (dataNode is! Map) {
          throw const QqMusicApiException(
            QqMusicErrorKind.badPayloadOrBase64OrNonLrc,
            'QQ 音乐搜索缺少 data 字段',
          );
        }
        final bodyNode = dataNode['body'];
        if (bodyNode is! Map) {
          throw const QqMusicApiException(
            QqMusicErrorKind.badPayloadOrBase64OrNonLrc,
            'QQ 音乐搜索缺少 body 字段',
          );
        }
        final songNode = bodyNode['song'];
        if (songNode == null) {
          songList = const [];
        } else if (songNode is! Map || songNode['list'] is! List) {
          throw const QqMusicApiException(
            QqMusicErrorKind.badPayloadOrBase64OrNonLrc,
            'QQ 音乐搜索歌曲列表结构异常',
          );
        } else {
          songList = songNode['list'] as List<dynamic>;
        }
      } else if (decoded['data'] is Map &&
          (decoded['data'] as Map)['song'] is Map &&
          ((decoded['data'] as Map)['song'] as Map)['list'] is List) {
        songList =
            ((decoded['data'] as Map)['song'] as Map)['list'] as List<dynamic>;
      } else {
        throw const QqMusicApiException(
          QqMusicErrorKind.badPayloadOrBase64OrNonLrc,
          'QQ 音乐搜索响应缺少结果节点',
        );
      }

      final mapped = <TrackSummary>[];
      for (final item in songList.take(limit)) {
        final summary = _mapSongItemToSummary(item);
        if (summary != null) {
          mapped.add(summary);
        }
      }
      return mapped;
    });
  }

  static String _decodeStrictBase64Utf8(String raw, {required String label}) {
    final compact = raw.replaceAll(RegExp(r'\s+'), '');
    if (compact.isEmpty) return '';
    try {
      final bytes = base64.decode(compact);
      return utf8.decode(bytes);
    } on FormatException {
      throw QqMusicApiException(
        QqMusicErrorKind.badPayloadOrBase64OrNonLrc,
        'QQ 音乐$label Base64/UTF-8 解码失败',
      );
    }
  }

  static void _validateNormalLrcFormat(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      throw const QqMusicApiException(
        QqMusicErrorKind.noLyrics,
        '该曲目在 QQ 音乐暂无歌词',
      );
    }
    if (trimmed.contains('<?xml') ||
        trimmed.contains('<QrcInfos') ||
        trimmed.contains('<LyricInfo') ||
        trimmed.contains('<Lyric_') ||
        trimmed.contains('LyricContent=')) {
      throw const QqMusicApiException(
        QqMusicErrorKind.badPayloadOrBase64OrNonLrc,
        'QQ 音乐返回了 QRC/XML 非普通 LRC 格式，首版暂不支持',
      );
    }
    final hasStandardLrcTimestamp = _lrcTimestampPattern.hasMatch(trimmed);
    if (!hasStandardLrcTimestamp) {
      if (_qrcWordTimingPattern.hasMatch(trimmed)) {
        throw const QqMusicApiException(
          QqMusicErrorKind.badPayloadOrBase64OrNonLrc,
          'QQ 音乐返回了逐字 QRC 格式，首版仅支持普通 LRC',
        );
      }
      throw const QqMusicApiException(
        QqMusicErrorKind.badPayloadOrBase64OrNonLrc,
        'QQ 音乐返回内容不是标准时间戳 LRC 格式',
      );
    }
  }

  static String _sanitizeTranslatedLrc(String rawTransLrc) {
    if (rawTransLrc.trim().isEmpty) return '';
    final cleaned = <String>[];
    for (final line in rawTransLrc.split(RegExp(r'\r\n|\r|\n'))) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      final content = trimmed.replaceAll(_lrcTimestampPattern, '').trim();
      if (content == 'QQ音乐享有本翻译作品的著作权') {
        continue;
      }
      cleaned.add(trimmed);
    }
    return cleaned.join('\n');
  }

  Future<Map<String, dynamic>> _requestLyricPayload({
    required String endpointUrl,
    required String resolvedMid,
    required int? resolvedSongId,
  }) async {
    final endpointUri = Uri.parse(endpointUrl);
    final isMusicu = endpointUri.path.contains('musicu.fcg');
    final http.Response resp;
    if (isMusicu) {
      final body = jsonEncode(<String, Object?>{
        'comm': const <String, Object?>{'ct': 24, 'cv': 0},
        'req': <String, Object?>{
          'module': 'music.musichallSong.PlayLyricInfo',
          'method': 'GetPlayLyricInfo',
          'param': <String, Object?>{
            if (resolvedMid.isNotEmpty) 'songMID': resolvedMid,
            if (resolvedSongId != null) 'songID': resolvedSongId,
            'trans': 1,
            'roma': 0,
            'qrc': 0,
          },
        },
      });
      resp = await _http
          .post(
            endpointUri,
            headers: <String, String>{
              ..._defaultHeaders,
              'Content-Type': 'application/json; charset=utf-8',
            },
            body: body,
          )
          .timeout(_requestTimeout);
    } else {
      final queryParams = <String, String>{
        if (resolvedMid.isNotEmpty) 'songmid': resolvedMid,
        if (resolvedSongId != null) 'musicid': '$resolvedSongId',
        'format': 'json',
        'nobase64': '0',
        'g_tk': '5381',
        'inCharset': 'utf8',
        'outCharset': 'utf-8',
      };
      final uri = endpointUri.replace(queryParameters: queryParams);
      resp = await _http
          .get(uri, headers: _defaultHeaders)
          .timeout(_requestTimeout);
    }

    if (resp.statusCode == 429 || resp.statusCode >= 500) {
      throw QqMusicApiException(
        QqMusicErrorKind.networkOrServiceFailure,
        'QQ 音乐歌词服务暂不可用 (HTTP ${resp.statusCode})',
        retryable: true,
      );
    }
    if (resp.statusCode != 200) {
      throw QqMusicApiException(
        QqMusicErrorKind.networkOrServiceFailure,
        'QQ 音乐获取歌词失败 (HTTP ${resp.statusCode})',
      );
    }

    final Object? decoded;
    try {
      decoded = _decodeJsonOrJsonp(resp.bodyBytes);
    } on FormatException {
      throw const QqMusicApiException(
        QqMusicErrorKind.badPayloadOrBase64OrNonLrc,
        'QQ 音乐歌词返回了无效 JSON',
      );
    }
    if (decoded is! Map<dynamic, dynamic>) {
      throw const QqMusicApiException(
        QqMusicErrorKind.badPayloadOrBase64OrNonLrc,
        'QQ 音乐歌词响应结构异常',
      );
    }

    final topMap = Map<String, dynamic>.from(decoded);
    if (isMusicu && topMap['req'] is Map) {
      final topCode = _parseInt(topMap['code']) ?? 0;
      if (topCode != 0) {
        final transient = _transientUpstreamCodes.contains(topCode);
        throw QqMusicApiException(
          QqMusicErrorKind.networkOrServiceFailure,
          transient
              ? 'QQ 音乐歌词服务繁忙 (code=$topCode)'
              : 'QQ 音乐歌词接口错误 (code=$topCode)',
          retryable: transient,
        );
      }
      final reqMap = Map<String, dynamic>.from(topMap['req'] as Map);
      final reqCode = _parseInt(reqMap['code']) ?? 0;
      if (_noLyricsCodes.contains(reqCode)) {
        throw const QqMusicApiException(
          QqMusicErrorKind.noLyrics,
          '该曲目在 QQ 音乐暂无歌词',
        );
      }
      if (reqCode != 0) {
        final transient = _transientUpstreamCodes.contains(reqCode);
        throw QqMusicApiException(
          QqMusicErrorKind.networkOrServiceFailure,
          transient
              ? 'QQ 音乐歌词服务繁忙 (code=$reqCode)'
              : 'QQ 音乐歌词接口错误 (code=$reqCode)',
          retryable: transient,
        );
      }
      final dataObj = reqMap['data'];
      if (dataObj is! Map) {
        throw const QqMusicApiException(
          QqMusicErrorKind.badPayloadOrBase64OrNonLrc,
          'QQ 音乐歌词缺少 data 字段',
        );
      }
      return Map<String, dynamic>.from(dataObj);
    }

    return topMap;
  }

  static bool _isTrialOrPreviewPurl(String purl) {
    final lower = purl.toLowerCase();
    return lower.startsWith('rs02') ||
        lower.contains('/rs02') ||
        lower.contains('preview') ||
        lower.contains('try_');
  }

  static String _normalizeStreamBaseUrl(String rawSip) {
    var base = rawSip.trim();
    if (base.isEmpty) return '';
    if (base.startsWith('http://')) {
      base = 'https://${base.substring('http://'.length)}';
    }
    if (!base.endsWith('/')) {
      base = '$base/';
    }
    return base;
  }

  /// Resolves a playable full-track audio URL via QQ Music `CgiGetVkey`.
  ///
  /// Free tracks (`payplay == 0`) resolve without a Cookie; VIP tracks require
  /// a logged-in Cookie containing `uin` and `qm_keyst` / `qqmusic_key`.
  /// Never attaches short preview/trial streams as main audio.
  Future<QqMusicAudioResolution> fetchSongAudioUrl({
    required String songmid,
    String? mediaMid,
    String cookie = '',
  }) async {
    final cleanMid = songmid.trim();
    if (cleanMid.isEmpty || _vkeyUrl.isEmpty) {
      return const QqMusicAudioResolution(
        audioUrl: '',
        playability: AudioPlayability.unplayable,
      );
    }

    final normCookie = normalizeQqMusicCookie(cookie);
    final uin = normCookie.isNotEmpty ? extractQqMusicUin(normCookie) : '0';

    try {
      return await _executeWithRetry<QqMusicAudioResolution>(() async {
        final body = jsonEncode(<String, Object?>{
          'comm': <String, Object?>{'ct': 24, 'cv': 0, 'uin': uin},
          'req_0': <String, Object?>{
            'module': 'vkey.GetVkeyServer',
            'method': 'CgiGetVkey',
            'param': <String, Object?>{
              'guid': '10000',
              'songmid': <String>[cleanMid],
              'songtype': const <int>[0],
              'uin': uin,
              'loginflag': 1,
              'platform': '20',
            },
          },
        });
        final headers = <String, String>{
          ..._defaultHeaders,
          'Content-Type': 'application/json; charset=utf-8',
          if (normCookie.isNotEmpty) 'Cookie': normCookie,
        };
        final resp = await _http
            .post(Uri.parse(_vkeyUrl), headers: headers, body: body)
            .timeout(_requestTimeout);

        if (resp.statusCode == 429 || resp.statusCode >= 500) {
          throw QqMusicApiException(
            QqMusicErrorKind.networkOrServiceFailure,
            'QQ 音乐音频取流服务暂不可用 (HTTP ${resp.statusCode})',
            retryable: true,
          );
        }
        if (resp.statusCode != 200) {
          return const QqMusicAudioResolution(
            audioUrl: '',
            playability: AudioPlayability.unplayable,
          );
        }

        final Object? decoded;
        try {
          decoded = _decodeJsonOrJsonp(resp.bodyBytes);
        } on FormatException {
          return const QqMusicAudioResolution(
            audioUrl: '',
            playability: AudioPlayability.unknown,
          );
        }
        if (decoded is! Map<dynamic, dynamic>) {
          return const QqMusicAudioResolution(
            audioUrl: '',
            playability: AudioPlayability.unknown,
          );
        }

        final req0 = decoded['req_0'];
        if (req0 is! Map) {
          return const QqMusicAudioResolution(
            audioUrl: '',
            playability: AudioPlayability.unplayable,
          );
        }
        final data = req0['data'];
        if (data is! Map) {
          return const QqMusicAudioResolution(
            audioUrl: '',
            playability: AudioPlayability.unplayable,
          );
        }
        final midInfos = data['midurlinfo'];
        if (midInfos is! List || midInfos.isEmpty || midInfos.first is! Map) {
          return const QqMusicAudioResolution(
            audioUrl: '',
            playability: AudioPlayability.unplayable,
          );
        }
        final firstInfo = midInfos.first as Map;
        final purl = (firstInfo['purl'] ?? '').toString().trim();
        if (purl.isEmpty) {
          return const QqMusicAudioResolution(
            audioUrl: '',
            playability: AudioPlayability.unplayable,
          );
        }
        if (_isTrialOrPreviewPurl(purl)) {
          return const QqMusicAudioResolution(
            audioUrl: '',
            playability: AudioPlayability.previewClip,
          );
        }

        String sipBase = '';
        final sips = data['sip'];
        if (sips is List) {
          for (final rawSip in sips) {
            final candidate = _normalizeStreamBaseUrl(rawSip?.toString() ?? '');
            if (candidate.isNotEmpty) {
              sipBase = candidate;
              break;
            }
          }
        }
        if (sipBase.isEmpty) {
          sipBase = 'https://aqqmusic.tc.qq.com/';
        }
        final resolvedUrl =
            purl.startsWith('http://') || purl.startsWith('https://')
            ? (purl.startsWith('http://')
                  ? 'https://${purl.substring('http://'.length)}'
                  : purl)
            : '$sipBase${purl.startsWith('/') ? purl.substring(1) : purl}';

        return QqMusicAudioResolution(
          audioUrl: resolvedUrl,
          playability: AudioPlayability.full,
        );
      });
    } catch (_) {
      return const QqMusicAudioResolution(
        audioUrl: '',
        playability: AudioPlayability.unplayable,
      );
    }
  }

  /// Fetches official track BPM from QQ Music `get_song_detail_yqq` metadata.
  /// Returns `null` cleanly if unavailable or outside valid musical range.
  Future<int?> fetchSongBpm({required String songmid, int? songid}) async {
    final cleanMid = songmid.trim();
    if ((cleanMid.isEmpty && songid == null) || _vkeyUrl.isEmpty) {
      return null;
    }
    try {
      final body = jsonEncode(<String, Object?>{
        'comm': const <String, Object?>{'ct': 24, 'cv': 0},
        'songinfo': <String, Object?>{
          'method': 'get_song_detail_yqq',
          'module': 'music.pf_song_detail_svr',
          'param': <String, Object?>{
            if (cleanMid.isNotEmpty) 'song_mid': cleanMid,
            if (songid != null) 'song_id': songid,
          },
        },
      });
      final resp = await _http
          .post(
            Uri.parse(_vkeyUrl),
            headers: <String, String>{
              ..._defaultHeaders,
              'Content-Type': 'application/json; charset=utf-8',
            },
            body: body,
          )
          .timeout(const Duration(seconds: 5));
      if (resp.statusCode != 200) return null;
      final decoded = _decodeJsonOrJsonp(resp.bodyBytes);
      if (decoded is! Map<dynamic, dynamic>) return null;
      final songInfo = decoded['songinfo'];
      if (songInfo is! Map) return null;
      final data = songInfo['data'];
      if (data is! Map) return null;
      final trackInfo = data['track_info'];
      if (trackInfo is! Map) return null;
      final bpm = _parseInt(trackInfo['bpm']);
      if (bpm != null && bpm >= 40 && bpm <= 300) {
        return bpm;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  static final RegExp _matchStripPunctPattern = RegExp(
    r'''[\s\-_·・,，.。!！?？'"「」『』()（）\[\]【】]+''',
  );
  static final RegExp _matchParenPattern = RegExp(
    r'[\(（\[【][^\)）\]】]*[\)）\]】]',
  );
  static final RegExp _variantMarkerPattern = RegExp(
    r'(live|remix|dj|cover|acoustic|unplugged|inst\.?|instrumental|off\s*vocal|翻唱|伴奏|纯音乐|现场版|演唱会)',
    caseSensitive: false,
  );
  static final RegExp _artistSplitPattern = RegExp(
    r'\s*(?:/|、|,|，|&|;|；|feat\.?|ft\.?)\s*',
    caseSensitive: false,
  );

  static String _normalizeForMatch(String input) =>
      input.trim().toLowerCase().replaceAll(_matchStripPunctPattern, '');

  static String _stripBracketed(String input) =>
      input.replaceAll(_matchParenPattern, ' ').trim();

  static List<String> _extractArtistTokens(String artist) {
    final trimmed = artist.trim();
    if (trimmed.isEmpty) return const <String>[];
    final tokens = <String>[];
    for (final raw in trimmed.split(_artistSplitPattern)) {
      final norm = _normalizeForMatch(raw);
      if (norm.isNotEmpty) {
        tokens.add(norm);
      }
    }
    return tokens;
  }

  /// Best-effort cross-source official BPM lookup by [title], [artist], and
  /// optional [durationMs] for tracks imported from platforms without BPM
  /// metadata (e.g. Netease Cloud Music).
  ///
  /// Candidates are scored on title similarity, artist overlap, variant-marker
  /// safety (avoiding Live/Remix/Cover mismatches), and duration proximity
  /// before fetching official BPM via [fetchSongBpm]. Never throws.
  Future<int?> lookupOfficialBpmByMetadata({
    required String title,
    String artist = '',
    int durationMs = 0,
  }) async {
    final cleanTitle = title.trim();
    final targetNorm = _normalizeForMatch(cleanTitle);
    if (cleanTitle.isEmpty || targetNorm.isEmpty) return null;

    final targetBaseNorm = _normalizeForMatch(_stripBracketed(cleanTitle));
    final targetArtistTokens = _extractArtistTokens(artist);
    final primaryArtist = artist.trim().isEmpty
        ? ''
        : artist.trim().split(_artistSplitPattern).first.trim();
    final query = primaryArtist.isNotEmpty
        ? '$cleanTitle $primaryArtist'
        : cleanTitle;

    List<TrackSummary> candidates;
    try {
      candidates = await searchTracks(query, limit: 8, page: 1);
    } catch (_) {
      return null;
    }
    if (candidates.isEmpty) return null;

    final targetHasVariant = _variantMarkerPattern.hasMatch(cleanTitle);
    final scored = <({TrackSummary track, int score})>[];

    for (final cand in candidates) {
      final candTitle = cand.title.trim();
      final candNorm = _normalizeForMatch(candTitle);
      if (candNorm.isEmpty) continue;
      final candBaseNorm = _normalizeForMatch(_stripBracketed(candTitle));

      var score = 0;
      if (candNorm == targetNorm) {
        score += 60;
      } else if (targetBaseNorm.isNotEmpty && candBaseNorm == targetBaseNorm) {
        score += 48;
      } else {
        final longer = candNorm.length >= targetNorm.length
            ? candNorm
            : targetNorm;
        final shorter = candNorm.length < targetNorm.length
            ? candNorm
            : targetNorm;
        if (longer.contains(shorter) &&
            shorter.length / longer.length >= 0.65) {
          score += 28;
        } else {
          continue;
        }
      }

      if (!targetHasVariant && _variantMarkerPattern.hasMatch(candTitle)) {
        score -= 50;
      }

      if (targetArtistTokens.isNotEmpty) {
        final candArtistTokens = _extractArtistTokens(cand.artist);
        final matchedArtist = candArtistTokens.any(
          (ct) => targetArtistTokens.any(
            (tt) => ct == tt || ct.contains(tt) || tt.contains(ct),
          ),
        );
        score += matchedArtist ? 30 : -15;
      }

      if (durationMs > 0 && cand.durationMs > 0) {
        final diffMs = (durationMs - cand.durationMs).abs();
        if (diffMs <= 3000) {
          score += 25;
        } else if (diffMs <= 8000) {
          score += 12;
        } else if (diffMs > 20000) {
          score -= 40;
        }
      }

      if (score >= 55) {
        scored.add((track: cand, score: score));
      }
    }

    if (scored.isEmpty) return null;
    scored.sort((a, b) => b.score.compareTo(a.score));

    final maxChecks = scored.length < 2 ? scored.length : 2;
    for (var i = 0; i < maxChecks; i++) {
      final cand = scored[i].track;
      final mid = (cand.songmid ?? cand.id).trim();
      final bpm = await fetchSongBpm(songmid: mid, songid: cand.songid);
      if (bpm != null) return bpm;
    }
    return null;
  }

  /// Validates QQ Music direct reachability and Cookie credentials (`uin` + `qm_keyst`).
  Future<QqMusicAccountProbe> probeAccount({String cookie = ''}) async {
    final normCookie = normalizeQqMusicCookie(cookie);
    final configured = normCookie.isNotEmpty;
    final masked = configured ? maskQqMusicCookie(normCookie) : '';
    final uin = configured ? extractQqMusicUin(normCookie) : '0';
    final key = configured ? extractQqMusicKey(normCookie) : '';

    if (configured && key.isEmpty) {
      return QqMusicAccountProbe(
        reachable: true,
        cookieConfigured: true,
        cookieMasked: masked,
        uin: uin != '0' ? uin : null,
        message: '已保存 QQ Cookie，但未检测到 qm_keyst / qqmusic_key 字段，VIP 曲目可能无法解锁',
      );
    }

    final probe = await fetchSongAudioUrl(
      songmid: '001qRbc92MyTjS',
      cookie: normCookie,
    );
    final ok = probe.playability == AudioPlayability.full;
    if (!configured) {
      return QqMusicAccountProbe(
        reachable: ok,
        cookieConfigured: false,
        cookieMasked: '',
        message: ok
            ? 'QQ 音乐直连就绪（游客模式可播放免费全曲；VIP 曲目可粘贴 Cookie 解锁）'
            : 'QQ 音乐游客模式已就绪（当前网络未能拉取测试音频，仍支持歌词与翻译）',
      );
    }
    return QqMusicAccountProbe(
      reachable: ok,
      cookieConfigured: true,
      cookieMasked: masked,
      uin: uin != '0' ? uin : null,
      message: ok
          ? 'QQ 音乐 Cookie 已保存并连通直连取流${uin != '0' ? '（uin: $uin）' : ''}'
          : 'QQ 音乐 Cookie 已保存，但取流探测未返回可用直链（请检查网络或 Cookie 有效性）',
    );
  }

  /// Fetches normal LRC lyrics, optional Chinese translation, and playable full audio for a QQ Music track.
  Future<TrackDetailResponse> fetchTrackDetail(
    String trackId, {
    String? songmid,
    int? songid,
    String? mediaMid,
    String cookie = '',
    TrackSummary? fallbackSummary,
  }) async {
    final resolvedMid =
        _nonEmptyTrimmed(songmid) ??
        _nonEmptyTrimmed(fallbackSummary?.songmid) ??
        trackId.trim();
    final resolvedSongId = songid ?? fallbackSummary?.songid;
    final resolvedMediaMid =
        _nonEmptyTrimmed(mediaMid) ??
        _nonEmptyTrimmed(fallbackSummary?.mediaMid);

    if (resolvedMid.isEmpty && resolvedSongId == null) {
      throw const QqMusicApiException(
        QqMusicErrorKind.badPayloadOrBase64OrNonLrc,
        'QQ 音乐曲目标识缺失',
      );
    }

    return _executeWithRetry<TrackDetailResponse>(() async {
      Map<String, dynamic> payload;
      try {
        payload = await _requestLyricPayload(
          endpointUrl: _lyricUrl,
          resolvedMid: resolvedMid,
          resolvedSongId: resolvedSongId,
        );
      } on QqMusicApiException catch (err) {
        final canFallback =
            _fallbackLyricUrl.isNotEmpty &&
            _fallbackLyricUrl != _lyricUrl &&
            err.kind == QqMusicErrorKind.networkOrServiceFailure;
        if (!canFallback) rethrow;
        payload = await _requestLyricPayload(
          endpointUrl: _fallbackLyricUrl,
          resolvedMid: resolvedMid,
          resolvedSongId: resolvedSongId,
        );
      }

      final retcode =
          _parseInt(payload['retcode']) ?? _parseInt(payload['code']) ?? 0;
      if (_noLyricsCodes.contains(retcode)) {
        throw const QqMusicApiException(
          QqMusicErrorKind.noLyrics,
          '该曲目在 QQ 音乐暂无歌词',
        );
      }
      if (retcode != 0) {
        final transient = _transientUpstreamCodes.contains(retcode);
        throw QqMusicApiException(
          QqMusicErrorKind.networkOrServiceFailure,
          transient
              ? 'QQ 音乐歌词服务繁忙 (code=$retcode)'
              : 'QQ 音乐歌词接口错误 (code=$retcode)',
          retryable: transient,
        );
      }

      var rawBase64Lyric = payload['lyric']?.toString() ?? '';
      if (rawBase64Lyric.trim().isEmpty &&
          _fallbackLyricUrl.isNotEmpty &&
          _fallbackLyricUrl != _lyricUrl) {
        final fallbackPayload = await _requestLyricPayload(
          endpointUrl: _fallbackLyricUrl,
          resolvedMid: resolvedMid,
          resolvedSongId: resolvedSongId,
        );
        final fbRet =
            _parseInt(fallbackPayload['retcode']) ??
            _parseInt(fallbackPayload['code']) ??
            0;
        if (fbRet == 0 &&
            (fallbackPayload['lyric']?.toString().trim().isNotEmpty ?? false)) {
          payload = fallbackPayload;
          rawBase64Lyric = payload['lyric']?.toString() ?? '';
        }
      }

      if (rawBase64Lyric.trim().isEmpty) {
        throw const QqMusicApiException(
          QqMusicErrorKind.noLyrics,
          '该曲目在 QQ 音乐暂无歌词',
        );
      }

      final rawLrc = _decodeStrictBase64Utf8(rawBase64Lyric, label: '原词');
      _validateNormalLrcFormat(rawLrc);

      final rawBase64Trans = payload['trans']?.toString() ?? '';
      final decodedTrans = rawBase64Trans.trim().isEmpty
          ? ''
          : _decodeStrictBase64Utf8(rawBase64Trans, label: '译文');
      final translatedLrc = _sanitizeTranslatedLrc(decodedTrans);

      var rawAudioUrl = _nonEmptyTrimmed(payload['audioUrl']) ?? '';
      final rawPlayability = payload['audioPlayability']?.toString();
      final payloadBpm = _parseInt(payload['bpm']);
      int? resolvedBpm =
          (payloadBpm != null && payloadBpm >= 40 && payloadBpm <= 300)
          ? payloadBpm
          : fallbackSummary?.bpm;
      AudioPlayability playability;
      if (rawPlayability != null) {
        playability = AudioPlayability.fromJson(rawPlayability);
      } else if (rawAudioUrl.isNotEmpty) {
        playability = AudioPlayability.full;
      } else if (resolvedMid.isNotEmpty) {
        final audioFuture = fetchSongAudioUrl(
          songmid: resolvedMid,
          mediaMid: resolvedMediaMid,
          cookie: cookie,
        );
        final bpmFuture = resolvedBpm == null
            ? fetchSongBpm(songmid: resolvedMid, songid: resolvedSongId)
            : Future<int?>.value(resolvedBpm);
        final audioRes = await audioFuture;
        resolvedBpm ??= await bpmFuture;
        rawAudioUrl = audioRes.audioUrl;
        playability = audioRes.playability;
      } else {
        playability = AudioPlayability.unplayable;
      }

      if (resolvedBpm == null &&
          resolvedMid.isNotEmpty &&
          rawPlayability == null &&
          rawAudioUrl.isNotEmpty) {
        resolvedBpm = await fetchSongBpm(
          songmid: resolvedMid,
          songid: resolvedSongId,
        );
      }

      final lines = parseLrcOffline(rawLrc, translationLrc: translatedLrc);
      final summary = TrackSummary(
        id: resolvedMid.isNotEmpty ? resolvedMid : '${resolvedSongId ?? ''}',
        platform: platformId,
        title: fallbackSummary?.title ?? 'QQ Music Track',
        artist: fallbackSummary?.artist ?? 'Unknown Artist',
        album: fallbackSummary?.album ?? '',
        durationMs: fallbackSummary?.durationMs ?? 0,
        bpm: resolvedBpm,
        hasSyncedLyrics: true,
        hasAudioUrl:
            rawAudioUrl.isNotEmpty && playability == AudioPlayability.full,
        provider: providerId,
        songmid: resolvedMid.isNotEmpty ? resolvedMid : null,
        songid: resolvedSongId,
        mediaMid: resolvedMediaMid,
        audioPlayability: playability,
      );

      return TrackDetailResponse(
        track: summary,
        audioUrl: playability == AudioPlayability.full ? rawAudioUrl : '',
        audioPlayability: playability,
        rawLrc: rawLrc,
        translatedLrc: translatedLrc,
        lines: lines,
      );
    });
  }

  void dispose() {
    _disposed = true;
    _http.close();
  }
}

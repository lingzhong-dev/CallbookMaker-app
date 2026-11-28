import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:live_call_studio/models/callbook_models.dart';
import 'package:live_call_studio/services/lrclib_direct_client.dart';
import 'package:live_call_studio/services/netease_direct_client.dart';
import 'package:live_call_studio/services/qqmusic_direct_client.dart';
import 'package:live_call_studio/state/callbook_controller.dart';
import 'package:live_call_studio/ui/widgets/audio_source_panel.dart';
import 'package:live_call_studio/ui/widgets/gateway_config_panel.dart';
import 'package:live_call_studio/utils/qqmusic_cookie_utils.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:shared_preferences/shared_preferences.dart';

import 'support/mock_audioplayers_harness.dart';

class _TestUiLocalizations implements prism.UiLocalizations {
  const _TestUiLocalizations();

  @override
  String get back => 'Back';
  @override
  String get cancel => 'Cancel';
  @override
  String get clearSearch => 'Clear';
  @override
  String get close => 'Close';
  @override
  String get copy => 'Copy';
  @override
  String get cut => 'Cut';
  @override
  String get dialog => 'Dialog';
  @override
  String get hidePassword => 'Hide';
  @override
  String get more => 'More';
  @override
  String get noSearchResults => 'No results';
  @override
  String get paste => 'Paste';
  @override
  String get reset => 'Reset';
  @override
  String get select => 'Select';
  @override
  String get search => 'Search';
  @override
  String get selectAll => 'Select all';
  @override
  String get showLess => 'Show less';
  @override
  String get showMore => 'Show more';
  @override
  String get showPassword => 'Show';
  @override
  String get sort => 'Sort';
  @override
  String get submit => 'Submit';
}

class _TestUiLocalizationsDelegate
    extends LocalizationsDelegate<prism.UiLocalizations> {
  const _TestUiLocalizationsDelegate();

  @override
  bool isSupported(Locale locale) => true;

  @override
  Future<prism.UiLocalizations> load(Locale locale) =>
      SynchronousFuture(const _TestUiLocalizations());

  @override
  bool shouldReload(
    covariant LocalizationsDelegate<prism.UiLocalizations> old,
  ) => false;
}

http.Response _jsonResp(Object body, {int status = 200}) => http.Response(
  jsonEncode(body),
  status,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

Map<String, Object?> _qqSearchPayload(List<Map<String, Object?>> songs) => {
  'code': 0,
  'data': {
    'song': {'list': songs},
  },
};

Map<String, Object?> _qqLyricPayload(Map<String, Object?> data) => {
  'code': 0,
  'req': {'code': 0, 'data': data},
};

Map<String, Object?> _qqVkeyPayload({
  String purl = '',
  List<String> sip = const ['http://aqqmusic.tc.qq.com/'],
}) => {
  'code': 0,
  'req_0': {
    'code': 0,
    'data': {
      'sip': sip,
      'midurlinfo': [
        {'purl': purl},
      ],
    },
  },
};

bool _isVkeyRequest(http.Request req) {
  if (!req.url.path.contains('musicu.fcg') || req.body.isEmpty) return false;
  final body = jsonDecode(req.body) as Map<String, dynamic>;
  return body.containsKey('req_0');
}

bool _isSongInfoRequest(http.Request req) {
  if (!req.url.path.contains('musicu.fcg') || req.body.isEmpty) return false;
  final body = jsonDecode(req.body) as Map<String, dynamic>;
  return body.containsKey('songinfo');
}

Map<String, Object?> _qqSongInfoPayload({int? bpm}) => {
  'code': 0,
  'songinfo': {
    'code': 0,
    'data': {
      'track_info': {if (bpm != null) 'bpm': bpm},
    },
  },
};

String _extractLyricMid(http.Request req) {
  if (req.url.path.contains('musicu.fcg')) {
    final body = jsonDecode(req.body) as Map<String, dynamic>;
    final param = (body['req'] as Map)['param'] as Map;
    return (param['songMID'] ?? '').toString();
  }
  return req.url.queryParameters['songmid'] ?? '';
}

String _b64(String text) => base64Encode(utf8.encode(text));

CallbookController _makeController({
  required QqMusicDirectClient qqClient,
}) {
  return CallbookController(
    neteaseDirectClient: NeteaseDirectClient(
      httpClient: MockClient((_) async => http.Response('offline', 503)),
    ),
    lrclibDirectClient: LrclibDirectClient(
      httpClient: MockClient((_) async => _jsonResp([])),
    ),
    qqMusicDirectClient: qqClient,
    enableAudioOutput: false,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    MockAudioplayersHarness().install();
  });

  group('Step 07: QQ Music Pure-Dart Lyrics Client & Controller Integration', () {
    test('QqMusicDirectClient distinguishes empty results, malformed JSON, invalid Base64, QRC XML, missing translation, missing lyrics, timeout & bounded retries', () async {
      // 1. Search mapping + interval seconds->ms conversion + empty results
      var searchCalls = 0;
      final client = QqMusicDirectClient(
        retryDelay: Duration.zero,
        maxRetries: 2,
        httpClient: MockClient((req) async {
          if (req.url.path.contains('client_search_cp')) {
            searchCalls++;
            final query = req.url.queryParameters['w'] ?? '';
            if (query == 'empty') {
              return _jsonResp(_qqSearchPayload(const []));
            }
            if (query == 'bad_json') {
              return http.Response('{not-json', 200);
            }
            if (query == 'transient_recover') {
              if (searchCalls < 3) {
                return http.Response('busy', 503);
              }
              return _jsonResp(
                _qqSearchPayload([
                  {
                    'songmid': '0039MnYb0qxYhV',
                    'songid': 97773,
                    'songname': '晴天 &amp; 彩云',
                    'interval': 269,
                    'singer': [
                      {'name': '周杰伦'},
                    ],
                    'albumname': '叶惠美',
                    'media_mid': '0039MnYb0qxYhV',
                    'try_end': 31000,
                  },
                ]),
              );
            }
            if (query == 'timeout_fail') {
              throw TimeoutException('timed out');
            }
          }
          if (_isVkeyRequest(req)) {
            return _jsonResp(_qqVkeyPayload(purl: ''));
          }
          if (_isSongInfoRequest(req)) {
            return _jsonResp(_qqSongInfoPayload(bpm: 132));
          }
          final mid = _extractLyricMid(req);
          if (mid == 'bad_b64') {
            return _jsonResp(
              _qqLyricPayload({
                'retcode': 0,
                'lyric': '%%%not-valid-base64%%%',
                'trans': '',
              }),
            );
          }
          if (mid == 'qrc_xml') {
            return _jsonResp(
              _qqLyricPayload({
                'retcode': 0,
                'lyric': _b64(
                  '<?xml version="1.0" encoding="utf-8"?><QrcInfos><Lyric_1 LyricContent="[0,200]word"/></QrcInfos>',
                ),
                'trans': '',
              }),
            );
          }
          if (mid == 'non_lrc') {
            return _jsonResp(
              _qqLyricPayload({
                'retcode': 0,
                'lyric': _b64('Just plain un-timestamped garbled string'),
                'trans': '',
              }),
            );
          }
          if (mid == 'no_lyric') {
            return _jsonResp(
              _qqLyricPayload({'retcode': -1901, 'lyric': '', 'trans': ''}),
            );
          }
          if (mid == 'no_trans') {
            return _jsonResp(
              _qqLyricPayload({
                'retcode': 0,
                'lyric': _b64('[00:05.00] First line\n[00:10.00] Second line'),
                'trans': '',
              }),
            );
          }
          if (mid == 'fallback_legacy') {
            if (req.url.path.contains('musicu.fcg')) {
              return http.Response('upstream down', 502);
            }
            return _jsonResp({
              'retcode': 0,
              'lyric': _b64('[00:05.00] Legacy fallback line'),
              'trans': _b64(
                '[00:00.00]QQ音乐享有本翻译作品的著作权\n[00:02.00]//\n[00:05.00] 兼容译文行',
              ),
            });
          }
          return _jsonResp(
            _qqLyricPayload({
              'retcode': 0,
              'lyric': _b64('[00:05.00] 光る空へ\n[00:12.00] 走り出そう'),
              'trans': _b64(
                '[00:00.00]QQ音乐享有本翻译作品的著作权\n[00:05.00] 飞向闪耀天空\n[00:12.00] 奔跑吧',
              ),
            }),
          );
        }),
      );

      try {
        expect(await client.searchTracks('empty'), isEmpty);

        // Bad JSON never masks as empty results & never retries.
        await expectLater(
          client.searchTracks('bad_json'),
          throwsA(
            isA<QqMusicApiException>().having(
              (e) => e.kind,
              'kind',
              QqMusicErrorKind.badPayloadOrBase64OrNonLrc,
            ),
          ),
        );

        // Bounded retry on 503 recovers on 3rd attempt (1 initial + 2 retries).
        searchCalls = 0;
        final recovered = await client.searchTracks('transient_recover');
        expect(searchCalls, 3);
        expect(recovered.length, 1);
        expect(recovered.first.id, '0039MnYb0qxYhV');
        expect(recovered.first.title, '晴天 & 彩云');
        expect(recovered.first.platform, 'qqmusic');
        expect(recovered.first.provider, 'qqmusic_direct');
        expect(recovered.first.songmid, '0039MnYb0qxYhV');
        expect(recovered.first.songid, 97773);
        expect(recovered.first.mediaMid, '0039MnYb0qxYhV');
        expect(recovered.first.durationMs, 269000);
        expect(recovered.first.audioPlayability, AudioPlayability.previewClip);

        // Timeout retries bounded (1 initial + 2 retries) then classifies networkOrServiceFailure.
        searchCalls = 0;
        await expectLater(
          client.searchTracks('timeout_fail'),
          throwsA(
            isA<QqMusicApiException>().having(
              (e) => e.kind,
              'kind',
              QqMusicErrorKind.networkOrServiceFailure,
            ),
          ),
        );
        expect(searchCalls, 3);

        // Corrupt Base64 -> badPayloadOrBase64OrNonLrc
        await expectLater(
          client.fetchTrackDetail('bad_b64'),
          throwsA(
            isA<QqMusicApiException>().having(
              (e) => e.kind,
              'kind',
              QqMusicErrorKind.badPayloadOrBase64OrNonLrc,
            ),
          ),
        );

        // QRC XML -> badPayloadOrBase64OrNonLrc
        await expectLater(
          client.fetchTrackDetail('qrc_xml'),
          throwsA(
            isA<QqMusicApiException>().having(
              (e) => e.kind,
              'kind',
              QqMusicErrorKind.badPayloadOrBase64OrNonLrc,
            ),
          ),
        );

        // Non-LRC text -> badPayloadOrBase64OrNonLrc
        await expectLater(
          client.fetchTrackDetail('non_lrc'),
          throwsA(
            isA<QqMusicApiException>().having(
              (e) => e.kind,
              'kind',
              QqMusicErrorKind.badPayloadOrBase64OrNonLrc,
            ),
          ),
        );

        // -1901 -> noLyrics
        await expectLater(
          client.fetchTrackDetail('no_lyric'),
          throwsA(
            isA<QqMusicApiException>().having(
              (e) => e.kind,
              'kind',
              QqMusicErrorKind.noLyrics,
            ),
          ),
        );

        // Missing translation still loads LRC cleanly.
        final noTransDetail = await client.fetchTrackDetail('no_trans');
        expect(noTransDetail.lines.length, 2);
        expect(noTransDetail.translatedLrc, isEmpty);

        // PlayLyricInfo failure falls back cleanly to fcg_query_lyric_new and ignores `//` placeholders.
        final fallbackDetail = await client.fetchTrackDetail('fallback_legacy');
        expect(fallbackDetail.lines.length, 1);
        expect(fallbackDetail.lines.first.text.translation, '兼容译文行');
      } finally {
        client.dispose();
      }
    });

    test('Controller rejects previewClip audio, keeps full-song duration & outro unpolluted, and exposes honest status without unimplemented swap promise', () async {
      SharedPreferences.setMockInitialValues({'live_call_studio_onboarding_v1': true});
      final qqClient = QqMusicDirectClient(
        retryDelay: Duration.zero,
        httpClient: MockClient((req) async {
          return _jsonResp(
            _qqLyricPayload({
              'retcode': 0,
              'audioUrl': 'https://cdn.example.invalid/30s_preview.m4a',
              'audioPlayability': 'previewClip',
              'lyric': _b64('[00:08.00] Line One\n[00:15.00] Line Two'),
              'trans': _b64('[00:08.00] 第一句\n[00:15.00] 第二句'),
            }),
          );
        }),
      );
      final controller = _makeController(qqClient: qqClient);
      try {
        await controller.init();
        await controller.loadRemoteTrack(
          const TrackSummary(
            id: '002PreviewMid',
            platform: 'qqmusic',
            provider: 'qqmusic_direct',
            title: 'Preview Song',
            artist: 'Tester',
            durationMs: 240000,
            songmid: '002PreviewMid',
            songid: 5566,
            mediaMid: '002PreviewMedia',
            audioPlayability: AudioPlayability.previewClip,
          ),
        );

        // Lyrics and Chinese translation import cleanly, yet preview audio is strictly excluded.
        expect(controller.hasExternalAudio, isFalse);
        expect(controller.project.meta.audioUrl, isEmpty);
        expect(controller.knownAudioDurationMs, 240000);
        expect(controller.durationMs, 240000);
        expect(
          controller.sortedLines.any((l) => l.text.translation == '第一句'),
          isTrue,
        );
        final outro = controller.sortedLines.firstWhere(
          (l) => l.kind == LyricLineKind.outro,
        );
        expect(outro.endTimeMs, 240000);
        expect(controller.statusMessage, contains('本地音频'));
        expect(controller.statusMessage, isNot(contains('一键换网易云音源')));
        expect(controller.lastTrackLoadErrorKind, QqMusicErrorKind.noAudio);
      } finally {
        controller.dispose();
      }
    });

    test('Archive save, JSON export/import, and archive reload preserve full QQ Music track identity', () async {
      SharedPreferences.setMockInitialValues({'live_call_studio_onboarding_v1': true});
      final qqClient = QqMusicDirectClient(
        retryDelay: Duration.zero,
        httpClient: MockClient((req) async {
          if (_isVkeyRequest(req)) {
            return _jsonResp(_qqVkeyPayload(purl: ''));
          }
          if (_isSongInfoRequest(req)) {
            return _jsonResp(_qqSongInfoPayload());
          }
          return _jsonResp(
            _qqLyricPayload({
              'retcode': 0,
              'lyric': _b64('[00:05.00] First line\n[00:10.00] Second line'),
              'trans': _b64('[00:05.00] 一行\n[00:10.00] 二行'),
            }),
          );
        }),
      );
      final controller = _makeController(qqClient: qqClient);
      try {
        await controller.init();
        await controller.loadRemoteTrack(
          const TrackSummary(
            id: '004ArchiveMid',
            platform: 'qqmusic',
            provider: 'qqmusic_direct',
            title: 'Archive Song',
            artist: 'Singer A',
            durationMs: 185000,
            songmid: '004ArchiveMid',
            songid: 889900,
            mediaMid: '004MediaMid',
          ),
        );

        final saved = controller.saveCurrentToArchive(
          asNew: true,
          customName: 'QQ Archive Check',
        );
        final exportedJson = controller.exportProjectJsonString();

        // Switch away to a default song, then import JSON and switch back to archive.
        await controller.loadDefaultSong('sweets');
        expect(controller.project.meta.platform, isNot('qqmusic'));

        expect(await controller.importProjectJson(exportedJson), isTrue);
        expect(controller.project.meta.platform, 'qqmusic');
        expect(controller.project.meta.sourceProvider, 'qqmusic_direct');
        expect(controller.project.meta.trackId, '004ArchiveMid');
        expect(controller.project.meta.songmid, '004ArchiveMid');
        expect(controller.project.meta.songid, 889900);
        expect(controller.project.meta.mediaMid, '004MediaMid');

        expect(await controller.switchToArchive(saved.id), isTrue);
        final restoredSummary = controller.restoreTrackSummaryFromMeta(
          controller.project.meta,
        );
        expect(restoredSummary, isNotNull);
        expect(restoredSummary!.platform, 'qqmusic');
        expect(restoredSummary.provider, 'qqmusic_direct');
        expect(restoredSummary.songmid, '004ArchiveMid');
        expect(restoredSummary.songid, 889900);
        expect(restoredSummary.mediaMid, '004MediaMid');
        expect(controller.hasExternalAudio, isFalse);
      } finally {
        controller.dispose();
      }
    });

    test('Race guard: rapid consecutive searchTracks & loadRemoteTrack keep only the latest selection', () async {
      SharedPreferences.setMockInitialValues({'live_call_studio_onboarding_v1': true});
      final searchCompleter1 = Completer<http.Response>();
      final trackCompleter1 = Completer<http.Response>();

      final qqClient = QqMusicDirectClient(
        retryDelay: Duration.zero,
        httpClient: MockClient((req) async {
          if (req.url.path.contains('client_search_cp')) {
            final q = req.url.queryParameters['w'] ?? '';
            if (q == 'slow_query') {
              return searchCompleter1.future;
            }
            return _jsonResp(
              _qqSearchPayload([
                {
                  'songmid': '002FastMid',
                  'songid': 202,
                  'songname': 'Fast Result',
                  'interval': 190,
                  'singer': [
                    {'name': 'Fast Artist'},
                  ],
                },
              ]),
            );
          }

          if (_isVkeyRequest(req)) {
            return _jsonResp(_qqVkeyPayload(purl: ''));
          }
          if (_isSongInfoRequest(req)) {
            return _jsonResp(_qqSongInfoPayload());
          }
          final mid = _extractLyricMid(req);
          if (mid == '001SlowMid') {
            return trackCompleter1.future;
          }
          return _jsonResp(
            _qqLyricPayload({
              'retcode': 0,
              'lyric': _b64('[00:05.00] Fast track wins'),
              'trans': _b64('[00:05.00] 后选胜出'),
            }),
          );
        }),
      );
      final controller = _makeController(qqClient: qqClient);
      try {
        await controller.init();

        // Search race: slow first, fast second.
        final fSearch1 = controller.searchTracks('slow_query', source: 'qqmusic');
        final fSearch2 = controller.searchTracks('fast_query', source: 'qqmusic');
        await fSearch2;
        expect(controller.searchResults.single.title, 'Fast Result');

        searchCompleter1.complete(
          _jsonResp(
            _qqSearchPayload([
              {
                'mid': '001SlowMid',
                'id': 101,
                'name': 'Slow Stale Result',
                'interval': 150,
                'singer': [
                  {'name': 'Slow Artist'},
                ],
              },
            ]),
          ),
        );
        await fSearch1;
        expect(controller.searchResults.single.title, 'Fast Result');

        // Load race: slow track A clicked first, fast track B clicked second.
        final slowTrack = const TrackSummary(
          id: '001SlowMid',
          platform: 'qqmusic',
          provider: 'qqmusic_direct',
          title: 'Slow Stale Track',
          artist: 'Artist 1',
          durationMs: 150000,
          songmid: '001SlowMid',
          songid: 101,
        );
        final fastTrack = const TrackSummary(
          id: '002FastMid',
          platform: 'qqmusic',
          provider: 'qqmusic_direct',
          title: 'Fast Winning Track',
          artist: 'Artist 2',
          durationMs: 190000,
          songmid: '002FastMid',
          songid: 202,
        );
        final fLoad1 = controller.loadRemoteTrack(slowTrack);
        final fLoad2 = controller.loadRemoteTrack(fastTrack);
        await fLoad2;
        expect(controller.project.meta.trackId, '002FastMid');
        expect(
          controller.sortedLines.any((l) => l.text.original == 'Fast track wins'),
          isTrue,
        );

        trackCompleter1.complete(
          _jsonResp({
            'retcode': 0,
            'lyric': _b64('[00:05.00] Stale slow track'),
            'trans': _b64('[00:05.00] 过期歌词'),
          }),
        );
        await fLoad1;
        expect(controller.project.meta.trackId, '002FastMid');
        expect(controller.project.meta.title, 'Fast Winning Track');
        expect(
          controller.sortedLines.any((l) => l.text.original == 'Stale slow track'),
          isFalse,
        );
      } finally {
        controller.dispose();
      }
    });

    testWidgets('AudioSourcePanel renders QQ 音乐 provider cleanly at 1280x820 & 390x844 and imports lyrics + translation', (tester) async {
      for (final viewport in [const Size(1280, 820), const Size(390, 844)]) {
        SharedPreferences.setMockInitialValues({'live_call_studio_onboarding_v1': true});
        final qqClient = QqMusicDirectClient(
          retryDelay: Duration.zero,
          httpClient: MockClient((req) async {
            if (req.url.path.contains('client_search_cp')) {
              if (req.url.queryParameters['w'] == 'empty_inline_check') {
                return _jsonResp(_qqSearchPayload(const []));
              }
              return _jsonResp(
                _qqSearchPayload([
                  {
                    'songmid': '001WidgetMid',
                    'songid': 7777,
                    'songname': 'QQ Test Track',
                    'interval': 200,
                    'singer': [
                      {'name': 'QQ Artist'},
                    ],
                    'media_mid': '001WidgetMedia',
                  },
                ]),
              );
            }
            if (_isVkeyRequest(req)) {
              return _jsonResp(_qqVkeyPayload(purl: ''));
            }
            if (_isSongInfoRequest(req)) {
              return _jsonResp(_qqSongInfoPayload(bpm: 165));
            }
            return _jsonResp(
              _qqLyricPayload({
                'retcode': 0,
                'lyric': _b64('[00:08.00] 星空の下で'),
                'trans': _b64('[00:08.00] 在星空之下'),
              }),
            );
          }),
        );
        final controller = _makeController(qqClient: qqClient);
        await controller.init();
        final errors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) => errors.add(details);
        try {
          tester.view.physicalSize = viewport;
          tester.view.devicePixelRatio = 1.0;

          await tester.pumpWidget(
            prism.PrismApp(
              title: 'Step 07 Test',
              theme: controller.buildPrismTheme(Brightness.light),
              darkTheme: controller.buildPrismTheme(Brightness.dark),
              themeMode: controller.themeMode,
              localizationsDelegates: const [
                _TestUiLocalizationsDelegate(),
                DefaultWidgetsLocalizations.delegate,
              ],
              supportedLocales: const [Locale('zh', 'CN'), Locale('zh')],
              home: prism.BannerHost(
                stacked: false,
                topInset: 0,
                child: SingleChildScrollView(
                  child: AudioSourcePanel(controller: controller),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          // LRCLIB entry is removed; only 自动聚合 / 网易云直连 / QQ 音乐 remain.
          expect(find.text('LRCLIB'), findsNothing);
          final qqChip = find.text('QQ 音乐');
          expect(qqChip, findsOneWidget);
          await tester.ensureVisible(qqChip);
          await tester.tap(qqChip);
          await tester.pumpAndSettle();

          final searchField = find.byWidgetPredicate(
            (w) =>
                w is prism.TextField &&
                w.decoration?.hintText == '输入歌名或歌手...',
          );
          // Empty search displays inline feedback below the search bar.
          await tester.enterText(searchField, 'empty_inline_check');
          await tester.pump();
          await tester.tap(find.text('搜索'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          expect(find.text('QQ 音乐未检索到匹配曲目'), findsOneWidget);

          await tester.enterText(searchField, '星空');
          await tester.pump();
          await tester.tap(find.text('搜索'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          expect(find.text('QQ Test Track'), findsOneWidget);
          await tester.tap(find.text('导入'));
          await tester.pump();
          await tester.runAsync(() async {
            final deadline = DateTime.now().add(const Duration(seconds: 5));
            while (controller.isFetchingLyrics &&
                DateTime.now().isBefore(deadline)) {
              await Future<void>.delayed(const Duration(milliseconds: 20));
            }
          });
          await tester.pumpAndSettle();

          expect(controller.project.meta.platform, 'qqmusic');
          expect(controller.project.meta.sourceProvider, 'qqmusic_direct');
          expect(controller.project.meta.songmid, '001WidgetMid');
          expect(controller.project.meta.songid, 7777);
          expect(controller.hasExternalAudio, isFalse);
          expect(
            controller.sortedLines.any((l) => l.text.translation == '在星空之下'),
            isTrue,
          );
          expect(errors, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          FlutterError.onError = prevOnError;
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          controller.dispose();
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        }
      }
    });

    test('QQ Music Cookie utils, CgiGetVkey full audio streaming (guest + Cookie), trial rejection & GatewayConfigPanel persistence', () async {
      // 1. Cookie utils
      final norm = normalizeQqMusicCookie(
        'Cookie: uin=o0123456789; qm_keyst=Q_H_L_abcdef123456; other=val',
      );
      expect(extractQqMusicUin(norm), '123456789');
      expect(extractQqMusicKey(norm), 'Q_H_L_abcdef123456');
      expect(maskQqMusicCookie(norm), contains('12***89'));
      expect(maskQqMusicCookie(norm), contains('Q_H_***3456'));
      expect(normalizeQqMusicCookie('   '), isEmpty);

      // 2. Guest free track & Cookie VIP track via CgiGetVkey + RS02 trial rejection
      String? seenCookieHeader;
      String? seenUin;
      final qqClient = QqMusicDirectClient(
        retryDelay: Duration.zero,
        httpClient: MockClient((req) async {
          if (_isVkeyRequest(req)) {
            seenCookieHeader = req.headers['Cookie'];
            final body = jsonDecode(req.body) as Map<String, dynamic>;
            seenUin = (body['comm'] as Map)['uin'].toString();
            final mid =
                (((body['req_0'] as Map)['param'] as Map)['songmid'] as List)
                    .first
                    .toString();
            if (mid == '001TrialMid') {
              return _jsonResp(
                _qqVkeyPayload(purl: 'RS02001TrialMid.m4a?vkey=trial'),
              );
            }
            if (mid == '001VipMid' && (seenCookieHeader ?? '').isEmpty) {
              return _jsonResp(_qqVkeyPayload(purl: ''));
            }
            return _jsonResp(
              _qqVkeyPayload(purl: 'C400004FullStream.m4a?vkey=ok123'),
            );
          }
          if (_isSongInfoRequest(req)) {
            return _jsonResp(_qqSongInfoPayload(bpm: 96));
          }
          return _jsonResp(
            _qqLyricPayload({
              'retcode': 0,
              'lyric': _b64('[00:05.00] テスト歌詞'),
              'trans': _b64('[00:05.00] 测试译文'),
            }),
          );
        }),
      );

      SharedPreferences.setMockInitialValues({
        'live_call_studio_onboarding_v1': true,
      });
      final controller = _makeController(qqClient: qqClient);
      try {
        await controller.init();

        // Guest free track gets full HTTPS stream automatically.
        final freeDetail = await qqClient.fetchTrackDetail('001FreeMid');
        expect(freeDetail.audioPlayability, AudioPlayability.full);
        expect(
          freeDetail.audioUrl,
          'https://aqqmusic.tc.qq.com/C400004FullStream.m4a?vkey=ok123',
        );

        // RS02 trial stream is rejected as previewClip.
        final trialDetail = await qqClient.fetchTrackDetail('001TrialMid');
        expect(trialDetail.audioPlayability, AudioPlayability.previewClip);
        expect(trialDetail.audioUrl, isEmpty);

        // VIP track without Cookie -> unplayable (no audio), with Cookie -> full HTTPS stream!
        final vipGuest = await qqClient.fetchTrackDetail('001VipMid');
        expect(vipGuest.audioPlayability, AudioPlayability.unplayable);
        expect(vipGuest.audioUrl, isEmpty);

        final savedOk = await controller.saveAndVerifyQqMusicCookie(
          cookie: 'uin=o0987654321; qm_keyst=Q_H_L_vipkey999999',
        );
        expect(savedOk, isTrue);
        expect(controller.gatewayStatus.qqCookieConfigured, isTrue);
        expect(seenUin, '987654321');
        expect(seenCookieHeader, contains('qm_keyst=Q_H_L_vipkey999999'));

        await controller.loadRemoteTrack(
          const TrackSummary(
            id: '001VipMid',
            platform: 'qqmusic',
            provider: 'qqmusic_direct',
            title: 'VIP Track',
            artist: 'Artist',
            durationMs: 210000,
            songmid: '001VipMid',
          ),
        );
        expect(
          controller.project.meta.audioUrl,
          'https://aqqmusic.tc.qq.com/C400004FullStream.m4a?vkey=ok123',
        );
        expect(controller.project.meta.bpm, 96);
        expect(controller.lastTrackLoadErrorKind, isNull);
      } finally {
        controller.dispose();
      }
    });

    testWidgets('AudioSourcePanel displays 20 scrollable search results and supports loadMoreSearchResults pagination', (tester) async {
      SharedPreferences.setMockInitialValues({
        'live_call_studio_onboarding_v1': true,
      });
      final requestedPages = <String>[];
      final qqClient = QqMusicDirectClient(
        retryDelay: Duration.zero,
        httpClient: MockClient((req) async {
          if (req.url.path.contains('client_search_cp')) {
            final page = req.url.queryParameters['p'] ?? '1';
            requestedPages.add(page);
            final count = page == '1' ? 20 : 5;
            final baseIdx = page == '1' ? 1 : 21;
            return _jsonResp(
              _qqSearchPayload([
                for (var i = 0; i < count; i++)
                  {
                    'songmid': '00Mid${baseIdx + i}',
                    'songid': 1000 + baseIdx + i,
                    'songname': 'Track #${baseIdx + i}',
                    'interval': 180,
                    'singer': [
                      {'name': 'Artist ${baseIdx + i}'},
                    ],
                  },
              ]),
            );
          }
          return _jsonResp(_qqVkeyPayload(purl: ''));
        }),
      );
      final controller = _makeController(qqClient: qqClient);
      await controller.init();
      try {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;

        await tester.pumpWidget(
          prism.PrismApp(
            title: 'Pagination Test',
            theme: controller.buildPrismTheme(Brightness.light),
            darkTheme: controller.buildPrismTheme(Brightness.dark),
            themeMode: controller.themeMode,
            localizationsDelegates: const [
              _TestUiLocalizationsDelegate(),
              DefaultWidgetsLocalizations.delegate,
            ],
            supportedLocales: const [Locale('zh', 'CN'), Locale('zh')],
            home: SingleChildScrollView(
              child: AudioSourcePanel(controller: controller),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await controller.searchTracks('Attack', source: 'qqmusic');
        await tester.pumpAndSettle();

        expect(requestedPages, ['1']);
        expect(controller.searchResults.length, 20);
        expect(controller.hasMoreSearchResults, isTrue);
        expect(find.textContaining('共 20 首结果'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('audio-source-load-more-button')),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const ValueKey('audio-source-load-more-button')),
        );
        await tester.pumpAndSettle();

        expect(requestedPages, ['1', '2']);
        expect(controller.searchResults.length, 25);
        expect(controller.hasMoreSearchResults, isFalse);
        expect(find.textContaining('共 25 首结果'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        controller.dispose();
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      }
    });

    testWidgets('GatewayConfigPanel renders QQ Music Cookie section cleanly at 390x844 with zero overflow', (tester) async {
      SharedPreferences.setMockInitialValues({
        'live_call_studio_onboarding_v1': true,
      });
      final qqClient = QqMusicDirectClient(
        retryDelay: Duration.zero,
        httpClient: MockClient((req) async {
          return _jsonResp(
            _qqVkeyPayload(purl: 'C400004Probe.m4a?vkey=probe'),
          );
        }),
      );
      final controller = _makeController(qqClient: qqClient);
      await controller.init();
      final errors = <FlutterErrorDetails>[];
      final prevOnError = FlutterError.onError;
      FlutterError.onError = (details) => errors.add(details);
      try {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;

        await tester.pumpWidget(
          prism.PrismApp(
            title: 'QQ Cookie Panel Test',
            theme: controller.buildPrismTheme(Brightness.light),
            darkTheme: controller.buildPrismTheme(Brightness.dark),
            themeMode: controller.themeMode,
            localizationsDelegates: const [
              _TestUiLocalizationsDelegate(),
              DefaultWidgetsLocalizations.delegate,
            ],
            supportedLocales: const [Locale('zh', 'CN'), Locale('zh')],
            home: SingleChildScrollView(
              child: GatewayConfigPanel(controller: controller),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('qqmusic-cookie-input')), findsOneWidget);
        expect(
          find.byKey(const ValueKey('qqmusic-cookie-save-button')),
          findsOneWidget,
        );
        expect(find.textContaining('LRCLIB'), findsNothing);
        expect(errors, isEmpty);
      } finally {
        FlutterError.onError = prevOnError;
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        controller.dispose();
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      }
    });

    test('lookupOfficialBpmByMetadata matches studio track, filters Live/duration mismatches, and enriches Netease loadRemoteTrack', () async {
      final qqClient = QqMusicDirectClient(
        retryDelay: Duration.zero,
        httpClient: MockClient((req) async {
          if (req.url.path.contains('client_search_cp')) {
            return _jsonResp(
              _qqSearchPayload([
                {
                  'songmid': '001LiveVer',
                  'songid': 101,
                  'songname': '来自瓦纳海姆 (Live)',
                  'singer': [
                    {'name': '洛天依'},
                  ],
                  'albumname': 'Live Album',
                  'interval': 240,
                },
                {
                  'songmid': '002StudioVer',
                  'songid': 102,
                  'songname': '来自瓦纳海姆',
                  'singer': [
                    {'name': '洛天依'},
                  ],
                  'albumname': 'Official Album',
                  'interval': 210,
                },
              ]),
            );
          }
          if (_isSongInfoRequest(req)) {
            final body = jsonDecode(req.body) as Map<String, dynamic>;
            final mid =
                (body['songinfo'] as Map)['param']['song_mid'].toString();
            return _jsonResp(
              _qqSongInfoPayload(bpm: mid == '002StudioVer' ? 148 : 132),
            );
          }
          return http.Response('unexpected', 404);
        }),
      );

      // Picks studio candidate over Live variant
      final matched = await qqClient.lookupOfficialBpmByMetadata(
        title: '来自瓦纳海姆',
        artist: '洛天依',
        durationMs: 211000,
      );
      expect(matched, 148);

      // Rejects wildly different title / live-only mismatch
      final noMatch = await qqClient.lookupOfficialBpmByMetadata(
        title: 'Completely Unrelated Song',
        artist: 'Other Artist',
        durationMs: 180000,
      );
      expect(noMatch, isNull);

      // Netease loadRemoteTrack without BPM triggers silent cross-source QQ BPM lookup
      final neteaseClient = NeteaseDirectClient(
        httpClient: MockClient((req) async {
          if (req.url.path.contains('song/lyric')) {
            return _jsonResp({
              'code': 200,
              'lrc': {'lyric': '[00:01.00]带我捕捉那道光芒'},
            });
          }
          if (req.url.path.contains('song/detail')) {
            return _jsonResp({
              'code': 200,
              'songs': [
                {
                  'id': 778899,
                  'name': '来自瓦纳海姆',
                  'ar': [
                    {'name': '洛天依'},
                  ],
                  'al': {'name': 'Official Album'},
                  'dt': 211000,
                },
              ],
            });
          }
          if (req.url.path.contains('song/url')) {
            return _jsonResp({
              'code': 200,
              'data': [
                {'id': 778899, 'url': ''},
              ],
            });
          }
          return http.Response('ok', 200);
        }),
      );

      SharedPreferences.setMockInitialValues({
        'live_call_studio_onboarding_v1': true,
      });
      final controller = CallbookController(
        neteaseDirectClient: neteaseClient,
        qqMusicDirectClient: qqClient,
        enableAudioOutput: false,
      );
      try {
        await controller.init();
        controller.setBpm(120);

        await controller.loadRemoteTrack(
          const TrackSummary(
            id: '778899',
            platform: 'netease',
            provider: 'netease_direct',
            title: '来自瓦纳海姆',
            artist: '洛天依',
            durationMs: 211000,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));

        expect(controller.project.meta.bpm, 148);
        expect(controller.statusMessage, contains('148'));
      } finally {
        controller.dispose();
      }
    });
  });
}

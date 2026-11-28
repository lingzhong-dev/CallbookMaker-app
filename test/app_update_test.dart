import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:live_call_studio/main.dart';
import 'package:live_call_studio/services/app_update_service.dart';
import 'package:live_call_studio/services/lrclib_direct_client.dart';
import 'package:live_call_studio/services/netease_direct_client.dart';
import 'package:live_call_studio/services/qqmusic_direct_client.dart';
import 'package:live_call_studio/state/callbook_controller.dart';
import 'package:live_call_studio/ui/more_view.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:shared_preferences/shared_preferences.dart';

import 'support/mock_audioplayers_harness.dart';

class _ControlledStreamingClient extends http.BaseClient {
  _ControlledStreamingClient({
    required this.controller,
    required this.contentLength,
  });

  final StreamController<List<int>> controller;
  final int contentLength;
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    return http.StreamedResponse(
      controller.stream,
      200,
      contentLength: contentLength,
    );
  }

  @override
  void close() {
    closed = true;
    super.close();
  }
}

Map<String, dynamic> _releaseJson({
  required String tagName,
  bool prerelease = false,
  bool draft = false,
  String? name,
  String body = 'Release notes body',
  String publishedAt = '2026-11-20T12:00:00Z',
  List<Map<String, dynamic>>? assets,
}) {
  return <String, dynamic>{
    'tag_name': tagName,
    'name': name ?? tagName,
    'prerelease': prerelease,
    'draft': draft,
    'body': body,
    'html_url':
        'https://github.com/lingzhong-dev/CallbookMaker-app/releases/tag/$tagName',
    'published_at': publishedAt,
    'assets': assets ??
        <Map<String, dynamic>>[
          <String, dynamic>{
            'name': 'CallbookMaker-$tagName-android-universal.apk',
            'size': 28 * 1024 * 1024,
            'content_type': 'application/vnd.android.package-archive',
            'browser_download_url':
                'https://github.com/lingzhong-dev/CallbookMaker-app/releases/download/$tagName/CallbookMaker-$tagName-android-universal.apk',
          },
          <String, dynamic>{
            'name': 'CallbookMaker-$tagName-android-arm64-v8a.apk',
            'size': 16 * 1024 * 1024,
            'content_type': 'application/vnd.android.package-archive',
            'browser_download_url':
                'https://github.com/lingzhong-dev/CallbookMaker-app/releases/download/$tagName/CallbookMaker-$tagName-android-arm64-v8a.apk',
          },
          <String, dynamic>{
            'name': 'CallbookMaker-$tagName-windows-x64-portable.zip',
            'size': 20 * 1024 * 1024,
            'content_type': 'application/zip',
            'browser_download_url':
                'https://github.com/lingzhong-dev/CallbookMaker-app/releases/download/$tagName/CallbookMaker-$tagName-windows-x64-portable.zip',
          },
          <String, dynamic>{
            'name': 'CallbookMaker-$tagName-windows-x64-setup.exe',
            'size': 14 * 1024 * 1024,
            'content_type': 'application/x-msdownload',
            'browser_download_url':
                'https://github.com/lingzhong-dev/CallbookMaker-app/releases/download/$tagName/CallbookMaker-$tagName-windows-x64-setup.exe',
          },
        ],
  };
}

CallbookController _buildOfflineController({
  required AppUpdateService updateService,
  bool? allowStartupUpdateCheck,
}) {
  return CallbookController(
    neteaseDirectClient: NeteaseDirectClient(
      httpClient: MockClient((_) async => http.Response('offline', 503)),
    ),
    lrclibDirectClient: LrclibDirectClient(
      httpClient: MockClient((_) async => http.Response('offline', 503)),
    ),
    qqMusicDirectClient: QqMusicDirectClient(
      retryDelay: Duration.zero,
      maxRetries: 0,
      httpClient: MockClient((_) async => http.Response('offline', 503)),
    ),
    appUpdateService: updateService,
    allowStartupUpdateCheck: allowStartupUpdateCheck,
    enableAudioOutput: false,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    MockAudioplayersHarness().install();
  });

  group('AppSemanticVersion strict parsing & comparison', () {
    test('parses stable, v-prefixed, beta-prefixed, and semver prerelease tags', () {
      final stable = AppSemanticVersion.tryParse('1.0.4');
      final vStable = AppSemanticVersion.tryParse('v1.0.4+104');
      final betaBuild = AppSemanticVersion.tryParse('beta-1.0.17');
      final betaTag = AppSemanticVersion.tryParse('beta-v1.0.17');
      final beta1 = AppSemanticVersion.tryParse('v1.0.4-beta.1');
      final beta2 = AppSemanticVersion.tryParse('v1.0.4-beta.2');

      expect(stable, isNotNull);
      expect(stable, equals(vStable));
      expect(stable!.isPrerelease, isFalse);

      expect(betaBuild, isNotNull);
      expect(betaBuild, equals(betaTag));
      expect(betaBuild!.isPrerelease, isTrue);

      // Core version precedence
      expect(
        AppSemanticVersion.tryParse('v1.0.5')! > stable,
        isTrue,
      );
      expect(
        AppSemanticVersion.tryParse('v1.1.0')! >
            AppSemanticVersion.tryParse('v1.0.99')!,
        isTrue,
      );
      expect(
        AppSemanticVersion.tryParse('v2.0.0')! >
            AppSemanticVersion.tryParse('v1.9.9')!,
        isTrue,
      );

      // Stable > prerelease on identical major.minor.patch
      expect(stable > AppSemanticVersion.tryParse('beta-v1.0.4')!, isTrue);
      expect(betaTag! > stable, isTrue);
      expect(beta2! > beta1!, isTrue);

      // Invalid versions rejected
      expect(AppSemanticVersion.tryParse(''), isNull);
      expect(AppSemanticVersion.tryParse('v1.0'), isNull);
      expect(AppSemanticVersion.tryParse('abc'), isNull);
      expect(AppSemanticVersion.tryParse('v1.a.0'), isNull);
      expect(AppSemanticVersion.tryParse('1.0.0-'), isNull);
    });
  });

  group('AppUpdateService channel filtering & asset resolution', () {
    test('stable channel ignores drafts and beta-v* releases, selects arm64 APK first and falls back to universal', () async {
      final payload = <Map<String, dynamic>>[
        _releaseJson(tagName: 'v1.0.9', draft: true),
        _releaseJson(tagName: 'beta-v1.0.18', prerelease: true),
        _releaseJson(tagName: 'v1.0.5', body: 'Stable 1.0.5 notes'),
        _releaseJson(tagName: 'v1.0.4', body: 'Old 1.0.4'),
      ];

      final service = AppUpdateService(
        currentVersionOverride: '1.0.4',
        targetPlatformOverride: UpdateTargetPlatform.android,
        httpClientFactory: () => MockClient(
          (_) async => http.Response(jsonEncode(payload), 200),
        ),
      );

      final result = await service.checkForUpdates(includePrerelease: false);
      expect(result.hasUpdate, isTrue);
      expect(result.latestRelease!.tagName, 'v1.0.5');
      expect(result.latestRelease!.isPrerelease, isFalse);
      expect(result.latestRelease!.releaseNotes, 'Stable 1.0.5 notes');
      expect(
        result.latestRelease!.asset!.name,
        endsWith('android-arm64-v8a.apk'),
      );

      // Fallback to universal.apk when arm64 is absent
      final universalOnly = AppUpdateService.selectAssetForPlatform(
        <Map<String, dynamic>>[
          <String, dynamic>{
            'name': 'CallbookMaker-v1.0.5-android-universal.apk',
            'size': 25000000,
            'browser_download_url': 'https://example.com/universal.apk',
          },
          <String, dynamic>{
            'name': 'CallbookMaker-v1.0.5-windows-x64-setup.exe',
            'size': 15000000,
            'browser_download_url': 'https://example.com/setup.exe',
          },
        ],
        UpdateTargetPlatform.android,
      );
      expect(universalOnly, isNotNull);
      expect(universalOnly!.name, endsWith('universal.apk'));
    });

    test('beta channel checks both v* and beta-v* and resolves Windows x64 setup.exe', () async {
      final payload = <Map<String, dynamic>>[
        _releaseJson(
          tagName: 'beta-v1.0.18',
          prerelease: true,
          body: 'Beta 1.0.18 preview',
        ),
        _releaseJson(tagName: 'v1.0.5', body: 'Stable 1.0.5'),
      ];

      final service = AppUpdateService(
        currentVersionOverride: 'beta-1.0.17',
        targetPlatformOverride: UpdateTargetPlatform.windows,
        httpClientFactory: () => MockClient(
          (_) async => http.Response(jsonEncode(payload), 200),
        ),
      );

      expect(service.isCurrentVersionBeta, isTrue);
      final result = await service.checkForUpdates(includePrerelease: true);
      expect(result.hasUpdate, isTrue);
      expect(result.latestRelease!.tagName, 'beta-v1.0.18');
      expect(result.latestRelease!.isPrerelease, isTrue);
      expect(
        result.latestRelease!.asset!.name,
        endsWith('windows-x64-setup.exe'),
      );
    });

    test('falls back to /releases/latest when first 30 releases are all prereleases', () async {
      final onlyBetas = List<Map<String, dynamic>>.generate(
        30,
        (i) => _releaseJson(tagName: 'beta-v1.0.${i + 1}', prerelease: true),
      );
      final requestedPaths = <String>[];

      final service = AppUpdateService(
        currentVersionOverride: '1.0.3',
        targetPlatformOverride: UpdateTargetPlatform.windows,
        httpClientFactory: () => MockClient((req) async {
          requestedPaths.add(req.url.path);
          if (req.url.path.endsWith('/releases/latest')) {
            return http.Response(
              jsonEncode(_releaseJson(tagName: 'v1.0.4')),
              200,
            );
          }
          return http.Response(jsonEncode(onlyBetas), 200);
        }),
      );

      final result = await service.checkForUpdates(includePrerelease: false);
      expect(result.hasUpdate, isTrue);
      expect(result.latestRelease!.tagName, 'v1.0.4');
      expect(requestedPaths.any((p) => p.endsWith('/releases/latest')), isTrue);
    });
  });

  group('AppUpdateService streaming download, cancel & installer handoff', () {
    test('streams chunks with monotonic progress and atomically writes final file', () async {
      final tempDir = await Directory.systemTemp.createTemp('cb_update_dl_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final chunks = <List<int>>[
        List<int>.filled(1024, 1),
        List<int>.filled(2048, 2),
        List<int>.filled(1024, 3),
      ];
      final totalLen = 4096;

      final service = AppUpdateService(
        targetPlatformOverride: UpdateTargetPlatform.windows,
        tempDirectoryProvider: () async => tempDir,
        httpClientFactory: () {
          final sc = StreamController<List<int>>();
          Future<void>(() async {
            for (final chunk in chunks) {
              sc.add(chunk);
              await Future<void>.delayed(Duration.zero);
            }
            await sc.close();
          });
          return _ControlledStreamingClient(
            controller: sc,
            contentLength: totalLen,
          );
        },
      );

      final progressEvents = <(int, int)>[];
      final asset = const UpdateAssetInfo(
        name: 'CallbookMaker-v1.0.5-windows-x64-setup.exe',
        downloadUrl: 'https://example.com/setup.exe',
        sizeBytes: 4096,
      );

      final file = await service.downloadAsset(
        asset,
        onProgress: (received, total) => progressEvents.add((received, total)),
      );

      expect(await file.exists(), isTrue);
      expect(await file.length(), totalLen);
      expect(await File('${file.path}.part').exists(), isFalse);
      expect(progressEvents.first, (0, totalLen));
      expect(progressEvents.last, (totalLen, totalLen));
      for (var i = 1; i < progressEvents.length; i++) {
        expect(
          progressEvents[i].$1,
          greaterThanOrEqualTo(progressEvents[i - 1].$1),
        );
      }
    });

    test('cancelling active download aborts stream and cleans up partial file', () async {
      final tempDir = await Directory.systemTemp.createTemp('cb_update_cancel_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final sc = StreamController<List<int>>();
      final token = UpdateDownloadCancelToken();

      final service = AppUpdateService(
        targetPlatformOverride: UpdateTargetPlatform.android,
        tempDirectoryProvider: () async => tempDir,
        httpClientFactory: () => _ControlledStreamingClient(
          controller: sc,
          contentLength: 10000,
        ),
      );

      final asset = const UpdateAssetInfo(
        name: 'CallbookMaker-v1.0.5-android-arm64-v8a.apk',
        downloadUrl: 'https://example.com/app.apk',
        sizeBytes: 10000,
      );

      final future = service.downloadAsset(
        asset,
        cancelToken: token,
        onProgress: (received, _) {
          if (received >= 512 && !token.isCancelled) {
            token.cancel();
          }
        },
      );

      sc.add(List<int>.filled(512, 7));

      await expectLater(future, throwsA(isA<UpdateDownloadCancelledException>()));

      final updatesDir = Directory(
        '${tempDir.path}${Platform.pathSeparator}callbook_updates',
      );
      final remaining = await updatesDir.exists()
          ? await updatesDir.list().toList()
          : const <FileSystemEntity>[];
      expect(remaining, isEmpty);
      await sc.close();
    });

    test('launchInstaller invokes Windows launcher + exit and Android permission/launch paths', () async {
      final tempDir = await Directory.systemTemp.createTemp('cb_update_inst_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      final dummyFile = File('${tempDir.path}${Platform.pathSeparator}setup.exe');
      await dummyFile.writeAsBytes(const [1, 2, 3]);

      String? launchedWinPath;
      var winExited = false;
      final winService = AppUpdateService(
        targetPlatformOverride: UpdateTargetPlatform.windows,
        windowsLauncherOverride: (path) async => launchedWinPath = path,
        windowsExitOverride: () async => winExited = true,
      );
      final winOutcome = await winService.launchInstaller(dummyFile);
      expect(winOutcome, UpdateInstallOutcome.launched);
      expect(launchedWinPath, dummyFile.path);
      expect(winExited, isTrue);

      String? androidPath;
      final androidService = AppUpdateService(
        targetPlatformOverride: UpdateTargetPlatform.android,
        androidInstallerOverride: (path) async {
          androidPath = path;
          return UpdateInstallOutcome.permissionRequired;
        },
      );
      final androidOutcome = await androidService.launchInstaller(dummyFile);
      expect(androidOutcome, UpdateInstallOutcome.permissionRequired);
      expect(androidPath, dummyFile.path);
    });
  });

  group('Controller persistence, startup silence & skipped version', () {
    test('persists autoCheckUpdates, includeBetaUpdates, and skippedUpdateVersion across restarts', () async {
      SharedPreferences.setMockInitialValues({
        'live_call_studio_onboarding_v1': true,
      });

      var apiCalls = 0;
      AppUpdateService makeService(String ver) => AppUpdateService(
            currentVersionOverride: ver,
            targetPlatformOverride: UpdateTargetPlatform.windows,
            httpClientFactory: () => MockClient((_) async {
              apiCalls++;
              return http.Response(
                jsonEncode([_releaseJson(tagName: 'v1.0.5')]),
                200,
              );
            }),
          );

      // Default in widget tests: allowStartupUpdateCheck defaults to false (0 network calls).
      final ctrl1 = _buildOfflineController(updateService: makeService('1.0.4'));
      await ctrl1.init();
      expect(ctrl1.autoCheckUpdates, isTrue);
      expect(ctrl1.includeBetaUpdates, isFalse);
      expect(ctrl1.skippedUpdateVersion, isNull);
      expect(apiCalls, 0);

      ctrl1.setAutoCheckUpdates(false);
      ctrl1.setIncludeBetaUpdates(true);
      await ctrl1.skipUpdateVersion('v1.0.5');
      await Future<void>.delayed(Duration.zero);
      ctrl1.dispose();

      // Restart controller with same SharedPreferences state
      final ctrl2 = _buildOfflineController(
        updateService: makeService('1.0.4'),
        allowStartupUpdateCheck: true,
      );
      await ctrl2.init();
      expect(ctrl2.autoCheckUpdates, isFalse);
      expect(ctrl2.includeBetaUpdates, isTrue);
      expect(ctrl2.skippedUpdateVersion, 'v1.0.5');
      // autoCheckUpdates == false prevents startup check
      expect(apiCalls, 0);

      // Beta build without saved preference auto-enables includeBetaUpdates
      SharedPreferences.setMockInitialValues({
        'live_call_studio_onboarding_v1': true,
      });
      final betaCtrl = _buildOfflineController(
        updateService: makeService('beta-1.0.17'),
      );
      await betaCtrl.init();
      expect(betaCtrl.includeBetaUpdates, isTrue);

      ctrl2.dispose();
      betaCtrl.dispose();
    });

    test('silent startup check suppresses banner for skipped version and prompts for newer version', () async {
      SharedPreferences.setMockInitialValues({
        'live_call_studio_onboarding_v1': true,
        'live_call_studio_skipped_update_version_v1': 'v1.0.5',
      });

      final serviceSkipped = AppUpdateService(
        currentVersionOverride: '1.0.4',
        targetPlatformOverride: UpdateTargetPlatform.windows,
        httpClientFactory: () => MockClient(
          (_) async => http.Response(
            jsonEncode([_releaseJson(tagName: 'v1.0.5')]),
            200,
          ),
        ),
      );
      final ctrlSkipped = _buildOfflineController(
        updateService: serviceSkipped,
        allowStartupUpdateCheck: true,
      );
      await ctrlSkipped.init();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(ctrlSkipped.availableUpdate?.tagName, 'v1.0.5');
      expect(ctrlSkipped.startupUpdatePromptListenable.value, isNull);
      ctrlSkipped.dispose();

      final serviceNewer = AppUpdateService(
        currentVersionOverride: '1.0.4',
        targetPlatformOverride: UpdateTargetPlatform.windows,
        httpClientFactory: () => MockClient(
          (_) async => http.Response(
            jsonEncode([_releaseJson(tagName: 'v1.0.6')]),
            200,
          ),
        ),
      );
      final ctrlNewer = _buildOfflineController(
        updateService: serviceNewer,
        allowStartupUpdateCheck: true,
      );
      await ctrlNewer.init();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(ctrlNewer.startupUpdatePromptListenable.value?.tagName, 'v1.0.6');
      ctrlNewer.dispose();
    });
  });

  group('Widget UI: startup banner, update dialog progress/cancel, MoreView & About zero overflow', () {
    testWidgets('HomeShell shows non-intrusive startup banner, opens update dialog with streaming progress & cancel', (tester) async {
      SharedPreferences.setMockInitialValues({
        'live_call_studio_onboarding_v1': true,
      });
      final tempDir = Directory.systemTemp.createTempSync('cb_update_ui_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final downloadStream = StreamController<List<int>>();
      final launchedUrls = <String>[];
      var callCount = 0;

      final updateService = AppUpdateService(
        currentVersionOverride: '1.0.4',
        targetPlatformOverride: UpdateTargetPlatform.android,
        tempDirectoryProvider: () async => tempDir,
        httpClientFactory: () {
          callCount++;
          if (callCount == 1) {
            return MockClient(
              (_) async => http.Response.bytes(
                utf8.encode(
                  jsonEncode([
                    _releaseJson(
                      tagName: 'v1.0.5',
                      body: '1. 新增应用内自动更新\n2. 修复音频缓冲同步问题',
                    ),
                  ]),
                ),
                200,
                headers: const {'content-type': 'application/json; charset=utf-8'},
              ),
            );
          }
          return _ControlledStreamingClient(
            controller: downloadStream,
            contentLength: 1000,
          );
        },
      );

      final controller = _buildOfflineController(
        updateService: updateService,
        allowStartupUpdateCheck: true,
      );
      await controller.init();

      tester.view.physicalSize = const Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;

      try {
        await tester.pumpWidget(LiveCallStudioApp(controller: controller));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        // Non-intrusive top banner is shown without blocking HomeShell
        final bannerFinder = find.text('发现新版本 v1.0.5，点击查看更新详情');
        expect(bannerFinder, findsOneWidget);

        // Tap banner to open update dialog
        await tester.tap(bannerFinder);
        await tester.pumpAndSettle();

        expect(find.text('发现新版本 v1.0.5'), findsOneWidget);
        expect(find.textContaining('新增应用内自动更新'), findsOneWidget);
        expect(find.text('浏览器打开 Release 页'), findsOneWidget);
        expect(find.text('复制下载链接'), findsOneWidget);

        // Start download and observe real-time progress bar + cancel button
        await tester.tap(find.text('立即更新'));
        for (var i = 0; i < 30 && !downloadStream.hasListener; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
        expect(downloadStream.hasListener, isTrue);

        downloadStream.add(List<int>.filled(500, 9));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.byType(prism.LinearProgressIndicator), findsOneWidget);
        expect(find.textContaining('50%'), findsOneWidget);
        expect(find.text('取消下载'), findsOneWidget);

        // Cancel download cleanly
        await tester.tap(find.text('取消下载'));
        for (var i = 0; i < 20 && controller.isDownloadingUpdate; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
        await tester.pump(const Duration(milliseconds: 100));

        expect(controller.isDownloadingUpdate, isFalse);
        expect(find.text('立即更新'), findsOneWidget);

        // Skip this version closes dialog and persists tag
        await tester.tap(find.text('跳过此版本'));
        await tester.pumpAndSettle();

        expect(controller.skippedUpdateVersion, 'v1.0.5');
        expect(find.text('发现新版本 v1.0.5'), findsNothing);
        expect(launchedUrls, isEmpty);
        expect(tester.takeException(), isNull);
      } finally {
        unawaited(downloadStream.close());
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }
    });

    testWidgets('Mobile 360x780 MoreView & About page render update controls with ZERO overflow', (tester) async {
      SharedPreferences.setMockInitialValues({
        'live_call_studio_onboarding_v1': true,
      });

      final launchedUrls = <String>[];
      final updateService = AppUpdateService(
        currentVersionOverride: '1.0.4',
        targetPlatformOverride: UpdateTargetPlatform.android,
        httpClientFactory: () => MockClient(
          (_) async => http.Response(
            jsonEncode([
              _releaseJson(
                tagName: 'v1.0.5',
                body: 'Narrow viewport overflow verification release notes.',
              ),
            ]),
            200,
          ),
        ),
      );
      final controller = _buildOfflineController(
        updateService: updateService,
        allowStartupUpdateCheck: false,
      );
      await controller.init();

      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;

      try {
        await tester.pumpWidget(
          prism.PrismApp(
            localizationsDelegates: const [
              _TestUiLocalizationsDelegate(),
              DefaultWidgetsLocalizations.delegate,
            ],
            theme: controller.buildPrismTheme(Brightness.light),
            darkTheme: controller.buildPrismTheme(Brightness.dark),
            themeMode: prism.ThemeMode.light,
            home: MoreView(
              controller: controller,
              onLaunchExternalUrl: (url) async => launchedUrls.add(url),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Level-1 MoreView menu hides update controls (merged exclusively into About)
        expect(find.text('应用更新'), findsNothing);
        expect(find.text('启动时自动检查更新'), findsNothing);
        expect(find.text('接收 Beta 预发布更新'), findsNothing);

        // Verify grouped menu rows align hover shapes with card corners (top 24 / mid 0 / bottom 24)
        final gatewaySurface = tester.widget<prism.PressSurface>(
          find.ancestor(
            of: find.text('网关配置'),
            matching: find.byType(prism.PressSurface),
          ).first,
        );
        final themeSurface = tester.widget<prism.PressSurface>(
          find.ancestor(
            of: find.text('主题'),
            matching: find.byType(prism.PressSurface),
          ).first,
        );
        final aboutSurface = tester.widget<prism.PressSurface>(
          find.ancestor(
            of: find.text('关于'),
            matching: find.byType(prism.PressSurface),
          ).first,
        );
        expect(
          gatewaySurface.shape,
          prism.AppShape.vertical(top: 24.0, bottom: prism.AppCorner.none),
        );
        expect(themeSurface.shape, prism.AppShape.none);
        expect(
          aboutSurface.shape,
          prism.AppShape.vertical(top: prism.AppCorner.none, bottom: 24.0),
        );
        expect(tester.takeException(), isNull);

        // Navigate into About subpage where all update controls are merged
        await tester.ensureVisible(find.text('关于'));
        await tester.tap(find.text('关于'));
        await tester.pumpAndSettle();

        expect(find.text('应用更新'), findsOneWidget);
        expect(find.text('启动时自动检查更新'), findsOneWidget);
        expect(find.text('接收 Beta 预发布更新'), findsOneWidget);
        expect(find.text('检查更新'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Toggle switches inside About page
        await tester.ensureVisible(find.text('接收 Beta 预发布更新'));
        final betaSwitch = find.bySemanticsLabel('接收 Beta 预发布更新');
        await tester.tap(betaSwitch);
        await tester.pumpAndSettle();
        expect(controller.includeBetaUpdates, isTrue);

        // Manual check opens dialog on narrow 360px viewport with zero overflow
        await tester.ensureVisible(find.text('检查更新'));
        await tester.tap(find.text('检查更新'));
        await tester.pumpAndSettle();

        expect(find.text('发现新版本 v1.0.5'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Browser fallback chip invokes callback cleanly
        await tester.tap(find.text('浏览器打开 Release 页'));
        await tester.pump();
        expect(
          launchedUrls.single,
          contains('/releases/tag/v1.0.5'),
        );

        // Copy download link works cleanly
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          return null;
        });
        await tester.tap(find.text('复制下载链接'));
        await tester.pump();

        // Dismiss dialog cleanly with zero overflow
        await tester.tap(find.text('稍后'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      } finally {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        controller.dispose();
      }
    });
  });
}

class _TestUiLocalizationsDelegate
    extends LocalizationsDelegate<prism.UiLocalizations> {
  const _TestUiLocalizationsDelegate();

  @override
  bool isSupported(Locale locale) => true;

  @override
  Future<prism.UiLocalizations> load(Locale locale) =>
      SynchronousFuture<prism.UiLocalizations>(const _TestUiLocalizations());

  @override
  bool shouldReload(
    covariant LocalizationsDelegate<prism.UiLocalizations> old,
  ) =>
      false;
}

class _TestUiLocalizations implements prism.UiLocalizations {
  const _TestUiLocalizations();

  @override
  String get back => '返回';
  @override
  String get cancel => '取消';
  @override
  String get clearSearch => '清除搜索';
  @override
  String get close => '关闭';
  @override
  String get copy => '复制';
  @override
  String get cut => '剪切';
  @override
  String get dialog => '对话框';
  @override
  String get hidePassword => '隐藏密码';
  @override
  String get more => '更多';
  @override
  String get noSearchResults => '无搜索结果';
  @override
  String get paste => '粘贴';
  @override
  String get reset => '重置';
  @override
  String get select => '选择';
  @override
  String get search => '搜索';
  @override
  String get selectAll => '全选';
  @override
  String get showLess => '收起';
  @override
  String get showMore => '展开';
  @override
  String get showPassword => '显示密码';
  @override
  String get sort => '排序';
  @override
  String get submit => '提交';
}

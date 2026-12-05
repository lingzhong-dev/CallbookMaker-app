import 'dart:typed_data';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:live_call_studio/main.dart';
import 'package:live_call_studio/models/callbook_models.dart';
import 'package:live_call_studio/services/batch_export_service.dart';
import 'package:live_call_studio/services/batch_playlist_import_service.dart';
import 'package:live_call_studio/services/japanese_ruby_annotator.dart';
import 'package:live_call_studio/services/lrclib_direct_client.dart';
import 'package:live_call_studio/services/netease_direct_client.dart';
import 'package:live_call_studio/services/project_storage.dart';
import 'package:live_call_studio/services/qqmusic_direct_client.dart';
import 'package:live_call_studio/state/callbook_controller.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:live_call_studio/ui/widgets/audio_source_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'support/mock_audioplayers_harness.dart';

const folder = CallbookFolder(
  id: 'folder',
  name: '演出/一',
  createdAt: 1,
  updatedAt: 2,
);
CallbookArchiveEntry entry(String id, {String? folderId}) =>
    CallbookArchiveEntry(
      id: id,
      name: 'song:*',
      folderId: folderId,
      createdAt: 1,
      savedAt: 2,
      project: const CallProject(
        meta: CallProjectMeta(
          title: 'Song',
          artist: 'Artist',
          editorName: 'Original',
        ),
      ),
    );

class QueueFixture extends BatchPlaylistImportService {
  QueueFixture()
    : super(
        NeteaseDirectClient(),
        QqMusicDirectClient(),
        LrclibDirectClient(),
        JapaneseRubyAnnotator(),
        neteaseCookie: '',
        qqCookie: '',
        thresholds: const SectionDetectThresholds(),
        interval: Duration.zero,
      );
  int running = 0, peak = 0;
  bool fail = true;
  @override
  Future<CallProject> buildProject(TrackSummary t, bool annotate) async {
    running++;
    if (running > peak) peak = running;
    await Future<void>.delayed(const Duration(milliseconds: 5));
    running--;
    if (fail && t.title == 'B') throw StateError('missing lyrics');
    return CallProject(
      meta: CallProjectMeta(title: t.title, artist: t.artist),
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'folder IDs round trip, legacy entries default to root and moves can clear folder',
    () {
      expect(
        CallbookFolder.fromJson(
          folder.copyWith(sortOrder: 3).toJson(),
        ).sortOrder,
        3,
      );
      final old = entry('a').toJson()..remove('folderId');
      expect(CallbookArchiveEntry.fromJson(old).folderId, isNull);
      final moved = entry('a').copyWith(folderId: folder.id);
      expect(CallbookArchiveEntry.fromJson(moved.toJson()).folderId, folder.id);
      expect(moved.copyWith(clearFolder: true).folderId, isNull);
    },
  );
  test(
    'migrate, incremental edits, direct switch and restart retain each library',
    () async {
      final temp = await Directory.systemTemp.createTemp('library-test-');
      addTearDown(() => temp.delete(recursive: true));
      final legacy = jsonEncode([entry('a'), entry('b')]);
      const key = 'live_call_studio_archives_v1';
      SharedPreferences.setMockInitialValues({key: legacy});
      ProjectStorage storage() =>
          ProjectStorage(documentsDirectory: () async => temp);
      final s = storage();
      var entries = await s.loadArchives();
      final firstRoot = s.archiveRootPath!;
      final b = File('$firstRoot/archives/b.json');
      await b.setLastModified(DateTime(2005));
      final stamp = await b.lastModified();
      await s.saveArchives([
        entries.first.copyWith(folderId: folder.id),
        entries.last,
      ]);
      await s.saveFolders([folder]);
      expect(await b.lastModified(), stamp);
      final second = '${temp.path}/second';
      await s.changeArchiveRootPath(second, migrate: true);
      expect((await storage().loadArchives()).length, 2);
      expect(s.folders.single.name, folder.name);
      await s.changeArchiveRootPath('${temp.path}/empty', migrate: false);
      expect(await s.loadArchives(), isEmpty);
      expect(await storage().loadArchives(), isEmpty);
      await s.changeArchiveRootPath(second, migrate: false);
      entries = await s.loadArchives();
      expect(entries.map((e) => e.id), unorderedEquals(['a', 'b']));
      expect(await s.validateWritableDirectory(b.path), contains('目录不可写'));
      await expectLater(
        s.changeArchiveRootPath(b.path, migrate: true),
        throwsA(isA<FileSystemException>()),
      );
      expect(s.archiveRootPath, Directory(second).absolute.path);
      expect((await SharedPreferences.getInstance()).getString(key), legacy);
    },
  );
  test(
    'platform playlist clients parse shared links and preserve track order',
    () async {
      expect(
        () => parsePlaylistId('https://other.example/playlist/42', 'qqmusic'),
        throwsFormatException,
      );
      final n = NeteaseDirectClient(
        httpClient: MockClient(
          (r) async => http.Response(
            jsonEncode(
              r.url.path.contains('playlist')
                  ? {
                      'playlist': {
                        'name': 'Live',
                        'trackIds': [
                          {'id': 2},
                          {'id': 1},
                        ],
                        'tracks': [
                          {'id': 1, 'name': 'A'},
                        ],
                      },
                    }
                  : {
                      'songs': [
                        {'id': 2, 'name': 'B'},
                      ],
                    },
            ),
            200,
          ),
        ),
      );
      final p = await n.fetchPlaylistTracks(
        '分享 https://music.163.com/#/playlist?id=42',
      );
      expect(p.tracks.map((e) => e.id), ['2', '1']);
      n.dispose();
      final q = QqMusicDirectClient(
        httpClient: MockClient((r) async {
          expect(r.url.queryParameters['disstid'], '123');
          expect(r.headers['Cookie'], 'uin=123');
          return http.Response(
            jsonEncode({
              'cdlist': [
                {
                  'dissname': 'QQ',
                  'songlist': [
                    {'songmid': 'MID', 'songid': 12, 'songname': 'B'},
                  ],
                },
              ],
            }),
            200,
          );
        }),
      );
      expect(
        (await q.fetchPlaylistTracks(
          'https://y.qq.com/n/ryqq/playlist/123',
          cookie: 'uin=123',
        )).tracks.single.songmid,
        'MID',
      );
      q.dispose();
    },
  );
  test(
    'queue runs two at a time, deduplicates, retries only failures, retains committed songs on cancel',
    () async {
      final q = QueueFixture();
      addTearDown(() {
        q.netease.dispose();
        q.qq.dispose();
        q.lrclib.dispose();
      });
      final tracks = BatchPlaylistImportService.parseText(
        'A - Artist\nB\nA - Artist\nC',
      );
      expect(tracks.first.artist, 'Artist');
      final saved = <String>[];
      final r = await q.run(
        tracks,
        token: CancellationToken(),
        save: (p) async => saved.add(p.meta.title),
      );
      expect(q.peak, 2);
      expect(r.success, 2);
      expect(r.skipped, 1);
      expect(r.failures.single.reason, contains('missing lyrics'));
      q.fail = false;
      final retry = await q.run(
        [r.failures.single.track],
        token: CancellationToken(),
        save: (p) async => saved.add(p.meta.title),
      );
      expect(retry.success, 1);
      final token = CancellationToken();
      final partial = await q.run(
        tracks,
        token: token,
        save: (p) async => token.cancel(),
      );
      expect(partial.cancelled, isTrue);
      expect(partial.success, 1);
    },
  );
  test(
    'ZIP names, folders, content and editor overrides across formats',
    () async {
      final service = BatchExportService();
      expect(BatchExportService.clean('..'), '未命名');
      expect(BatchExportService.clean('CON.txt'), '_CON.txt');
      final entries = [
        entry('a', folderId: folder.id),
        entry('b', folderId: folder.id),
        entry('c'),
      ];
      for (final format in [
        BatchExportFormat.json,
        BatchExportFormat.xlsx,
        BatchExportFormat.plainText,
      ]) {
        final result = await service.export(
          entries,
          folders: [folder],
          format: format,
          token: CancellationToken(),
          editorName: 'Batch',
        );
        final zip = ZipDecoder().decodeBytes(result.zip!);
        final ext = format.extension;
        expect(
          zip.files.map((e) => e.name),
          unorderedEquals([
            '演出_一/song__.$ext',
            '演出_一/song__ (2).$ext',
            'song__.$ext',
          ]),
        );
        final bytes = zip.files.first.content;
        if (format == BatchExportFormat.xlsx) {
          expect(
            ZipDecoder().decodeBytes(bytes).findFile('xl/workbook.xml'),
            isNotNull,
          );
        } else {
          expect(utf8.decode(bytes), contains('Batch'));
        }
      }
      expect(entries.first.project.meta.editorName, 'Original');
    },
  );
  test(
    'directory output preserves existing files and cancels between PNG renders',
    () async {
      final temp = await Directory.systemTemp.createTemp('batch-export-');
      addTearDown(() => temp.delete(recursive: true));
      final occupied = File('${temp.path}/song__.png');
      await occupied.writeAsString('existing');
      final token = CancellationToken();
      var calls = 0;
      final result = await BatchExportService().export(
        [entry('1'), entry('2')],
        folders: [],
        format: BatchExportFormat.png,
        token: token,
        directory: temp,
        renderPng: (data) async {
          calls++;
          return Uint8List.fromList([1, 2, 3]);
        },
        onProgress: (p) {
          if (p.completed == 1) token.cancel();
        },
      );
      expect(result.cancelled, isTrue);
      expect(calls, 1);
      expect(await occupied.readAsString(), 'existing');
      expect(await File('${temp.path}/song__ (2).png').readAsBytes(), [
        1,
        2,
        3,
      ]);
    },
  );
  test(
    'concurrent folders and archive moves preserve the active project',
    () async {
      final c = await createTestCallbookController(enableAudioOutput: false);
      addTearDown(c.dispose);
      final editing = c.project;
      final fs = await Future.wait([c.createFolder('A'), c.createFolder('B')]);
      final e = await c.saveProjectToArchiveEntry(
        entry('a').project,
        folderId: fs.first.id,
      );
      await c.moveArchivesToFolder([e.id], fs.last.id);
      expect(c.archives.single.folderId, fs.last.id);
      await c.deleteFolder(fs.last.id);
      expect(c.archives.single.folderId, isNull);
      await c.moveArchivesToFolder([e.id], fs.first.id);
      await c.deleteFolder(fs.first.id, deleteContents: true);
      expect(c.archives, isEmpty);
      expect(c.project, same(editing));
    },
  );
  for (final width in [390.0, 1100.0]) {
    testWidgets('switch archives from the playback card ($width)', (
      tester,
    ) async {
      tester.view.physicalSize = Size(width, 820);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final c = await createTestCallbookController(enableAudioOutput: false);
      final target = await c.saveProjectToArchiveEntry(entry('a').project);
      c.updateMeta(title: '未保存的排练');
      c.setRoute(StudioRoute.dashboard);
      await tester.pumpWidget(LiveCallStudioApp(controller: c));
      await tester.pumpAndSettle();
      await tester.tap(find.text('切换存档'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('切换到此存档'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消').last);
      await tester.pumpAndSettle();
      expect(c.project.meta.title, '未保存的排练');
      await tester.tap(find.text('切换到此存档'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存并继续'));
      await tester.pumpAndSettle();
      expect(c.activeArchiveId, target.id);
      expect(c.project.meta.title, 'Song');
      expect(c.archives.any((a) => a.project.meta.title == '未保存的排练'), isTrue);
      expect(c.route, StudioRoute.dashboard);
    });
    testWidgets(
      'archive folder navigation, selection dock and batch panels ($width)',
      (tester) async {
        tester.view.physicalSize = Size(width, 820);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final c = await createTestCallbookController(enableAudioOutput: false);
        final f = await c.createFolder('演出');
        await c.saveProjectToArchiveEntry(entry('a').project, folderId: f.id);
        await c.saveProjectToArchiveEntry(
          entry('b').project,
          customName: '根目录示例',
        );
        c.setRoute(StudioRoute.archive);
        await tester.pumpWidget(LiveCallStudioApp(controller: c));
        await tester.pumpAndSettle();
        final folderLeft = tester.getTopLeft(find.text('演出')).dx;
        expect(
          folderLeft,
          closeTo(tester.getTopLeft(find.text('根目录示例')).dx, 1),
        );
        await tester.tap(find.text('演出'));
        await tester.pumpAndSettle();
        expect(find.text('← 全部存档 / 演出'), findsOneWidget);
        await tester.longPress(find.text('Song').last);
        await tester.pumpAndSettle();
        expect(find.text('← 已选 1 项'), findsOneWidget);
        expect(find.text('移至文件夹'), findsOneWidget);
        await tester.tap(find.text('批量导出'));
        await tester.pumpAndSettle();
        expect(find.text('开始导出'), findsOneWidget);
        await tester.tap(find.text('关闭').last);
        await tester.pumpAndSettle();
        await tester.tap(find.text('完成'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('批量导入歌单'));
        await tester.pumpAndSettle();
        expect(find.text('预览曲目'), findsOneWidget);
        await tester.tap(find.text('文本歌单'));
        await tester.pumpAndSettle();
        expect(
          find.widgetWithText(prism.TextField, '每行输入歌名或 歌名 - 歌手'),
          findsOneWidget,
        );
        await tester.tap(find.text('关闭').last);
        await tester.pumpAndSettle();
        final host = tester.element(find.text('更改'));
        final source = showAudioSourceModal(host, c);
        await tester.pumpAndSettle();
        await tester.tap(find.text('本地音轨 + LRC').last);
        await tester.pumpAndSettle();
        final switches = find.descendant(
          of: find.byType(AudioSourcePanel).last,
          matching: find.byType(prism.Switch),
        );
        expect(switches, findsNWidgets(2));
        expect(
          tester.getTopLeft(switches.first).dx,
          closeTo(tester.getTopLeft(switches.last).dx, 0.5),
        );
        await tester.tap(find.text('批量导入歌单').last);
        await tester.pumpAndSettle();
        expect(find.text('预览曲目'), findsOneWidget);
        await tester.tap(find.text('关闭').last);
        await tester.pumpAndSettle();
        await source;
      },
    );
  }
}

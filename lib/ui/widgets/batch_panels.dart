import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:prism_ui/prism_ui.dart';
import 'package:share_plus/share_plus.dart';
import '../../models/callbook_models.dart';
import '../../platform/app_platform.dart';
import '../../services/batch_export_service.dart';
import '../../services/batch_playlist_import_service.dart';
import '../../state/callbook_controller.dart';
import '../../utils/file_export_helper.dart';
import '../export_view.dart' show renderCallbookPng;
import 'archive_path_dialog.dart';

Future<void> showBatchImport(BuildContext context, CallbookController c) =>
    showSheet<void>(
      context: context,
      builder: (ctx) => MediaQuery.sizeOf(ctx).width < 600
          ? NestedPagedSheet(builder: (_) => _ImportPanel(c))
          : _ImportPanel(c),
    );
Future<void> showBatchExport(
  BuildContext context,
  CallbookController c,
  List<CallbookArchiveEntry> entries,
) => showSheet<void>(
  context: context,
  builder: (_) => _ExportPanel(c, List.of(entries)),
);
Widget _option(String label, bool value, ValueChanged<bool> change) => Row(
  children: [
    Expanded(child: Text(label)),
    Switch(value: value, onChanged: change),
  ],
);

class _ImportPanel extends StatefulWidget {
  const _ImportPanel(this.c);
  final CallbookController c;
  @override
  State<_ImportPanel> createState() => _ImportState();
}

class _ImportState extends State<_ImportPanel> {
  final input = TextEditingController();
  var platform = 'netease', filter = '';
  PlaylistSummary? playlist;
  final selected = <TrackSummary>{}, existing = <TrackSummary>{};
  bool busy = false, autoFolder = true, annotate = false;
  String? error, createdFolder;
  CancellationToken token = CancellationToken();
  BatchImportProgress? progress;
  BatchImportResult? result;
  @override
  void dispose() {
    token.cancel();
    input.dispose();
    super.dispose();
  }

  Future<void> preview() async {
    setState(() {
      busy = true;
      error = null;
      token = CancellationToken();
    });
    try {
      final p = await widget.c.playlistImporter.preview(
        platform,
        input.text,
        token,
      );
      if (!mounted || token.cancelled) return;
      final seen = BatchPlaylistImportService.archiveKeys(widget.c.archives);
      selected.clear();
      existing.clear();
      for (final t in p.tracks) {
        final keys = BatchPlaylistImportService.trackKeys(t);
        if (keys.any(seen.contains)) {
          existing.add(t);
        } else {
          selected.add(t);
        }
        seen.addAll(keys);
      }
      playlist = p;
    } catch (e) {
      error = e.toString();
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> run({bool retry = false}) async {
    final p = playlist!;
    final tracks = retry
        ? result!.failures.map((f) => f.track).toList()
        : selected.toList();
    final previous = retry ? result : null;
    setState(() {
      busy = true;
      error = null;
      token = CancellationToken();
      progress = null;
    });
    try {
      final c = widget.c;
      if (autoFolder && createdFolder == null) {
        createdFolder = (await c.createFolder(p.name)).id;
      }
      final folder = createdFolder ?? c.currentFolderId;
      final r = await c.playlistImporter.run(
        tracks,
        token: token,
        annotate: annotate,
        skipped: retry ? 0 : p.tracks.length - tracks.length,
        save: (project) async {
          await c.saveProjectToArchiveEntry(project, folderId: folder);
        },
        onProgress: (v) {
          if (mounted) setState(() => progress = v);
        },
      );
      result = previous == null
          ? r
          : (
              total: previous.total,
              completed: previous.completed,
              success: previous.success + r.success,
              skipped: previous.skipped + r.skipped,
              cancelled: r.cancelled,
              failures: r.failures,
            );
    } catch (e) {
      error = e.toString();
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = playlist, r = result, pg = progress;
    final rows =
        p?.tracks
            .where(
              (t) => '${t.title} ${t.artist}'.toLowerCase().contains(
                filter.toLowerCase(),
              ),
            )
            .toList() ??
        [];
    final cookie = platform == 'netease'
        ? widget.c.savedNeteaseCookie
        : widget.c.savedQqMusicCookie;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: ListView(
          shrinkWrap: true,
          children: [
            Text('批量导入歌单', style: AppTextStyle.headline.of(context)),
            if (error != null) Text(error!),
            if (busy) ...[
              LinearProgressIndicator(
                value: pg == null || pg.total == 0
                    ? null
                    : pg.completed / pg.total,
              ),
              Text(
                pg == null
                    ? '正在读取歌单'
                    : '已完成 ${pg.completed} / ${pg.total} · ${pg.current}',
              ),
              TonalButton(label: '取消', onPressed: () => token.cancel()),
            ] else if (r != null) ...[
              Text(
                '${r.cancelled ? '已取消' : '导入完成'} · 成功 ${r.success} · 跳过 ${r.skipped} · 失败 ${r.failures.length}',
              ),
              if (r.failures.isNotEmpty) ...[
                CustomScrollView(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  slivers: [
                    SliverCollapsibleSection(
                      label: '失败详情（${r.failures.length}）',
                      initiallyExpanded: false,
                      itemCount: r.failures.length,
                      itemBuilder: (_, i) => Text(
                        '${r.failures[i].track.title} · ${r.failures[i].reason}',
                      ),
                    ),
                  ],
                ),
                TonalButton(label: '重试失败项', onPressed: () => run(retry: true)),
              ],
            ] else if (p == null) ...[
              SegmentedControl(
                segments: const [
                  ('netease', '网易云'),
                  ('qqmusic', 'QQ 音乐'),
                  ('text', '文本歌单'),
                ],
                value: platform,
                onChanged: (v) => setState(() => platform = v),
              ),
              TextField(
                controller: input,
                maxLines: platform == 'text' ? 5 : 2,
                decoration: InputDecoration(
                  hintText: platform == 'text'
                      ? '每行输入歌名或 歌名 - 歌手'
                      : '粘贴歌单分享链接或 ID',
                ),
              ),
              TonalButton(
                label: '粘贴',
                onPressed: () async {
                  final v = await Clipboard.getData('text/plain');
                  if (mounted) input.text = v?.text ?? '';
                },
              ),
              if (platform != 'text')
                Text(cookie.isEmpty ? '未配置 Cookie · 游客模式' : '已配置 Cookie'),
              if (platform != 'text' && cookie.isEmpty)
                TonalButton(
                  label: '前往更多配置',
                  onPressed: () {
                    sheetNavigatorOf(context).pop();
                    widget.c.setRoute(StudioRoute.more);
                  },
                ),
              FilledButton(onPressed: preview, child: const Text('预览曲目')),
            ] else ...[
              Text('${p.name} · ${p.tracks.length} 首'),
              SearchField(
                hintText: '筛选歌名或歌手',
                onChanged: (v) => setState(() => filter = v),
              ),
              SizedBox(
                height: 220,
                child: ListView.builder(
                  itemCount: rows.length,
                  itemBuilder: (_, i) {
                    final t = rows[i];
                    return Row(
                      children: [
                        Checkbox(
                          value: selected.contains(t),
                          onChanged: (v) => setState(() {
                            if (v == true) {
                              selected.add(t);
                            } else {
                              selected.remove(t);
                            }
                          }),
                        ),
                        Expanded(child: Text('${t.title} · ${t.artist}')),
                        if (existing.contains(t)) const Text('已存在'),
                      ],
                    );
                  },
                ),
              ),
              _option(
                '自动以歌单名新建文件夹',
                autoFolder,
                (v) => setState(() => autoFolder = v),
              ),
              _option(
                '导入后自动日文注音',
                annotate,
                (v) => setState(() => annotate = v),
              ),
              FilledButton(
                onPressed: selected.isEmpty ? null : () => run(),
                child: Text('导入 ${selected.length} 首'),
              ),
              TonalButton(
                label: '上一步',
                onPressed: () => setState(() => playlist = null),
              ),
            ],
            if (!busy)
              TonalButton(
                label: '关闭',
                onPressed: () => sheetNavigatorOf(context).pop(),
              ),
          ],
        ),
      ),
    );
  }
}

class _ExportPanel extends StatefulWidget {
  const _ExportPanel(this.c, this.entries);
  final CallbookController c;
  final List<CallbookArchiveEntry> entries;
  @override
  State<_ExportPanel> createState() => _ExportState();
}

class _ExportState extends State<_ExportPanel> {
  BatchExportFormat format = BatchExportFormat.json;
  BatchExportOutputMode mode = BatchExportOutputMode.zip;
  var overrideEditor = false, busy = false, name = '', note = '', message = '';
  String? outDir, zipPath;
  BatchExportProgress? progress;
  CancellationToken token = CancellationToken();
  @override
  void dispose() {
    token.cancel();
    super.dispose();
  }

  Future<void> export() async {
    setState(() {
      busy = true;
      message = '';
      progress = null;
      zipPath = null;
      outDir = null;
      token = CancellationToken();
    });
    try {
      Directory? dir;
      if (mode == BatchExportOutputMode.directory) {
        final path = await FilePicker.platform.getDirectoryPath();
        if (path == null) return;
        dir = Directory(path);
      }
      if (!mounted) return;
      final c = widget.c;
      final result = await BatchExportService().export(
        widget.entries,
        folders: c.folders,
        format: format,
        token: token,
        directory: dir,
        layers: c.displayLayers,
        useGoogleSans: c.useGoogleSans,
        editorName: overrideEditor ? name : null,
        editorNote: overrideEditor ? note : null,
        renderPng: (data) => renderCallbookPng(context, data),
        onProgress: (p) {
          if (mounted) setState(() => progress = p);
        },
      );
      if (!mounted) return;
      if (result.cancelled) {
        message = '已取消${dir == null ? '' : ' · 已写入 ${result.completed} 首'}';
        return;
      }
      if (result.zip != null) {
        final saved = await saveBytesToUserLocation(
          bytes: result.zip!,
          fileName: 'Callbooks.zip',
          dialogTitle: '保存 Callbook ZIP',
          allowedExtensions: ['zip'],
        );
        if (saved.cancelled) {
          message = '已取消保存';
          return;
        }
        zipPath = saved.savedPath;
        if (AppPlatform.isAndroid &&
            (zipPath == null || !await File(zipPath!).exists())) {
          final tmp = await (await getTemporaryDirectory()).createTemp(
            'callbook-share-',
          );
          final cached = await File(
            '${tmp.path}/Callbooks.zip',
          ).writeAsBytes(result.zip!, flush: true);
          zipPath = cached.path;
        }
        outDir = zipPath == null || AppPlatform.isWeb
            ? null
            : File(zipPath!).parent.path;
      } else {
        outDir = dir?.path;
      }
      message = '已导出 ${result.completed} 首';
    } catch (e) {
      message = '导出失败：$e';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = progress;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: ListView(
          shrinkWrap: true,
          children: [
            Text('批量导出 Callbook', style: AppTextStyle.headline.of(context)),
            Text(
              '${widget.entries.length} 首 · ${widget.entries.map((e) => e.folderId).toSet().length} 个来源目录',
            ),
            if (!busy) ...[
              SegmentedControl(
                segments: const [
                  (BatchExportFormat.json, 'JSON'),
                  (BatchExportFormat.xlsx, 'Excel'),
                  (BatchExportFormat.plainText, '纯文本'),
                  (BatchExportFormat.png, 'PNG'),
                ],
                value: format,
                onChanged: (v) => setState(() => format = v),
              ),
              if (format == BatchExportFormat.png)
                Text(
                  widget.entries.length >= 5
                      ? '曲目较多，生成长图耗时，ZIP 大小会影响内存占用。'
                      : '将逐首渲染长图。',
                ),
              if (AppPlatform.isWindows)
                SegmentedControl(
                  segments: const [
                    (BatchExportOutputMode.zip, 'ZIP 打包'),
                    (BatchExportOutputMode.directory, '目录直出'),
                  ],
                  value: mode,
                  onChanged: (v) => setState(() => mode = v),
                ),
              SegmentedControl(
                segments: const [(false, '保留原编者信息'), (true, '统一覆盖')],
                value: overrideEditor,
                onChanged: (v) => setState(() => overrideEditor = v),
              ),
              if (overrideEditor) ...[
                TextField(
                  onChanged: (v) => name = v,
                  decoration: const InputDecoration(hintText: '编者姓名'),
                ),
                TextField(
                  onChanged: (v) => note = v,
                  decoration: const InputDecoration(hintText: '编者语'),
                ),
              ],
              FilledButton(
                onPressed: widget.entries.isEmpty ? null : export,
                child: const Text('开始导出'),
              ),
            ] else ...[
              LinearProgressIndicator(
                value: p == null ? null : p.completed / p.total,
              ),
              Text(
                '已完成 ${p?.completed ?? 0} / ${widget.entries.length} · ${p?.current ?? ''}',
              ),
              TonalButton(label: '取消', onPressed: () => token.cancel()),
            ],
            if (message.isNotEmpty) Text(message),
            if (AppPlatform.isWindows && outDir != null)
              TonalButton(
                label: '打开所在目录',
                onPressed: () => openArchiveDirectory(outDir!),
              ),
            if (AppPlatform.isAndroid && zipPath != null)
              TonalButton(
                label: '分享 ZIP',
                onPressed: () => Share.shareXFiles([XFile(zipPath!)]),
              ),
            if (!busy)
              TonalButton(label: '关闭', onPressed: () => Navigator.pop(context)),
          ],
        ),
      ),
    );
  }
}

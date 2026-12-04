import 'dart:async';
import 'dart:convert';
import 'dart:io' show File;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:prism_ui/icons/icons.dart';
import 'package:prism_ui/prism_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/callbook_models.dart';
import '../platform/app_platform.dart';
import '../state/callbook_controller.dart';
import '../utils/aligned_calls.dart';
import '../utils/color_parser.dart';
import '../utils/file_export_helper.dart';
import '../utils/lrc_ruby_parser.dart';
import '../utils/xlsx_export.dart';
import 'theme/app_tokens.dart';
import 'widgets/app_dialog.dart';
import 'widgets/archive_switcher_dialog.dart';
import 'widgets/call_badge_pill.dart';
import 'widgets/callbook_glyphs.dart';
import 'widgets/ruby_lyric_text.dart';

class ExportView extends StatefulWidget {
  const ExportView({
    super.key,
    required this.controller,
    this.jsonFileExporter,
  });

  final CallbookController controller;
  final Future<String?> Function(String fileName, Uint8List bytes)?
      jsonFileExporter;

  @override
  State<ExportView> createState() => _ExportViewState();
}

class _ExportViewState extends State<ExportView> {
  bool _exportingPng = false;
  bool _exportingXlsx = false;
  List<LyricLine>? _cachedWidthLines;
  Map<String, CallPreset>? _cachedWidthPresets;
  String? _cachedWidthFont;
  bool? _cachedWidthWide;
  double _cachedCallColWidth = 116.0;

  double _resolvePreviewCallColWidth(
    List<LyricLine> lines,
    Map<String, CallPreset> presetMap, {
    required String? fontFamily,
    required bool wide,
  }) {
    if (identical(_cachedWidthLines, lines) &&
        identical(_cachedWidthPresets, presetMap) &&
        _cachedWidthFont == fontFamily &&
        _cachedWidthWide == wide) {
      return _cachedCallColWidth;
    }
    _cachedWidthLines = lines;
    _cachedWidthPresets = presetMap;
    _cachedWidthFont = fontFamily;
    _cachedWidthWide = wide;
    _cachedCallColWidth = _measureUniformCallColumnWidth(
      lines,
      presetMap,
      fontFamily: fontFamily,
      minWidth: wide ? 116.0 : 88.0,
      maxWidth: wide ? 220.0 : 128.0,
    );
    return _cachedCallColWidth;
  }

  Future<void> _openExportedPath(String? path) async {
    if (path == null || path.trim().isEmpty) return;
    if (AppPlatform.isWidgetTest) return;
    try {
      await launchUrl(
        Uri.file(path),
        mode: LaunchMode.externalApplication,
      );
    } catch (_) {
      widget.controller.notify('无法自动打开文件：$path', level: BannerLevel.warning);
    }
  }

  Future<bool> _promptEditorInfoBeforeExport({String? formatBadge}) async {
    final c = widget.controller;
    final meta = c.project.meta;
    final res = await showAppDialog<
        ({
          String editorName,
          String editorNote,
          String composer,
          String lyricist,
          String arranger,
          String mixer,
          String vocalist,
          String supportColor,
          bool showTuner,
          String tuner,
        })>(
      context: context,
      builder: (_) => _ExportEditorInfoDialog(
        initialMeta: meta,
        seedColor: c.seedColor,
        formatBadge: formatBadge,
      ),
    );
    if (res == null || !mounted) return false;
    c.updateMeta(
      editorName: res.editorName,
      editorNote: res.editorNote,
      composer: res.composer,
      lyricist: res.lyricist,
      arranger: res.arranger,
      mixer: res.mixer,
      vocalist: res.vocalist,
      supportColor: res.supportColor,
      showTuner: res.showTuner,
      tuner: res.tuner,
    );
    setState(() {});
    await WidgetsBinding.instance.endOfFrame;
    return mounted;
  }

  String _safeFileStem(String rawTitle) {
    final stem = rawTitle
        .replaceAll(RegExp(r'[^\w\u4e00-\u9fff-]+'), '_')
        .replaceAll(RegExp(r'_+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    return stem.isEmpty ? 'callbook' : stem;
  }

  Future<void> _importJsonFile() async {
    final c = widget.controller;
    try {
      final res = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['json'],
        withData: true,
      );
      if (res == null || res.files.isEmpty || !mounted) return;
      final picked = res.files.first;
      String? rawJson;
      if (picked.bytes != null) {
        rawJson = utf8.decode(picked.bytes!, allowMalformed: true);
      } else if (picked.path != null && picked.path!.isNotEmpty) {
        rawJson = await File(picked.path!).readAsString();
      }
      if (rawJson == null || rawJson.trim().isEmpty || !mounted) {
        c.setStatus('所选 JSON 工程文件为空');
        c.notify(
          '导入失败：文件为空',
          level: BannerLevel.error,
          actionLabel: '重试',
          onAction: _importJsonFile,
        );
        return;
      }

      final ok = await confirmArchiveSaveIfNeeded(
        context,
        c,
        actionLabel: '导入 JSON 工程',
        targetLabel: picked.name,
      );
      if (!ok || !mounted) return;

      await c.importProjectJson(rawJson, sourceName: picked.name);
      c.notify('已导入工程：${picked.name}', level: BannerLevel.success);
    } catch (err) {
      c.setStatus('导入 JSON 工程失败：$err');
      c.notify(
        '导入 JSON 工程失败：$err',
        level: BannerLevel.error,
        actionLabel: '重试',
        onAction: _importJsonFile,
      );
    }
  }

  Future<void> _exportCallbookPng() async {
    if (_exportingPng) return;
    if (!await _promptEditorInfoBeforeExport(formatBadge: 'PNG 长图')) return;
    if (!mounted) return;
    setState(() => _exportingPng = true);
    final c = widget.controller;
    OverlayEntry? offscreenEntry;
    try {
      final overlay = Overlay.maybeOf(context, rootOverlay: true);
      if (overlay == null) {
        c.setStatus('当前环境不支持离屏视图挂载');
        return;
      }

      final presetMap = c.presetMap;
      final lines = c.sortedLines;
      final fontFamily = c.useGoogleSans ? 'GoogleSans' : null;
      final uniformCallColWidth = _measureUniformCallColumnWidth(
        lines,
        presetMap,
        fontFamily: fontFamily,
        minWidth: 116.0,
        maxWidth: double.infinity,
      );
      final measuredExportWidth = _measureUnconstrainedExportWidth(
        controller: c,
        lines: lines,
        presetMap: presetMap,
        callColWidth: uniformCallColWidth,
        fontFamily: fontFamily,
      );

      final offscreenKey = GlobalKey();
      final baseMq = MediaQuery.of(context);
      offscreenEntry = OverlayEntry(
        builder: (_) => Positioned(
          left: -50000,
          top: 0,
          child: IgnorePointer(
            child: MediaQuery(
              data: baseMq.copyWith(
                size: Size(measuredExportWidth, 4000),
                textScaler: TextScaler.noScaling,
              ),
              child: SizedBox(
                width: measuredExportWidth,
                child: RepaintBoundary(
                  key: offscreenKey,
                  child: _CallbookSheet(
                    controller: c,
                    presetMap: presetMap,
                    forExport: true,
                    uniformCallColWidth: uniformCallColWidth,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      overlay.insert(offscreenEntry);

      await WidgetsBinding.instance.endOfFrame;
      await WidgetsBinding.instance.endOfFrame;

      final ctx = offscreenKey.currentContext;
      final ro = ctx?.findRenderObject();
      if (ro is! RenderRepaintBoundary) {
        c.setStatus('离屏 Callbook 视图尚未完成渲染，请稍后再试');
        return;
      }

      final safePixelRatio = computeSafePngPixelRatio(
        logicalWidth: ro.size.width,
        logicalHeight: ro.size.height,
        preferredRatio: 2.5,
      );
      final image = await ro.toImage(pixelRatio: safePixelRatio);
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      if (byteData == null) {
        c.setStatus('PNG 编码失败');
        return;
      }

      final bytes = byteData.buffer.asUint8List();
      final fileName = '${_safeFileStem(c.project.meta.title)}_callbook.png';
      final saveResult = await saveBytesToUserLocation(
        bytes: bytes,
        fileName: fileName,
        dialogTitle: '保存 CallBook PNG 长图',
        allowedExtensions: const ['png'],
        shareText: '${c.project.meta.title} · Callbook',
      );
      if (saveResult.cancelled) {
        c.setStatus('已取消导出 PNG');
      } else {
        c.setStatus('PNG 长图已生成：${saveResult.savedPath ?? fileName}');
        c.notify(
          saveResult.savedPath != null
              ? 'PNG 长图已导出（点击打开）'
              : 'PNG 长图已生成',
          level: BannerLevel.success,
          actionLabel: saveResult.savedPath != null ? '打开' : null,
          onAction: saveResult.savedPath != null
              ? () => unawaited(_openExportedPath(saveResult.savedPath))
              : null,
        );
      }
    } catch (err) {
      c.setStatus('导出 PNG 失败：$err');
      c.notify(
        '导出 PNG 失败：$err',
        level: BannerLevel.error,
        actionLabel: '重试',
        onAction: _exportCallbookPng,
      );
    } finally {
      offscreenEntry?.remove();
      if (mounted) setState(() => _exportingPng = false);
    }
  }

  Future<void> _exportXlsx() async {
    if (_exportingXlsx) return;
    if (!await _promptEditorInfoBeforeExport(formatBadge: 'Excel (.xlsx)')) {
      return;
    }
    if (!mounted) return;
    setState(() => _exportingXlsx = true);
    final c = widget.controller;
    try {
      final bytes = buildCallBookXlsxBytes(
        c.project,
        c.allPresets,
        displayLayers: c.displayLayers,
      );
      final fileName = '${_safeFileStem(c.project.meta.title)}_callbook.xlsx';
      final saveResult = await saveBytesToUserLocation(
        bytes: bytes,
        fileName: fileName,
        dialogTitle: '保存 CallBook Excel 表格',
        allowedExtensions: const ['xlsx'],
        shareText: '${c.project.meta.title} · Call 本 Excel (.xlsx)',
      );
      if (saveResult.cancelled) {
        c.setStatus('已取消导出 Excel');
      } else {
        c.setStatus('Excel (.xlsx) 已生成：${saveResult.savedPath ?? fileName}');
        c.notify(
          saveResult.savedPath != null
              ? 'Excel (.xlsx) 已导出（点击打开）'
              : 'Excel (.xlsx) 已生成',
          level: BannerLevel.success,
          actionLabel: saveResult.savedPath != null ? '打开' : null,
          onAction: saveResult.savedPath != null
              ? () => unawaited(_openExportedPath(saveResult.savedPath))
              : null,
        );
      }
    } catch (err) {
      c.setStatus('导出 Excel 失败：$err');
      c.notify(
        '导出 Excel 失败：$err',
        level: BannerLevel.error,
        actionLabel: '重试',
        onAction: _exportXlsx,
      );
    } finally {
      if (mounted) setState(() => _exportingXlsx = false);
    }
  }

  Future<void> _exportJsonFile() async {
    if (!await _promptEditorInfoBeforeExport(formatBadge: 'JSON 工程')) return;
    if (!mounted) return;
    final c = widget.controller;
    final fileName = '${_safeFileStem(c.project.meta.title)}_callbook.json';
    final jsonStr = c.exportProjectJsonString();
    final bytes = Uint8List.fromList(utf8.encode(jsonStr));

    if (widget.jsonFileExporter != null) {
      try {
        final savedPath = await widget.jsonFileExporter!(fileName, bytes);
        if (savedPath == null || savedPath.trim().isEmpty) {
          c.setStatus('已取消导出 JSON');
        } else {
          c.setStatus('JSON 工程已导出：$savedPath');
        }
      } catch (err) {
        c.setStatus('导出 JSON 失败：$err');
      }
      return;
    }

    try {
      final saveResult = await saveBytesToUserLocation(
        bytes: bytes,
        fileName: fileName,
        dialogTitle: '保存 CallBook JSON 工程',
        allowedExtensions: const ['json'],
        shareText: '${c.project.meta.title} · CallBook JSON 工程',
      );
      if (saveResult.cancelled) {
        c.setStatus('已取消导出 JSON');
      } else {
        c.setStatus('JSON 工程已导出：${saveResult.savedPath ?? fileName}');
        c.notify(
          saveResult.savedPath != null
              ? 'JSON 工程已导出（点击打开）'
              : 'JSON 工程已生成',
          level: BannerLevel.success,
          actionLabel: saveResult.savedPath != null ? '打开' : null,
          onAction: saveResult.savedPath != null
              ? () => unawaited(_openExportedPath(saveResult.savedPath))
              : null,
        );
      }
    } catch (err) {
      c.setStatus('导出 JSON 失败：$err');
      c.notify(
        '导出 JSON 失败：$err',
        level: BannerLevel.error,
        actionLabel: '重试',
        onAction: _exportJsonFile,
      );
    }
  }

  String _buildPlainText() {
    final c = widget.controller;
    final meta = c.project.meta;
    final presetMap = c.presetMap;
    final displayTitle = meta.title.trim().isEmpty
        ? '未命名 Call 本'
        : meta.title.trim();
    final creditParts = <String>[
      if (meta.artist.trim().isNotEmpty) '艺人：${meta.artist.trim()}',
      if (meta.composer.trim().isNotEmpty) '作曲：${meta.composer.trim()}',
      if (meta.lyricist.trim().isNotEmpty) '作词：${meta.lyricist.trim()}',
      if (meta.arranger.trim().isNotEmpty) '编曲：${meta.arranger.trim()}',
      if (meta.mixer.trim().isNotEmpty) '混音：${meta.mixer.trim()}',
      if (meta.vocalist.trim().isNotEmpty)
        '演唱：${meta.vocalist.trim()}'
      else if (meta.artist.trim().isNotEmpty)
        '演唱：${meta.artist.trim()}',
      if (meta.supportColor.trim().isNotEmpty)
        '应援色：${meta.supportColor.trim()}',
      if (meta.showTuner && meta.tuner.trim().isNotEmpty)
        '调教：${meta.tuner.trim()}',
    ];
    final editorDisplay = meta.editorName.trim().isEmpty
        ? '未署名'
        : meta.editorName.trim();
    final noteDisplay = meta.editorNote.trim();

    final buf = StringBuffer()..writeln('《$displayTitle》');
    if (creditParts.isNotEmpty) {
      buf.writeln(creditParts.join(' · '));
    }
    buf
      ..writeln(
        noteDisplay.isEmpty
            ? '编者：$editorDisplay'
            : '编者：$editorDisplay ｜ 编者语：$noteDisplay',
      )
      ..writeln()
      ..writeln('—— 歌词与 Call 时间轴 ——');

    for (final line in c.sortedLines) {
      final isSec = line.kind.isSection;
      final timestamp = formatMsToClock(line.startTimeMs);
      final tags = <String>[
        for (final t in line.calls)
          if (presetMap[t.presetId] case final p?)
            '${p.label}${t.suffix != null && t.suffix!.trim().isNotEmpty ? " ${t.suffix!.trim()}" : ""}',
      ];
      final gtAlert = c.getAlertForLine(line.id);
      final gtNote = gtAlert?.note.trim() ?? '';
      final unalignedShout = isSec
          ? line.customShout.trim()
          : getUnalignedCustomShout(line);
      final alignedShouts = <String>[
        if (!isSec)
          for (final cue in line.alignedCalls)
            if (cue.text.trim().isNotEmpty) cue.text.trim(),
      ];

      final annotations = <String>[
        if (gtAlert != null)
          'GT 警报${gtNote.isNotEmpty ? " · $gtNote" : ""}',
        if (tags.isNotEmpty) tags.join(' / '),
        if (unalignedShout.isNotEmpty) unalignedShout,
        if (alignedShouts.isNotEmpty) alignedShouts.join(' / '),
      ];

      final mainLineText = isSec
          ? (line.text.original.trim().isEmpty
                ? '【${line.kind.zhLabel}】'
                : line.text.original.trim())
          : line.text.original.trim();
      final updraftSuffix = line.tailUpdraft ? ' ↗ 尾句上升气流' : '';
      final annotationSuffix = annotations.isEmpty
          ? ''
          : ' ｜ ${annotations.join(' · ')}';

      buf.writeln('[$timestamp] $mainLineText$updraftSuffix$annotationSuffix');
      if (!isSec &&
          c.displayLayers.showRomaji &&
          line.text.romaji != null &&
          line.text.romaji!.trim().isNotEmpty) {
        buf.writeln('  ${line.text.romaji!.trim()}');
      }
      if (!isSec &&
          c.displayLayers.showTranslation &&
          line.text.translation != null &&
          line.text.translation!.trim().isNotEmpty) {
        buf.writeln('  ${line.text.translation!.trim()}');
      }
    }
    return buf.toString();
  }

  Future<void> _copyPlainText() async {
    if (!await _promptEditorInfoBeforeExport(formatBadge: '纯文本')) return;
    final c = widget.controller;
    await Clipboard.setData(ClipboardData(text: _buildPlainText()));
    c.setStatus('已复制纯文本 Call 本到剪贴板');
    c.notify('已复制纯文本 Call 本到剪贴板', level: BannerLevel.success);
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final scheme = context.colorScheme;
    final bottomInset = BottomInsetScope.of(context);
    final presetMap = c.presetMap;
    final fontFamily = c.useGoogleSans ? 'GoogleSans' : null;
    final lines = c.sortedLines;

    final controlsCard = Card(
      inert: true,
      radius: AppTokens.radiusCard,
      padding: const EdgeInsets.all(AppTokens.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              final titleColumn = Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    c.siteText('导出当前Callbook'),
                    style: AppTextStyle.headline
                        .of(context, emphasized: true)
                        .copyWith(color: scheme.onSurface),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '可导出PNG长图和Excel来分享与整合',
                    style: AppTextStyle.caption1.of(context).copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              );
              final jsonActions = Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  TonalChip(
                    label: '导出 JSON',
                    color: scheme.surfaceContainerHigh,
                    foregroundColor: scheme.onSurface,
                    onPressed: _exportJsonFile,
                  ),
                  TonalChip(
                    label: '导入工程',
                    color: scheme.surfaceContainerHigh,
                    foregroundColor: scheme.onSurface,
                    onPressed: _importJsonFile,
                  ),
                ],
              );
              if (constraints.maxWidth < 560) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    titleColumn,
                    const SizedBox(height: 10),
                    jsonActions,
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: titleColumn),
                  const SizedBox(width: 12),
                  jsonActions,
                ],
              );
            },
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.icon(
                onPressed: _exportingPng ? null : _exportCallbookPng,
                icon: const GlyphIcon(CallbookGlyphs.exportCard, size: 17),
                label: Text(_exportingPng ? '导出中...' : '生成 PNG 长图'),
              ),
              TonalButton(
                size: TonalButtonSize.compact,
                label: _exportingXlsx ? '生成中...' : '导出 Excel (.xlsx)',
                onPressed: _exportingXlsx ? null : _exportXlsx,
              ),
              TonalButton(
                size: TonalButtonSize.compact,
                glyph: Glyphs.copy,
                label: '复制纯文本',
                onPressed: _copyPlainText,
              ),
            ],
          ),
          if (_exportingPng || _exportingXlsx) ...[
            const SizedBox(height: AppTokens.s12),
            const LinearProgressIndicator(),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                '显示与导出层：',
                style: AppTextStyle.caption1.of(context).copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              _ExportLayerChip(
                label: '日语注音 (Furigana)',
                selected: c.displayLayers.showRuby,
                onPressed: () => c.updateDisplayLayers(
                  showRuby: !c.displayLayers.showRuby,
                ),
              ),
              _ExportLayerChip(
                label: '罗马音 (Romaji)',
                selected: c.displayLayers.showRomaji,
                onPressed: () => c.updateDisplayLayers(
                  showRomaji: !c.displayLayers.showRomaji,
                ),
              ),
              _ExportLayerChip(
                label: '中文翻译',
                selected: c.displayLayers.showTranslation,
                onPressed: () => c.updateDisplayLayers(
                  showTranslation: !c.displayLayers.showTranslation,
                ),
              ),
            ],
          ),
        ],
      ),
    );

    return LayoutBuilder(
      builder: (context, viewportConstraints) {
        final sheetContentWidth = math.max(
          0.0,
          viewportConstraints.maxWidth - 32.0,
        );
        final wideSheet = sheetContentWidth >= 560;
        final callColWidth = _resolvePreviewCallColWidth(
          lines,
          presetMap,
          fontFamily: fontFamily,
          wide: wideSheet,
        );

        if (!viewportConstraints.hasBoundedHeight) {
          return SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(16, 4, 16, 20 + bottomInset),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                controlsCard,
                const SizedBox(height: 14),
                _CallbookSheet(
                  controller: c,
                  presetMap: presetMap,
                  forExport: false,
                  uniformCallColWidth: callColWidth,
                ),
              ],
            ),
          );
        }

        const sheetBorderSide = BorderSide(color: Color(0xFFE2E8F0));
        const topRadius = BorderRadius.vertical(top: Radius.circular(24));
        const bottomRadius = BorderRadius.vertical(bottom: Radius.circular(24));
        final sheetTextStyle = TextStyle(
          fontFamily: fontFamily,
          color: const Color(0xFF0F172A),
        );

        return CustomScrollView(
          scrollCacheExtent: const ScrollCacheExtent.pixels(600),
          physics: const ClampingScrollPhysics(),
          slivers: [
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
              sliver: SliverToBoxAdapter(child: controlsCard),
            ),
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              sliver: SliverToBoxAdapter(
                child: DefaultTextStyle(
                  style: sheetTextStyle,
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(22, 22, 22, 14),
                    decoration: const BoxDecoration(
                      color: Color(0xFFFFFFFF),
                      borderRadius: topRadius,
                      border: Border(
                        top: sheetBorderSide,
                        left: sheetBorderSide,
                        right: sheetBorderSide,
                      ),
                    ),
                    child: _CallbookSheetHeader(
                      controller: c,
                      lines: lines,
                      wideSheet: wideSheet,
                      fontFamily: fontFamily,
                    ),
                  ),
                ),
              ),
            ),
            if (lines.isEmpty)
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                sliver: SliverToBoxAdapter(
                  child: DefaultTextStyle(
                    style: sheetTextStyle,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 22,
                        vertical: 28,
                      ),
                      decoration: const BoxDecoration(
                        color: Color(0xFFFFFFFF),
                        border: Border(
                          left: sheetBorderSide,
                          right: sheetBorderSide,
                        ),
                      ),
                      child: const Center(
                        child: Text(
                          '暂无时间轴歌词内容',
                          style: TextStyle(
                            fontSize: 12,
                            color: Color(0xFF94A3B8),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                sliver: SliverList.builder(
                  itemCount: lines.length,
                  itemBuilder: (context, idx) {
                    final line = lines[idx];
                    return RepaintBoundary(
                      child: DefaultTextStyle(
                        style: sheetTextStyle,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 22),
                          decoration: const BoxDecoration(
                            color: Color(0xFFFFFFFF),
                            border: Border(
                              left: sheetBorderSide,
                              right: sheetBorderSide,
                            ),
                          ),
                          child: _CallbookLineRow(
                            line: line,
                            gtAlert: c.getAlertForLine(line.id),
                            presetMap: presetMap,
                            displayLayers: c.displayLayers,
                            callColWidth: callColWidth,
                            forExport: false,
                            fontFamily: fontFamily,
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            SliverPadding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 20 + bottomInset),
              sliver: SliverToBoxAdapter(
                child: DefaultTextStyle(
                  style: sheetTextStyle,
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(22, 12, 22, 22),
                    decoration: const BoxDecoration(
                      color: Color(0xFFFFFFFF),
                      borderRadius: bottomRadius,
                      border: Border(
                        left: sheetBorderSide,
                        right: sheetBorderSide,
                        bottom: sheetBorderSide,
                      ),
                    ),
                    child: _CallbookSheetFooter(
                      lineCount: lines.length,
                      wideSheet: wideSheet,
                      forExport: false,
                      fontFamily: fontFamily,
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _CallbookSheetHeader extends StatelessWidget {
  const _CallbookSheetHeader({
    required this.controller,
    required this.lines,
    required this.wideSheet,
    required this.fontFamily,
  });

  final CallbookController controller;
  final List<LyricLine> lines;
  final bool wideSheet;
  final String? fontFamily;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final meta = c.project.meta;
    final displayTitle = meta.title.trim().isEmpty
        ? '未命名 Call 本'
        : meta.title.trim();
    final displayArtist = meta.artist.trim().isEmpty
        ? 'Unknown Artist'
        : meta.artist.trim();
    final editorDisplay = meta.editorName.trim().isEmpty
        ? '未署名'
        : meta.editorName.trim();
    final editorNoteDisplay = meta.editorNote.trim().isEmpty
        ? '暂无编者语'
        : meta.editorNote.trim();

    final usedIds = <String>{
      for (final line in lines)
        for (final tag in line.calls) tag.presetId,
    };
    final filteredPresets = c.allPresets
        .where((p) => usedIds.contains(p.id))
        .toList();
    final legendPresets = filteredPresets.isNotEmpty
        ? filteredPresets
        : c.allPresets;

    final titleAndEditor = Column(
      key: const ValueKey('export-title-column'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          displayTitle,
          style: const TextStyle(
            fontSize: 20,
            fontWeight: FontWeight.w800,
            color: Color(0xFF0F172A),
          ),
        ),
        const SizedBox(height: 2),
        Text(
          displayArtist,
          style: const TextStyle(
            fontSize: 13,
            color: Color(0xFF64748B),
          ),
        ),
        const SizedBox(height: 6),
        _ExportPill(
          label: '编者：$editorDisplay',
          background: const Color(0xFFF1F5F9),
          foreground: const Color(0xFF334155),
          fontFamily: fontFamily,
          fontSize: 12,
          padding: const EdgeInsets.symmetric(
            horizontal: 9,
            vertical: 3,
          ),
        ),
      ],
    );

    final editorNoteBox = Container(
      key: const ValueKey('export-editor-note-box'),
      padding: const EdgeInsets.symmetric(
        horizontal: 12,
        vertical: 10,
      ),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '编者语',
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.6,
              color: Color(0xFF64748B),
            ),
          ),
          const SizedBox(height: 4),
          Text(
            editorNoteDisplay,
            style: TextStyle(
              fontSize: 12,
              height: 1.4,
              color: meta.editorNote.trim().isEmpty
                  ? const Color(0xFF94A3B8)
                  : const Color(0xFF1E293B),
            ),
          ),
        ],
      ),
    );

    final supportColorSwatch = extractSupportColor(meta.supportColor);
    final creditsBox = Wrap(
      key: const ValueKey('export-credits-wrap'),
      spacing: 6,
      runSpacing: 6,
      alignment: wideSheet ? WrapAlignment.end : WrapAlignment.start,
      runAlignment: WrapAlignment.start,
      children: [
        _CreditTagPill(
          role: '作曲',
          value: _formatCreditValue(meta.composer),
          fontFamily: fontFamily,
        ),
        _CreditTagPill(
          role: '作词',
          value: _formatCreditValue(meta.lyricist),
          fontFamily: fontFamily,
        ),
        _CreditTagPill(
          role: '编曲',
          value: _formatCreditValue(meta.arranger),
          fontFamily: fontFamily,
        ),
        _CreditTagPill(
          role: '混音',
          value: _formatCreditValue(meta.mixer),
          fontFamily: fontFamily,
        ),
        _CreditTagPill(
          role: '演唱',
          value: _formatCreditValue(
            meta.vocalist,
            fallback: meta.artist,
          ),
          background: const Color(0xFF0F172A),
          roleColor: const Color(0xFFCBD5E1),
          valueColor: const Color(0xFFFFFFFF),
          fontFamily: fontFamily,
        ),
        _CreditTagPill(
          role: '应援色',
          value: _formatCreditValue(meta.supportColor),
          swatchColor: supportColorSwatch,
          fontFamily: fontFamily,
        ),
        if (meta.showTuner)
          _CreditTagPill(
            role: '调教',
            value: _formatCreditValue(meta.tuner),
            background: const Color(0xFFEEF2FF),
            borderColor: const Color(0xFFC7D2FE),
            roleColor: const Color(0xFF6366F1),
            valueColor: const Color(0xFF3730A3),
            fontFamily: fontFamily,
          ),
      ],
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (wideSheet)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: _kExportHeaderLeftFlex,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    titleAndEditor,
                    const SizedBox(height: 10),
                    editorNoteBox,
                  ],
                ),
              ),
              const SizedBox(width: _kExportHeaderGap),
              Expanded(
                flex: _kExportHeaderRightFlex,
                child: creditsBox,
              ),
            ],
          )
        else ...[
          titleAndEditor,
          const SizedBox(height: 10),
          creditsBox,
          const SizedBox(height: 10),
          editorNoteBox,
        ],
        const SizedBox(height: 14),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            for (final p in legendPresets)
              CallBadgePill(preset: p, compact: true),
            _ExportPill(
              label: 'GT 警报',
              background: const Color(0xFFF59E0B),
              foreground: const Color(0xFF000000),
              fontFamily: fontFamily,
            ),
            if (lines.any((l) => l.tailUpdraft))
              _TailUpdraftExportPill(fontFamily: fontFamily),
          ],
        ),
      ],
    );
  }
}

class _CallbookSheetFooter extends StatelessWidget {
  const _CallbookSheetFooter({
    required this.lineCount,
    required this.wideSheet,
    required this.forExport,
    required this.fontFamily,
  });

  final int lineCount;
  final bool wideSheet;
  final bool forExport;
  final String? fontFamily;

  @override
  Widget build(BuildContext context) {
    final footerLeft = Text(
      'Generated by CallbookMaker\nMade with ❤️ by 澪终(LingZhong)',
      softWrap: forExport ? false : true,
      maxLines: forExport ? 2 : null,
      style: TextStyle(
        fontFamily: fontFamily ?? 'GoogleSans',
        fontSize: 10,
        height: 1.35,
        color: const Color(0xFF94A3B8),
      ),
    );

    final footerStats = Text(
      '共 $lineCount 句歌词',
      softWrap: forExport ? false : true,
      maxLines: forExport ? 1 : null,
      style: TextStyle(
        fontFamily: fontFamily ?? 'GoogleSans',
        fontFeatures: const [ui.FontFeature.tabularFigures()],
        fontSize: 10,
        fontWeight: FontWeight.w600,
        color: const Color(0xFF94A3B8),
      ),
    );

    return Container(
      padding: const EdgeInsets.only(top: 10),
      decoration: const BoxDecoration(
        border: Border(
          top: BorderSide(color: Color(0xFFE2E8F0)),
        ),
      ),
      child: wideSheet
          ? Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [footerLeft, footerStats],
            )
          : Wrap(
              spacing: 12,
              runSpacing: 6,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [footerLeft, footerStats],
            ),
    );
  }
}

class _CallbookSheet extends StatelessWidget {
  const _CallbookSheet({
    required this.controller,
    required this.presetMap,
    required this.forExport,
    required this.uniformCallColWidth,
  });

  final CallbookController controller;
  final Map<String, CallPreset> presetMap;
  final bool forExport;
  final double uniformCallColWidth;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final lines = c.sortedLines;
    final fontFamily = c.useGoogleSans ? 'GoogleSans' : null;

    return DefaultTextStyle(
      style: TextStyle(
        fontFamily: fontFamily,
        color: const Color(0xFF0F172A),
      ),
      child: Container(
        padding: const EdgeInsets.all(22),
        decoration: const ShapeDecoration(
          color: Color(0xFFFFFFFF),
          shape: RoundedSuperellipseBorder(
            borderRadius: AppRadius.xl,
            side: BorderSide(color: Color(0xFFE2E8F0)),
          ),
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final wideSheet = forExport || constraints.maxWidth >= 560;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _CallbookSheetHeader(
                  controller: c,
                  lines: lines,
                  wideSheet: wideSheet,
                  fontFamily: fontFamily,
                ),
                const SizedBox(height: 14),
                if (lines.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 28),
                    child: Center(
                      child: Text(
                        '暂无时间轴歌词内容',
                        style: TextStyle(
                          fontSize: 12,
                          color: Color(0xFF94A3B8),
                        ),
                      ),
                    ),
                  )
                else
                  for (final line in lines)
                    _CallbookLineRow(
                      line: line,
                      gtAlert: c.getAlertForLine(line.id),
                      presetMap: presetMap,
                      displayLayers: c.displayLayers,
                      callColWidth: uniformCallColWidth,
                      forExport: forExport,
                      fontFamily: fontFamily,
                    ),
                const SizedBox(height: 12),
                _CallbookSheetFooter(
                  lineCount: lines.length,
                  wideSheet: wideSheet,
                  forExport: forExport,
                  fontFamily: fontFamily,
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _CreditTagPill extends StatelessWidget {
  const _CreditTagPill({
    required this.role,
    required this.value,
    this.background = const Color(0xFFF1F5F9),
    this.borderColor,
    this.roleColor = const Color(0xFF64748B),
    this.valueColor = const Color(0xFF0F172A),
    this.swatchColor,
    this.fontFamily,
  });

  final String role;
  final String value;
  final Color background;
  final Color? borderColor;
  final Color roleColor;
  final Color valueColor;
  final Color? swatchColor;
  final String? fontFamily;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
      decoration: ShapeDecoration(
        color: background,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(999),
          side: borderColor != null
              ? BorderSide(color: borderColor!)
              : BorderSide.none,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (swatchColor != null) ...[
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                color: swatchColor,
                shape: BoxShape.circle,
                border: Border.all(
                  color: const Color(0x33000000),
                  width: 0.8,
                ),
              ),
            ),
            const SizedBox(width: 5),
          ],
          Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: '$role ',
                  style: TextStyle(
                    fontFamily: fontFamily,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: roleColor,
                  ),
                ),
                TextSpan(
                  text: value,
                  style: TextStyle(
                    fontFamily: fontFamily,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: valueColor,
                  ),
                ),
              ],
            ),
            softWrap: false,
            maxLines: 1,
          ),
        ],
      ),
    );
  }
}

class _CallbookLineRow extends StatelessWidget {
  const _CallbookLineRow({
    required this.line,
    required this.gtAlert,
    required this.presetMap,
    required this.displayLayers,
    required this.callColWidth,
    required this.forExport,
    required this.fontFamily,
  });

  final LyricLine line;
  final GtAlert? gtAlert;
  final Map<String, CallPreset> presetMap;
  final DisplayLayers displayLayers;
  final double callColWidth;
  final bool forExport;
  final String? fontFamily;

  @override
  Widget build(BuildContext context) {
    final isSec = line.kind.isSection;
    final gtNote = (gtAlert?.note ?? '').trim();
    final shout = isSec ? line.customShout.trim() : getUnalignedCustomShout(line);

    final secColor = switch (line.kind) {
      LyricLineKind.intro => const Color(0xFF0284C7),
      LyricLineKind.interlude => const Color(0xFF4F46E5),
      LyricLineKind.outro => const Color(0xFF7C3AED),
      LyricLineKind.lyric => const Color(0xFF4F46E5),
    };
    final secBg = switch (line.kind) {
      LyricLineKind.intro => const Color(0xFFF0F9FF),
      LyricLineKind.interlude => const Color(0xFFF8FAFF),
      LyricLineKind.outro => const Color(0xFFFAF5FF),
      LyricLineKind.lyric => const Color(0xFFF8FAFF),
    };

    // Compensate border left thickness so inner Call column & lyric start X
    // stay pixel-identical across section, GT, and regular lyric rows.
    final leftBorderThickness = gtAlert != null
        ? 1.4
        : isSec
        ? 3.0
        : 0.0;
    final rowPadding = EdgeInsets.fromLTRB(
      12.0 - leftBorderThickness,
      10,
      12.0,
      10,
    );

    final sectionDisplayTitle = line.text.original.trim().isEmpty
        ? '【${line.kind.zhLabel}】'
        : line.text.original.trim();

    final topAlertStripWidgets = <Widget>[
      if (gtAlert != null)
        _ExportPill(
          label: 'GT 警报',
          background: const Color(0xFFF59E0B),
          foreground: const Color(0xFF000000),
          fontFamily: fontFamily,
        ),
      if (gtAlert != null && gtNote.isNotEmpty)
        Text(
          gtNote,
          softWrap: forExport ? false : true,
          maxLines: forExport ? 1 : null,
          style: TextStyle(
            fontFamily: fontFamily,
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: const Color(0xFF92400E),
          ),
        ),
      if (shout.isNotEmpty && !isSec)
        _ExportPill(
          label: shout,
          background: const Color(0xFFE0E7FF),
          foreground: const Color(0xFF3730A3),
          fontFamily: fontFamily,
        ),
    ];

    Widget buildMainTextWithTrailing() {
      if (isSec) {
        final sectionChildren = <Widget>[
          Text(
            sectionDisplayTitle,
            softWrap: forExport ? false : true,
            maxLines: forExport ? 1 : null,
            style: TextStyle(
              fontFamily: fontFamily,
              fontSize: 15,
              fontWeight: FontWeight.w800,
              color: secColor,
            ),
          ),
          if (shout.isNotEmpty)
            _ExportPill(
              label: shout,
              background: const Color(0xFFE0E7FF),
              foreground: const Color(0xFF3730A3),
              fontFamily: fontFamily,
            ),
          if (line.tailUpdraft) _TailUpdraftExportPill(fontFamily: fontFamily),
        ];

        if (forExport) {
          return Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              for (var i = 0; i < sectionChildren.length; i++) ...[
                if (i > 0) const SizedBox(width: 8),
                sectionChildren[i],
              ],
            ],
          );
        }
        return Wrap(
          spacing: 8,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: sectionChildren,
        );
      }

      final lyricWidget = RubyLyricText(
        original: line.text.original,
        rubyHtml: line.text.ruby,
        showRuby: displayLayers.showRuby,
        lineRomaji: line.text.romaji,
        showRomaji: displayLayers.showRomaji,
        romajiStyle: TextStyle(
          fontFamily: fontFamily ?? 'GoogleSans',
          fontSize: 11,
          color: const Color(0xFF0061FF),
        ),
        alignedRomajiHighlightColor: const Color(0xFF4F46E5),
        alignedCalls: line.alignedCalls,
        customShout: line.customShout,
        pillBackground: const Color(0xFFE0E7FF),
        pillForeground: const Color(0xFF3730A3),
        pillBorderColor: const Color(0xFFC7D2FE),
        underlineColor: const Color(0x886366F1),
        pillFontSize: 10.5,
        pillPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
        softWrap: forExport ? false : null,
        maxLines: forExport ? 1 : null,
        baseStyle: TextStyle(
          fontFamily: fontFamily,
          fontSize: 16,
          fontWeight: FontWeight.w700,
          color: const Color(0xFF0F172A),
        ),
        rtStyle: TextStyle(
          fontFamily: fontFamily,
          fontSize: 10,
          color: const Color(0xFF64748B),
        ),
      );

      if (!line.tailUpdraft) return lyricWidget;
      final updraftPill = _TailUpdraftExportPill(fontFamily: fontFamily);
      if (forExport) {
        return Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [lyricWidget, const SizedBox(width: 8), updraftPill],
        );
      }
      return Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [lyricWidget, updraftPill],
      );
    }

    return Container(
      margin: (gtAlert != null || isSec)
          ? const EdgeInsets.symmetric(vertical: 3)
          : EdgeInsets.zero,
      padding: rowPadding,
      decoration: gtAlert != null
          ? BoxDecoration(
              color: const Color(0xFFFFFBEB),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: const Color(0xFFF59E0B),
                width: 1.4,
              ),
            )
          : isSec
          ? BoxDecoration(
              color: secBg,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: secColor.withValues(alpha: 0.45),
                width: 1.2,
              ),
            )
          : const BoxDecoration(
              border: Border(top: BorderSide(color: Color(0xFFE2E8F0))),
            ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: callColWidth,
            child: line.calls.isEmpty
                ? const Padding(
                    padding: EdgeInsets.only(top: 3),
                    child: Text(
                      '—',
                      style: TextStyle(
                        fontFamily: 'GoogleSans',
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: Color(0xFF94A3B8),
                      ),
                    ),
                  )
                : Wrap(
                    spacing: 4,
                    runSpacing: 4,
                    children: [
                      for (final tag in line.calls)
                        if (presetMap[tag.presetId] case final CallPreset p?)
                          CallBadgePill(
                            preset: p,
                            suffix: tag.suffix,
                            compact: true,
                          ),
                    ],
                  ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (topAlertStripWidgets.isNotEmpty) ...[
                  if (forExport)
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        for (var i = 0; i < topAlertStripWidgets.length; i++) ...[
                          if (i > 0) const SizedBox(width: 6),
                          topAlertStripWidgets[i],
                        ],
                      ],
                    )
                  else
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: topAlertStripWidgets,
                    ),
                  const SizedBox(height: 6),
                ],
                buildMainTextWithTrailing(),
                if (!isSec &&
                    !RubyLyricText.willRenderInlineRomaji(
                      original: line.text.original,
                      rubyHtml: line.text.ruby,
                      lineRomaji: line.text.romaji,
                      showRomaji: displayLayers.showRomaji,
                      alignedCalls: line.alignedCalls,
                      customShout: line.customShout,
                    ) &&
                    displayLayers.showRomaji &&
                    line.text.romaji != null &&
                    line.text.romaji!.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      line.text.romaji!,
                      softWrap: forExport ? false : true,
                      maxLines: forExport ? 1 : null,
                      style: TextStyle(
                        fontFamily: fontFamily ?? 'GoogleSans',
                        fontSize: 11,
                        color: const Color(0xFF0061FF),
                      ),
                    ),
                  ),
                if (!isSec &&
                    displayLayers.showTranslation &&
                    line.text.translation != null &&
                    line.text.translation!.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      line.text.translation!,
                      softWrap: forExport ? false : true,
                      maxLines: forExport ? 1 : null,
                      style: TextStyle(
                        fontFamily: fontFamily,
                        fontSize: 13,
                        color: const Color(0xFF475569),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ExportPill extends StatelessWidget {
  const _ExportPill({
    required this.label,
    required this.background,
    required this.foreground,
    this.fontFamily,
    this.fontSize = 11,
    this.padding = const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
  });

  final String label;
  final Color background;
  final Color foreground;
  final String? fontFamily;
  final double fontSize;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: padding,
      decoration: ShapeDecoration(
        color: background,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(999),
        ),
      ),
      child: Text(
        label,
        softWrap: false,
        maxLines: 1,
        overflow: TextOverflow.visible,
        style: TextStyle(
          fontFamily: fontFamily,
          fontSize: fontSize,
          fontWeight: FontWeight.w700,
          color: foreground,
          height: 1.15,
        ),
      ),
    );
  }
}

class _TailUpdraftExportPill extends StatelessWidget {
  const _TailUpdraftExportPill({this.fontFamily});

  final String? fontFamily;

  @override
  Widget build(BuildContext context) {
    const foreground = Color(0xFF0369A1);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
      decoration: BoxDecoration(
        color: const Color(0xFFE0F2FE),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: const Color(0xFF38BDF8)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const GlyphIcon(
            CallbookGlyphs.updraftArrow,
            size: 11.5,
            color: foreground,
          ),
          const SizedBox(width: 3),
          Text(
            '上升气流',
            softWrap: false,
            maxLines: 1,
            overflow: TextOverflow.visible,
            style: TextStyle(
              fontFamily: fontFamily,
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: foreground,
              height: 1.15,
            ),
          ),
        ],
      ),
    );
  }
}

String _formatCreditValue(String raw, {String fallback = ''}) {
  final clean = raw.trim();
  if (clean.isNotEmpty) return clean;
  final alt = fallback.trim();
  return alt.isEmpty ? '—' : alt;
}

double _measureTextWidth(String text, TextStyle style) {
  if (text.isEmpty) return 0;
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    textDirection: ui.TextDirection.ltr,
    maxLines: 1,
  )..layout();
  return painter.width;
}

double _measureRubyLineWidth({
  required String original,
  required String? rubyHtml,
  required bool showRuby,
  required TextStyle baseStyle,
  required TextStyle rtStyle,
}) {
  if (!showRuby || rubyHtml == null || !rubyHtml.contains('<ruby')) {
    return _measureTextWidth(original, baseStyle);
  }
  final segments = parseRubySegments(rubyHtml, original);
  var total = 0.0;
  for (final seg in segments) {
    final baseW = _measureTextWidth(seg.base, baseStyle);
    final rtW = seg.rt == null ? 0.0 : _measureTextWidth(seg.rt!, rtStyle);
    total += math.max(baseW, rtW);
  }
  return total;
}

double _measureAlignedRubyLineWidth({
  required LyricLine line,
  required bool showRuby,
  required bool showRomaji,
  required TextStyle baseStyle,
  required TextStyle rtStyle,
  required TextStyle alignedPillStyle,
  required TextStyle romajiStyle,
}) {
  if (line.alignedCalls.isEmpty && line.customShout.trim().isEmpty) {
    return _measureRubyLineWidth(
      original: line.text.original,
      rubyHtml: line.text.ruby,
      showRuby: showRuby,
      baseStyle: baseStyle,
      rtStyle: rtStyle,
    );
  }
  final inlineRomaji = RubyLyricText.willRenderInlineRomaji(
    original: line.text.original,
    rubyHtml: line.text.ruby,
    lineRomaji: line.text.romaji,
    showRomaji: showRomaji,
    alignedCalls: line.alignedCalls,
    customShout: line.customShout,
  );
  final runs = inlineRomaji
      ? buildAlignedWordRunsForRomaji(line, showRuby: showRuby)
      : buildAlignedLyricRuns(line, showRuby: showRuby);
  if (runs.isEmpty) {
    return _measureRubyLineWidth(
      original: line.text.original,
      rubyHtml: line.text.ruby,
      showRuby: showRuby,
      baseStyle: baseStyle,
      rtStyle: rtStyle,
    );
  }
  var total = 0.0;
  for (final run in runs) {
    var sliceW = 0.0;
    for (final seg in run.rubyParts) {
      final baseW = _measureTextWidth(seg.base, baseStyle);
      final rtW = seg.rt == null ? 0.0 : _measureTextWidth(seg.rt!, rtStyle);
      sliceW += math.max(baseW, rtW);
    }
    var runRomajiW = 0.0;
    if (inlineRomaji) {
      final rText = (run.romaji ?? '').trim();
      final rStyle = run.call != null
          ? romajiStyle.copyWith(fontWeight: FontWeight.w700)
          : romajiStyle;
      final pad = run.call != null ? 8.0 : (rText.isEmpty ? 1.0 : 5.0);
      runRomajiW =
          (rText.isEmpty ? 0.0 : _measureTextWidth(rText, rStyle)) + pad;
    }
    if (run.call != null) {
      final cueRomaji = showRomaji ? (run.call!.cue.romaji ?? '').trim() : '';
      var pillInnerW = _measureTextWidth(run.call!.text, alignedPillStyle);
      if (cueRomaji.isNotEmpty) {
        final pillRomaStyle = alignedPillStyle.copyWith(
          fontSize: ((alignedPillStyle.fontSize ?? 10.5) - 1.5).clamp(
            8.5,
            11.5,
          ),
          fontWeight: FontWeight.w600,
        );
        pillInnerW += 4.0 + _measureTextWidth(cueRomaji, pillRomaStyle);
      }
      final pillW = 14.0 + pillInnerW + 2.0;
      total += math.max(sliceW, math.max(pillW, runRomajiW)) + 3.0;
    } else {
      total += math.max(sliceW, runRomajiW);
    }
  }
  return total;
}

double _measureUniformCallColumnWidth(
  List<LyricLine> lines,
  Map<String, CallPreset> presetMap, {
  String? fontFamily,
  double minWidth = 116.0,
  double maxWidth = 240.0,
}) {
  final labelStyle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 13,
    fontWeight: FontWeight.w700,
  );
  final suffixStyle = TextStyle(
    fontFamily: fontFamily ?? 'GoogleSans',
    fontSize: 11,
    fontWeight: FontWeight.w700,
  );
  var widest = minWidth;
  for (final line in lines) {
    if (line.calls.isEmpty) continue;
    var rowW = 0.0;
    var count = 0;
    for (final tag in line.calls) {
      final preset = presetMap[tag.presetId];
      if (preset == null) continue;
      if (count > 0) rowW += 4.0;
      rowW += 18.0 + _measureTextWidth(preset.label, labelStyle) + 2.0;
      final sfx = (tag.suffix ?? '').trim();
      if (sfx.isNotEmpty) {
        rowW += 5.0 + 10.0 + _measureTextWidth(sfx, suffixStyle) + 2.0;
      }
      count++;
    }
    if (rowW > widest) widest = rowW;
  }
  return widest.clamp(minWidth, maxWidth).ceilToDouble();
}

const int _kExportHeaderLeftFlex = 11;
const int _kExportHeaderRightFlex = 9;
const double _kExportHeaderGap = 16.0;

double _measureUnconstrainedExportWidth({
  required CallbookController controller,
  required List<LyricLine> lines,
  required Map<String, CallPreset> presetMap,
  required double callColWidth,
  String? fontFamily,
}) {
  final meta = controller.project.meta;
  final displayTitle = meta.title.trim().isEmpty
      ? '未命名 Call 本'
      : meta.title.trim();
  final displayArtist = meta.artist.trim().isEmpty
      ? 'Unknown Artist'
      : meta.artist.trim();
  final titleStyle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 20,
    fontWeight: FontWeight.w800,
  );
  final artistStyle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 13,
  );
  final lyricBaseStyle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 16,
    fontWeight: FontWeight.w700,
  );
  final secStyle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 15,
    fontWeight: FontWeight.w800,
  );
  final rtStyle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 10,
    fontWeight: FontWeight.w500,
  );
  final pillStyle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 11,
    fontWeight: FontWeight.w700,
  );
  final alignedPillStyle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 10.5,
    fontWeight: FontWeight.w800,
  );
  final noteStyle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 11,
    fontWeight: FontWeight.w600,
  );
  final romajiStyle = TextStyle(
    fontFamily: fontFamily ?? 'GoogleSans',
    fontSize: 11,
  );
  final transStyle = TextStyle(fontFamily: fontFamily, fontSize: 13);

  final updraftPillWidth =
      18.0 + 16.0 + _measureTextWidth('上升气流', pillStyle) + 2.0;

  final headerTitleWidth = math.max(
    _measureTextWidth(displayTitle, titleStyle),
    _measureTextWidth(displayArtist, artistStyle),
  );
  final desiredLeftColWidth = math.min(
    520.0,
    math.max(320.0, headerTitleWidth + 16.0),
  );
  const leftColFraction =
      _kExportHeaderLeftFlex /
      (_kExportHeaderLeftFlex + _kExportHeaderRightFlex);
  final minHeaderWidth =
      44.0 + (desiredLeftColWidth / leftColFraction) + _kExportHeaderGap;

  var maxRightContentWidth = 0.0;
  for (final line in lines) {
    final isSec = line.kind.isSection;
    final gtAlert = controller.getAlertForLine(line.id);
    final gtNote = (gtAlert?.note ?? '').trim();
    final shout = isSec ? line.customShout.trim() : getUnalignedCustomShout(line);

    var topStripWidth = 0.0;
    var stripCount = 0;
    if (gtAlert != null) {
      topStripWidth += 16.0 + _measureTextWidth('GT 警报', pillStyle) + 2.0;
      stripCount++;
      if (gtNote.isNotEmpty) {
        topStripWidth += 6.0 + _measureTextWidth(gtNote, noteStyle);
        stripCount++;
      }
    }
    if (shout.isNotEmpty && !isSec) {
      if (stripCount > 0) topStripWidth += 6.0;
      topStripWidth += 16.0 + _measureTextWidth(shout, pillStyle) + 2.0;
    }

    var mainRowWidth = 0.0;
    if (isSec) {
      final secTitle = line.text.original.trim().isEmpty
          ? '【${line.kind.zhLabel}】'
          : line.text.original.trim();
      mainRowWidth = _measureTextWidth(secTitle, secStyle);
      if (shout.isNotEmpty) {
        mainRowWidth += 8.0 + 16.0 + _measureTextWidth(shout, pillStyle) + 2.0;
      }
      if (line.tailUpdraft) {
        mainRowWidth += 8.0 + updraftPillWidth;
      }
    } else {
      mainRowWidth = _measureAlignedRubyLineWidth(
        line: line,
        showRuby: controller.displayLayers.showRuby,
        showRomaji: controller.displayLayers.showRomaji,
        baseStyle: lyricBaseStyle,
        rtStyle: rtStyle,
        alignedPillStyle: alignedPillStyle,
        romajiStyle: romajiStyle,
      );
      if (line.tailUpdraft) {
        mainRowWidth += 8.0 + updraftPillWidth;
      }
    }

    final romajiWidth =
        (!isSec &&
            controller.displayLayers.showRomaji &&
            (line.text.romaji ?? '').isNotEmpty)
        ? _measureTextWidth(line.text.romaji!, romajiStyle)
        : 0.0;
    final transWidth =
        (!isSec &&
            controller.displayLayers.showTranslation &&
            (line.text.translation ?? '').isNotEmpty)
        ? _measureTextWidth(line.text.translation!, transStyle)
        : 0.0;

    final rowMax = math.max(
      math.max(topStripWidth, mainRowWidth),
      math.max(romajiWidth, transWidth),
    );
    if (rowMax > maxRightContentWidth) {
      maxRightContentWidth = rowMax;
    }
  }

  // Outer card horizontal padding (22 * 2) + row inner horizontal padding (12 * 2)
  // + Call column + gap (12) + right content + safety margin (40).
  return math
      .max(
        math.max(760.0, minHeaderWidth),
        44.0 + 24.0 + callColWidth + 12.0 + maxRightContentWidth + 40.0,
      )
      .ceilToDouble();
}

class _ExportEditorInfoDialog extends StatefulWidget {
  const _ExportEditorInfoDialog({
    required this.initialMeta,
    required this.seedColor,
    this.formatBadge,
  });

  final CallProjectMeta initialMeta;
  final Color seedColor;
  final String? formatBadge;

  @override
  State<_ExportEditorInfoDialog> createState() =>
      _ExportEditorInfoDialogState();
}

class _ExportEditorInfoDialogState extends State<_ExportEditorInfoDialog> {
  late final TextEditingController _editorNameCtrl = TextEditingController(
    text: widget.initialMeta.editorName,
  );
  late final TextEditingController _editorNoteCtrl = TextEditingController(
    text: widget.initialMeta.editorNote,
  );
  late final TextEditingController _composerCtrl = TextEditingController(
    text: widget.initialMeta.composer,
  );
  late final TextEditingController _lyricistCtrl = TextEditingController(
    text: widget.initialMeta.lyricist,
  );
  late final TextEditingController _arrangerCtrl = TextEditingController(
    text: widget.initialMeta.arranger,
  );
  late final TextEditingController _mixerCtrl = TextEditingController(
    text: widget.initialMeta.mixer,
  );
  late final TextEditingController _vocalistCtrl = TextEditingController(
    text: widget.initialMeta.vocalist.trim().isNotEmpty
        ? widget.initialMeta.vocalist
        : widget.initialMeta.artist,
  );
  late final TextEditingController _supportColorCtrl = TextEditingController(
    text: widget.initialMeta.supportColor,
  );
  late final TextEditingController _tunerCtrl = TextEditingController(
    text: widget.initialMeta.tuner,
  );
  late bool _showTuner = widget.initialMeta.showTuner;

  @override
  void dispose() {
    _editorNameCtrl.dispose();
    _editorNoteCtrl.dispose();
    _composerCtrl.dispose();
    _lyricistCtrl.dispose();
    _arrangerCtrl.dispose();
    _mixerCtrl.dispose();
    _vocalistCtrl.dispose();
    _supportColorCtrl.dispose();
    _tunerCtrl.dispose();
    super.dispose();
  }

  Widget _labeledField(
    BuildContext context,
    ColorScheme scheme, {
    required String label,
    required TextEditingController controller,
    String hintText = '',
    Widget? prefix,
    ValueChanged<String>? onChanged,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: AppTextStyle.caption2
              .of(context, emphasized: true)
              .copyWith(color: scheme.onSurfaceVariant),
        ),
        const SizedBox(height: 3),
        Row(
          children: [
            if (prefix != null) ...[prefix, const SizedBox(width: 6)],
            Expanded(
              child: TextField(
                controller: controller,
                onChanged: onChanged,
                decoration: InputDecoration(
                  hintText: hintText,
                  isDense: true,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    final formatBadge = widget.formatBadge;
    final previewColor = extractSupportColor(_supportColorCtrl.text);
    final themeHex = formatHexColor(widget.seedColor);

    return AlertDialog(
      title: '导出前确认编者与曲目署名',
      hasFields: true,
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop((
            editorName: _editorNameCtrl.text.trim(),
            editorNote: _editorNoteCtrl.text.trim(),
            composer: _composerCtrl.text.trim(),
            lyricist: _lyricistCtrl.text.trim(),
            arranger: _arrangerCtrl.text.trim(),
            mixer: _mixerCtrl.text.trim(),
            vocalist: _vocalistCtrl.text.trim(),
            supportColor: _supportColorCtrl.text.trim(),
            showTuner: _showTuner,
            tuner: _tunerCtrl.text.trim(),
          )),
          child: const Text('确认并导出'),
        ),
      ],
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 520),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (formatBadge != null && formatBadge.isNotEmpty) ...[
                Align(
                  alignment: Alignment.centerLeft,
                  child: TonalChip(
                    label: formatBadge,
                    color: scheme.primaryContainer,
                    foregroundColor: scheme.onPrimaryContainer,
                  ),
                ),
                const SizedBox(height: 6),
              ],
              Text(
                '确认后将立即同步至 Callbook 与导出文件',
                style: AppTextStyle.caption1.of(context).copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _editorNameCtrl,
                decoration: const InputDecoration(
                  hintText: '编者（你的圈名/cn）',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _editorNoteCtrl,
                maxLines: 3,
                minLines: 2,
                decoration: const InputDecoration(
                  hintText: '写给现场打 Call 同好的备注、切拍提示或寄语...',
                ),
              ),
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: scheme.outlineVariant),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '曲目署名确认',
                            style: AppTextStyle.caption1
                                .of(context, emphasized: true)
                                .copyWith(color: scheme.onSurface),
                          ),
                        ),
                        Text(
                          '添加调教',
                          style: AppTextStyle.caption2
                              .of(context)
                              .copyWith(color: scheme.onSurfaceVariant),
                        ),
                        const SizedBox(width: 6),
                        Switch(
                          value: _showTuner,
                          onChanged: (v) => setState(() => _showTuner = v),
                          semanticLabel: '添加调教',
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: _labeledField(
                            context,
                            scheme,
                            label: '作曲',
                            controller: _composerCtrl,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _labeledField(
                            context,
                            scheme,
                            label: '作词',
                            controller: _lyricistCtrl,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: _labeledField(
                            context,
                            scheme,
                            label: '编曲',
                            controller: _arrangerCtrl,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _labeledField(
                            context,
                            scheme,
                            label: '混音',
                            controller: _mixerCtrl,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    _labeledField(
                      context,
                      scheme,
                      label: '演唱',
                      controller: _vocalistCtrl,
                    ),
                    const SizedBox(height: 8),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Expanded(
                          child: _labeledField(
                            context,
                            scheme,
                            label: '应援色',
                            controller: _supportColorCtrl,
                            onChanged: (_) => setState(() {}),
                            prefix: Container(
                              width: 22,
                              height: 22,
                              decoration: BoxDecoration(
                                color: previewColor ?? const Color(0x00000000),
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: scheme.outlineVariant,
                                  width: 1.5,
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        TonalChip(
                          label: '同步主题色',
                          color: scheme.primaryContainer,
                          foregroundColor: scheme.onPrimaryContainer,
                          onPressed: () {
                            _supportColorCtrl.text = themeHex;
                            setState(() {});
                          },
                        ),
                      ],
                    ),
                    if (_showTuner) ...[
                      const SizedBox(height: 8),
                      _labeledField(
                        context,
                        scheme,
                        label: '调教',
                        controller: _tunerCtrl,
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ExportLayerChip extends StatelessWidget {
  const _ExportLayerChip({
    required this.label,
    required this.selected,
    required this.onPressed,
  });

  final String label;
  final bool selected;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    final fg = selected ? scheme.onPrimaryContainer : scheme.onSurfaceVariant;
    final bg = selected
        ? scheme.primaryContainer
        : scheme.surfaceContainerHigh;
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: PressSurface(
        fill: bg,
        shape: AppShape.full,
        foreground: fg,
        inkColor: fg,
        selected: selected,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        onPressed: onPressed,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (selected) ...[
              GlyphIcon(Glyphs.check, size: 13, color: fg),
              const SizedBox(width: 4),
            ],
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTextStyle.caption1
                  .of(context, emphasized: selected)
                  .copyWith(color: fg),
            ),
          ],
        ),
      ),
    );
  }
}


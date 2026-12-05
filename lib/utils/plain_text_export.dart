import '../models/callbook_models.dart';
import 'aligned_calls.dart';
import 'lrc_ruby_parser.dart';

String buildCallbookPlainText(CallbookExportData c) {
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
    if (meta.supportColor.trim().isNotEmpty) '应援色：${meta.supportColor.trim()}',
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
      if (gtAlert != null) 'GT 警报${gtNote.isNotEmpty ? " · $gtNote" : ""}',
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

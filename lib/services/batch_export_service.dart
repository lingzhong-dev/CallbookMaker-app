import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:archive/archive.dart';
import '../models/callbook_models.dart';
import '../utils/plain_text_export.dart';
import '../utils/xlsx_export.dart';

enum BatchExportFormat {
  json('json'),
  xlsx('xlsx'),
  plainText('txt'),
  png('png');

  const BatchExportFormat(this.extension);
  final String extension;
}

enum BatchExportOutputMode { zip, directory }

typedef BatchExportProgress = ({int total, int completed, String current});
typedef BatchExportResult = ({int completed, bool cancelled, Uint8List? zip});

class BatchExportService {
  static String clean(String name) {
    var result = name
        .trim()
        .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_')
        .replaceFirst(RegExp(r'[. ]+$'), '');
    if (result.isEmpty) result = '未命名';
    if (RegExp(
      r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)',
      caseSensitive: false,
    ).hasMatch(result)) {
      result = '_$result';
    }
    return String.fromCharCodes(result.runes.take(100));
  }

  Future<BatchExportResult> export(
    List<CallbookArchiveEntry> entries, {
    required List<CallbookFolder> folders,
    required BatchExportFormat format,
    required CancellationToken token,
    Directory? directory,
    DisplayLayers layers = const DisplayLayers(),
    bool useGoogleSans = false,
    String? editorName,
    String? editorNote,
    Future<Uint8List> Function(CallbookExportData)? renderPng,
    void Function(BatchExportProgress)? onProgress,
  }) async {
    final output = OutputMemoryStream();
    final encoder = ZipEncoder();
    if (directory == null) encoder.startEncode(output);
    final used = <String>{};
    bool occupied(String path) =>
        used.contains(path.toLowerCase()) ||
        (directory != null &&
            FileSystemEntity.typeSync(
                  '${directory.path}/$path',
                  followLinks: false,
                ) !=
                FileSystemEntityType.notFound);
    String allocate(String prefix, String name, String suffix) {
      final stem = clean(name);
      var path = '$prefix$stem$suffix';
      for (var n = 2; occupied(path); n++) {
        path = '$prefix$stem ($n)$suffix';
      }
      used.add(path.toLowerCase());
      return path;
    }

    final dirs = <String, String>{};
    int done = 0;
    for (final e in entries) {
      await Future<void>.delayed(Duration.zero);
      if (token.cancelled) break;
      onProgress?.call((
        total: entries.length,
        completed: done,
        current: e.name,
      ));
      final folder = folders.where((f) => f.id == e.folderId).firstOrNull;
      final prefix = folder == null
          ? ''
          : dirs.putIfAbsent(
              folder.id,
              () => '${allocate('', folder.name, '')}/',
            );
      final path = allocate(prefix, e.name, '.${format.extension}');
      final project = e.project.copyWith(
        meta: e.project.meta.copyWith(
          editorName: editorName,
          editorNote: editorNote,
        ),
      );
      final data = ArchiveExportData(
        project,
        e.customPresets,
        layers,
        useGoogleSans,
      );
      final bytes = switch (format) {
        BatchExportFormat.json => utf8.encode(project.toPrettyJson()),
        BatchExportFormat.xlsx => buildCallBookXlsxBytes(
          project,
          data.allPresets,
          displayLayers: layers,
        ),
        BatchExportFormat.plainText => utf8.encode(
          buildCallbookPlainText(data),
        ),
        BatchExportFormat.png =>
          await (renderPng ?? (d) => throw StateError('PNG 导出需要渲染上下文'))(data),
      };
      if (token.cancelled) break;
      if (directory == null) {
        encoder.add(ArchiveFile.bytes(path, bytes));
      } else {
        final file = File('${directory.path}/$path');
        await file.parent.create(recursive: true);
        await file.create(exclusive: true);
        try {
          await file.writeAsBytes(bytes, flush: true);
        } catch (_) {
          await file.delete();
          rethrow;
        }
      }
      done++;
      onProgress?.call((
        total: entries.length,
        completed: done,
        current: e.name,
      ));
    }
    if (directory == null) encoder.endEncode();
    return (
      completed: done,
      cancelled: token.cancelled,
      zip: directory == null && !token.cancelled ? output.getBytes() : null,
    );
  }
}

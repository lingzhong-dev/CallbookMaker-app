import '../models/callbook_models.dart';
import '../utils/lrc_ruby_parser.dart';
import '../utils/section_detector.dart';
import 'japanese_ruby_annotator.dart';
import 'lrclib_direct_client.dart';
import 'netease_direct_client.dart';
import 'qqmusic_direct_client.dart';

typedef BatchImportProgress = ({
  int total,
  int completed,
  String current,
  int success,
  int skipped,
});
typedef BatchImportFailure = ({TrackSummary track, String reason});
typedef BatchImportResult = ({
  int total,
  int completed,
  int success,
  int skipped,
  bool cancelled,
  List<BatchImportFailure> failures,
});

class BatchPlaylistImportService {
  BatchPlaylistImportService(
    this.netease,
    this.qq,
    this.lrclib,
    this.ruby, {
    required this.neteaseCookie,
    required this.qqCookie,
    required this.thresholds,
    this.preferRoma = true,
    this.filterCredits = true,
    this.interval = const Duration(milliseconds: 400),
  });
  final NeteaseDirectClient netease;
  final QqMusicDirectClient qq;
  final LrclibDirectClient lrclib;
  final JapaneseRubyAnnotator ruby;
  final String neteaseCookie, qqCookie;
  final SectionDetectThresholds thresholds;
  final bool preferRoma, filterCredits;
  final Duration interval;
  static List<TrackSummary> parseText(String text) {
    return [
      for (final line
          in text
              .split(RegExp(r'\r?\n'))
              .map((e) => e.trim())
              .where((e) => e.isNotEmpty))
        TrackSummary(
          id: line,
          platform: 'text',
          provider: 'text',
          title: line.split(' - ').first.trim(),
          artist: line.split(' - ').skip(1).join(' - ').trim(),
        ),
    ];
  }

  Future<TrackSummary> _resolve(TrackSummary t) async {
    if (t.platform != 'text') return t;
    final query = '${t.title} ${t.artist}'.trim();
    try {
      final rows = await netease.searchTracks(
        query,
        cookie: neteaseCookie,
        limit: 1,
      );
      if (rows.isNotEmpty) return rows.first;
    } catch (_) {
      /* Try the second catalog. */
    }
    final rows = await qq.searchTracks(query, limit: 1);
    if (rows.isEmpty) throw StateError('未找到曲目：$query');
    return rows.first;
  }

  Future<PlaylistSummary> preview(
    String platform,
    String input,
    CancellationToken token,
  ) async {
    if (platform == 'netease') {
      return netease.fetchPlaylistTracks(input, cookie: neteaseCookie);
    }
    if (platform == 'qqmusic') {
      return qq.fetchPlaylistTracks(input, cookie: qqCookie);
    }
    final rows = <TrackSummary>[];
    for (final t in parseText(input)) {
      if (token.cancelled) break;
      try {
        rows.add(await _resolve(t));
      } catch (_) {
        rows.add(t);
      }
    }
    return PlaylistSummary('text', '', '文本歌单', rows);
  }

  static Set<String> keys(
    String platform,
    String? id,
    String? mid,
    String title,
    String artist,
  ) => {
    if (id != null && id.isNotEmpty) '$platform:$id',
    if (mid != null && mid.isNotEmpty) 'qqmusic:$mid',
    'title:${title.trim().toLowerCase()}|${artist.trim().toLowerCase()}',
  };
  static Set<String> archiveKeys(Iterable<CallbookArchiveEntry> entries) => {
    for (final e in entries)
      ...keys(
        e.project.meta.platform,
        e.project.meta.trackId,
        e.project.meta.songmid,
        e.project.meta.title,
        e.project.meta.artist,
      ),
  };
  static Set<String> trackKeys(TrackSummary t) =>
      keys(t.platform, t.id, t.songmid, t.title, t.artist);
  Future<CallProject> buildProject(TrackSummary input, bool annotate) async {
    final t = await _resolve(input);
    TrackDetailResponse? detail;
    Object? initialError;
    try {
      detail = t.platform == 'qqmusic'
          ? await qq.fetchTrackDetail(
              t.id,
              songmid: t.songmid,
              songid: t.songid,
              mediaMid: t.mediaMid,
              cookie: qqCookie,
              fallbackSummary: t,
            )
          : await netease.fetchTrackDetail(
              t.id,
              cookie: neteaseCookie,
              fallbackSummary: t,
            );
    } catch (e) {
      initialError = e;
    }
    var lyrics = detail;
    if (lyrics == null ||
        (lyrics.lines.isEmpty && lyrics.rawLrc.trim().isEmpty)) {
      final matches = await lrclib.searchTracks(
        '${t.title} ${t.artist}'.trim(),
      );
      final candidate = matches
          .where(
            (m) =>
                m.hasSyncedLyrics &&
                m.title.toLowerCase() == t.title.toLowerCase(),
          )
          .firstOrNull;
      if (candidate == null) {
        throw StateError('${initialError ?? '缺少同步歌词'} · LRCLIB 未找到匹配');
      }
      lyrics = await lrclib.fetchTrackDetail(candidate.id);
    }
    var lines = lyrics.rawLrc.isEmpty
        ? lyrics.lines
        : parseLrcOfflineDetailed(
            lyrics.rawLrc,
            translationLrc: lyrics.translatedLrc,
            romaLrc: preferRoma ? lyrics.romaLrc : '',
            filterHeaderCredits: filterCredits,
          ).lines;
    if (lines.isEmpty) throw StateError('没有可导入的时间轴歌词');
    if (annotate) {
      lines = await ruby.annotateLines(lines, preferExistingRomaji: preferRoma);
    }
    var bpm = detail?.track.bpm ?? t.bpm;
    bpm ??= await qq.lookupOfficialBpmByMetadata(
      title: t.title,
      artist: t.artist,
      durationMs: t.durationMs,
    );
    return CallProject(
      meta: CallProjectMeta(
        title: t.title,
        artist: t.artist,
        vocalist: t.artist,
        platform: t.platform,
        trackId: t.id,
        songmid: t.songmid,
        songid: t.songid,
        mediaMid: t.mediaMid,
        sourceProvider: t.provider,
        bpm: bpm ?? 128,
        audioUrl: detail?.audioPlayability == AudioPlayability.full
            ? detail!.audioUrl
            : '',
      ),
      lines: detectAndMergeSections(
        lines,
        thresholds: thresholds,
        totalDurationMs: t.durationMs > 0 ? t.durationMs : null,
      ).lines,
    );
  }

  Future<BatchImportResult> run(
    List<TrackSummary> tracks, {
    required CancellationToken token,
    required Future<void> Function(CallProject) save,
    bool annotate = false,
    int skipped = 0,
    void Function(BatchImportProgress)? onProgress,
  }) async {
    final failures = <BatchImportFailure>[];
    final seen = <String>{};
    final total = tracks.length + skipped;
    var success = 0, completed = skipped;
    void report(String current) => onProgress?.call((
      total: total,
      completed: completed,
      current: current,
      success: success,
      skipped: skipped,
    ));
    for (var i = 0; i < tracks.length && !token.cancelled; i += 2) {
      await Future.wait(
        tracks.skip(i).take(2).map((t) async {
          final keys = trackKeys(t);
          if (keys.any(seen.contains)) {
            skipped++;
            completed++;
            report(t.title);
            return;
          }
          seen.addAll(keys);
          report(t.title);
          try {
            final project = await buildProject(t, annotate);
            if (token.cancelled) return;
            await save(project);
            success++;
          } catch (e) {
            failures.add((track: t, reason: e.toString()));
          }
          completed++;
          report(t.title);
        }),
      );
      if (i + 2 < tracks.length && !token.cancelled) {
        await Future<void>.delayed(interval);
      }
    }
    return (
      total: total,
      completed: completed,
      success: success,
      skipped: skipped,
      cancelled: token.cancelled,
      failures: failures,
    );
  }
}

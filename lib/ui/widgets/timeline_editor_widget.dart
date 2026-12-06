import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:prism_ui/icons/icons.dart';
import 'package:prism_ui/prism_ui.dart';

import '../../models/callbook_models.dart';
import '../../services/japanese_ruby_annotator.dart';
import '../../state/callbook_controller.dart';
import '../../utils/aligned_calls.dart';
import '../../utils/lrc_ruby_parser.dart';
import '../../utils/section_detector.dart';
import '../../utils/shortcut_validator.dart';
import '../theme/app_motion.dart';
import '../theme/app_tokens.dart';
import 'app_dialog.dart';
import 'call_badge_pill.dart';
import 'call_preset_dialogs.dart';
import 'callbook_glyphs.dart';
import 'continuous_auto_scroller.dart';
import 'ruby_lyric_text.dart';
import 'scroll_viewport_edges.dart';

int? _parseClockText(String raw) {
  final m = RegExp(r'^(\d{1,3}):(\d{2})(?:\.(\d{1,3}))?$').firstMatch(raw.trim());
  if (m == null) return null;
  final min = int.parse(m.group(1)!);
  final sec = int.parse(m.group(2)!);
  final msRaw = m.group(3) ?? '0';
  final ms = switch (msRaw.length) {
    1 => int.parse(msRaw) * 100,
    2 => int.parse(msRaw) * 10,
    _ => int.parse(msRaw.substring(0, 3)),
  };
  return min * 60000 + sec * 1000 + ms;
}

Color _sectionAccentColor(ColorScheme scheme, LyricLineKind kind) => switch (kind) {
  LyricLineKind.intro => scheme.tertiary,
  LyricLineKind.interlude => scheme.secondary,
  LyricLineKind.outro => scheme.tertiary,
  LyricLineKind.lyric => scheme.primary,
};

class TimelineEditorWidget extends StatefulWidget {
  const TimelineEditorWidget({
    super.key,
    required this.controller,
    this.compact = false,
    this.externalScrollController,
    this.leadingHeaders = const <Widget>[],
    this.compactHorizontalPadding = 0.0,
  });

  final CallbookController controller;
  final bool compact;
  final ScrollController? externalScrollController;
  final List<Widget> leadingHeaders;
  final double compactHorizontalPadding;

  @override
  State<TimelineEditorWidget> createState() => TimelineEditorWidgetState();
}

class TimelineEditorWidgetState extends State<TimelineEditorWidget>
    with TickerProviderStateMixin {
  static const int _maxAnimatedLineDelta = 25;

  final ScrollController _scrollController = ScrollController();
  final Map<String, GlobalKey> _lineKeys = {};
  late final EntryTransitions<String> _lineTransitions =
      EntryTransitions<String>(vsync: this, onLeft: _handleLineEntryLeft);
  late final ContinuousAutoScroller _autoScroller = ContinuousAutoScroller(
    vsync: this,
    onResumeAutoFollow: _handleResumeAutoFollow,
  );
  late List<TimelineLineItem> _displayedItems = List<TimelineLineItem>.from(
    widget.controller.timelineItems,
  );
  String? _lastActiveLineId;
  String? _lastFollowedLineId;
  late bool _lastFollowPlayback = widget.controller.followPlayback;
  late bool _lastIsPlaying = widget.controller.isPlaying;
  String? _lastLineListSignature;
  String? _pendingScrollLineId;
  String? _pendingLocateTargetId;
  int _locateAttemptCount = 0;
  bool _locateRefinementScheduled = false;
  ScrollController? _attachedScrollController;
  bool _showSectionPanel = false;
  late bool _showShortcuts = widget.controller.shortcutsVisibleNotifier.value;

  ScrollController get _effectiveScrollController =>
      widget.externalScrollController ?? _scrollController;

  void _syncScrollControllerListener() {
    final next = _effectiveScrollController;
    if (_attachedScrollController == next) return;
    _attachedScrollController?.removeListener(_onEffectiveScrollTick);
    _attachedScrollController = next;
    next.addListener(_onEffectiveScrollTick);
  }

  void _onEffectiveScrollTick() {
    final targetId = _pendingLocateTargetId;
    if (targetId == null || !mounted || _autoScroller.isManualPauseActive) {
      return;
    }
    final ctx = _lineKeys[targetId]?.currentContext;
    if (ctx == null) return;
    final computed = ContinuousAutoScroller.computeTargetOffset(
      scrollController: _effectiveScrollController,
      itemContext: ctx,
      alignment: 0.42,
    );
    if (computed == null) return;
    if (!_locateRefinementScheduled) {
      _locateRefinementScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _locateRefinementScheduled = false;
        if (!mounted || _pendingLocateTargetId != targetId) return;
        if (_autoScroller.isManualPauseActive) {
          _pendingLocateTargetId = null;
          return;
        }
        _performScrollToLine(targetId);
      });
    }
  }

  /// Forwards scroll notifications from the outer [DashboardView]
  /// [SingleChildScrollView] so manual scrolling pauses auto-follow for 3s.
  void handleOuterScrollNotification(ScrollNotification notification) {
    _autoScroller.handleScrollNotification(notification, widget.controller);
  }

  void recenterFollowTargetIfActive() {
    final c = widget.controller;
    if (!mounted ||
        !c.followPlayback ||
        c.isPracticeMode ||
        c.followPausedByScrollTop ||
        _autoScroller.isManualPauseActive) {
      return;
    }
    final targetId = c.followTargetLineId;
    if (targetId != null) {
      _lastFollowedLineId = targetId;
      _pendingScrollLineId = null;
      _scheduleScrollToLine(targetId);
    }
  }

  /// Scrolls the timeline to the current follow target line, or to the top
  /// when no target line is available.
  void jumpToFollowTargetOrTop() {
    _autoScroller.clearManualPause();
    final targetId = widget.controller.followTargetLineId;
    if (targetId != null) {
      _lastFollowedLineId = targetId;
      _pendingScrollLineId = null;
      _scheduleScrollToLine(targetId);
      return;
    }
    final sc = _effectiveScrollController;
    if (sc.hasClients) {
      _autoScroller.scrollToOffset(
        context: context,
        scrollController: sc,
        targetOffset: 0.0,
      );
    }
  }

  void _handleLineEntryLeft(String lineId) {
    if (!mounted) return;
    if (widget.controller.timelineItems.any((item) => item.line.id == lineId)) {
      return;
    }
    setState(() {
      _displayedItems = [
        for (final item in _displayedItems)
          if (item.line.id != lineId) item,
      ];
    });
  }

  void _syncDisplayedItems(List<TimelineLineItem> nextItems) {
    final prevIds = {
      for (final item in _displayedItems)
        if (!_lineTransitions.isLeaving(item.line.id)) item.line.id,
    };
    final nextIds = {for (final item in nextItems) item.line.id};
    final addedCount = nextIds.difference(prevIds).length;
    final removedCount = prevIds.difference(nextIds).length;
    if (addedCount == 0 && removedCount == 0) {
      // Preserve leaving entries while updating staying item references.
      final byId = {for (final item in nextItems) item.line.id: item};
      _displayedItems = [
        for (final item in _displayedItems) byId[item.line.id] ?? item,
      ];
      return;
    }
    if (addedCount + removedCount > _maxAnimatedLineDelta || !mounted) {
      _displayedItems = List<TimelineLineItem>.from(nextItems);
      return;
    }
    final duration = AppMotion.d(context, AppMotion.effectsDefault);
    _displayedItems = _lineTransitions.sync(
      _displayedItems,
      nextItems,
      (item) => item.line.id,
      duration,
    );
  }

  String _computeLineListSignature(List<TimelineLineItem> items) {
    if (items.isEmpty) return '';
    return '${items.length}:${items.first.line.id}:${items.last.line.id}';
  }

  /// Reports whether the active/upcoming playback line is currently visible in
  /// the viewport of [_effectiveScrollController].
  bool isFollowTargetVisible() {
    final targetId = widget.controller.followTargetLineId;
    if (targetId == null) return false;
    final ctx = _lineKeys[targetId]?.currentContext;
    if (ctx == null) return false;
    final ro = ctx.findRenderObject();
    if (ro is! RenderBox || !ro.attached || !ro.hasSize) return false;
    final sc = _effectiveScrollController;
    if (!sc.hasClients) return false;
    final position = sc.position;
    if (!position.hasContentDimensions) return false;
    final scrollContext =
        position.context.notificationContext ?? position.context.storageContext;
    final scrollBox = scrollContext.findRenderObject();
    if (scrollBox is! RenderBox || !scrollBox.attached || !scrollBox.hasSize) {
      return false;
    }
    RenderObject? cursor = ro;
    var isDescendant = false;
    while (cursor != null) {
      if (identical(cursor, scrollBox)) {
        isDescendant = true;
        break;
      }
      final pd = cursor.parentData;
      if (pd is SliverMultiBoxAdaptorParentData && pd.keptAlive) {
        return false;
      }
      cursor = cursor.parent;
    }
    if (!isDescendant) return false;
    final rawInset = widget.compact
        ? (context.getInheritedWidgetOfExactType<BottomInsetScope>()?.inset ??
              0.0)
        : 0.0;
    final bottomOcclusion = rawInset > 0 ? rawInset + 44.0 : 0.0;
    final visibleBottom = math.max(0.0, scrollBox.size.height - bottomOcclusion);
    final topLeft = ro.localToGlobal(Offset.zero, ancestor: scrollBox);
    final rect = topLeft & ro.size;
    return rect.bottom > 0 && rect.top < visibleBottom;
  }

  @override
  void initState() {
    super.initState();
    _lastActiveLineId = widget.controller.activeLineId;
    _lastFollowPlayback = widget.controller.followPlayback;
    _lastIsPlaying = widget.controller.isPlaying;
    _lastLineListSignature = _computeLineListSignature(
      widget.controller.timelineItems,
    );
    _syncScrollControllerListener();
    widget.controller.projectListenable.addListener(_handleProjectChanged);
    widget.controller.playbackSyncListenable.addListener(_handlePlaybackSync);
    widget.controller.isPlayingListenable.addListener(_handleIsPlayingChanged);
    widget.controller.jumpToCurrentLineSignal.addListener(_handleJumpToCurrent);
    widget.controller.shortcutsVisibleNotifier.addListener(
      _handleShortcutsChanged,
    );
  }

  @override
  void didUpdateWidget(covariant TimelineEditorWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncScrollControllerListener();
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.projectListenable.removeListener(
        _handleProjectChanged,
      );
      oldWidget.controller.playbackSyncListenable.removeListener(
        _handlePlaybackSync,
      );
      oldWidget.controller.isPlayingListenable.removeListener(
        _handleIsPlayingChanged,
      );
      oldWidget.controller.jumpToCurrentLineSignal.removeListener(
        _handleJumpToCurrent,
      );
      oldWidget.controller.shortcutsVisibleNotifier.removeListener(
        _handleShortcutsChanged,
      );
      _lastActiveLineId = widget.controller.activeLineId;
      _lastFollowedLineId = null;
      _lastFollowPlayback = widget.controller.followPlayback;
      _lastIsPlaying = widget.controller.isPlaying;
      _pendingLocateTargetId = null;
      _lastLineListSignature = _computeLineListSignature(
        widget.controller.timelineItems,
      );
      _displayedItems = List<TimelineLineItem>.from(
        widget.controller.timelineItems,
      );
      _showShortcuts = widget.controller.shortcutsVisibleNotifier.value;
      widget.controller.projectListenable.addListener(_handleProjectChanged);
      widget.controller.playbackSyncListenable.addListener(_handlePlaybackSync);
      widget.controller.isPlayingListenable.addListener(
        _handleIsPlayingChanged,
      );
      widget.controller.jumpToCurrentLineSignal.addListener(
        _handleJumpToCurrent,
      );
      widget.controller.shortcutsVisibleNotifier.addListener(
        _handleShortcutsChanged,
      );
    }
  }

  void _handleShortcutsChanged() {
    final next = widget.controller.shortcutsVisibleNotifier.value;
    if (next != _showShortcuts && mounted) {
      setState(() => _showShortcuts = next);
    }
  }

  void _handleIsPlayingChanged() {
    final next = widget.controller.isPlaying;
    if (next != _lastIsPlaying) {
      _lastIsPlaying = next;
      if (!next) {
        _lastFollowedLineId = null;
      }
    }
  }

  void _handleResumeAutoFollow() {
    _lastFollowedLineId = null;
    _handlePlaybackSync();
  }

  void _handleJumpToCurrent() {
    if (!mounted) return;
    _autoScroller.clearManualPause();
    final targetId = widget.controller.followTargetLineId;
    if (targetId != null) {
      _lastFollowedLineId = targetId;
      _pendingScrollLineId = null;
      _scheduleScrollToLine(targetId);
    }
  }

  void _scheduleScrollToLine(String targetId) {
    if (_pendingScrollLineId == targetId) return;
    final wasScheduled = _pendingScrollLineId != null;
    _pendingScrollLineId = targetId;
    if (!wasScheduled) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final scheduledId = _pendingScrollLineId;
        _pendingScrollLineId = null;
        if (!mounted || scheduledId == null) return;
        _performScrollToLine(scheduledId);
      });
    }
  }

  void _performScrollToLine(String targetId) {
    if (!mounted) return;
    final sc = _effectiveScrollController;
    if (!sc.hasClients || !sc.position.hasContentDimensions) return;

    final ctx = _lineKeys[targetId]?.currentContext;
    if (ctx != null) {
      final rawInset = widget.compact
          ? (context.getInheritedWidgetOfExactType<BottomInsetScope>()?.inset ??
                0.0)
          : 0.0;
      final bottomOcclusion = rawInset > 0 ? rawInset + 44.0 : 0.0;
      final ok = _autoScroller.scrollToContext(
        context: context,
        scrollController: sc,
        itemContext: ctx,
        alignment: 0.42,
        bottomOcclusion: bottomOcclusion,
      );
      if (ok) {
        _pendingLocateTargetId = null;
        _locateAttemptCount = 0;
        return;
      }
    }

    // Target item is either unmounted (off-screen) or parked in KeepAlive.
    final idx = _displayedItems.indexWhere((item) => item.line.id == targetId);
    if (idx < 0 || _displayedItems.isEmpty) {
      _pendingLocateTargetId = null;
      _locateAttemptCount = 0;
      return;
    }
    if (_pendingLocateTargetId != targetId) {
      _pendingLocateTargetId = targetId;
      _locateAttemptCount = 0;
    } else if (_autoScroller.isAnimating) {
      // Wait for the in-flight spring to bring the item into mounted range;
      // _onEffectiveScrollTick will refine as soon as it mounts.
      return;
    }
    _locateAttemptCount++;
    if (_locateAttemptCount > 12) {
      _pendingLocateTargetId = null;
      _locateAttemptCount = 0;
      return;
    }

    final pos = sc.position;
    final maxExtent = pos.maxScrollExtent;
    final viewport = pos.viewportDimension;
    int? minMountedIdx;
    int? maxMountedIdx;
    for (var i = 0; i < _displayedItems.length; i++) {
      final itemCtx = _lineKeys[_displayedItems[i].line.id]?.currentContext;
      if (itemCtx != null &&
          ContinuousAutoScroller.computeTargetOffset(
                scrollController: sc,
                itemContext: itemCtx,
                alignment: 0.0,
              ) !=
              null) {
        minMountedIdx ??= i;
        maxMountedIdx = i;
      }
    }

    double nextOffset;
    if (_locateAttemptCount == 1 ||
        minMountedIdx == null ||
        maxMountedIdx == null) {
      nextOffset = _displayedItems.length <= 1
          ? 0.0
          : (maxExtent * (idx / (_displayedItems.length - 1))).clamp(
              pos.minScrollExtent,
              maxExtent,
            );
    } else if (idx < minMountedIdx) {
      nextOffset = (pos.pixels - viewport * 0.85).clamp(
        pos.minScrollExtent,
        maxExtent,
      );
    } else if (idx > maxMountedIdx) {
      nextOffset = (pos.pixels + viewport * 0.85).clamp(
        pos.minScrollExtent,
        maxExtent,
      );
    } else {
      _pendingLocateTargetId = null;
      _locateAttemptCount = 0;
      return;
    }

    if ((nextOffset - pos.pixels).abs() > viewport * 2.5 &&
        !context.disableAnimations) {
      _autoScroller.jumpToOffset(
        scrollController: sc,
        targetOffset: nextOffset,
      );
    } else {
      _autoScroller.scrollToOffset(
        context: context,
        scrollController: sc,
        targetOffset: nextOffset,
      );
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _pendingLocateTargetId != targetId) return;
      if (_autoScroller.isManualPauseActive) {
        _pendingLocateTargetId = null;
        _locateAttemptCount = 0;
        return;
      }
      _performScrollToLine(targetId);
    });
  }

  void _handleProjectChanged() {
    final c = widget.controller;
    final items = c.timelineItems;
    _syncDisplayedItems(items);
    final nextSig = _computeLineListSignature(items);
    if (nextSig != _lastLineListSignature) {
      _lastLineListSignature = nextSig;
      _lastFollowedLineId = null;
      final validIds = {for (final item in _displayedItems) item.line.id};
      _lineKeys.removeWhere((id, _) => !validIds.contains(id));
    }

    final nextActive = c.activeLineId;
    final activeChanged = nextActive != null && nextActive != _lastActiveLineId;
    _lastActiveLineId = nextActive;

    final prevFollow = _lastFollowPlayback;
    _lastFollowPlayback = c.followPlayback;
    if (prevFollow && !c.followPlayback) {
      _lastFollowedLineId = null;
      _pendingLocateTargetId = null;
      if (!activeChanged) {
        _pendingScrollLineId = null;
        _autoScroller.cancelAnimation();
      }
    }

    if (activeChanged) {
      _autoScroller.clearManualPause();
      _scheduleScrollToLine(nextActive);
    }
    if (mounted) {
      setState(() {});
    }
  }

  void _handlePlaybackSync() {
    final c = widget.controller;
    if (!c.followPlayback ||
        c.isPracticeMode ||
        c.followPausedByScrollTop ||
        _autoScroller.isManualPauseActive) {
      return;
    }
    final targetId = c.followTargetLineId;
    if (targetId == null) return;
    if (targetId == _lastFollowedLineId &&
        _pendingScrollLineId == null &&
        _pendingLocateTargetId == null) {
      return;
    }
    _lastFollowedLineId = targetId;
    _scheduleScrollToLine(targetId);
  }

  @override
  void dispose() {
    _attachedScrollController?.removeListener(_onEffectiveScrollTick);
    _attachedScrollController = null;
    widget.controller.projectListenable.removeListener(_handleProjectChanged);
    widget.controller.playbackSyncListenable.removeListener(
      _handlePlaybackSync,
    );
    widget.controller.isPlayingListenable.removeListener(
      _handleIsPlayingChanged,
    );
    widget.controller.jumpToCurrentLineSignal.removeListener(
      _handleJumpToCurrent,
    );
    widget.controller.shortcutsVisibleNotifier.removeListener(
      _handleShortcutsChanged,
    );
    _autoScroller.dispose();
    _lineTransitions.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _openCreatePresetDialog(BuildContext context) async {
    final result = await showAppDialog<
        ({
          String label,
          String colorHex,
          CallCategory category,
          String shortcut,
        })>(
      context: context,
      builder: (ctx) => _CreatePresetDialog(
        existingPresets: widget.controller.allPresets,
      ),
    );

    if (result != null && result.label.trim().isNotEmpty) {
      widget.controller.addCustomPreset(
        label: result.label.trim(),
        colorHex: result.colorHex,
        category: result.category,
        shortcut: result.shortcut.trim(),
      );
    }
  }

  Future<void> _openEditLineDialog(
    BuildContext context,
    LyricLine line, {
    bool autofocusOriginal = false,
  }) async {
    final result = await showAppAdaptiveSheetOrDialog<
        ({
          String action,
          int startTimeMs,
          int endTimeMs,
          LyricLineKind kind,
          String original,
          String translation,
          String customShout,
        })>(
      context: context,
      dialogBuilder: (ctx) => _EditLineDialog(
        line: line,
        autofocusOriginal: autofocusOriginal,
      ),
      sheetBuilder: (sheetCtx, scrollController) => _EditLineSheet(
        line: line,
        autofocusOriginal: autofocusOriginal,
        scrollController: scrollController,
      ),
    );

    if (result == null ||
        (result.action != 'save' && result.action != 'split')) {
      return;
    }

    widget.controller.updateLineDetails(
      lineId: line.id,
      startTimeMs: result.startTimeMs,
      endTimeMs: result.endTimeMs,
      kind: result.kind,
      original: result.original,
      translation: result.translation,
      customShout: result.customShout,
    );

    if (result.action == 'split' && context.mounted) {
      final updated = widget.controller.project.lines.cast<LyricLine?>().firstWhere(
            (l) => l?.id == line.id,
            orElse: () => null,
          );
      if (updated != null &&
          !updated.kind.isSection &&
          updated.text.original.runes.length >= 2) {
        await _openSplitLineDialog(context, updated);
      }
    }
  }

  Future<void> _openSplitLineDialog(
    BuildContext context,
    LyricLine line,
  ) async {
    if (line.kind.isSection || line.text.original.runes.length < 2) {
      widget.controller.setStatus('至少需要 2 个字符的非段落歌词才能按字拆分');
      return;
    }
    final result = await showAppDialog<({List<int> splits, List<int> times})>(
      context: context,
      builder: (ctx) => _SplitLyricDialog(
        controller: widget.controller,
        line: line,
      ),
    );
    if (result == null) return;
    widget.controller.splitLineAtRunes(
      line.id,
      result.splits,
      boundaryTimesMs: result.times,
    );
  }

  Future<void> _openSplitSectionDialog(
    BuildContext context,
    LyricLine section,
  ) async {
    if (!section.kind.isSection ||
        (section.endTimeMs - section.startTimeMs) < 1000) {
      widget.controller.setStatus('该段落时长过短，无法拆分为两段');
      return;
    }
    final result = await showAppDialog<
        ({int splitTimeMs, String firstTitle, String secondTitle})>(
      context: context,
      builder: (ctx) => _SplitSectionDialog(
        controller: widget.controller,
        section: section,
      ),
    );
    if (result == null) return;
    widget.controller.splitSectionAtTime(
      section.id,
      result.splitTimeMs,
      firstTitle: result.firstTitle,
      secondTitle: result.secondTitle,
    );
  }

  Future<void> _openAddSectionDialog(
    BuildContext context, {
    LyricLineKind initialKind = LyricLineKind.interlude,
    String? afterLineId,
  }) async {
    await showAppDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: '添加前奏 / 间奏 / 尾奏',
        hasFields: true,
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
        ],
        child: _ManualSectionForm(
          controller: widget.controller,
          initialKind: initialKind,
          afterLineId: afterLineId,
          onAdded: () => Navigator.of(ctx).pop(),
        ),
      ),
    );
  }

  Future<void> _openSuffixDialog(
    BuildContext context,
    LyricLine line,
    LineCallTag tag,
    CallPreset preset,
  ) async {
    final isSingAlong = preset.id == singAlongPresetId;
    final result = await showAppDialog<({bool removed, String suffix})>(
      context: context,
      builder: (ctx) => _EditSuffixDialog(
        preset: preset,
        initialSuffix: tag.suffix ?? '',
        isSingAlong: isSingAlong,
      ),
    );
    if (result == null) return;
    if (result.removed) {
      widget.controller.toggleLineCall(line.id, tag.presetId);
      return;
    }
    if (!isSingAlong || result.suffix.trim().isNotEmpty) {
      widget.controller.setCallTagSuffix(
        line.id,
        tag.presetId,
        result.suffix,
      );
    }
  }

  Widget _buildTimelineItem(
    BuildContext context,
    int idx,
    Map<String, CallPreset> presetMap,
  ) {
    final c = widget.controller;
    final line = _displayedItems[idx].line;
    final leaving = _lineTransitions.isLeaving(line.id);
    final gtAlert = c.getAlertForLine(line.id);
    final canMergeNext = !leaving &&
        !line.kind.isSection &&
        idx + 1 < _displayedItems.length &&
        !_lineTransitions.isLeaving(_displayedItems[idx + 1].line.id) &&
        !_displayedItems[idx + 1].line.kind.isSection;
    final canSplit = !leaving &&
        !line.kind.isSection &&
        line.text.original.runes.length >= 2;
    final canSplitSection = !leaving &&
        line.kind.isSection &&
        (line.endTimeMs - line.startTimeMs) >= 1000;
    return RepaintBoundary(
      child: EntryTransition(
        key: ValueKey<String>('timeline-entry-${line.id}'),
        animation: _lineTransitions.animationOf(line.id),
        leaving: leaving,
        child: KeyedSubtree(
          key: _lineKeys.putIfAbsent(line.id, GlobalKey.new),
          child: _ReactiveTimelineLineCard(
            controller: c,
            line: line,
            presetMap: presetMap,
            gtAlert: gtAlert,
            isSelected: !leaving && c.activeLineId == line.id,
            canMergeNext: canMergeNext,
            canSplit: canSplit,
            canSplitSection: canSplitSection,
            onCreatePreset: () => _openCreatePresetDialog(context),
            onAddSectionAfter: () => _openAddSectionDialog(
              context,
              initialKind: LyricLineKind.interlude,
              afterLineId: line.id,
            ),
            onEditLine: () => _openEditLineDialog(context, line),
            onDoubleTapEdit: () => _openEditLineDialog(
              context,
              line,
              autofocusOriginal: true,
            ),
            onSplitLine: () => _openSplitLineDialog(context, line),
            onSplitSection: () => _openSplitSectionDialog(context, line),
            onOpenSuffix: (tag, preset) =>
                _openSuffixDialog(context, line, tag, preset),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final scheme = context.colorScheme;
    final items = c.timelineItems;
    final presetMap = c.presetMap;
    final activeLineHasGt =
        c.activeLineId != null && c.getAlertForLine(c.activeLineId!) != null;

    final toolbarCard = Card(
      inert: true,
      padding: const EdgeInsets.all(14),
      radius: AppTokens.radiusCard,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              final titleGroup = Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8,
                runSpacing: 6,
                children: [
                  Text(
                    c.siteText('编写工作台'),
                    style: AppTextStyle.headline
                        .of(context, emphasized: true)
                        .copyWith(color: scheme.onSurface),
                  ),
                  TonalChip(
                    label:
                        '${c.sortedLines.length} 句 · ${c.sectionStats.total} 段落 · ${c.sortedAlerts.length} GT 警报',
                    color: scheme.surfaceContainerHigh,
                    foregroundColor: scheme.onSurfaceVariant,
                  ),
                  Semantics(
                    label: '键盘快捷键说明',
                    button: true,
                    child: Tooltip(
                      message: '键盘快捷键说明（?）',
                      child: TonalChip(
                        label: '?',
                        color: _showShortcuts
                            ? scheme.primaryContainer
                            : scheme.surfaceContainerHigh,
                        foregroundColor: _showShortcuts
                            ? scheme.onPrimaryContainer
                            : scheme.onSurfaceVariant,
                        onPressed: c.toggleShortcutsPanel,
                      ),
                    ),
                  ),
                ],
              );
              final actionsGroup = Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    '跟随滚动',
                    style: AppTextStyle.caption1.of(context).copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  Switch(
                    value: c.followPlayback,
                    onChanged: c.setFollowPlayback,
                    semanticLabel: '跟随播放滚动',
                  ),
                  Text(
                    '自动跳下句',
                    style: AppTextStyle.caption1.of(context).copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  Switch(
                    value: c.autoAdvanceOnTag,
                    onChanged: c.setAutoAdvanceOnTag,
                    semanticLabel: '打标后自动跳转下一句',
                  ),
                  Tooltip(
                    message: activeLineHasGt
                        ? '取消当前行 GT 警报（G）'
                        : '插入当前行 GT 警报（G）',
                    child: TonalButton(
                      size: TonalButtonSize.compact,
                      label: activeLineHasGt
                          ? c.siteText('取消 GT 警报')
                          : c.siteText('GT 警报'),
                      onPressed:
                          items.isEmpty ? null : () => c.insertGtAlert(),
                    ),
                  ),
                  TonalButton(
                    size: TonalButtonSize.compact,
                    label: _showSectionPanel ? '收起段落' : '前/间/尾奏',
                    onPressed: () => setState(() {
                      _showSectionPanel = !_showSectionPanel;
                    }),
                  ),
                  if (c.canUndo)
                    Semantics(
                      label: '撤销 ${c.lastUndoLabel ?? ''}'.trim(),
                      button: true,
                      child: TonalButton(
                        size: TonalButtonSize.compact,
                        label: '撤销',
                        onPressed: c.undoLastTimelineEdit,
                      ),
                    ),
                  TonalButton(
                    size: TonalButtonSize.compact,
                    label: '加行',
                    onPressed: c.addEmptyLine,
                  ),
                ],
              );
              if (constraints.maxWidth < 680) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    titleGroup,
                    const SizedBox(height: 8),
                    actionsGroup,
                  ],
                );
              }
              return Row(
                children: [
                  Expanded(child: titleGroup),
                  const SizedBox(width: 8),
                  actionsGroup,
                ],
              );
            },
          ),
          if (_showSectionPanel) ...[
            const SizedBox(height: 10),
            _InlineSectionPanel(
              controller: c,
              onClose: () => setState(() => _showSectionPanel = false),
            ),
          ],
          if (_showShortcuts) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 9,
              ),
              decoration: ShapeDecoration(
                color: scheme.surfaceContainerLow,
                shape: AppShape.lg,
              ),
              child: Text(
                'Space 播放/暂停 · 1~0 切换军 Call · G 切换当前行 GT 警报 · ↑/↓ 切行 · ←/→ 跳 2s · F 现场演练 · Ctrl+Z 撤销 · Ctrl+Home 回到顶部 · ? 收起/展开',
                style: AppTextStyle.caption1.of(context).copyWith(
                  fontFamily: 'GoogleSans',
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final preset in c.allPresets)
                CallBadgePill(
                  preset: preset,
                  selected: c.activeLineId != null &&
                      c.project.lines.any(
                        (l) =>
                            l.id == c.activeLineId &&
                            l.calls.any((tag) => tag.presetId == preset.id),
                      ),
                  compact: true,
                  showShortcut: MediaQuery.sizeOf(context).width >= 600,
                  enableSparkle: true,
                  onTap: () => triggerCallPresetWithUi(
                    context: context,
                    controller: c,
                    presetId: preset.id,
                  ),
                  menuItems: preset.builtIn
                      ? null
                      : buildCustomPresetMenuItems(
                          context,
                          controller: c,
                          preset: preset,
                        ),
                ),
              ValueListenableBuilder<String?>(
                valueListenable: c.playingLineIdListenable,
                builder: (context, _, _) {
                  final quickTargetLine = c.resolveLineForQuickTag();
                  return _TailUpdraftToggleChip(
                    enabled: quickTargetLine?.tailUpdraft == true,
                    compact: true,
                    onTap: quickTargetLine == null
                        ? null
                        : () {
                            final enabled = c.toggleTailUpdraft(
                              quickTargetLine.id,
                            );
                            if (enabled && c.autoAdvanceOnTag) {
                              c.stepActiveLine(1);
                            }
                          },
                  );
                },
              ),
              TonalChip(
                label: '+ 自定义标签',
                color: scheme.primaryContainer,
                foregroundColor: scheme.onPrimaryContainer,
                onPressed: () => _openCreatePresetDialog(context),
              ),
            ],
          ),
        ],
      ),
    );

    final emptyCard = Card(
      inert: true,
      padding: const EdgeInsets.all(24),
      child: Center(
        child: Text(
          '时间轴为空，点击「导入音源 / LRC」或右上角「加行」开始制作 Call 本。',
          style: AppTextStyle.subheadline.of(context).copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      ),
    );

    final isMobileViewport = MediaQuery.sizeOf(context).width < 600;
    final cardGap = isMobileViewport ? 12.0 : 8.0;

    return LayoutBuilder(
      builder: (context, constraints) {
        final useIndependentScroll =
            !widget.compact && constraints.hasBoundedHeight;
        if (useIndependentScroll) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: math.max(180.0, constraints.maxHeight * 0.5),
                ),
                child: ScrollViewportEdges(
                  child: SingleChildScrollView(child: toolbarCard),
                ),
              ),
              const SizedBox(height: 10),
              if (_displayedItems.isEmpty)
                emptyCard
              else
                Expanded(
                  child: ScrollViewportEdges(
                    child: NotificationListener<ScrollNotification>(
                      onNotification: (notification) {
                        _autoScroller.handleScrollNotification(notification, c);
                        return false;
                      },
                      child: ListView.separated(
                        controller: _effectiveScrollController,
                        scrollCacheExtent: const ScrollCacheExtent.pixels(600),
                        physics: const ClampingScrollPhysics(),
                        padding: EdgeInsets.only(
                          bottom: BottomInsetScope.of(context) + 72,
                        ),
                        itemCount: _displayedItems.length,
                        separatorBuilder: (_, _) => SizedBox(height: cardGap),
                        itemBuilder: (context, idx) =>
                            _buildTimelineItem(context, idx, presetMap),
                      ),
                    ),
                  ),
                ),
            ],
          );
        }

        if (widget.compact && constraints.hasBoundedHeight) {
          final hPad = widget.compactHorizontalPadding;
          final bottomInset = BottomInsetScope.of(context);
          return NotificationListener<ScrollNotification>(
            onNotification: (notification) {
              _autoScroller.handleScrollNotification(notification, c);
              return false;
            },
            child: CustomScrollView(
              controller: _effectiveScrollController,
              scrollCacheExtent: const ScrollCacheExtent.pixels(600),
              physics: const ClampingScrollPhysics(),
              slivers: [
                for (var i = 0; i < widget.leadingHeaders.length; i++)
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(
                      hPad,
                      i == 0 ? 4 : 0,
                      hPad,
                      12,
                    ),
                    sliver: SliverToBoxAdapter(
                      child: RepaintBoundary(child: widget.leadingHeaders[i]),
                    ),
                  ),
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(
                    hPad,
                    widget.leadingHeaders.isEmpty ? 4 : 0,
                    hPad,
                    isMobileViewport ? 12 : 10,
                  ),
                  sliver: SliverToBoxAdapter(child: toolbarCard),
                ),
                if (_displayedItems.isEmpty)
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(
                      hPad,
                      0,
                      hPad,
                      20 + bottomInset,
                    ),
                    sliver: SliverToBoxAdapter(child: emptyCard),
                  )
                else
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(
                      hPad,
                      0,
                      hPad,
                      20 + bottomInset,
                    ),
                    sliver: SliverList.separated(
                      itemCount: _displayedItems.length,
                      separatorBuilder: (_, _) => SizedBox(height: cardGap),
                      itemBuilder: (context, idx) =>
                          _buildTimelineItem(context, idx, presetMap),
                    ),
                  ),
              ],
            ),
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final header in widget.leadingHeaders) ...[
              header,
              const SizedBox(height: 12),
            ],
            toolbarCard,
            SizedBox(height: isMobileViewport ? 12 : 10),
            if (_displayedItems.isEmpty)
              emptyCard
            else
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var idx = 0; idx < _displayedItems.length; idx++) ...[
                    if (idx > 0) SizedBox(height: cardGap),
                    _buildTimelineItem(context, idx, presetMap),
                  ],
                ],
              ),
          ],
        );
      },
    );
  }
}

class _ReactiveTimelineLineCard extends StatefulWidget {
  const _ReactiveTimelineLineCard({
    required this.controller,
    required this.line,
    required this.presetMap,
    required this.gtAlert,
    required this.isSelected,
    required this.canMergeNext,
    required this.canSplit,
    required this.canSplitSection,
    required this.onCreatePreset,
    required this.onAddSectionAfter,
    required this.onEditLine,
    required this.onDoubleTapEdit,
    required this.onSplitLine,
    required this.onSplitSection,
    required this.onOpenSuffix,
  });

  final CallbookController controller;
  final LyricLine line;
  final Map<String, CallPreset> presetMap;
  final GtAlert? gtAlert;
  final bool isSelected;
  final bool canMergeNext;
  final bool canSplit;
  final bool canSplitSection;
  final VoidCallback onCreatePreset;
  final VoidCallback onAddSectionAfter;
  final VoidCallback onEditLine;
  final VoidCallback onDoubleTapEdit;
  final VoidCallback onSplitLine;
  final VoidCallback onSplitSection;
  final void Function(LineCallTag tag, CallPreset preset) onOpenSuffix;

  @override
  State<_ReactiveTimelineLineCard> createState() =>
      _ReactiveTimelineLineCardState();
}

class _ReactiveTimelineLineCardState extends State<_ReactiveTimelineLineCard>
    with TickerProviderStateMixin, AutomaticKeepAliveClientMixin {
  late bool _isPlaying;
  late bool _isUpcoming;
  late bool _isPlaybackActive;
  Timer? _doubleTapTimer;
  int _lastGtFlashSeq = 0;

  late final AnimationController _gtFlashCtrl = AnimationController(
    vsync: this,
    duration: AppMotion.gtFlashDuration,
  );
  late final EntryTransitions<String> _tagTransitions =
      EntryTransitions<String>(vsync: this, onLeft: _handleTagEntryLeft);
  late List<LineCallTag> _displayedTags = List<LineCallTag>.from(
    widget.line.calls,
  );

  @override
  bool get wantKeepAlive => widget.isSelected;

  @override
  void initState() {
    super.initState();
    _isPlaying = widget.controller.playingLineId == widget.line.id;
    _isUpcoming = widget.controller.upcomingLineId == widget.line.id;
    _isPlaybackActive = widget.controller.isPlaying;
    _lastGtFlashSeq = widget.controller.gtFlashListenable.value?.seq ?? 0;
    widget.controller.playingLineIdListenable.addListener(_onPlaybackChanged);
    widget.controller.upcomingLineIdListenable.addListener(_onPlaybackChanged);
    widget.controller.isPlayingListenable.addListener(_onPlaybackChanged);
    widget.controller.gtFlashListenable.addListener(_onGtFlashEvent);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _gtFlashCtrl.duration = AppMotion.d(context, AppMotion.gtFlashDuration);
    if (context.disableAnimations && _gtFlashCtrl.isAnimating) {
      _gtFlashCtrl.stop();
      _gtFlashCtrl.value = 0.0;
    }
  }

  void _handleTagEntryLeft(String presetId) {
    if (!mounted) return;
    if (widget.line.calls.any((t) => t.presetId == presetId)) return;
    setState(() {
      _displayedTags = [
        for (final t in _displayedTags)
          if (t.presetId != presetId) t,
      ];
    });
  }

  void _onGtFlashEvent() {
    if (!mounted) return;
    final event = widget.controller.gtFlashListenable.value;
    if (event == null ||
        event.seq == _lastGtFlashSeq ||
        event.lineId != widget.line.id) {
      return;
    }
    _lastGtFlashSeq = event.seq;
    if (context.disableAnimations) return;
    _gtFlashCtrl.duration = AppMotion.d(context, AppMotion.gtFlashDuration);
    if (event.reverse) {
      _gtFlashCtrl.reverse(from: 1.0);
    } else {
      _gtFlashCtrl.forward(from: 0.0);
    }
  }

  @override
  void didUpdateWidget(covariant _ReactiveTimelineLineCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isSelected != widget.isSelected) {
      updateKeepAlive();
    }
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.playingLineIdListenable
          .removeListener(_onPlaybackChanged);
      oldWidget.controller.upcomingLineIdListenable
          .removeListener(_onPlaybackChanged);
      oldWidget.controller.isPlayingListenable.removeListener(
        _onPlaybackChanged,
      );
      oldWidget.controller.gtFlashListenable.removeListener(_onGtFlashEvent);
      widget.controller.playingLineIdListenable.addListener(_onPlaybackChanged);
      widget.controller.upcomingLineIdListenable.addListener(
        _onPlaybackChanged,
      );
      widget.controller.isPlayingListenable.addListener(_onPlaybackChanged);
      widget.controller.gtFlashListenable.addListener(_onGtFlashEvent);
    }
    if (oldWidget.line.id != widget.line.id) {
      _doubleTapTimer?.cancel();
      _doubleTapTimer = null;
      _displayedTags = List<LineCallTag>.from(widget.line.calls);
    } else if (!identical(oldWidget.line.calls, widget.line.calls)) {
      _displayedTags = _tagTransitions.sync(
        _displayedTags,
        widget.line.calls,
        (tag) => tag.presetId,
        AppMotion.d(context, AppMotion.effectsDefault),
      );
    }
    _isPlaying = widget.controller.playingLineId == widget.line.id;
    _isUpcoming = widget.controller.upcomingLineId == widget.line.id;
    _isPlaybackActive = widget.controller.isPlaying;
  }

  void _onPlaybackChanged() {
    final nextPlaying = widget.controller.playingLineId == widget.line.id;
    final nextUpcoming = widget.controller.upcomingLineId == widget.line.id;
    final nextPlaybackActive = widget.controller.isPlaying;
    if (nextPlaying != _isPlaying ||
        nextUpcoming != _isUpcoming ||
        nextPlaybackActive != _isPlaybackActive) {
      setState(() {
        _isPlaying = nextPlaying;
        _isUpcoming = nextUpcoming;
        _isPlaybackActive = nextPlaybackActive;
      });
    }
  }

  void _handleCardTap() {
    final isDoubleTap = _doubleTapTimer?.isActive ?? false;
    _doubleTapTimer?.cancel();
    if (isDoubleTap) {
      _doubleTapTimer = null;
    } else {
      _doubleTapTimer = Timer(const Duration(milliseconds: 350), () {
        _doubleTapTimer = null;
      });
    }
    widget.controller.selectLine(widget.line.id, seekToLine: true);
    if (isDoubleTap) {
      widget.onDoubleTapEdit();
    }
  }

  @override
  void dispose() {
    _doubleTapTimer?.cancel();
    widget.controller.playingLineIdListenable
        .removeListener(_onPlaybackChanged);
    widget.controller.upcomingLineIdListenable
        .removeListener(_onPlaybackChanged);
    widget.controller.isPlayingListenable.removeListener(_onPlaybackChanged);
    widget.controller.gtFlashListenable.removeListener(_onGtFlashEvent);
    _tagTransitions.dispose();
    _gtFlashCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final c = widget.controller;
    final line = widget.line;
    final presetMap = widget.presetMap;
    final gtAlert = widget.gtAlert;
    final isSelected = widget.isSelected;
    final isPlaying = _isPlaying;
    final isUpcoming = _isUpcoming && !isPlaying;

    final scheme = context.colorScheme;
    final isMobile = MediaQuery.sizeOf(context).width < 600;
    final highlighted = isPlaying || isSelected || isUpcoming;
    final isSection = line.kind.isSection;
    final sectionAccent = _sectionAccentColor(scheme, line.kind);
    final unalignedShout = isSection
        ? line.customShout.trim()
        : getUnalignedCustomShout(line);

    Widget buildActionChip({
      required String label,
      required Color color,
      required Color foregroundColor,
      required VoidCallback onPressed,
    }) {
      if (!isMobile) {
        return TonalChip(
          label: label,
          color: color,
          foregroundColor: foregroundColor,
          onPressed: onPressed,
        );
      }
      return PressSurface(
        fill: color,
        shape: AppShape.sm,
        foreground: foregroundColor,
        inkColor: foregroundColor,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        onPressed: onPressed,
        child: Text(
          label,
          softWrap: false,
          maxLines: 1,
          overflow: TextOverflow.visible,
          style: AppTextStyle.caption1
              .of(context, emphasized: true)
              .copyWith(color: foregroundColor, height: 1.15),
        ),
      );
    }

    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        LayoutBuilder(
          builder: (context, headerConstraints) {
            final metaChips = Wrap(
              spacing: isMobile ? 8 : 6,
              runSpacing: isMobile ? 8 : 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                TonalChip(
                  label: formatMsToClock(line.startTimeMs),
                  color: gtAlert != null
                      ? scheme.warningContainer
                      : (isSection
                            ? sectionAccent.withValues(alpha: 0.16)
                            : scheme.primaryContainer),
                  foregroundColor: gtAlert != null
                      ? scheme.onWarningContainer
                      : (isSection
                            ? sectionAccent
                            : scheme.onPrimaryContainer),
                  onPressed: () => c.seek(line.startTimeMs),
                ),
                if (isSection)
                  TonalChip(
                    label:
                        '${line.kind.zhLabel} · ${formatGapSec(math.max(0, line.endTimeMs - line.startTimeMs))}',
                    color: sectionAccent.withValues(alpha: 0.14),
                    foregroundColor: sectionAccent,
                  ),
                if (gtAlert != null)
                  TonalChip(
                    label: 'GT 警报',
                    color: scheme.warning,
                    foregroundColor: const Color(0xFF000000),
                  ),
                if (isPlaying && _isPlaybackActive)
                  TonalChip(
                    label: 'PLAYING',
                    color: scheme.primary,
                    foregroundColor: scheme.onPrimary,
                  )
                else if (isPlaying)
                  TonalChip(
                    label: c.siteText('当前句 · 已暂停'),
                    color: scheme.primaryContainer,
                    foregroundColor: scheme.onPrimaryContainer,
                  )
                else if (isUpcoming)
                  TonalChip(
                    label: c.siteText('即将演唱'),
                    color: scheme.secondaryContainer,
                    foregroundColor: scheme.onSecondaryContainer,
                  ),
              ],
            );

            final List<Widget> actionChildren;
            if (isMobile) {
              final overflowItems = <PopupMenuItem>[
                if (widget.canMergeNext)
                  PopupMenuItem(
                    label: '合并下句',
                    onPressed: () => c.mergeWithNextLine(line.id),
                  ),
                if (widget.canSplit || widget.canSplitSection)
                  PopupMenuItem(
                    label: '拆分',
                    glyph: CallbookGlyphs.split,
                    onPressed: widget.canSplitSection
                        ? widget.onSplitSection
                        : widget.onSplitLine,
                  ),
                if (line.kind != LyricLineKind.outro)
                  PopupMenuItem(
                    label: '+间奏',
                    onPressed: widget.onAddSectionAfter,
                  ),
                PopupMenuItem(
                  label: '删除此行',
                  glyph: CallbookGlyphs.trash,
                  danger: true,
                  section: const PopupMenuSection(),
                  onPressed: () => c.deleteLine(line.id),
                ),
              ];
              actionChildren = [
                _TailUpdraftToggleChip(
                  enabled: line.tailUpdraft,
                  compact: false,
                  shortLabel: true,
                  onTap: () {
                    final enabled = c.toggleTailUpdraft(line.id);
                    if (enabled && c.autoAdvanceOnTag) {
                      c.stepActiveLine(1);
                    }
                  },
                ),
                buildActionChip(
                  label: gtAlert != null ? c.siteText('取消 GT') : 'GT',
                  color: gtAlert != null
                      ? scheme.warning
                      : scheme.warningContainer,
                  foregroundColor: gtAlert != null
                      ? const Color(0xFF000000)
                      : scheme.onWarningContainer,
                  onPressed: () => c.toggleLineGtAlert(lineId: line.id),
                ),
                buildActionChip(
                  label: '校时',
                  color: scheme.surfaceContainerHigh,
                  foregroundColor: scheme.onSurface,
                  onPressed: () => c.snapLineToCurrentTime(line.id),
                ),
                buildActionChip(
                  label: '编辑',
                  color: scheme.surfaceContainerHigh,
                  foregroundColor: scheme.onSurface,
                  onPressed: widget.onEditLine,
                ),
                PopupAnchor(
                  placement: PopupPlacement.overAnchorEnd,
                  targetBuilder: (open) => Semantics(
                    container: true,
                    excludeSemantics: true,
                    button: true,
                    label: '更多操作',
                    child: Tooltip(
                      message: '更多操作',
                      child: PressSurface(
                        key: ValueKey('line-more-actions-${line.id}'),
                        fill: scheme.surfaceContainerHigh,
                        shape: AppShape.sm,
                        foreground: scheme.onSurface,
                        inkColor: scheme.onSurface,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 6,
                        ),
                        onPressed: open,
                        child: GlyphIcon(
                          CallbookGlyphs.moreHoriz,
                          size: 16,
                          color: scheme.onSurface,
                        ),
                      ),
                    ),
                  ),
                  popupBuilder: (context) => PopupMenu(items: overflowItems),
                ),
              ];
            } else {
              actionChildren = [
                _TailUpdraftToggleChip(
                  enabled: line.tailUpdraft,
                  compact: true,
                  onTap: () {
                    final enabled = c.toggleTailUpdraft(line.id);
                    if (enabled && c.autoAdvanceOnTag) {
                      c.stepActiveLine(1);
                    }
                  },
                ),
                buildActionChip(
                  label: gtAlert != null ? c.siteText('取消 GT') : 'GT',
                  color: gtAlert != null
                      ? scheme.warning
                      : scheme.warningContainer,
                  foregroundColor: gtAlert != null
                      ? const Color(0xFF000000)
                      : scheme.onWarningContainer,
                  onPressed: () => c.toggleLineGtAlert(lineId: line.id),
                ),
                buildActionChip(
                  label: '校时',
                  color: scheme.surfaceContainerHigh,
                  foregroundColor: scheme.onSurface,
                  onPressed: () => c.snapLineToCurrentTime(line.id),
                ),
                if (widget.canMergeNext)
                  buildActionChip(
                    label: '合并下句',
                    color: scheme.surfaceContainerHigh,
                    foregroundColor: scheme.onSurface,
                    onPressed: () => c.mergeWithNextLine(line.id),
                  ),
                if (isSelected && (widget.canSplit || widget.canSplitSection))
                  buildActionChip(
                    label: '拆分',
                    color: scheme.primaryContainer,
                    foregroundColor: scheme.onPrimaryContainer,
                    onPressed: widget.canSplitSection
                        ? widget.onSplitSection
                        : widget.onSplitLine,
                  ),
                if (isSelected && line.kind != LyricLineKind.outro)
                  buildActionChip(
                    label: '+间奏',
                    color: scheme.primaryContainer,
                    foregroundColor: scheme.onPrimaryContainer,
                    onPressed: widget.onAddSectionAfter,
                  ),
                buildActionChip(
                  label: '编辑',
                  color: scheme.surfaceContainerHigh,
                  foregroundColor: scheme.onSurface,
                  onPressed: widget.onEditLine,
                ),
                Semantics(
                  container: true,
                  excludeSemantics: true,
                  button: true,
                  label: '删除歌词行',
                  child: Tooltip(
                    message: '删除此行',
                    child: PressSurface(
                      fill: const Color(0x00000000),
                      shape: AppShape.full,
                      inkColor: scheme.error,
                      padding: const EdgeInsets.all(4),
                      onPressed: () => c.deleteLine(line.id),
                      child: GlyphIcon(
                        CallbookGlyphs.trash,
                        size: 16,
                        color: scheme.error,
                      ),
                    ),
                  ),
                ),
              ];
            }

            final actionChips = Wrap(
              spacing: isMobile ? 8 : 6,
              runSpacing: isMobile ? 8 : 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              alignment: isMobile ? WrapAlignment.start : WrapAlignment.end,
              children: actionChildren,
            );
            if (headerConstraints.maxWidth < 560) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  metaChips,
                  SizedBox(height: isMobile ? 10 : 6),
                  actionChips,
                ],
              );
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: headerConstraints.maxWidth * 0.42,
                  ),
                  child: metaChips,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Align(
                    alignment: Alignment.topRight,
                    child: actionChips,
                  ),
                ),
              ],
            );
          },
        ),
        if (_displayedTags.isNotEmpty || unalignedShout.isNotEmpty || isSelected) ...[
          SizedBox(height: isMobile ? 10 : 8),
          Wrap(
            spacing: isMobile ? 8 : 6,
            runSpacing: isMobile ? 8 : 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final tag in _displayedTags)
                if (presetMap[tag.presetId] case final preset?)
                  _InlineTagEntryTransition(
                    key: ValueKey<String>('tag-entry-${tag.presetId}'),
                    animation: _tagTransitions.animationOf(tag.presetId),
                    leaving: _tagTransitions.isLeaving(tag.presetId),
                    child: CallBadgePill(
                      preset: preset,
                      suffix: tag.suffix,
                      compact: true,
                      onTap: () => widget.onOpenSuffix(tag, preset),
                      menuItems: preset.builtIn
                          ? null
                          : buildCustomPresetMenuItems(
                              context,
                              controller: c,
                              preset: preset,
                            ),
                    ),
                  ),
              if (unalignedShout.isNotEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 9,
                    vertical: 4,
                  ),
                  decoration: ShapeDecoration(
                    color: scheme.tertiaryContainer,
                    shape: AppShape.full,
                  ),
                  child: Text(
                    unalignedShout,
                    softWrap: false,
                    maxLines: 1,
                    overflow: TextOverflow.visible,
                    style: AppTextStyle.caption1
                        .of(context, emphasized: true)
                        .copyWith(color: scheme.onTertiaryContainer),
                  ),
                ),
              if (line.calls.isEmpty && isSelected)
                Text(
                  isMobile
                      ? '使用底部「速标栏」添加 Call 法'
                      : '轻触下方胶囊直接添加 Call 法',
                  style: AppTextStyle.caption2.of(context).copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
            ],
          ),
        ],
        SizedBox(height: isMobile ? 10 : 8),
        Builder(
          builder: (context) {
            final inlineRomaji = !isSection &&
                RubyLyricText.willRenderInlineRomaji(
                  original: line.text.original,
                  rubyHtml: line.text.ruby,
                  lineRomaji: line.text.romaji,
                  showRomaji: c.displayLayers.showRomaji,
                  alignedCalls: line.alignedCalls,
                  customShout: line.customShout,
                );
            final romajiStyle = AppTextStyle.caption1.of(context).copyWith(
              fontFamily: 'GoogleSans',
              color: scheme.primary,
            );
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    RubyLyricText(
                      original: line.text.original,
                      rubyHtml: line.text.ruby,
                      showRuby: c.displayLayers.showRuby,
                      lineRomaji: line.text.romaji,
                      showRomaji: !isSection && c.displayLayers.showRomaji,
                      romajiStyle: romajiStyle,
                      alignedRomajiHighlightColor: scheme.tertiary,
                      alignedCalls: isSection ? const [] : line.alignedCalls,
                      customShout: isSection ? '' : line.customShout,
                      pillBackground: scheme.tertiaryContainer,
                      pillForeground: scheme.onTertiaryContainer,
                      pillBorderColor: scheme.outlineVariant,
                      underlineColor: const Color(0x886366F1),
                      baseStyle: AppTextStyle.body
                          .of(context, emphasized: true)
                          .copyWith(color: scheme.onSurface, fontSize: 17),
                    ),
                    if (line.tailUpdraft) const _TailUpdraftTagBadge(),
                  ],
                ),
                if (!inlineRomaji &&
                    c.displayLayers.showRomaji &&
                    line.text.romaji != null &&
                    line.text.romaji!.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(
                    line.text.romaji!,
                    style: romajiStyle,
                  ),
                ],
              ],
            );
          },
        ),
        if (c.displayLayers.showTranslation &&
            line.text.translation != null &&
            line.text.translation!.isNotEmpty) ...[
          const SizedBox(height: 3),
          Text(
            line.text.translation!,
            style: AppTextStyle.subheadline.of(context).copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
        if (isSelected) ...[
          SizedBox(height: isMobile ? 12 : 10),
          Container(
            height: 1,
            color: scheme.outlineVariant.withValues(alpha: 0.45),
          ),
          if (!isMobile) ...[
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'Call 法速选',
                  style: AppTextStyle.caption1
                      .of(context, emphasized: true)
                      .copyWith(color: scheme.primary),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    '轻触胶囊添加 / 取消',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.end,
                    style: AppTextStyle.caption2
                        .of(context)
                        .copyWith(color: scheme.onSurfaceVariant),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            SizedBox(
              height: 32,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  for (final preset in c.allPresets) ...[
                    CallBadgePill(
                      preset: preset,
                      selected: line.calls.any((t) => t.presetId == preset.id),
                      compact: true,
                      showShortcut: false,
                      enableSparkle: true,
                      onTap: () => triggerCallPresetWithUi(
                        context: context,
                        controller: c,
                        presetId: preset.id,
                        lineId: line.id,
                      ),
                      menuItems: preset.builtIn
                          ? null
                          : buildCustomPresetMenuItems(
                              context,
                              controller: c,
                              preset: preset,
                            ),
                    ),
                    const SizedBox(width: 6),
                  ],
                  _TailUpdraftToggleChip(
                    enabled: line.tailUpdraft,
                    compact: true,
                    onTap: () {
                      final enabled = c.toggleTailUpdraft(line.id);
                      if (enabled && c.autoAdvanceOnTag) {
                        c.stepActiveLine(1);
                      }
                    },
                  ),
                  const SizedBox(width: 6),
                  TonalChip(
                    label: '+ 自定义',
                    color: scheme.surfaceContainerHigh,
                    foregroundColor: scheme.onSurfaceVariant,
                    onPressed: widget.onCreatePreset,
                  ),
                ],
              ),
            ),
          ],
          SizedBox(height: isMobile ? 12 : 10),
          _InlineCustomShoutField(
            key: ValueKey('custom-shout-${line.id}'),
            initialValue: line.customShout,
            onChanged: (v) => c.updateLineDetails(
              lineId: line.id,
              customShout: v,
            ),
          ),
          if (!isSection && line.text.original.isNotEmpty) ...[
            SizedBox(height: isMobile ? 10 : 8),
            _InlineAlignedCallsBar(
              line: line,
              controller: c,
            ),
          ],
        ],
        if (gtAlert != null) ...[
          const SizedBox(height: 10),
          _InlineGtEditor(
            key: ValueKey('gt-editor-${line.id}-${gtAlert.id}'),
            lineId: line.id,
            alert: gtAlert,
            controller: c,
          ),
        ],
      ],
    );

    Widget wrapGtFlash(Widget card) {
      return AnimatedBuilder(
        animation: _gtFlashCtrl,
        builder: (context, child) {
          final v = _gtFlashCtrl.value;
          if (v <= 0.0 || v >= 1.0) {
            return child!;
          }
          // Smooth bell flash peaking at ~0.58 alpha over ~400ms (and plays
          // identically in reverse when cancelling/undoing GT).
          final flashAlpha = math.sin(v * math.pi) * 0.58;
          return Stack(
            children: [
              child!,
              Positioned.fill(
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: ShapeDecoration(
                      color: scheme.warningContainer.withValues(
                        alpha: flashAlpha,
                      ),
                      shape: AppShape.all(AppTokens.radiusSection),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
        child: card,
      );
    }

    final cardPadding = EdgeInsets.all(isMobile ? 16 : 14);

    if (gtAlert != null) {
      return wrapGtFlash(
        Semantics(
          selected: highlighted,
          label: line.text.original.isNotEmpty
              ? '歌词行：${line.text.original}'
              : '空白歌词行',
          child: PressSurface(
            fill: Color.alphaBlend(
              scheme.warningContainer.withValues(
                alpha: highlighted ? 0.46 : 0.34,
              ),
              scheme.surfaceContainerLow,
            ),
            shape: AppShape.all(AppTokens.radiusSection),
            side: BorderSide(
              color: scheme.warning,
              width: highlighted ? 1.8 : 1.4,
            ),
            padding: cardPadding,
            tapTarget: AppTokens.minTapTargetSize,
            selected: highlighted,
            onPressed: _handleCardTap,
            child: body,
          ),
        ),
      );
    }

    return wrapGtFlash(
      Card(
        isSelected: highlighted,
        radius: AppTokens.radiusSection,
        padding: cardPadding,
        shape: RoundedSuperellipseBorder(
          borderRadius: AppTokens.radiusSectionBorder,
          side: highlighted
              ? BorderSide(
                  color: isSection ? sectionAccent : scheme.primary,
                  width: isPlaying ? 2.0 : 1.4,
                )
              : (isSection
                    ? BorderSide(
                        color: sectionAccent.withValues(alpha: 0.42),
                        width: 1.2,
                      )
                    : (scheme.brightness == Brightness.light
                          ? BorderSide(
                              color: scheme.outlineVariant.withValues(
                                alpha: 0.45,
                              ),
                              width: 1.0,
                            )
                          : BorderSide.none)),
        ),
        onPressed: _handleCardTap,
        child: body,
      ),
    );
  }
}

class _InlineCustomShoutField extends StatefulWidget {
  const _InlineCustomShoutField({
    super.key,
    required this.initialValue,
    required this.onChanged,
  });

  final String initialValue;
  final ValueChanged<String> onChanged;

  @override
  State<_InlineCustomShoutField> createState() =>
      _InlineCustomShoutFieldState();
}

class _InlineCustomShoutFieldState extends State<_InlineCustomShoutField> {
  late final TextEditingController _ctrl = TextEditingController(
    text: widget.initialValue,
  );
  final FocusNode _focus = FocusNode();

  @override
  void didUpdateWidget(covariant _InlineCustomShoutField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_focus.hasFocus && _ctrl.text != widget.initialValue) {
      _ctrl.text = widget.initialValue;
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    return Container(
      padding: const EdgeInsets.only(top: 8),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.45)),
        ),
      ),
      child: Row(
        children: [
          Text(
            '喊声 / 口上',
            style: AppTextStyle.caption1
                .of(context, emphasized: true)
                .copyWith(color: scheme.tertiary),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: TextField(
              controller: _ctrl,
              focusNode: _focus,
              style: AppTextStyle.caption1
                  .of(context, emphasized: true)
                  .copyWith(color: scheme.onSurface),
              decoration: const InputDecoration.collapsed(
                hintText: '输入自定义 Mix / 口上...',
              ),
              onChanged: widget.onChanged,
            ),
          ),
        ],
      ),
    );
  }
}

class _InlineGtEditor extends StatefulWidget {
  const _InlineGtEditor({
    super.key,
    required this.lineId,
    required this.alert,
    required this.controller,
  });

  final String lineId;
  final GtAlert alert;
  final CallbookController controller;

  @override
  State<_InlineGtEditor> createState() => _InlineGtEditorState();
}

class _InlineGtEditorState extends State<_InlineGtEditor> {
  late final TextEditingController _noteCtrl = TextEditingController(
    text: widget.alert.note,
  );
  final FocusNode _noteFocus = FocusNode();

  @override
  void didUpdateWidget(covariant _InlineGtEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_noteFocus.hasFocus && _noteCtrl.text != widget.alert.note) {
      _noteCtrl.text = widget.alert.note;
    }
  }

  @override
  void dispose() {
    _noteCtrl.dispose();
    _noteFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: ShapeDecoration(
        color: scheme.surface.withValues(alpha: 0.72),
        shape: AppShape.lg,
      ),
      child: FilledInputTheme(
        borderRadius: AppRadius.md,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 10,
          vertical: 8,
        ),
        fillColor: scheme.surfaceContainerHigh,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'GT 警报备注',
              style: AppTextStyle.caption1
                  .of(context, emphasized: true)
                  .copyWith(color: scheme.onWarningContainer),
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _noteCtrl,
              focusNode: _noteFocus,
              decoration: const InputDecoration(
                hintText: '可选备注（如：吉他进场，准备衔接下一段 Call）',
              ),
              onChanged: (v) => widget.controller.updateLineGtAlert(
                widget.lineId,
                note: v,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _InlineSectionPanel extends StatelessWidget {
  const _InlineSectionPanel({
    required this.controller,
    required this.onClose,
  });

  final CallbookController controller;
  final VoidCallback onClose;

  Widget _thresholdStepper(
    BuildContext context, {
    required String label,
    required int valueMs,
    required void Function(int nextMs) onChanged,
  }) {
    final scheme = context.colorScheme;
    final sec = (valueMs / 1000).round();
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: AppTextStyle.caption1.of(context, emphasized: true).copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 6),
          TonalChip(
            label: '-',
            color: scheme.surfaceContainerHigh,
            foregroundColor: scheme.onSurface,
            onPressed: sec > 2 ? () => onChanged((sec - 1) * 1000) : null,
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Text(
              '≥ ${sec}s',
              style: AppTextStyle.caption1.of(context, emphasized: true).copyWith(
                color: scheme.onSurface,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          TonalChip(
            label: '+',
            color: scheme.surfaceContainerHigh,
            foregroundColor: scheme.onSurface,
            onPressed: sec < 60 ? () => onChanged((sec + 1) * 1000) : null,
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    final t = controller.sectionThresholds;
    final stats = controller.sectionStats;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: scheme.primary.withValues(alpha: 0.25),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      '段落识别与手动插入',
                      style: AppTextStyle.subheadline
                          .of(context, emphasized: true)
                          .copyWith(color: scheme.onSurface),
                    ),
                    TonalChip(
                      label:
                          '当前 前奏 ${stats.intro} / 间奏 ${stats.interlude} / 尾奏 ${stats.outro}',
                      color: scheme.primaryContainer,
                      foregroundColor: scheme.onPrimaryContainer,
                    ),
                  ],
                ),
              ),
              TonalChip(
                label: '收起',
                color: scheme.surfaceContainerHigh,
                foregroundColor: scheme.onSurfaceVariant,
                onPressed: onClose,
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _thresholdStepper(
                context,
                label: '前奏空档',
                valueMs: t.introThresholdMs,
                onChanged: (ms) => controller.setSectionThresholds(
                  t.copyWith(introThresholdMs: ms),
                ),
              ),
              _thresholdStepper(
                context,
                label: '间奏间隔',
                valueMs: t.interludeThresholdMs,
                onChanged: (ms) => controller.setSectionThresholds(
                  t.copyWith(interludeThresholdMs: ms),
                ),
              ),
              _thresholdStepper(
                context,
                label: '尾奏空档',
                valueMs: t.outroThresholdMs,
                onChanged: (ms) => controller.setSectionThresholds(
                  t.copyWith(outroThresholdMs: ms),
                ),
              ),
              TonalButton(
                size: TonalButtonSize.compact,
                label: '重新识别前间尾奏',
                onPressed: controller.detectSections,
              ),
            ],
          ),
          const SizedBox(height: 12),
          _ManualSectionForm(
            controller: controller,
            initialKind: LyricLineKind.interlude,
            onAdded: onClose,
          ),
        ],
      ),
    );
  }
}

class _ManualSectionForm extends StatefulWidget {
  const _ManualSectionForm({
    required this.controller,
    required this.initialKind,
    this.afterLineId,
    required this.onAdded,
  });

  final CallbookController controller;
  final LyricLineKind initialKind;
  final String? afterLineId;
  final VoidCallback onAdded;

  @override
  State<_ManualSectionForm> createState() => _ManualSectionFormState();
}

class _ManualSectionFormState extends State<_ManualSectionForm> {
  late LyricLineKind _kind = widget.initialKind == LyricLineKind.lyric
      ? LyricLineKind.interlude
      : widget.initialKind;
  late final TextEditingController _startCtrl;
  late final TextEditingController _endCtrl;
  late final TextEditingController _titleCtrl;
  final TextEditingController _noteCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    final range = _suggestedRange(_kind, afterLineId: widget.afterLineId);
    _startCtrl = TextEditingController(
      text: formatMsToClock(range.startTimeMs),
    );
    _endCtrl = TextEditingController(text: formatMsToClock(range.endTimeMs));
    _titleCtrl = TextEditingController(text: _kind.bracketTitle);
  }

  ({int startTimeMs, int endTimeMs}) _suggestedRange(
    LyricLineKind kind, {
    String? afterLineId,
  }) {
    final c = widget.controller;
    return suggestManualSectionRange(
      kind,
      c.project.lines,
      afterLineId: afterLineId ?? c.activeLineId,
      currentTimeMs: c.currentTimeMs,
      totalDurationMs: c.knownAudioDurationMs,
    );
  }

  void _selectKind(LyricLineKind nextKind) {
    final prevTitle = _kind.bracketTitle;
    final range = _suggestedRange(nextKind, afterLineId: widget.afterLineId);
    setState(() {
      _kind = nextKind;
      _startCtrl.text = formatMsToClock(range.startTimeMs);
      _endCtrl.text = formatMsToClock(range.endTimeMs);
      if (_titleCtrl.text.trim().isEmpty || _titleCtrl.text.trim() == prevTitle) {
        _titleCtrl.text = nextKind.bracketTitle;
      }
    });
  }

  @override
  void dispose() {
    _startCtrl.dispose();
    _endCtrl.dispose();
    _titleCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final scheme = context.colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SegmentedControl<LyricLineKind>(
          segments: const [
            (LyricLineKind.intro, '前奏'),
            (LyricLineKind.interlude, '间奏'),
            (LyricLineKind.outro, '尾奏'),
          ],
          value: _kind,
          onChanged: _selectKind,
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _startCtrl,
                decoration: const InputDecoration(hintText: '开始 mm:ss.ms'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: TextField(
                controller: _endCtrl,
                decoration: const InputDecoration(hintText: '结束 mm:ss.ms'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            ListenableBuilder(
              listenable: c.playbackListenable,
              builder: (context, _) => TonalChip(
                label: '填入当前 ${formatMsToClock(c.currentTimeMs)}',
                color: scheme.surfaceContainerHigh,
                foregroundColor: scheme.onSurface,
                onPressed: () {
                  final oldStart = _parseClockText(_startCtrl.text) ?? 0;
                  final oldEnd =
                      _parseClockText(_endCtrl.text) ?? (oldStart + 8000);
                  final dur = math.max(1500, oldEnd - oldStart);
                  setState(() {
                    _startCtrl.text = formatMsToClock(c.currentTimeMs);
                    _endCtrl.text = formatMsToClock(c.currentTimeMs + dur);
                  });
                },
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _titleCtrl,
          decoration: const InputDecoration(hintText: '段落标题（如 【间奏】、Solo）'),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _noteCtrl,
          decoration: const InputDecoration(hintText: '可选说明（如 可喊虎火发动 Mix）'),
        ),
        const SizedBox(height: 10),
        FilledButton(
          onPressed: () {
            final startMs = _parseClockText(_startCtrl.text) ?? c.currentTimeMs;
            final endMs = math.max(
              startMs + 1000,
              _parseClockText(_endCtrl.text) ?? (startMs + 8000),
            );
            c.addSectionLine(
              kind: _kind,
              startTimeMs: startMs,
              endTimeMs: endMs,
              title: _titleCtrl.text,
              note: _noteCtrl.text,
            );
            widget.onAdded();
          },
          child: Text('添加到时间轴（${_kind.zhLabel}）'),
        ),
      ],
    );
  }
}

class _TailUpdraftToggleChip extends StatelessWidget {
  const _TailUpdraftToggleChip({
    required this.enabled,
    required this.onTap,
    this.compact = false,
    this.shortLabel = false,
  });

  final bool enabled;
  final VoidCallback? onTap;
  final bool compact;
  final bool shortLabel;

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    final bg = enabled ? scheme.tertiary : scheme.surfaceContainerHigh;
    final fg = enabled ? scheme.onTertiary : scheme.onSurface;
    final labelText = shortLabel
        ? (enabled ? '✓ 上升气流' : '+ 上升气流')
        : (enabled ? '✓ 尾句上升气流' : '+ 尾句上升气流');
    return Semantics(
      button: true,
      selected: enabled,
      label: enabled ? '取消尾句上升气流' : '标记尾句上升气流',
      child: Opacity(
        opacity: onTap == null ? 0.45 : 1.0,
        child: PressSurface(
          fill: bg,
          shape: AppShape.full,
          side: BorderSide(
            color: enabled ? scheme.tertiary : scheme.outlineVariant,
          ),
          foreground: fg,
          inkColor: fg,
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 9 : 11,
            vertical: compact ? 4 : 6,
          ),
          onPressed: onTap,
          child: Text(
            labelText,
            softWrap: false,
            maxLines: 1,
            overflow: TextOverflow.visible,
            style: AppTextStyle.caption1
                .of(context, emphasized: true)
                .copyWith(color: fg, height: 1.1),
          ),
        ),
      ),
    );
  }
}

class _TailUpdraftTagBadge extends StatelessWidget {
  const _TailUpdraftTagBadge();

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: ShapeDecoration(
        color: scheme.tertiaryContainer,
        shape: AppShape.full,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          GlyphIcon(
            CallbookGlyphs.updraftArrow,
            size: 12,
            color: scheme.onTertiaryContainer,
          ),
          const SizedBox(width: 3),
          Text(
            '上升气流',
            softWrap: false,
            maxLines: 1,
            overflow: TextOverflow.visible,
            style: AppTextStyle.caption2
                .of(context, emphasized: true)
                .copyWith(
                  color: scheme.onTertiaryContainer,
                  height: 1.15,
                ),
          ),
        ],
      ),
    );
  }
}

class _InlineAlignedCallsBar extends StatelessWidget {
  const _InlineAlignedCallsBar({
    required this.line,
    required this.controller,
  });

  final LyricLine line;
  final CallbookController controller;

  Future<void> _openPicker(BuildContext context, [AlignedCallCue? editing]) async {
    final res = await showAppDialog<_AlignedCallFormResult>(
      context: context,
      builder: (ctx) => _AlignedCallPickerDialog(
        line: line,
        initialCue: editing,
      ),
    );
    if (res == null) return;
    controller.upsertAlignedCall(
      line.id,
      id: editing?.id,
      start: res.start,
      end: res.end,
      text: res.text,
      colorHex: res.colorHex,
      romaji: res.romaji,
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    final original = line.text.original;
    final resolved = resolveLineAlignedCalls(line).aligned;
    final autoCues = [for (final c in resolved) if (c.isAuto) c];

    return Container(
      padding: const EdgeInsets.only(top: 8),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.45)),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                'CALL 词对位',
                style: AppTextStyle.caption1
                    .of(context, emphasized: true)
                    .copyWith(color: scheme.primary),
              ),
              TonalChip(
                label: '+ 对位 Call',
                color: scheme.primaryContainer,
                foregroundColor: scheme.onPrimaryContainer,
                onPressed: () => _openPicker(context),
              ),
              for (final cue in line.alignedCalls)
                _AlignedCueChip(
                  cue: cue,
                  targetSnippet: original.substring(
                    cue.start.clamp(0, original.length),
                    cue.end.clamp(0, original.length),
                  ),
                  onEdit: () => _openPicker(context, cue),
                  onRemove: () => controller.removeAlignedCall(line.id, cue.id),
                ),
              for (final auto in autoCues)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: ShapeDecoration(
                    color: scheme.tertiaryContainer.withValues(alpha: 0.55),
                    shape: AppShape.full,
                  ),
                  child: Text(
                    '自动对位: ${auto.text}',
                    style: AppTextStyle.caption2.of(context).copyWith(
                      color: scheme.onTertiaryContainer,
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _AlignedCueChip extends StatelessWidget {
  const _AlignedCueChip({
    required this.cue,
    required this.targetSnippet,
    required this.onEdit,
    required this.onRemove,
  });

  final AlignedCallCue cue;
  final String targetSnippet;
  final VoidCallback onEdit;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    final customColor = cue.color;
    final bg = customColor ?? scheme.secondaryContainer;
    final fg = customColor != null
        ? (customColor.computeLuminance() > 0.56
              ? const Color(0xFF0F172A)
              : const Color(0xFFFFFFFF))
        : scheme.onSecondaryContainer;
    return Container(
      decoration: ShapeDecoration(
        color: bg,
        shape: AppShape.full,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            button: true,
            label: '编辑对位喊声 ${cue.text}',
            child: PressSurface(
              fill: const Color(0x00000000),
              shape: AppShape.full,
              foreground: fg,
              inkColor: fg,
              tapTarget: AppTokens.minTapTargetSize,
              padding: const EdgeInsets.fromLTRB(9, 4, 4, 4),
              onPressed: onEdit,
              child: Text(
                (cue.romaji ?? '').trim().isNotEmpty
                    ? '${cue.text} (${cue.romaji!.trim()}) → $targetSnippet'
                    : '${cue.text} → $targetSnippet',
                style: AppTextStyle.caption1
                    .of(context, emphasized: true)
                    .copyWith(color: fg),
              ),
            ),
          ),
          Semantics(
            button: true,
            label: '移除对位喊声 ${cue.text}',
            child: PressSurface(
              fill: const Color(0x00000000),
              shape: AppShape.circle,
              foreground: fg,
              inkColor: fg,
              tapTarget: AppTokens.minTapTargetSize,
              padding: const EdgeInsets.fromLTRB(2, 4, 8, 4),
              onPressed: onRemove,
              child: GlyphIcon(
                Glyphs.close,
                size: 13,
                color: fg.withValues(alpha: 0.85),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _AlignedCallFormResult {
  const _AlignedCallFormResult({
    required this.start,
    required this.end,
    required this.text,
    this.colorHex,
    this.romaji,
  });

  final int start;
  final int end;
  final String text;
  final String? colorHex;
  final String? romaji;
}

class _AlignedCallPickerDialog extends StatefulWidget {
  const _AlignedCallPickerDialog({
    required this.line,
    this.initialCue,
  });

  final LyricLine line;
  final AlignedCallCue? initialCue;

  @override
  State<_AlignedCallPickerDialog> createState() =>
      _AlignedCallPickerDialogState();
}

class _AlignedCallPickerDialogState extends State<_AlignedCallPickerDialog> {
  late final List<({String text, int start, int end})> _chars;
  late int _start;
  late int _end;
  late final TextEditingController _textCtrl;
  late final TextEditingController _romajiCtrl;
  String? _colorHex;
  bool _textAutoFilled = false;
  late bool _showShoutRomajiField;

  String get _original => widget.line.text.original;

  @override
  void initState() {
    super.initState();
    final spans = <({String text, int start, int end})>[];
    var offset = 0;
    for (final rune in _original.runes) {
      final ch = String.fromCharCode(rune);
      spans.add((text: ch, start: offset, end: offset + ch.length));
      offset += ch.length;
    }
    _chars = spans;

    final initRomaji = widget.initialCue?.romaji?.trim() ?? '';
    _romajiCtrl = TextEditingController(text: initRomaji);
    _showShoutRomajiField = initRomaji.isNotEmpty;

    if (widget.initialCue != null) {
      _start = widget.initialCue!.start.clamp(0, _original.length - 1);
      _end = widget.initialCue!.end.clamp(_start + 1, _original.length);
      _textCtrl = TextEditingController(text: widget.initialCue!.text);
      _colorHex = widget.initialCue!.colorHex;
      _textAutoFilled = false;
    } else if (_chars.isNotEmpty) {
      _start = _chars.first.start;
      _end = _chars.first.end;
      _textCtrl = TextEditingController(
        text: _original.substring(_start, _end),
      );
      _textAutoFilled = true;
    } else {
      _start = 0;
      _end = 0;
      _textCtrl = TextEditingController();
    }

    if (!JapaneseRubyAnnotator.instance.isLoaded) {
      unawaited(
        JapaneseRubyAnnotator.instance.ensureLoaded().then((tokenizer) {
          if (tokenizer != null && mounted) {
            setState(() {});
          }
        }),
      );
    }
  }

  @override
  void dispose() {
    _textCtrl.dispose();
    _romajiCtrl.dispose();
    super.dispose();
  }

  void _onTapChar(({String text, int start, int end}) span) {
    final prevSlice = _original.substring(_start, _end);
    int nextStart;
    int nextEnd;
    if (_end - _start > 1 || (span.start == _start && span.end == _end)) {
      nextStart = span.start;
      nextEnd = span.end;
    } else {
      nextStart = math.min(_start, span.start);
      nextEnd = math.max(_end, span.end);
    }
    final nextSlice = _original.substring(nextStart, nextEnd);
    setState(() {
      _start = nextStart;
      _end = nextEnd;
      if (_textCtrl.text.trim().isEmpty ||
          _textAutoFilled ||
          _textCtrl.text.trim() == prevSlice.trim()) {
        _textCtrl.text = nextSlice;
        _textAutoFilled = true;
      }
    });
  }

  void _autoFillShoutRomaji() {
    final derived = JapaneseRubyAnnotator.deriveCueRomaji(
      _textCtrl.text,
      tokenizer: JapaneseRubyAnnotator.instance.loadedTokenizer,
    );
    if (derived != null && derived.isNotEmpty) {
      setState(() {
        _romajiCtrl.text = derived;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    final selectedSlice = _original.isEmpty
        ? ''
        : _original.substring(_start, _end);
    final tokenizer = JapaneseRubyAnnotator.instance.loadedTokenizer;
    final selectedRomaji = _original.isEmpty
        ? ''
        : JapaneseRubyAnnotator.sliceRomajiForRange(
            widget.line,
            _start,
            _end,
            tokenizer: tokenizer,
          );
    final derivedFullRomaji = JapaneseRubyAnnotator.sliceRomajiForRange(
      widget.line,
      0,
      _original.length,
      tokenizer: tokenizer,
    );
    final lineRomajiHint = (widget.line.text.romaji ?? '').trim().isNotEmpty
        ? widget.line.text.romaji!.trim()
        : derivedFullRomaji;
    final canSave = _end > _start && _textCtrl.text.trim().isNotEmpty;

    return AlertDialog(
      title: widget.initialCue != null ? '编辑词对位 Call' : '添加词对位 Call',
      hasFields: true,
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: canSave
              ? () => Navigator.of(context).pop(
                  _AlignedCallFormResult(
                    start: _start,
                    end: _end,
                    text: _textCtrl.text.trim(),
                    colorHex: _colorHex,
                    romaji: _showShoutRomajiField &&
                            _romajiCtrl.text.trim().isNotEmpty
                        ? _romajiCtrl.text.trim()
                        : null,
                  ),
                )
              : null,
          child: const Text('确认对位'),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '点击选字确定对位范围（点首尾两字可连选）：当前已选「$selectedSlice」',
            style: AppTextStyle.caption1.of(context).copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          if (lineRomajiHint.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              '整行罗马音参考：$lineRomajiHint',
              style: AppTextStyle.caption2.of(context).copyWith(
                fontFamily: 'GoogleSans',
                color: scheme.primary,
              ),
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 4,
            runSpacing: 4,
            children: [
              for (final span in _chars)
                Semantics(
                  button: true,
                  selected: span.start >= _start && span.end <= _end,
                  label: span.text == ' ' ? '空格' : span.text,
                  child: PressSurface(
                    fill: (span.start >= _start && span.end <= _end)
                        ? scheme.primary
                        : scheme.surfaceContainerHigh,
                    shape: AppShape.sm,
                    foreground: (span.start >= _start && span.end <= _end)
                        ? scheme.onPrimary
                        : scheme.onSurface,
                    tapTarget: AppTokens.minTapTargetSize,
                    selected: span.start >= _start && span.end <= _end,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 5,
                    ),
                    onPressed: () => _onTapChar(span),
                    child: Text(
                      span.text == ' ' ? '␣' : span.text,
                      style: AppTextStyle.subheadline
                          .of(context, emphasized: true)
                          .copyWith(
                            color: (span.start >= _start && span.end <= _end)
                                ? scheme.onPrimary
                                : scheme.onSurface,
                          ),
                    ),
                  ),
                ),
            ],
          ),
          if (selectedRomaji.isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: ShapeDecoration(
                color: scheme.surfaceContainerLow,
                shape: AppShape.md,
              ),
              child: Row(
                children: [
                  Text(
                    '对位词罗马音',
                    style: AppTextStyle.caption2.of(context).copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      selectedRomaji,
                      style: AppTextStyle.caption1
                          .of(context, emphasized: true)
                          .copyWith(
                            fontFamily: 'GoogleSans',
                            color: scheme.primary,
                          ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          TextField(
            controller: _textCtrl,
            decoration: const InputDecoration(
              hintText: '输入对位喊声（如 高い / Hi! / L.O.V.E）',
            ),
            onChanged: (_) => setState(() {
              _textAutoFilled = false;
            }),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              TonalChip(
                label: _showShoutRomajiField ? '收起喊声罗马音' : '+ 附带喊声罗马音（可选）',
                color: _showShoutRomajiField
                    ? scheme.primaryContainer
                    : scheme.surfaceContainerHigh,
                foregroundColor: _showShoutRomajiField
                    ? scheme.onPrimaryContainer
                    : scheme.onSurface,
                onPressed: () => setState(() {
                  _showShoutRomajiField = !_showShoutRomajiField;
                  if (_showShoutRomajiField &&
                      _romajiCtrl.text.trim().isEmpty) {
                    final derived = JapaneseRubyAnnotator.deriveCueRomaji(
                      _textCtrl.text,
                      tokenizer: tokenizer,
                    );
                    if (derived != null) {
                      _romajiCtrl.text = derived;
                    }
                  }
                }),
              ),
              if (_showShoutRomajiField &&
                  JapaneseRubyAnnotator.deriveCueRomaji(
                        _textCtrl.text,
                        tokenizer: tokenizer,
                      ) !=
                      null)
                TonalChip(
                  label: '按日语生成罗马音',
                  color: scheme.secondaryContainer,
                  foregroundColor: scheme.onSecondaryContainer,
                  onPressed: _autoFillShoutRomaji,
                ),
            ],
          ),
          if (_showShoutRomajiField) ...[
            const SizedBox(height: 8),
            TextField(
              controller: _romajiCtrl,
              decoration: const InputDecoration(
                hintText: '可选：喊声的罗马音标注（如 Seeno / Daisuki）',
              ),
            ),
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Semantics(
                button: true,
                selected: _colorHex == null,
                label: '默认配色',
                child: PressSurface(
                  fill: scheme.secondaryContainer,
                  shape: AppShape.full,
                  side: _colorHex == null
                      ? BorderSide(color: scheme.onSurface, width: 2)
                      : BorderSide(color: scheme.outlineVariant),
                  foreground: scheme.onSecondaryContainer,
                  tapTarget: AppTokens.minTapTargetSize,
                  selected: _colorHex == null,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  onPressed: () => setState(() => _colorHex = null),
                  child: Text(
                    '默认配色',
                    style: AppTextStyle.caption2
                        .of(context, emphasized: true)
                        .copyWith(color: scheme.onSecondaryContainer),
                  ),
                ),
              ),
              for (final hex in customPresetColorPalette)
                Semantics(
                  button: true,
                  selected: _colorHex == hex,
                  label: '颜色 $hex',
                  child: PressSurface(
                    fill: Color(
                      int.parse('FF${hex.substring(1)}', radix: 16),
                    ),
                    shape: AppShape.circle,
                    side: _colorHex == hex
                        ? BorderSide(color: scheme.onSurface, width: 2.5)
                        : BorderSide.none,
                    tapTarget: AppTokens.minTapTargetSize,
                    selected: _colorHex == hex,
                    onPressed: () => setState(() => _colorHex = hex),
                    child: const SizedBox(width: 24, height: 24),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _SplitLyricDialog extends StatefulWidget {
  const _SplitLyricDialog({
    required this.controller,
    required this.line,
  });

  final CallbookController controller;
  final LyricLine line;

  @override
  State<_SplitLyricDialog> createState() => _SplitLyricDialogState();
}

class _SplitLyricDialogState extends State<_SplitLyricDialog> {
  late final List<String> _runeChars = [
    for (final rune in widget.line.text.original.runes)
      String.fromCharCode(rune),
  ];
  late final Set<int> _splitIndices = <int>{};
  final Map<int, TextEditingController> _ctrlsBySplitIdx =
      <int, TextEditingController>{};
  final List<TextEditingController> _retiredCtrls = <TextEditingController>[];
  final Map<int, int> _customTimeBySplitIdx = <int, int>{};

  @override
  void initState() {
    super.initState();
    if (_runeChars.length >= 2) {
      _splitIndices.add(_runeChars.length ~/ 2);
    }
    _syncBoundaryControllers();
  }

  @override
  void dispose() {
    for (final ctrl in _ctrlsBySplitIdx.values) {
      ctrl.dispose();
    }
    for (final ctrl in _retiredCtrls) {
      ctrl.dispose();
    }
    super.dispose();
  }

  List<int> _sortedSplits() => _splitIndices.toList()..sort();

  List<int> _defaultTimesFor(List<int> sortedSplits) {
    if (sortedSplits.isEmpty) return const [];
    final runeCount = _runeChars.length;
    final cutPoints = <int>[0, ...sortedSplits, runeCount];
    final chunkRuneCounts = <int>[
      for (var i = 0; i < cutPoints.length - 1; i++)
        cutPoints[i + 1] - cutPoints[i],
    ];
    return computeDefaultSplitTimes(
      widget.line.startTimeMs,
      widget.line.endTimeMs,
      chunkRuneCounts,
    );
  }

  void _syncBoundaryControllers() {
    final activeSet = _splitIndices;
    final removedKeys = [
      for (final k in _ctrlsBySplitIdx.keys)
        if (!activeSet.contains(k)) k,
    ];
    for (final k in removedKeys) {
      final removed = _ctrlsBySplitIdx.remove(k);
      if (removed != null) {
        // Retire rather than disposing synchronously during setState(), so any
        // unmounting TextField can cleanly detach listeners on the next frame.
        _retiredCtrls.add(removed);
      }
      _customTimeBySplitIdx.remove(k);
    }

    final sorted = _sortedSplits();
    final defaults = _defaultTimesFor(sorted);
    for (var i = 0; i < sorted.length; i++) {
      final splitIdx = sorted[i];
      final targetMs = _customTimeBySplitIdx[splitIdx] ?? defaults[i];
      final targetText = formatMsToClock(targetMs);
      final existing = _ctrlsBySplitIdx[splitIdx];
      if (existing == null) {
        _ctrlsBySplitIdx[splitIdx] = TextEditingController(text: targetText);
      } else if (!_customTimeBySplitIdx.containsKey(splitIdx) &&
          existing.text != targetText) {
        existing.value = TextEditingValue(
          text: targetText,
          selection: TextSelection.collapsed(offset: targetText.length),
        );
      }
    }
  }

  void _toggleSplitAt(int splitIdx) {
    if (splitIdx <= 0 || splitIdx >= _runeChars.length) return;
    setState(() {
      if (_splitIndices.contains(splitIdx)) {
        _splitIndices.remove(splitIdx);
      } else {
        _splitIndices.add(splitIdx);
      }
      _syncBoundaryControllers();
    });
  }

  void _resetTwoWayMidpoint() {
    setState(() {
      _splitIndices
        ..clear()
        ..add(_runeChars.length ~/ 2);
      _customTimeBySplitIdx.clear();
      _syncBoundaryControllers();
    });
  }

  void _clearAllSplits() {
    setState(() {
      _splitIndices.clear();
      _customTimeBySplitIdx.clear();
      _syncBoundaryControllers();
    });
  }

  void _resetProportionalTimes() {
    setState(() {
      _customTimeBySplitIdx.clear();
      _syncBoundaryControllers();
    });
  }

  void _setBoundaryTimeMs(int splitIdx, int ms) {
    final clamped = ms.clamp(
      widget.line.startTimeMs,
      widget.line.endTimeMs,
    );
    final formatted = formatMsToClock(clamped);
    setState(() {
      _customTimeBySplitIdx[splitIdx] = clamped;
      final ctrl = _ctrlsBySplitIdx[splitIdx];
      if (ctrl != null) {
        ctrl.value = TextEditingValue(
          text: formatted,
          selection: TextSelection.collapsed(offset: formatted.length),
        );
      }
    });
  }

  List<int> _resolvedBoundaryTimesMs(List<int> sortedSplits) {
    if (sortedSplits.isEmpty) return const [];
    final defaults = _defaultTimesFor(sortedSplits);
    return [
      for (var i = 0; i < sortedSplits.length; i++)
        _parseClockText(_ctrlsBySplitIdx[sortedSplits[i]]?.text ?? '') ??
            _customTimeBySplitIdx[sortedSplits[i]] ??
            defaults[i],
    ];
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    final sortedSplits = _sortedSplits();
    final resolvedTimes = _resolvedBoundaryTimesMs(sortedSplits);
    final previewChunks = sortedSplits.isEmpty
        ? const <LyricLine>[]
        : sliceLyricLineForSplit(
            widget.line,
            sortedSplits,
            boundaryTimesMs: resolvedTimes,
            idFactory: (idx) => 'split-preview-$idx',
          );

    return AlertDialog(
      title: '按字拆分歌词',
      hasFields: true,
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: sortedSplits.isNotEmpty
              ? () => Navigator.of(context).pop((
                  splits: sortedSplits,
                  times: _resolvedBoundaryTimesMs(sortedSplits),
                ))
              : null,
          child: const Text('确认拆分'),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '原句时段 ${formatMsToClock(widget.line.startTimeMs)} → ${formatMsToClock(widget.line.endTimeMs)} · 共 ${_runeChars.length} 字',
            style: AppTextStyle.caption1.of(context).copyWith(
              color: scheme.onSurfaceVariant,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              TonalChip(
                label: '均分 2 段',
                color: scheme.secondaryContainer,
                foregroundColor: scheme.onSecondaryContainer,
                onPressed: _resetTwoWayMidpoint,
              ),
              TonalChip(
                label: '清空切分',
                color: scheme.surfaceContainerHigh,
                foregroundColor: scheme.onSurface,
                onPressed: sortedSplits.isEmpty ? null : _clearAllSplits,
              ),
              if (_customTimeBySplitIdx.isNotEmpty)
                TonalChip(
                  label: '按字数均分时间',
                  color: scheme.surfaceContainerHigh,
                  foregroundColor: scheme.onSurface,
                  onPressed: _resetProportionalTimes,
                ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            '点击字间分隔符 ⋮ / ✂ 选择拆分位置：',
            style: AppTextStyle.caption2.of(context).copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.all(8),
            decoration: ShapeDecoration(
              color: scheme.surfaceContainerLow,
              shape: AppShape.lg,
            ),
            child: Wrap(
              spacing: 2,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (var i = 0; i < _runeChars.length; i++) ...[
                  Builder(
                    builder: (context) {
                      final chunkIdx = _splitIndices.where((s) => s <= i).length;
                      final evenChunk = chunkIdx.isEven;
                      return Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 4,
                        ),
                        decoration: ShapeDecoration(
                          color: evenChunk
                              ? scheme.primaryContainer.withValues(alpha: 0.72)
                              : scheme.secondaryContainer.withValues(alpha: 0.72),
                          shape: AppShape.sm,
                        ),
                        child: Text(
                          _runeChars[i] == ' ' ? '␣' : _runeChars[i],
                          style: AppTextStyle.subheadline
                              .of(context, emphasized: true)
                              .copyWith(
                                color: evenChunk
                                    ? scheme.onPrimaryContainer
                                    : scheme.onSecondaryContainer,
                              ),
                        ),
                      );
                    },
                  ),
                  if (i < _runeChars.length - 1)
                    Semantics(
                      label: '在第 ${i + 1} 字后拆分',
                      button: true,
                      selected: _splitIndices.contains(i + 1),
                      excludeSemantics: true,
                      child: PressSurface(
                        fill: _splitIndices.contains(i + 1)
                            ? scheme.primary
                            : scheme.surfaceContainerHigh,
                        shape: AppShape.sm,
                        foreground: _splitIndices.contains(i + 1)
                            ? scheme.onPrimary
                            : scheme.onSurfaceVariant,
                        tapTarget: AppTokens.minTapTargetSize,
                        selected: _splitIndices.contains(i + 1),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 4,
                        ),
                        onPressed: () => _toggleSplitAt(i + 1),
                        child: Text(
                          _splitIndices.contains(i + 1) ? '✂' : '⋮',
                          style: AppTextStyle.caption1
                              .of(context, emphasized: true)
                              .copyWith(
                                color: _splitIndices.contains(i + 1)
                                    ? scheme.onPrimary
                                    : scheme.onSurfaceVariant,
                              ),
                        ),
                      ),
                    ),
                ],
              ],
            ),
          ),
          if (sortedSplits.isNotEmpty) ...[
            const SizedBox(height: 10),
            ListenableBuilder(
              listenable: widget.controller.playbackListenable,
              builder: (context, _) {
                final nowMs = widget.controller.currentTimeMs;
                final canUseCurrentTime = nowMs > widget.line.startTimeMs &&
                    nowMs < widget.line.endTimeMs;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < sortedSplits.length; i++) ...[
                      Padding(
                        padding: EdgeInsets.only(bottom: i < sortedSplits.length - 1 ? 8 : 0),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text(
                              '切分点 ${i + 1}（第 ${sortedSplits[i]} 字后）时间戳',
                              style: AppTextStyle.caption1
                                  .of(context, emphasized: true)
                                  .copyWith(color: scheme.onSurface),
                            ),
                            const SizedBox(height: 4),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                SizedBox(
                                  width: 118,
                                  child: TextField(
                                    controller: _ctrlsBySplitIdx[sortedSplits[i]],
                                    decoration: const InputDecoration(
                                      hintText: 'mm:ss.ms',
                                    ),
                                    onChanged: (raw) {
                                      final parsed = _parseClockText(raw);
                                      if (parsed != null) {
                                        setState(() {
                                          _customTimeBySplitIdx[sortedSplits[i]] =
                                              parsed;
                                        });
                                      }
                                    },
                                  ),
                                ),
                                if (canUseCurrentTime)
                                  TonalChip(
                                    label: '采用当前时刻 ${formatMsToClock(nowMs)}',
                                    color: scheme.tertiaryContainer,
                                    foregroundColor: scheme.onTertiaryContainer,
                                    onPressed: () => _setBoundaryTimeMs(
                                      sortedSplits[i],
                                      nowMs,
                                    ),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                );
              },
            ),
            const SizedBox(height: 10),
            Text(
              '拆分预览（${previewChunks.length} 句）',
              style: AppTextStyle.caption1
                  .of(context, emphasized: true)
                  .copyWith(color: scheme.primary),
            ),
            const SizedBox(height: 6),
            for (var i = 0; i < previewChunks.length; i++)
              Container(
                margin: EdgeInsets.only(
                  bottom: i < previewChunks.length - 1 ? 6 : 0,
                ),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 7,
                ),
                decoration: ShapeDecoration(
                  color: scheme.surfaceContainerLow,
                  shape: AppShape.md,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '#${i + 1} · ${formatMsToClock(previewChunks[i].startTimeMs)} → ${formatMsToClock(previewChunks[i].endTimeMs)}',
                      style: AppTextStyle.caption2.of(context).copyWith(
                        color: scheme.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      previewChunks[i].text.original,
                      style: AppTextStyle.subheadline
                          .of(context, emphasized: true)
                          .copyWith(color: scheme.onSurface),
                    ),
                    if (previewChunks[i].alignedCalls.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          '保留 ${previewChunks[i].alignedCalls.length} 个词对位 Call',
                          style: AppTextStyle.caption2.of(context).copyWith(
                            color: scheme.tertiary,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }
}

class _SplitSectionDialog extends StatefulWidget {
  const _SplitSectionDialog({
    required this.controller,
    required this.section,
  });

  final CallbookController controller;
  final LyricLine section;

  @override
  State<_SplitSectionDialog> createState() => _SplitSectionDialogState();
}

class _SplitSectionDialogState extends State<_SplitSectionDialog> {
  static const int _minSegmentMs = 500;

  late int _splitTimeMs;
  late final TextEditingController _timeCtrl;
  late final TextEditingController _firstTitleCtrl;
  late final TextEditingController _secondTitleCtrl;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    final start = widget.section.startTimeMs;
    final end = widget.section.endTimeMs;
    final playhead = widget.controller.currentTimeMs;
    if (playhead >= start + _minSegmentMs && playhead <= end - _minSegmentMs) {
      _splitTimeMs = playhead;
    } else {
      _splitTimeMs = (start + end) ~/ 2;
    }
    _timeCtrl = TextEditingController(text: formatMsToClock(_splitTimeMs));
    _firstTitleCtrl = TextEditingController(text: widget.section.text.original);
    _secondTitleCtrl = TextEditingController(
      text: widget.section.kind.bracketTitle,
    );
  }

  @override
  void dispose() {
    _timeCtrl.dispose();
    _firstTitleCtrl.dispose();
    _secondTitleCtrl.dispose();
    super.dispose();
  }

  int? _validatedSplitMs() {
    final parsed = _parseClockText(_timeCtrl.text);
    if (parsed == null) return null;
    if (parsed < widget.section.startTimeMs + _minSegmentMs ||
        parsed > widget.section.endTimeMs - _minSegmentMs) {
      return null;
    }
    return parsed;
  }

  void _applyTimeMs(int ms) {
    final minBound = widget.section.startTimeMs + _minSegmentMs;
    final maxBound = widget.section.endTimeMs - _minSegmentMs;
    final clamped = ms.clamp(minBound, maxBound);
    setState(() {
      _splitTimeMs = clamped;
      _errorText = null;
      final formatted = formatMsToClock(clamped);
      _timeCtrl.value = TextEditingValue(
        text: formatted,
        selection: TextSelection.collapsed(offset: formatted.length),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    final start = widget.section.startTimeMs;
    final end = widget.section.endTimeMs;
    final currentPlayhead = widget.controller.currentTimeMs;
    final playheadInRange =
        currentPlayhead >= start + _minSegmentMs &&
        currentPlayhead <= end - _minSegmentMs;
    final validMs = _validatedSplitMs();

    return AlertDialog(
      title: '拆分${widget.section.kind.zhLabel}段落',
      hasFields: true,
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: validMs == null
              ? null
              : () => Navigator.of(context).pop((
                    splitTimeMs: validMs,
                    firstTitle: _firstTitleCtrl.text.trim(),
                    secondTitle: _secondTitleCtrl.text.trim(),
                  )),
          child: const Text('确认拆分'),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '原段落时段 ${formatMsToClock(start)} → ${formatMsToClock(end)}',
            style: AppTextStyle.caption1
                .of(context)
                .copyWith(color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _timeCtrl,
            decoration: InputDecoration(
              hintText: '切分时刻 mm:ss.ms',
              errorText: _errorText,
            ),
            onChanged: (v) {
              final parsed = _parseClockText(v);
              setState(() {
                if (parsed == null) {
                  _errorText = '请输入有效时间格式 mm:ss.ms';
                } else if (parsed < start + _minSegmentMs ||
                    parsed > end - _minSegmentMs) {
                  _errorText =
                      '切分时刻需位于 ${formatMsToClock(start + _minSegmentMs)} ~ ${formatMsToClock(end - _minSegmentMs)} 之间';
                } else {
                  _splitTimeMs = parsed;
                  _errorText = null;
                }
              });
            },
          ),
          if (playheadInRange) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: TonalChip(
                label: '采用当前时刻 ${formatMsToClock(currentPlayhead)}',
                color: scheme.primaryContainer,
                foregroundColor: scheme.onPrimaryContainer,
                onPressed: () => _applyTimeMs(currentPlayhead),
              ),
            ),
          ],
          const SizedBox(height: 10),
          TextField(
            controller: _firstTitleCtrl,
            decoration: const InputDecoration(hintText: '第一段标题（保留原有 Call 与 GT）'),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _secondTitleCtrl,
            decoration: const InputDecoration(hintText: '第二段标题（继承尾句标记）'),
          ),
        ],
      ),
    );
  }
}

class _CreatePresetDialog extends StatefulWidget {
  const _CreatePresetDialog({required this.existingPresets});

  final List<CallPreset> existingPresets;

  @override
  State<_CreatePresetDialog> createState() => _CreatePresetDialogState();
}

class _CreatePresetDialogState extends State<_CreatePresetDialog> {
  final TextEditingController _labelCtrl = TextEditingController();
  final TextEditingController _shortcutCtrl = TextEditingController(text: 'Q');
  String _colorHex = '#EC4899';
  CallCategory _category = CallCategory.compound;
  static const _palette = [
    '#EF4444',
    '#F59E0B',
    '#8B5CF6',
    '#06B6D4',
    '#10B981',
    '#EC4899',
    '#14B8A6',
    '#2563EB',
  ];

  @override
  void dispose() {
    _labelCtrl.dispose();
    _shortcutCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    final shortcutCheck = validatePresetShortcut(
      _shortcutCtrl.text,
      existingPresets: widget.existingPresets,
    );
    final canCreate =
        _labelCtrl.text.trim().isNotEmpty && shortcutCheck.isValid;
    return AlertDialog(
      title: '添加自定义 Call 标签',
      hasFields: true,
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: canCreate
              ? () => Navigator.of(context).pop((
                  label: _labelCtrl.text,
                  colorHex: _colorHex,
                  category: _category,
                  shortcut: shortcutCheck.normalized,
                ))
              : null,
          child: const Text('创建'),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _labelCtrl,
            decoration: const InputDecoration(hintText: '标签名称（如：园长 / 克拉普）'),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _shortcutCtrl,
            decoration: const InputDecoration(hintText: '快捷键（单字符，如 Q / W）'),
            onChanged: (_) => setState(() {}),
          ),
          if (!shortcutCheck.isValid && shortcutCheck.errorMessage != null) ...[
            const SizedBox(height: 6),
            Text(
              shortcutCheck.errorMessage!,
              style: AppTextStyle.caption2.of(context).copyWith(
                color: scheme.error,
              ),
            ),
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final hex in _palette)
                Semantics(
                  button: true,
                  selected: _colorHex == hex,
                  label: '颜色 $hex',
                  child: PressSurface(
                    fill: Color(
                      int.parse('FF${hex.substring(1)}', radix: 16),
                    ),
                    shape: AppShape.circle,
                    side: _colorHex == hex
                        ? BorderSide(color: scheme.onSurface, width: 2.5)
                        : BorderSide.none,
                    tapTarget: AppTokens.minTapTargetSize,
                    selected: _colorHex == hex,
                    onPressed: () => setState(() => _colorHex = hex),
                    child: const SizedBox(width: 28, height: 28),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 12),
          SegmentedControl<CallCategory>(
            segments: const [
              (CallCategory.downbeat, '正拍'),
              (CallCategory.upbeat, '里拍'),
              (CallCategory.build, '推升'),
              (CallCategory.compound, '复合'),
            ],
            value: _category,
            onChanged: (v) => setState(() => _category = v),
          ),
        ],
      ),
    );
  }
}

class _EditLineDialog extends StatefulWidget {
  const _EditLineDialog({
    required this.line,
    this.autofocusOriginal = false,
  });

  final LyricLine line;
  final bool autofocusOriginal;

  @override
  State<_EditLineDialog> createState() => _EditLineDialogState();
}

class _EditLineDialogState extends State<_EditLineDialog> {
  late final TextEditingController _originalCtrl = TextEditingController(
    text: widget.line.text.original,
  );
  late final TextEditingController _transCtrl = TextEditingController(
    text: widget.line.text.translation ?? '',
  );
  late final TextEditingController _shoutCtrl = TextEditingController(
    text: widget.line.customShout,
  );
  late final TextEditingController _startCtrl = TextEditingController(
    text: formatMsToClock(widget.line.startTimeMs),
  );
  late final TextEditingController _endCtrl = TextEditingController(
    text: formatMsToClock(widget.line.endTimeMs),
  );
  late LyricLineKind _selectedKind = widget.line.kind;

  @override
  void dispose() {
    _originalCtrl.dispose();
    _transCtrl.dispose();
    _shoutCtrl.dispose();
    _startCtrl.dispose();
    _endCtrl.dispose();
    super.dispose();
  }

  void _closeWithAction(String action) {
    final parsedStart = math.max(
      0,
      _parseClockText(_startCtrl.text) ?? widget.line.startTimeMs,
    );
    final parsedEnd = _parseClockText(_endCtrl.text) ?? widget.line.endTimeMs;
    Navigator.of(context).pop((
      action: action,
      startTimeMs: parsedStart,
      endTimeMs: parsedEnd > parsedStart ? parsedEnd : parsedStart + 400,
      kind: _selectedKind,
      original: _originalCtrl.text,
      translation: _transCtrl.text,
      customShout: _shoutCtrl.text,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    final canSplitEdited =
        !_selectedKind.isSection && _originalCtrl.text.runes.length >= 2;
    return AlertDialog(
      title: '编辑歌词与段落',
      hasFields: true,
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => _closeWithAction('save'),
          child: const Text('保存'),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SegmentedControl<LyricLineKind>(
            segments: const [
              (LyricLineKind.lyric, '歌词'),
              (LyricLineKind.intro, '前奏'),
              (LyricLineKind.interlude, '间奏'),
              (LyricLineKind.outro, '尾奏'),
            ],
            value: _selectedKind,
            onChanged: (v) {
              setState(() {
                _selectedKind = v;
                if (v.isSection &&
                    (_originalCtrl.text.trim().isEmpty ||
                        _originalCtrl.text.trim().startsWith('【'))) {
                  _originalCtrl.text = v.bracketTitle;
                }
              });
            },
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _startCtrl,
                  decoration: const InputDecoration(
                    hintText: '开始 mm:ss.ms',
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  controller: _endCtrl,
                  decoration: const InputDecoration(
                    hintText: '结束 mm:ss.ms',
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _originalCtrl,
            autofocus: widget.autofocusOriginal,
            decoration: const InputDecoration(
              hintText: '歌词原文 / 段落标题',
            ),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _transCtrl,
            decoration: const InputDecoration(hintText: '中文翻译 / 段落说明'),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _shoutCtrl,
            decoration: const InputDecoration(hintText: '自定义口上 / Mix'),
          ),
          if (canSplitEdited) ...[
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerLeft,
              child: TonalChip(
                label: '按字拆分此句',
                color: scheme.primaryContainer,
                foregroundColor: scheme.onPrimaryContainer,
                onPressed: () => _closeWithAction('split'),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _EditLineSheet extends StatefulWidget {
  const _EditLineSheet({
    required this.line,
    this.autofocusOriginal = false,
    this.scrollController,
  });

  final LyricLine line;
  final bool autofocusOriginal;
  final ScrollController? scrollController;

  @override
  State<_EditLineSheet> createState() => _EditLineSheetState();
}

class _EditLineSheetState extends State<_EditLineSheet> {
  late final TextEditingController _originalCtrl = TextEditingController(
    text: widget.line.text.original,
  );
  late final TextEditingController _transCtrl = TextEditingController(
    text: widget.line.text.translation ?? '',
  );
  late final TextEditingController _shoutCtrl = TextEditingController(
    text: widget.line.customShout,
  );
  late final TextEditingController _startCtrl = TextEditingController(
    text: formatMsToClock(widget.line.startTimeMs),
  );
  late final TextEditingController _endCtrl = TextEditingController(
    text: formatMsToClock(widget.line.endTimeMs),
  );
  late LyricLineKind _selectedKind = widget.line.kind;

  @override
  void dispose() {
    _originalCtrl.dispose();
    _transCtrl.dispose();
    _shoutCtrl.dispose();
    _startCtrl.dispose();
    _endCtrl.dispose();
    super.dispose();
  }

  void _closeWithAction(String action) {
    final parsedStart = math.max(
      0,
      _parseClockText(_startCtrl.text) ?? widget.line.startTimeMs,
    );
    final parsedEnd = _parseClockText(_endCtrl.text) ?? widget.line.endTimeMs;
    Navigator.of(context).pop((
      action: action,
      startTimeMs: parsedStart,
      endTimeMs: parsedEnd > parsedStart ? parsedEnd : parsedStart + 400,
      kind: _selectedKind,
      original: _originalCtrl.text,
      translation: _transCtrl.text,
      customShout: _shoutCtrl.text,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    final canSplitEdited =
        !_selectedKind.isSection && _originalCtrl.text.runes.length >= 2;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const SheetDragHandle(),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '编辑歌词与段落',
                  style: AppTextStyle.headline
                      .of(context, emphasized: true)
                      .copyWith(color: scheme.onSurface),
                ),
              ),
              Semantics(
                button: true,
                label: '关闭编辑面板',
                child: IconButton(
                  tooltip: '关闭',
                  icon: const GlyphIcon(Glyphs.close, size: 18),
                  style: const ButtonStyle(
                    minimumSize: AppTokens.minTapTargetSize,
                  ),
                  onPressed: () => Navigator.of(context).pop(null),
                ),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: ListView(
            controller: widget.scrollController,
            padding: const EdgeInsets.all(AppTokens.s16),
            children: [
              SegmentedControl<LyricLineKind>(
                segments: const [
                  (LyricLineKind.lyric, '歌词'),
                  (LyricLineKind.intro, '前奏'),
                  (LyricLineKind.interlude, '间奏'),
                  (LyricLineKind.outro, '尾奏'),
                ],
                value: _selectedKind,
                onChanged: (v) {
                  setState(() {
                    _selectedKind = v;
                    if (v.isSection &&
                        (_originalCtrl.text.trim().isEmpty ||
                            _originalCtrl.text.trim().startsWith('【'))) {
                      _originalCtrl.text = v.bracketTitle;
                    }
                  });
                },
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _startCtrl,
                      decoration: const InputDecoration(
                        hintText: '开始 mm:ss.ms',
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _endCtrl,
                      decoration: const InputDecoration(
                        hintText: '结束 mm:ss.ms',
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _originalCtrl,
                autofocus: widget.autofocusOriginal,
                decoration: const InputDecoration(
                  hintText: '歌词原文 / 段落标题',
                ),
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _transCtrl,
                decoration: const InputDecoration(hintText: '中文翻译 / 段落说明'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _shoutCtrl,
                decoration: const InputDecoration(hintText: '自定义口上 / Mix'),
              ),
              if (canSplitEdited) ...[
                const SizedBox(height: 10),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TonalChip(
                    label: '按字拆分此句',
                    color: scheme.primaryContainer,
                    foregroundColor: scheme.onPrimaryContainer,
                    onPressed: () => _closeWithAction('split'),
                  ),
                ),
              ],
            ],
          ),
        ),
        const Divider(height: 1),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(null),
                child: const Text('取消'),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: () => _closeWithAction('save'),
                child: const Text('保存'),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _EditSuffixDialog extends StatefulWidget {
  const _EditSuffixDialog({
    required this.preset,
    required this.initialSuffix,
    required this.isSingAlong,
  });

  final CallPreset preset;
  final String initialSuffix;
  final bool isSingAlong;

  @override
  State<_EditSuffixDialog> createState() => _EditSuffixDialogState();
}

class _EditSuffixDialogState extends State<_EditSuffixDialog> {
  late final TextEditingController _suffixCtrl = TextEditingController(
    text: widget.initialSuffix,
  );

  @override
  void dispose() {
    _suffixCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    return AlertDialog(
      title: widget.isSingAlong
          ? '编辑跟唱部分'
          : '${widget.preset.label} 备注 / 倍率',
      hasFields: true,
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop((
            removed: true,
            suffix: '',
          )),
          child: Text('移除', style: TextStyle(color: scheme.error)),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop((
            removed: false,
            suffix: _suffixCtrl.text,
          )),
          child: const Text('确认'),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _suffixCtrl,
            autofocus: true,
            decoration: InputDecoration(
              hintText: widget.isSingAlong
                  ? '例如：La la la~ / 副歌跟唱句'
                  : '例如：×4、全员、加速',
            ),
            onSubmitted: (_) => Navigator.of(context).pop((
              removed: false,
              suffix: _suffixCtrl.text,
            )),
          ),
          if (!widget.isSingAlong) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final quick in const ['×2', '×4', '全员', '加速'])
                  TonalChip(
                    label: quick,
                    color: scheme.secondaryContainer,
                    foregroundColor: scheme.onSecondaryContainer,
                    onPressed: () => Navigator.of(context).pop((
                      removed: false,
                      suffix: quick,
                    )),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _InlineTagEntryTransition extends StatelessWidget {
  const _InlineTagEntryTransition({
    super.key,
    required this.animation,
    required this.leaving,
    required this.child,
  });

  final Animation<double>? animation;
  final bool leaving;
  final Widget child;

  static final Animatable<double> _size = CurveTween(
    curve: AppMotion.curveEffects,
  );
  static final Animatable<double> _fade = CurveTween(
    curve: const Interval(0.0, 0.7, curve: Curves.easeOut),
  );

  @override
  Widget build(BuildContext context) {
    final anim = animation;
    if (anim == null) {
      return IgnorePointer(ignoring: leaving, child: child);
    }
    return IgnorePointer(
      ignoring: leaving,
      child: AnimatedBuilder(
        animation: anim,
        builder: (context, inner) {
          final widthFactor = _size.evaluate(anim).clamp(0.0, 1.0);
          return ClipRect(
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              widthFactor: widthFactor,
              heightFactor: 1.0,
              child: inner,
            ),
          );
        },
        child: FadeTransition(
          opacity: anim.drive(_fade),
          child: child,
        ),
      ),
    );
  }
}

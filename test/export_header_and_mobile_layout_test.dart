import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_call_studio/main.dart';
import 'package:live_call_studio/state/callbook_controller.dart';
import 'package:live_call_studio/ui/export_view.dart';
import 'package:live_call_studio/ui/widgets/timeline_editor_widget.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/mock_audioplayers_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Export PNG header 2B dual-column layout', () {
    testWidgets(
      'wide sheet places title + editor note in left column and all credits in a single right-aligned Wrap without squeezing English titles',
      (tester) async {
        SharedPreferences.setMockInitialValues({
          'live_call_studio_onboarding_v1': true,
        });
        final controller = await createTestCallbookController(
          enableAudioOutput: false,
        );
        controller.updateMeta(
          title: 'ODDS&ENDS',
          artist: 'ryo (supercell) feat. 初音ミク',
          composer: 'ryo (supercell)',
          lyricist: 'ryo (supercell)',
          arranger: 'ryo (supercell)',
          mixer: 'ryo',
          vocalist: '初音ミク',
          supportColor: '#39C5BB 葱绿',
          showTuner: true,
          tuner: 'ryo',
          editorName: 'LingZhong',
          editorNote: '副歌注意连打节奏与尾句上升气流，间奏留好挥棒蓄力空拍。',
        );
        controller.setRoute(StudioRoute.export);

        final captured = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (d) => captured.add(d);

        try {
          tester.view.physicalSize = const Size(1280, 900);
          tester.view.devicePixelRatio = 1.0;

          await tester.pumpWidget(LiveCallStudioApp(controller: controller));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 120));

          expect(find.byType(ExportView), findsOneWidget);
          expect(captured, isEmpty);
          expect(tester.takeException(), isNull);

          final titleColFinder = find.byKey(
            const ValueKey('export-title-column'),
          );
          final noteBoxFinder = find.byKey(
            const ValueKey('export-editor-note-box'),
          );
          final creditsWrapFinder = find.byKey(
            const ValueKey('export-credits-wrap'),
          );
          expect(titleColFinder, findsOneWidget);
          expect(noteBoxFinder, findsOneWidget);
          expect(creditsWrapFinder, findsOneWidget);

          // Credits live inside one unified Wrap (no split 4+3 Wrap staircase).
          final creditsWrap = tester.widget<Wrap>(creditsWrapFinder);
          expect(creditsWrap.alignment, WrapAlignment.end);
          expect(creditsWrap.children.length, 7);

          // Left column has title above editor note, both aligned on the left and wide enough.
          final titleColRect = tester.getRect(titleColFinder);
          final noteBoxRect = tester.getRect(noteBoxFinder);
          final creditsRect = tester.getRect(creditsWrapFinder);

          expect(noteBoxRect.top, greaterThan(titleColRect.bottom));
          expect((noteBoxRect.left - titleColRect.left).abs(), lessThan(1.0));
          expect(noteBoxRect.width, greaterThanOrEqualTo(280.0));

          // Credits sit cleanly to the right of the left column without overlap.
          expect(creditsRect.left, greaterThan(titleColRect.right));
          expect(creditsRect.left, greaterThan(noteBoxRect.right));

          // English title ODDS&ENDS renders on a single unbroken line.
          final titleTextFinder = find.descendant(
            of: titleColFinder,
            matching: find.text('ODDS&ENDS'),
          );
          expect(titleTextFinder, findsOneWidget);
          expect(tester.getSize(titleTextFinder).height, lessThan(36.0));
        } finally {
          FlutterError.onError = prevOnError;
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        }
      },
    );

    testWidgets(
      'narrow preview stacks title, single left-aligned credits Wrap, and editor note cleanly without overflow',
      (tester) async {
        SharedPreferences.setMockInitialValues({
          'live_call_studio_onboarding_v1': true,
        });
        final controller = await createTestCallbookController(
          enableAudioOutput: false,
        );
        controller.updateMeta(
          title: 'ODDS&ENDS',
          artist: 'ryo (supercell) feat. 初音ミク',
          editorNote: '手机预览下应垂直排布且不出现挤断词。',
        );
        controller.setRoute(StudioRoute.export);

        final captured = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (d) => captured.add(d);

        try {
          tester.view.physicalSize = const Size(390, 844);
          tester.view.devicePixelRatio = 1.0;

          await tester.pumpWidget(LiveCallStudioApp(controller: controller));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 120));

          expect(captured, isEmpty);
          expect(tester.takeException(), isNull);

          final titleRect = tester.getRect(
            find.byKey(const ValueKey('export-title-column')),
          );
          final creditsFinder = find.byKey(
            const ValueKey('export-credits-wrap'),
          );
          final creditsRect = tester.getRect(creditsFinder);
          final noteRect = tester.getRect(
            find.byKey(const ValueKey('export-editor-note-box')),
          );

          expect(tester.widget<Wrap>(creditsFinder).alignment, WrapAlignment.start);
          expect(creditsRect.top, greaterThan(titleRect.bottom));
          expect(noteRect.top, greaterThan(creditsRect.bottom));
        } finally {
          FlutterError.onError = prevOnError;
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        }
      },
    );
  });

  group('Mobile layout decluttering optimizations (1-4)', () {
    testWidgets(
      'mobile defaults to collapsed quick tray & collapsed secondary cards, hides duplicate inline mini picker, and moves destructive actions into overflow menu',
      (tester) async {
        SharedPreferences.setMockInitialValues({
          'live_call_studio_onboarding_v1': true,
        });
        final controller = await createTestCallbookController(
          enableAudioOutput: false,
        );
        final firstLine = controller.sortedLines.first;
        controller.selectLine(firstLine.id);

        final captured = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (d) => captured.add(d);

        try {
          tester.view.physicalSize = const Size(390, 844);
          tester.view.devicePixelRatio = 1.0;

          await tester.pumpWidget(LiveCallStudioApp(controller: controller));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 160));

          expect(captured, isEmpty);
          expect(tester.takeException(), isNull);

          // (1) Bottom quick-tag tray starts collapsed on mobile.
          expect(find.text('速标栏'), findsOneWidget);
          expect(find.text('收起速标'), findsNothing);
          expect(find.text('打完跳下句'), findsNothing);

          // (4) Secondary control cards are collapsed behind "歌曲信息与工具" toggle.
          final toolsToggle = find.byKey(
            const ValueKey('mobile-tools-toggle-card'),
          );
          expect(toolsToggle, findsOneWidget);
          expect(find.text('歌曲信息与工具'), findsOneWidget);
          expect(find.text('曲目制作与编者信息'), findsNothing);
          expect(find.text('节拍器音频'), findsNothing);

          // Expand secondary tools panel and verify cards appear, then collapse again.
          await tester.ensureVisible(toolsToggle);
          await tester.tap(toolsToggle);
          await tester.pump();
          expect(find.text('曲目制作与编者信息'), findsOneWidget);
          expect(find.text('节拍器音频'), findsOneWidget);

          await tester.tap(toolsToggle);
          await tester.pump();
          expect(find.text('曲目制作与编者信息'), findsNothing);

          // (3) Duplicate 32px inline "Call 法速选" mini picker is omitted on mobile.
          expect(find.text('Call 法速选'), findsNothing);

          // (2) Low-frequency / destructive buttons are tucked behind overflow menu on mobile.
          final timelineFinder = find.byType(TimelineEditorWidget);
          expect(
            find.descendant(of: timelineFinder, matching: find.text('合并下句')),
            findsNothing,
          );
          expect(
            find.descendant(
              of: timelineFinder,
              matching: find.bySemanticsLabel('删除歌词行'),
            ),
            findsNothing,
          );
          final moreButton = find.byKey(
            ValueKey('line-more-actions-${firstLine.id}'),
          );
          await tester.ensureVisible(moreButton);
          await tester.pump();
          expect(moreButton, findsOneWidget);

          // Open overflow menu and delete the selected line through it.
          final initialLineCount = controller.sortedLines.length;
          await tester.tap(moreButton);
          await tester.pumpAndSettle();

          expect(find.text('合并下句'), findsOneWidget);
          expect(find.text('+间奏'), findsOneWidget);
          expect(find.text('删除此行'), findsOneWidget);

          await tester.tap(find.text('删除此行'));
          await tester.pumpAndSettle();

          expect(controller.sortedLines.length, initialLineCount - 1);
          expect(
            controller.sortedLines.any((l) => l.id == firstLine.id),
            isFalse,
          );
          expect(captured, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          FlutterError.onError = prevOnError;
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        }
      },
    );

    testWidgets(
      'desktop retains inline Call 法速选 picker and full card action bar',
      (tester) async {
        SharedPreferences.setMockInitialValues({
          'live_call_studio_onboarding_v1': true,
        });
        final controller = await createTestCallbookController(
          enableAudioOutput: false,
        );
        final firstLine = controller.sortedLines.first;
        controller.selectLine(firstLine.id);

        try {
          tester.view.physicalSize = const Size(1280, 820);
          tester.view.devicePixelRatio = 1.0;

          await tester.pumpWidget(LiveCallStudioApp(controller: controller));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 160));

          expect(tester.takeException(), isNull);
          expect(find.text('Call 法速选'), findsOneWidget);
          expect(find.text('曲目制作与编者信息'), findsOneWidget);
          expect(
            find.byKey(const ValueKey('mobile-tools-toggle-card')),
            findsNothing,
          );
          expect(
            find.byKey(ValueKey('line-more-actions-${firstLine.id}')),
            findsNothing,
          );
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        }
      },
    );

    testWidgets(
      'mobile dock tab switch keeps visited tabs alive without rebuild and virtualizes 120-line timeline & export preview',
      (tester) async {
        SharedPreferences.setMockInitialValues({
          'live_call_studio_onboarding_v1': true,
        });
        final controller = await createTestCallbookController(
          enableAudioOutput: false,
        );
        final lrcBuffer = StringBuffer();
        for (var i = 0; i < 120; i++) {
          final totalSec = i * 2;
          final mm = (totalSec ~/ 60).toString().padLeft(2, '0');
          final ss = (totalSec % 60).toString().padLeft(2, '0');
          lrcBuffer.writeln('[$mm:$ss.00] 第${i + 1}句虚拟化性能测试歌词 #$i');
        }
        await controller.importLrcText(lrc: lrcBuffer.toString());
        expect(controller.sortedLines.length, 120);

        final captured = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (d) => captured.add(d);

        try {
          tester.view.physicalSize = const Size(390, 844);
          tester.view.devicePixelRatio = 1.0;

          await tester.pumpWidget(LiveCallStudioApp(controller: controller));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 120));

          expect(captured, isEmpty);
          expect(tester.takeException(), isNull);

          // Mobile DashboardView uses CustomScrollView + SliverList virtualization (<30 of 120 mounted).
          expect(find.byType(CustomScrollView), findsWidgets);
          final mountedLyricCards = find
              .textContaining('虚拟化性能测试歌词')
              .evaluate()
              .length;
          expect(mountedLyricCards, greaterThan(0));
          expect(mountedLyricCards, lessThan(35));

          // ExportView is lazily mounted only after switching to the Export tab.
          expect(
            find.byType(ExportView, skipOffstage: false),
            findsNothing,
          );
          final dashboardElementBefore = tester.element(
            find.byType(TimelineEditorWidget),
          );

          // Switch to Export via dock label and verify virtualized preview.
          await tester.tap(find.text('导出').first);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 120));

          expect(find.byType(ExportView), findsOneWidget);
          final mountedExportRows = find
              .textContaining('虚拟化性能测试歌词')
              .evaluate()
              .length;
          expect(mountedExportRows, greaterThan(0));
          expect(mountedExportRows, lessThan(35));

          // Switch back to Dashboard -> same TimelineEditorWidget element is kept alive (no rebuild from scratch).
          await tester.tap(find.text('主页').first);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 120));

          final dashboardElementAfter = tester.element(
            find.byType(TimelineEditorWidget),
          );
          expect(identical(dashboardElementBefore, dashboardElementAfter), isTrue);
          expect(
            find.byType(ExportView, skipOffstage: false),
            findsOneWidget,
          );
          expect(captured, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          FlutterError.onError = prevOnError;
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        }
      },
    );
  });
}

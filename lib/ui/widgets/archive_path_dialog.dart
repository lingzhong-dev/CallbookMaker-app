import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';
import 'package:prism_ui/prism_ui.dart';
import '../../platform/app_platform.dart';
import '../../state/callbook_controller.dart';
import 'app_dialog.dart';

String? displayArchivePath(String? path) =>
    AppPlatform.isWindows ? path?.replaceAll('/', '\\') : path;

Future<void> openArchiveDirectory(String path) async {
  if (AppPlatform.isWindows) {
    await Process.start('explorer.exe', [Directory(path).absolute.path]);
  }
}

Future<void> showArchivePathDialog(
  BuildContext context,
  CallbookController c,
) async {
  bool migrate = true, busy = false;
  String? error;
  await showAppDialog<void>(
    context: context,
    dismissible: false,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, update) {
        Future<void> change(String mode) async {
          update(() {
            busy = true;
            error = null;
          });
          try {
            String? path;
            if (mode == 'custom') {
              path = await FilePicker.platform.getDirectoryPath();
              if (path == null) return;
            } else if (mode == 'external') {
              final dir = await getExternalStorageDirectory();
              if (dir == null) throw StateError('应用专属外部目录不可用');
              path = '${dir.path}/archives';
            }
            await c.changeArchiveRootPath(path, migrate: migrate);
            if (ctx.mounted) Navigator.pop(ctx);
          } catch (e) {
            error = '已保留原存档路径。$e';
            c.notify(error!, level: BannerLevel.error);
          } finally {
            if (ctx.mounted) update(() => busy = false);
          }
        }

        return AlertDialog(
          title: '存档路径',
          actions: [
            TextButton(
              onPressed: busy ? null : () => Navigator.pop(ctx),
              child: const Text('关闭'),
            ),
          ],
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                AppPlatform.isWeb
                    ? '当前平台使用浏览器本地存储'
                    : displayArchivePath(c.archiveRootPath) ?? '本地存储',
              ),
              if (!AppPlatform.isWeb) ...[
                const SizedBox(height: 12),
                for (final option in [true, false]) ...[
                  Card(
                    onPressed: busy
                        ? null
                        : () => update(() => migrate = option),
                    shape: AppShape.all(10),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    isSelected: migrate == option,
                    child: Row(
                      children: [
                        Checkbox(
                          isCircle: true,
                          value: migrate == option,
                          onChanged: busy
                              ? null
                              : (_) => update(() => migrate = option),
                        ),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                option ? '迁移现有存档到新路径' : '直接读取新路径已有存档',
                                style: AppTextStyle.subheadline.of(
                                  ctx,
                                  emphasized: true,
                                ),
                              ),
                              if (option)
                                Text(
                                  '${c.folders.length} 个文件夹 · ${c.archives.length} 首',
                                  style: AppTextStyle.caption1
                                      .of(ctx)
                                      .copyWith(
                                        color: ctx.colorScheme.onSurfaceVariant,
                                      ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
                const SizedBox(height: 4),
                TonalButton(
                  label: AppPlatform.isAndroid ? '应用内部文档目录' : '恢复默认目录',
                  onPressed: busy ? null : () => change('default'),
                ),
                if (AppPlatform.isAndroid) ...[
                  const SizedBox(height: 8),
                  TonalButton(
                    label: '应用专属外部目录',
                    onPressed: busy ? null : () => change('external'),
                  ),
                ],
                const SizedBox(height: 8),
                TonalButton(
                  label: '选择自定义目录',
                  onPressed: busy ? null : () => change('custom'),
                ),
              ],
              if (error != null) Text(error!),
            ],
          ),
        );
      },
    ),
  );
}

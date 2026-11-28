import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:prism_ui/prism_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../constants/app_info.dart';
import '../../platform/app_platform.dart';
import '../../services/app_update_service.dart';
import '../../state/callbook_controller.dart';
import '../theme/app_tokens.dart';
import 'app_dialog.dart';

/// Shows the in-app update dialog for the currently discovered release,
/// including release notes, download progress with cancel, skip-version, and
/// browser/link fallbacks.
Future<void> showAppUpdateDialog(
  BuildContext context,
  CallbookController controller, {
  Future<void> Function(String url)? onLaunchExternalUrl,
}) {
  return showAppDialog<void>(
    context: context,
    dismissible: !controller.isDownloadingUpdate,
    builder: (dialogCtx) => _AppUpdateDialogContent(
      controller: controller,
      onLaunchExternalUrl: onLaunchExternalUrl,
    ),
  );
}

class _AppUpdateDialogContent extends StatelessWidget {
  const _AppUpdateDialogContent({
    required this.controller,
    this.onLaunchExternalUrl,
  });

  final CallbookController controller;
  final Future<void> Function(String url)? onLaunchExternalUrl;

  Future<void> _openExternalUrl(String url) async {
    if (onLaunchExternalUrl != null) {
      await onLaunchExternalUrl!(url);
      return;
    }
    if (AppPlatform.isWidgetTest) return;
    try {
      final launched = await launchUrl(
        Uri.parse(url),
        mode: LaunchMode.externalApplication,
      );
      if (!launched) {
        await Clipboard.setData(ClipboardData(text: url));
        controller.notify('无法拉起浏览器，已复制链接到剪贴板', level: BannerLevel.info);
      }
    } catch (_) {
      await Clipboard.setData(ClipboardData(text: url));
      controller.notify('无法拉起浏览器，已复制链接到剪贴板', level: BannerLevel.info);
    }
  }

  Future<void> _copyLink(String url) async {
    await Clipboard.setData(ClipboardData(text: url));
    controller.setStatus('已复制更新链接');
    controller.notify('已复制下载链接', level: BannerLevel.success);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    return ListenableBuilder(
      listenable: controller.updateListenable,
      builder: (ctx, _) {
        final release = controller.availableUpdate;
        if (release == null) {
          return AlertDialog(
            title: '检查更新',
            actions: [
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('关闭'),
              ),
            ],
            child: Text(
              '当前版本 ${controller.appVersion} 已是最新版本。',
              style: AppTextStyle.caption1.of(ctx).copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          );
        }

        final asset = release.asset;
        final isDownloading = controller.isDownloadingUpdate;
        final isInstalling = controller.isInstallingUpdate;
        final isReadyToInstall = controller.hasDownloadedUpdateForAvailable;
        final progress = controller.updateDownloadProgress;
        final received = controller.updateReceivedBytes;
        final total = controller.updateTotalBytes;
        final percentLabel =
            progress != null ? '${(progress * 100).round()}%' : '下载中…';
        final fallbackLink = asset?.downloadUrl ?? release.htmlUrl;
        final notes = release.releaseNotes.trim().isNotEmpty
            ? release.releaseNotes.trim()
            : '本次发布未附带更新说明，可前往 GitHub Release 页面查看完整变更。';

        final actions = <Widget>[
          if (isDownloading)
            TextButton(
              onPressed: controller.cancelUpdateDownload,
              child: const Text('取消下载'),
            )
          else ...[
            TextButton(
              onPressed: isInstalling
                  ? null
                  : () {
                      unawaited(controller.skipUpdateVersion(release.tagName));
                      Navigator.of(ctx).pop();
                    },
              child: const Text('跳过此版本'),
            ),
            TextButton(
              onPressed: isInstalling ? null : () => Navigator.of(ctx).pop(),
              child: const Text('稍后'),
            ),
            if (release.hasDownloadableAsset)
              FilledButton(
                onPressed: isInstalling
                    ? null
                    : () => unawaited(controller.downloadAndInstallUpdate()),
                child: Text(
                  isInstalling
                      ? '正在拉起安装…'
                      : (isReadyToInstall ? '立即安装' : '立即更新'),
                ),
              )
            else
              FilledButton(
                onPressed: () => unawaited(_openExternalUrl(release.htmlUrl)),
                child: const Text('前往下载页'),
              ),
          ],
        ];

        return PopScope(
          canPop: !isDownloading && !isInstalling,
          child: AlertDialog(
            title: '发现新版本 ${release.displayVersion}',
            actions: actions,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    TonalChip(
                      label: '${controller.appVersion} -> ${release.displayVersion}',
                      color: scheme.primaryContainer,
                      foregroundColor: scheme.onPrimaryContainer,
                    ),
                    if (release.isPrerelease)
                      TonalChip(
                        label: 'Beta 预发布',
                        color: scheme.secondaryContainer,
                        foregroundColor: scheme.onSecondaryContainer,
                      ),
                    if (asset != null)
                      TonalChip(
                        label: asset.formattedSize,
                        color: scheme.surfaceContainerHigh,
                        foregroundColor: scheme.onSurfaceVariant,
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                Container(
                  constraints: const BoxConstraints(maxHeight: 168),
                  padding: const EdgeInsets.all(10),
                  decoration: ShapeDecoration(
                    color: scheme.surfaceContainerHigh.withValues(alpha: 0.65),
                    shape: AppTokens.shapeSection,
                  ),
                  child: SingleChildScrollView(
                    child: Text(
                      notes,
                      style: AppTextStyle.caption1.of(ctx).copyWith(
                        color: scheme.onSurface,
                        height: 1.45,
                      ),
                    ),
                  ),
                ),
                if (isDownloading || isReadyToInstall) ...[
                  const SizedBox(height: 12),
                  LinearProgressIndicator(
                    value: isReadyToInstall ? 1.0 : progress,
                    minHeight: 6,
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          isReadyToInstall ? '安装包已就绪' : '正在下载安装包…',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppTextStyle.caption2.of(ctx).copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        isReadyToInstall
                            ? '100%'
                            : (total > 0
                                ? '${formatUpdateByteSize(received)} / ${formatUpdateByteSize(total)} · $percentLabel'
                                : '${formatUpdateByteSize(received)} · $percentLabel'),
                        style: AppTextStyle.caption2.of(ctx).copyWith(
                          color: scheme.onSurfaceVariant,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ],
                if (controller.updateError != null) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: ShapeDecoration(
                      color: scheme.errorContainer.withValues(alpha: 0.75),
                      shape: AppTokens.shapeSection,
                    ),
                    child: Text(
                      controller.updateError!,
                      style: AppTextStyle.caption2.of(ctx).copyWith(
                        color: scheme.onErrorContainer,
                        height: 1.4,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    TonalChip(
                      label: '浏览器打开 Release 页',
                      color: scheme.surfaceContainerHigh,
                      foregroundColor: scheme.onSurface,
                      onPressed: () => unawaited(
                        _openExternalUrl(
                          release.htmlUrl.isNotEmpty
                              ? release.htmlUrl
                              : kGithubReleasesPageUrl,
                        ),
                      ),
                    ),
                    TonalChip(
                      label: '复制下载链接',
                      color: scheme.surfaceContainerHigh,
                      foregroundColor: scheme.onSurface,
                      onPressed: () => unawaited(_copyLink(fallbackLink)),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

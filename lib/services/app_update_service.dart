import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show immutable;
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../constants/app_info.dart';
import '../platform/app_platform.dart';

/// Supported target platforms for release asset matching and installation.
enum UpdateTargetPlatform {
  android,
  windows,
  unsupported,
}

/// Result of handing off a downloaded installer package to the OS.
enum UpdateInstallOutcome {
  launched,
  permissionRequired,
  unsupported,
}

/// User-facing exception thrown when an update check or download fails.
class AppUpdateException implements Exception {
  const AppUpdateException(this.message, {this.cause});

  final String message;
  final Object? cause;

  @override
  String toString() => message;
}

/// Exception thrown when an in-progress update download is cancelled.
class UpdateDownloadCancelledException implements Exception {
  const UpdateDownloadCancelledException();

  @override
  String toString() => '下载已取消';
}

/// Cancellation handle for an active streaming download.
class UpdateDownloadCancelToken {
  bool _cancelled = false;
  final List<void Function()> _listeners = <void Function()>[];

  bool get isCancelled => _cancelled;

  void addListener(void Function() listener) {
    if (_cancelled) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  void removeListener(void Function() listener) {
    _listeners.remove(listener);
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final copy = List<void Function()>.from(_listeners);
    _listeners.clear();
    for (final listener in copy) {
      try {
        listener();
      } catch (_) {}
    }
  }
}

/// Strict semantic version model supporting stable (`v1.0.4`, `1.0.4`) and
/// prerelease (`beta-v1.0.17`, `beta-1.0.17`, `1.0.4-beta.1`) formats.
@immutable
class AppSemanticVersion implements Comparable<AppSemanticVersion> {
  const AppSemanticVersion({
    required this.major,
    required this.minor,
    required this.patch,
    this.prerelease = const <String>[],
  });

  final int major;
  final int minor;
  final int patch;
  final List<String> prerelease;

  bool get isPrerelease => prerelease.isNotEmpty;

  String get canonicalString {
    final base = '$major.$minor.$patch';
    if (prerelease.isEmpty) return base;
    return '$base-${prerelease.join('.')}';
  }

  static final RegExp _corePattern = RegExp(r'^(\d+)\.(\d+)\.(\d+)$');
  static final RegExp _numericIdentPattern = RegExp(r'^\d+$');
  static final RegExp _prereleaseIdentPattern = RegExp(r'^[0-9A-Za-z-]+$');

  /// Returns whether a raw version or tag string represents a prerelease build.
  static bool isPrereleaseVersionString(String raw) {
    final parsed = tryParse(raw);
    if (parsed != null) return parsed.isPrerelease;
    final lower = raw.trim().toLowerCase();
    return lower.startsWith('beta-') || lower.contains('-beta');
  }

  /// Parses a strict SemVer string, accepting optional `v` or `beta-`/`beta-v`
  /// prefixes used by GitHub Actions release tags.
  static AppSemanticVersion? tryParse(String raw) {
    var s = raw.trim();
    if (s.isEmpty) return null;

    // Strip build metadata (+build.123), which does not affect precedence.
    final plusIndex = s.indexOf('+');
    if (plusIndex >= 0) {
      s = s.substring(0, plusIndex);
    }

    final prefixPrerelease = <String>[];
    final lower = s.toLowerCase();
    if (lower.startsWith('beta-v')) {
      prefixPrerelease.add('beta');
      s = s.substring(6);
    } else if (lower.startsWith('beta-')) {
      prefixPrerelease.add('beta');
      s = s.substring(5);
    } else if (lower.startsWith('v')) {
      s = s.substring(1);
    }

    final hyphenIndex = s.indexOf('-');
    final corePart = hyphenIndex >= 0 ? s.substring(0, hyphenIndex) : s;
    final suffixPart = hyphenIndex >= 0 ? s.substring(hyphenIndex + 1) : '';

    final coreMatch = _corePattern.firstMatch(corePart);
    if (coreMatch == null) return null;

    final major = int.tryParse(coreMatch.group(1)!);
    final minor = int.tryParse(coreMatch.group(2)!);
    final patch = int.tryParse(coreMatch.group(3)!);
    if (major == null || minor == null || patch == null) return null;

    final prerelease = <String>[...prefixPrerelease];
    if (hyphenIndex >= 0) {
      if (suffixPart.isEmpty) return null;
      final parts = suffixPart.split('.');
      for (final part in parts) {
        if (part.isEmpty || !_prereleaseIdentPattern.hasMatch(part)) {
          return null;
        }
        prerelease.add(part.toLowerCase());
      }
    }

    return AppSemanticVersion(
      major: major,
      minor: minor,
      patch: patch,
      prerelease: List<String>.unmodifiable(prerelease),
    );
  }

  @override
  int compareTo(AppSemanticVersion other) {
    if (major != other.major) return major.compareTo(other.major);
    if (minor != other.minor) return minor.compareTo(other.minor);
    if (patch != other.patch) return patch.compareTo(other.patch);

    // SemVer 2.0.0: a normal version has higher precedence than a prerelease.
    if (prerelease.isEmpty && other.prerelease.isEmpty) return 0;
    if (prerelease.isEmpty) return 1;
    if (other.prerelease.isEmpty) return -1;

    final minLen = prerelease.length < other.prerelease.length
        ? prerelease.length
        : other.prerelease.length;
    for (var i = 0; i < minLen; i++) {
      final a = prerelease[i];
      final b = other.prerelease[i];
      if (a == b) continue;
      final aNum = _numericIdentPattern.hasMatch(a) ? int.tryParse(a) : null;
      final bNum = _numericIdentPattern.hasMatch(b) ? int.tryParse(b) : null;
      if (aNum != null && bNum != null) {
        return aNum.compareTo(bNum);
      }
      if (aNum != null) return -1;
      if (bNum != null) return 1;
      return a.compareTo(b);
    }
    return prerelease.length.compareTo(other.prerelease.length);
  }

  bool operator >(AppSemanticVersion other) => compareTo(other) > 0;
  bool operator <(AppSemanticVersion other) => compareTo(other) < 0;
  bool operator >=(AppSemanticVersion other) => compareTo(other) >= 0;
  bool operator <=(AppSemanticVersion other) => compareTo(other) <= 0;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! AppSemanticVersion) return false;
    if (major != other.major ||
        minor != other.minor ||
        patch != other.patch ||
        prerelease.length != other.prerelease.length) {
      return false;
    }
    for (var i = 0; i < prerelease.length; i++) {
      if (prerelease[i] != other.prerelease[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
        major,
        minor,
        patch,
        Object.hashAll(prerelease),
      );

  @override
  String toString() => canonicalString;
}

/// Downloadable release artifact matched for the current platform.
@immutable
class UpdateAssetInfo {
  const UpdateAssetInfo({
    required this.name,
    required this.downloadUrl,
    required this.sizeBytes,
    this.contentType = '',
  });

  final String name;
  final String downloadUrl;
  final int sizeBytes;
  final String contentType;

  String get formattedSize => formatUpdateByteSize(sizeBytes);
}

/// Parsed GitHub Release metadata relevant to app updates.
@immutable
class AppReleaseInfo {
  const AppReleaseInfo({
    required this.tagName,
    required this.version,
    required this.title,
    required this.releaseNotes,
    required this.htmlUrl,
    required this.isPrerelease,
    required this.publishedAt,
    required this.asset,
  });

  final String tagName;
  final AppSemanticVersion version;
  final String title;
  final String releaseNotes;
  final String htmlUrl;
  final bool isPrerelease;
  final DateTime? publishedAt;
  final UpdateAssetInfo? asset;

  String get displayVersion =>
      tagName.trim().isNotEmpty ? tagName.trim() : 'v${version.canonicalString}';

  bool get hasDownloadableAsset =>
      asset != null && asset!.downloadUrl.trim().isNotEmpty;
}

/// Result of checking GitHub Releases against the running version.
@immutable
class AppUpdateCheckResult {
  const AppUpdateCheckResult({
    required this.currentVersionRaw,
    required this.currentVersion,
    required this.latestRelease,
    required this.hasUpdate,
    required this.includePrerelease,
    required this.checkedAt,
  });

  final String currentVersionRaw;
  final AppSemanticVersion currentVersion;
  final AppReleaseInfo? latestRelease;
  final bool hasUpdate;
  final bool includePrerelease;
  final DateTime checkedAt;
}

/// Formats byte sizes in human-readable units (B / KB / MB / GB).
String formatUpdateByteSize(int bytes) {
  if (bytes <= 0) return '未知大小';
  const kb = 1024;
  const mb = 1024 * 1024;
  const gb = 1024 * 1024 * 1024;
  if (bytes >= gb) {
    return '${(bytes / gb).toStringAsFixed(2)} GB';
  }
  if (bytes >= mb) {
    return '${(bytes / mb).toStringAsFixed(1)} MB';
  }
  if (bytes >= kb) {
    return '${(bytes / kb).toStringAsFixed(0)} KB';
  }
  return '$bytes B';
}

/// Pure-Dart GitHub Releases updater with streaming download and native
/// Android/Windows install handoff.
class AppUpdateService {
  AppUpdateService({
    http.Client Function()? httpClientFactory,
    String? currentVersionOverride,
    UpdateTargetPlatform? targetPlatformOverride,
    Future<Directory> Function()? tempDirectoryProvider,
    Future<UpdateInstallOutcome> Function(String filePath)?
        androidInstallerOverride,
    Future<void> Function(String filePath)? windowsLauncherOverride,
    Future<void> Function()? windowsExitOverride,
    DateTime Function()? clock,
    Duration requestTimeout = const Duration(seconds: 15),
    String releasesApiUrl = kGithubReleasesApiUrl,
    String releasesPageUrl = kGithubReleasesPageUrl,
  })  : _httpClientFactory = httpClientFactory ?? http.Client.new,
        _currentVersionOverride = currentVersionOverride,
        _targetPlatformOverride = targetPlatformOverride,
        _tempDirectoryProvider = tempDirectoryProvider ?? getTemporaryDirectory,
        _androidInstallerOverride = androidInstallerOverride,
        _windowsLauncherOverride = windowsLauncherOverride,
        _windowsExitOverride = windowsExitOverride,
        _clock = clock ?? DateTime.now,
        _requestTimeout = requestTimeout,
        _releasesApiUrl = releasesApiUrl,
        _releasesPageUrl = releasesPageUrl;

  static const MethodChannel _androidChannel = MethodChannel(
    'com.livecall.studio/app_updater',
  );

  static final RegExp _stableTagPattern = RegExp(
    r'^v\d+\.\d+\.\d+$',
    caseSensitive: false,
  );
  static final RegExp _betaTagPattern = RegExp(
    r'^beta-v\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$',
    caseSensitive: false,
  );

  final http.Client Function() _httpClientFactory;
  final String? _currentVersionOverride;
  final UpdateTargetPlatform? _targetPlatformOverride;
  final Future<Directory> Function() _tempDirectoryProvider;
  final Future<UpdateInstallOutcome> Function(String filePath)?
      _androidInstallerOverride;
  final Future<void> Function(String filePath)? _windowsLauncherOverride;
  final Future<void> Function()? _windowsExitOverride;
  final DateTime Function() _clock;
  final Duration _requestTimeout;
  final String _releasesApiUrl;
  final String _releasesPageUrl;

  String get currentVersionRaw => _currentVersionOverride ?? kAppVersion;

  bool get isCurrentVersionBeta =>
      AppSemanticVersion.isPrereleaseVersionString(currentVersionRaw);

  UpdateTargetPlatform get targetPlatform {
    if (_targetPlatformOverride != null) return _targetPlatformOverride;
    if (AppPlatform.isAndroid) return UpdateTargetPlatform.android;
    if (AppPlatform.isWindows) return UpdateTargetPlatform.windows;
    return UpdateTargetPlatform.unsupported;
  }

  /// Checks GitHub Releases for a newer version according to [includePrerelease].
  Future<AppUpdateCheckResult> checkForUpdates({
    required bool includePrerelease,
  }) async {
    final currentVersion = AppSemanticVersion.tryParse(currentVersionRaw) ??
        const AppSemanticVersion(major: 0, minor: 0, patch: 0);

    final client = _httpClientFactory();
    try {
      final listUri = Uri.parse('$_releasesApiUrl?per_page=30');
      final response = await client
          .get(listUri, headers: _buildApiHeaders())
          .timeout(_requestTimeout);

      final rawReleases = _decodeReleasesResponse(response);
      var selected = selectLatestRelease(
        rawReleases,
        includePrerelease: includePrerelease,
        platform: targetPlatform,
        fallbackHtmlUrl: _releasesPageUrl,
      );

      // If more than 30 consecutive prereleases pushed the latest stable
      // release off the first page, fall back to `/releases/latest`.
      if (selected == null && !includePrerelease) {
        final latestUri = Uri.parse('$_releasesApiUrl/latest');
        final latestResp = await client
            .get(latestUri, headers: _buildApiHeaders())
            .timeout(_requestTimeout);
        if (latestResp.statusCode == 200) {
          final latestList = _decodeReleasesResponse(latestResp);
          selected = selectLatestRelease(
            latestList,
            includePrerelease: false,
            platform: targetPlatform,
            fallbackHtmlUrl: _releasesPageUrl,
          );
        } else if (latestResp.statusCode != 404) {
          _throwForHttpStatus(latestResp.statusCode);
        }
      }

      final hasUpdate =
          selected != null && selected.version.compareTo(currentVersion) > 0;

      return AppUpdateCheckResult(
        currentVersionRaw: currentVersionRaw,
        currentVersion: currentVersion,
        latestRelease: selected,
        hasUpdate: hasUpdate,
        includePrerelease: includePrerelease,
        checkedAt: _clock(),
      );
    } on AppUpdateException {
      rethrow;
    } on TimeoutException catch (e) {
      throw AppUpdateException('连接 GitHub 超时，请检查网络后重试', cause: e);
    } on SocketException catch (e) {
      throw AppUpdateException('网络连接失败，无法访问 GitHub Releases', cause: e);
    } on FormatException catch (e) {
      throw AppUpdateException('更新元数据解析失败', cause: e);
    } catch (e) {
      throw AppUpdateException('检查更新失败：$e', cause: e);
    } finally {
      client.close();
    }
  }

  /// Selects the newest eligible release from raw GitHub API JSON objects.
  static AppReleaseInfo? selectLatestRelease(
    List<Map<String, dynamic>> rawReleases, {
    required bool includePrerelease,
    required UpdateTargetPlatform platform,
    String fallbackHtmlUrl = kGithubReleasesPageUrl,
  }) {
    AppReleaseInfo? best;

    for (final raw in rawReleases) {
      if (raw['draft'] == true) continue;
      final tagName = (raw['tag_name'] as String? ?? '').trim();
      if (tagName.isEmpty) continue;

      final parsed = AppSemanticVersion.tryParse(tagName);
      if (parsed == null) continue;

      final isBetaTag = _betaTagPattern.hasMatch(tagName);
      final isStableTag = _stableTagPattern.hasMatch(tagName);
      final flaggedPrerelease =
          raw['prerelease'] == true || parsed.isPrerelease || isBetaTag;

      if (!includePrerelease) {
        if (flaggedPrerelease || !isStableTag) continue;
      } else {
        if (!isStableTag && !isBetaTag && !parsed.isPrerelease) continue;
      }

      final effectiveVersion =
          flaggedPrerelease && !parsed.isPrerelease
              ? AppSemanticVersion(
                  major: parsed.major,
                  minor: parsed.minor,
                  patch: parsed.patch,
                  prerelease: const <String>['prerelease'],
                )
              : parsed;

      final rawAssets = raw['assets'];
      final asset = selectAssetForPlatform(
        rawAssets is List ? rawAssets : const <dynamic>[],
        platform,
      );

      final title = (raw['name'] as String? ?? '').trim();
      final body = (raw['body'] as String? ?? '').trim();
      final htmlUrl = (raw['html_url'] as String? ?? '').trim();
      final publishedRaw = (raw['published_at'] as String? ?? '').trim();
      final publishedAt =
          publishedRaw.isEmpty ? null : DateTime.tryParse(publishedRaw);

      final candidate = AppReleaseInfo(
        tagName: tagName,
        version: effectiveVersion,
        title: title.isEmpty ? tagName : title,
        releaseNotes: body,
        htmlUrl: htmlUrl.isEmpty ? fallbackHtmlUrl : htmlUrl,
        isPrerelease: flaggedPrerelease,
        publishedAt: publishedAt,
        asset: asset,
      );

      if (best == null) {
        best = candidate;
        continue;
      }
      final cmp = candidate.version.compareTo(best.version);
      if (cmp > 0) {
        best = candidate;
      } else if (cmp == 0) {
        final candTime = candidate.publishedAt;
        final bestTime = best.publishedAt;
        if (candTime != null &&
            (bestTime == null || candTime.isAfter(bestTime))) {
          best = candidate;
        }
      }
    }

    return best;
  }

  /// Resolves the best release asset for [platform].
  ///
  /// - Android: `arm64-v8a.apk` -> `universal.apk` -> any `.apk`
  /// - Windows: `windows-x64-setup.exe` -> `setup.exe` -> any `.exe`
  static UpdateAssetInfo? selectAssetForPlatform(
    List<dynamic> rawAssets,
    UpdateTargetPlatform platform,
  ) {
    if (platform == UpdateTargetPlatform.unsupported) return null;

    final parsedAssets = <UpdateAssetInfo>[];
    for (final entry in rawAssets) {
      if (entry is! Map) continue;
      final name = (entry['name'] as String? ?? '').trim();
      final url = (entry['browser_download_url'] as String? ?? '').trim();
      if (name.isEmpty || url.isEmpty) continue;
      final uri = Uri.tryParse(url);
      if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http')) {
        continue;
      }
      final size = (entry['size'] as num?)?.toInt() ?? 0;
      final contentType = (entry['content_type'] as String? ?? '').trim();
      parsedAssets.add(
        UpdateAssetInfo(
          name: name,
          downloadUrl: url,
          sizeBytes: size < 0 ? 0 : size,
          contentType: contentType,
        ),
      );
    }

    if (parsedAssets.isEmpty) return null;

    UpdateAssetInfo? findMatch(bool Function(String lowerName) predicate) {
      for (final asset in parsedAssets) {
        if (predicate(asset.name.toLowerCase())) return asset;
      }
      return null;
    }

    return switch (platform) {
      UpdateTargetPlatform.android =>
        findMatch((n) => n.endsWith('arm64-v8a.apk')) ??
            findMatch((n) => n.endsWith('universal.apk')) ??
            findMatch((n) => n.endsWith('.apk')),
      UpdateTargetPlatform.windows =>
        findMatch((n) => n.endsWith('windows-x64-setup.exe')) ??
            findMatch((n) => n.endsWith('setup.exe')) ??
            findMatch((n) => n.endsWith('.exe')),
      UpdateTargetPlatform.unsupported => null,
    };
  }

  /// Downloads [asset] via streaming HTTP to a cache directory with real-time
  /// progress callbacks and cancellation support.
  Future<File> downloadAsset(
    UpdateAssetInfo asset, {
    required void Function(int receivedBytes, int totalBytes) onProgress,
    UpdateDownloadCancelToken? cancelToken,
  }) async {
    if (cancelToken?.isCancelled == true) {
      throw const UpdateDownloadCancelledException();
    }

    final uri = Uri.tryParse(asset.downloadUrl);
    if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http')) {
      throw const AppUpdateException('无效的下载链接');
    }

    final tempRoot = await _tempDirectoryProvider();
    final updatesDir = Directory(
      '${tempRoot.path}${Platform.pathSeparator}callbook_updates',
    );
    if (!await updatesDir.exists()) {
      await updatesDir.create(recursive: true);
    }

    final safeName = _sanitizeFileName(asset.name);
    final finalFile = File(
      '${updatesDir.path}${Platform.pathSeparator}$safeName',
    );
    final partFile = File('${finalFile.path}.part');
    if (await partFile.exists()) {
      await _safeDelete(partFile);
    }

    final client = _httpClientFactory();
    IOSink? sink;
    StreamSubscription<List<int>>? subscription;
    void Function()? onCancel;

    try {
      final request = http.Request('GET', uri)
        ..headers['User-Agent'] = 'CallbookMaker/$currentVersionRaw'
        ..headers['Accept'] = 'application/octet-stream';

      final streamed = await client.send(request).timeout(_requestTimeout);
      if (cancelToken?.isCancelled == true) {
        throw const UpdateDownloadCancelledException();
      }
      if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
        _throwForHttpStatus(streamed.statusCode);
      }

      final totalBytes = (streamed.contentLength != null &&
              streamed.contentLength! > 0)
          ? streamed.contentLength!
          : asset.sizeBytes;
      var receivedBytes = 0;
      onProgress(0, totalBytes);

      sink = partFile.openWrite();
      final completer = Completer<void>();

      onCancel = () {
        final sub = subscription;
        if (sub != null) {
          unawaited(sub.cancel());
        }
        client.close();
        if (!completer.isCompleted) {
          completer.completeError(const UpdateDownloadCancelledException());
        }
      };
      cancelToken?.addListener(onCancel);

      subscription = streamed.stream.listen(
        (chunk) {
          if (cancelToken?.isCancelled == true) {
            return;
          }
          sink?.add(chunk);
          receivedBytes += chunk.length;
          onProgress(receivedBytes, totalBytes);
        },
        onError: (Object err, StackTrace st) {
          if (!completer.isCompleted) {
            if (cancelToken?.isCancelled == true) {
              completer.completeError(const UpdateDownloadCancelledException());
            } else {
              completer.completeError(
                AppUpdateException('下载中断：$err', cause: err),
                st,
              );
            }
          }
        },
        onDone: () {
          if (!completer.isCompleted) {
            completer.complete();
          }
        },
        cancelOnError: true,
      );

      await completer.future;

      if (cancelToken?.isCancelled == true) {
        throw const UpdateDownloadCancelledException();
      }

      await sink.flush();
      await sink.close();
      sink = null;

      if (await finalFile.exists()) {
        await _safeDelete(finalFile);
      }
      return await partFile.rename(finalFile.path);
    } on UpdateDownloadCancelledException {
      await _cleanupPartial(sink, partFile);
      rethrow;
    } on AppUpdateException {
      await _cleanupPartial(sink, partFile);
      rethrow;
    } on TimeoutException catch (e) {
      await _cleanupPartial(sink, partFile);
      throw AppUpdateException('下载超时，请检查网络或改用浏览器下载', cause: e);
    } on SocketException catch (e) {
      await _cleanupPartial(sink, partFile);
      throw AppUpdateException('网络断开，安装包下载失败', cause: e);
    } catch (e) {
      await _cleanupPartial(sink, partFile);
      if (cancelToken?.isCancelled == true) {
        throw const UpdateDownloadCancelledException();
      }
      throw AppUpdateException('下载安装包失败：$e', cause: e);
    } finally {
      if (onCancel != null) {
        cancelToken?.removeListener(onCancel);
      }
      await subscription?.cancel();
      client.close();
    }
  }

  /// Launches the downloaded installer for the active platform.
  ///
  /// - Android: hands the APK path to native `FileProvider` + system package installer.
  /// - Windows: launches `setup.exe` detached and safely exits the current process.
  Future<UpdateInstallOutcome> launchInstaller(File installerFile) async {
    if (!await installerFile.exists()) {
      throw const AppUpdateException('安装包文件不存在，请重新下载');
    }

    switch (targetPlatform) {
      case UpdateTargetPlatform.android:
        if (_androidInstallerOverride != null) {
          return _androidInstallerOverride(installerFile.path);
        }
        try {
          final status = await _androidChannel.invokeMethod<String>(
            'installApk',
            <String, Object?>{'filePath': installerFile.path},
          );
          return switch (status) {
            'launched' => UpdateInstallOutcome.launched,
            'permission_required' => UpdateInstallOutcome.permissionRequired,
            _ => throw AppUpdateException('系统安装器返回未知状态：$status'),
          };
        } on PlatformException catch (e) {
          throw AppUpdateException(
            e.message ?? '拉起 Android 安装器失败',
            cause: e,
          );
        }

      case UpdateTargetPlatform.windows:
        if (_windowsLauncherOverride != null) {
          await _windowsLauncherOverride(installerFile.path);
        } else {
          await _launchWindowsExecutable(installerFile.path);
        }
        if (_windowsExitOverride != null) {
          await _windowsExitOverride();
        } else {
          // Give the detached installer handle time to spawn before exiting so
          // Inno Setup can overwrite the running binary without file locks.
          await Future<void>.delayed(const Duration(milliseconds: 250));
          exit(0);
        }
        return UpdateInstallOutcome.launched;

      case UpdateTargetPlatform.unsupported:
        return UpdateInstallOutcome.unsupported;
    }
  }

  Future<void> _launchWindowsExecutable(String filePath) async {
    try {
      await Process.start(
        filePath,
        const <String>[],
        mode: ProcessStartMode.detached,
      );
      return;
    } on ProcessException catch (e) {
      // Win32 ERROR_ELEVATION_REQUIRED (740): installer manifest requires UAC.
      if (e.errorCode != 740) rethrow;
    }

    final escapedPath = filePath.replaceAll("'", "''");
    final command = "Start-Process -FilePath '$escapedPath'";
    final encoded = _encodePowerShellUtf16LeBase64(command);
    await Process.start(
      'powershell.exe',
      <String>[
        '-NoProfile',
        '-WindowStyle',
        'Hidden',
        '-EncodedCommand',
        encoded,
      ],
      mode: ProcessStartMode.detached,
    );
  }

  static String _encodePowerShellUtf16LeBase64(String script) {
    final codeUnits = script.codeUnits;
    final bytes = Uint8List(codeUnits.length * 2);
    for (var i = 0; i < codeUnits.length; i++) {
      final unit = codeUnits[i];
      bytes[i * 2] = unit & 0xFF;
      bytes[i * 2 + 1] = (unit >> 8) & 0xFF;
    }
    return base64Encode(bytes);
  }

  Map<String, String> _buildApiHeaders() => <String, String>{
        'Accept': 'application/vnd.github+json',
        'X-GitHub-Api-Version': '2022-11-28',
        'User-Agent': 'CallbookMaker/$currentVersionRaw',
      };

  List<Map<String, dynamic>> _decodeReleasesResponse(http.Response response) {
    if (response.statusCode == 404) {
      return const <Map<String, dynamic>>[];
    }
    if (response.statusCode != 200) {
      _throwForHttpStatus(response.statusCode);
    }
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    if (decoded is List) {
      return <Map<String, dynamic>>[
        for (final item in decoded)
          if (item is Map<String, dynamic>) item,
      ];
    }
    if (decoded is Map<String, dynamic>) {
      return <Map<String, dynamic>>[decoded];
    }
    throw const FormatException('Unexpected GitHub Releases JSON root');
  }

  Never _throwForHttpStatus(int statusCode) {
    if (statusCode == 403 || statusCode == 429) {
      throw const AppUpdateException('GitHub API 请求频率受限，请稍后再试或使用浏览器检查');
    }
    throw AppUpdateException('GitHub 服务返回异常状态码 ($statusCode)');
  }

  static String _sanitizeFileName(String raw) {
    final normalized = raw.replaceAll('\\', '/');
    final base = normalized.split('/').last.trim();
    final safe = base.replaceAll(RegExp(r'[^0-9A-Za-z._-]'), '_');
    return safe.isEmpty ? 'CallbookMaker-update.bin' : safe;
  }

  Future<void> _cleanupPartial(IOSink? sink, File partFile) async {
    try {
      await sink?.close();
    } catch (_) {}
    await _safeDelete(partFile);
  }

  Future<void> _safeDelete(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }
}

import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:path_provider/path_provider.dart';
import '../platform/app_platform.dart';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/callbook_models.dart';

class ProjectStorage {
  static const _projectKey = 'live_call_studio_project_v1';
  static const _presetsKey = 'live_call_studio_custom_presets_v1';
  static const _layersKey = 'live_call_studio_display_layers_v1';
  static const _themeKey = 'live_call_studio_theme_v1';
  static const _neteaseCookieKey = 'live_call_studio_netease_cookie_v1';
  static const _qqMusicCookieKey = 'live_call_studio_qqmusic_cookie_v1';
  static const _archivesKey = 'live_call_studio_archives_v1';
  static const _archiveSessionKey = 'live_call_studio_archive_session_v1';
  static const _onboardingKey = 'live_call_studio_onboarding_v1';
  static const _cueOutputCompensationMsKey =
      'live_call_studio_cue_output_offset_ms_v1';
  static const _autoCheckUpdatesKey = 'live_call_studio_auto_check_updates_v1';
  static const _includeBetaUpdatesKey =
      'live_call_studio_include_beta_updates_v1';
  static const _skippedUpdateVersionKey =
      'live_call_studio_skipped_update_version_v1';

  Future<bool> loadAutoCheckUpdates() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_autoCheckUpdatesKey) ?? true;
  }

  Future<void> saveAutoCheckUpdates(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoCheckUpdatesKey, enabled);
  }

  Future<bool?> loadIncludeBetaUpdates() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_includeBetaUpdatesKey);
  }

  Future<void> saveIncludeBetaUpdates(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_includeBetaUpdatesKey, enabled);
  }

  Future<String?> loadSkippedUpdateVersion() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_skippedUpdateVersionKey)?.trim();
    return (raw == null || raw.isEmpty) ? null : raw;
  }

  Future<void> saveSkippedUpdateVersion(String? versionTag) async {
    final prefs = await SharedPreferences.getInstance();
    final trimmed = versionTag?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      await prefs.remove(_skippedUpdateVersionKey);
    } else {
      await prefs.setString(_skippedUpdateVersionKey, trimmed);
    }
  }

  Future<int> loadCueOutputCompensationMs() async {
    final prefs = await SharedPreferences.getInstance();
    final value = prefs.getInt(_cueOutputCompensationMsKey) ?? 0;
    return clampCueOutputCompensationMs(value);
  }

  Future<void> saveCueOutputCompensationMs(int ms) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(
      _cueOutputCompensationMsKey,
      clampCueOutputCompensationMs(ms),
    );
  }

  Future<bool> hasSavedProjectKey() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.containsKey(_projectKey);
  }

  Future<bool> loadOnboardingCompleted() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_onboardingKey) ?? false;
  }

  Future<void> saveOnboardingCompleted(bool completed) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_onboardingKey, completed);
  }

  Future<CallProject?> loadProject() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_projectKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      return CallProject.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }

  Future<void> saveProject(CallProject project) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_projectKey, jsonEncode(project.toJson()));
  }

  Future<List<CallPreset>> loadCustomPresets() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_presetsKey);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final list = jsonDecode(raw) as List<dynamic>;
      return [
        for (final item in list)
          if (item is Map<String, dynamic>) CallPreset.fromJson(item),
      ];
    } catch (_) {
      return const [];
    }
  }

  Future<void> saveCustomPresets(List<CallPreset> presets) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _presetsKey,
      jsonEncode([for (final p in presets) p.toJson()]),
    );
  }

  Future<DisplayLayers> loadDisplayLayers() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_layersKey);
    if (raw == null || raw.isEmpty) return const DisplayLayers();
    try {
      return DisplayLayers.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return const DisplayLayers();
    }
  }

  Future<void> saveDisplayLayers(DisplayLayers layers) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_layersKey, jsonEncode(layers.toJson()));
  }

  Future<Map<String, dynamic>?> loadThemePrefs() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_themeKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      return jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  Future<void> saveThemePrefs(Map<String, dynamic> themeJson) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_themeKey, jsonEncode(themeJson));
  }

  Future<String?> loadNeteaseCookie() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_neteaseCookieKey);
  }

  Future<void> saveNeteaseCookie(String cookie) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_neteaseCookieKey, cookie);
  }

  Future<String?> loadQqMusicCookie() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_qqMusicCookieKey);
  }

  Future<void> saveQqMusicCookie(String cookie) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_qqMusicCookieKey, cookie);
  }

  ProjectStorage({this.documentsDirectory});
  final Future<Directory> Function()? documentsDirectory;
  static const _archiveRootPathKey = 'live_call_studio_archive_root_path_v1';
  static const _foldersKey = 'live_call_studio_folders_v1';
  Directory? _root;
  bool _ready = false;
  String? recoveryMessage;
  static const _recoveryMessageKey = 'live_call_studio_archive_recovery_v1';
  static const _recoveryEntriesKey = 'live_call_studio_recovery_archives_v1';
  static const _recoveryFoldersKey = 'live_call_studio_recovery_folders_v1';
  bool isCustomArchivePath = false;
  String? get archiveRootPath => _root?.path;
  List<CallbookFolder> folders = [];
  Map<String, CallbookArchiveEntry> _known = {};
  Future<void> _tail = Future.value();

  Future<T> _serial<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  Future<Directory> _defaultRoot() async {
    final docs =
        await (documentsDirectory ?? getApplicationDocumentsDirectory)();
    return Directory('${docs.path}/CallbookMaker/archives');
  }

  Future<String?> validateWritableDirectory(String path) async {
    try {
      if (path.trim().isEmpty) return '目录路径为空';
      final dir = Directory(path);
      await dir.create(recursive: true);
      final probe = await dir.createTemp('.callbook-probe-');
      try {
        await File('${probe.path}/write').writeAsString('ok', flush: true);
      } finally {
        await probe.delete(recursive: true);
      }
      return null;
    } catch (e) {
      return '目录不可写：$e';
    }
  }

  static String _stem(String id) =>
      RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(id) &&
          !RegExp(
            r'^(con|prn|aux|nul|com\d|lpt\d)$',
            caseSensitive: false,
          ).hasMatch(id)
      ? id
      : '~${base64Url.encode(utf8.encode(id))}';
  File _file(Directory root, String id) =>
      File('${root.path}/archives/${_stem(id)}.json');
  Future<void> _write(File file, Object value) async {
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(value), flush: true);
    await tmp.rename(file.path);
  }

  List<CallbookFolder> _decodeFolders(String raw) => (jsonDecode(raw) as List)
      .map((e) => CallbookFolder.fromJson(e as Map<String, dynamic>))
      .toList();
  List<CallbookArchiveEntry> _decodeEntries(String raw) =>
      (jsonDecode(raw) as List)
          .map((e) => CallbookArchiveEntry.fromJson(e as Map<String, dynamic>))
          .toList();

  Future<(List<CallbookFolder>, Map<String, CallbookArchiveEntry>)> _read(
    Directory root,
  ) async {
    final index = File('${root.path}/folders.json');
    final fs = await index.exists()
        ? _decodeFolders(await index.readAsString())
        : <CallbookFolder>[];
    final dir = Directory('${root.path}/archives');
    final entries = <String, CallbookArchiveEntry>{};
    if (await dir.exists()) {
      await for (final file in dir.list(followLinks: false)) {
        if (file is! File || !file.path.endsWith('.json')) continue;
        final entry = CallbookArchiveEntry.fromJson(
          jsonDecode(await file.readAsString()) as Map<String, dynamic>,
        );
        if (file.uri.pathSegments.last != '${_stem(entry.id)}.json' ||
            entries.containsKey(entry.id)) {
          throw FormatException('存档文件与 ID 不匹配：${file.path}');
        }
        entries[entry.id] = entry;
      }
    }
    return (fs, entries);
  }

  Future<void> _initialize() async {
    if (_ready) return;
    final prefs = await SharedPreferences.getInstance();
    final path = prefs.getString(_archiveRootPathKey);
    recoveryMessage = prefs.getString(_recoveryMessageKey);
    if (recoveryMessage != null) {
      folders = _decodeFolders(
        prefs.getString(_recoveryFoldersKey) ??
            prefs.getString(_foldersKey) ??
            '[]',
      );
      _known = {
        for (final e in _decodeEntries(
          prefs.getString(_recoveryEntriesKey) ??
              prefs.getString(_archivesKey) ??
              '[]',
        ))
          e.id: e,
      };
      _ready = true;
      return;
    }
    Directory? root;
    if (!AppPlatform.isWeb &&
        (documentsDirectory != null || !AppPlatform.isWidgetTest)) {
      if (path != null) {
        root = Directory(path);
      } else {
        try {
          root = await _defaultRoot();
        } on MissingPluginException {
          root = null;
        }
      }
    }
    final legacy = prefs.getString(_archivesKey) ?? '[]';
    try {
      if (root == null) {
        folders = _decodeFolders(prefs.getString(_foldersKey) ?? '[]');
        _known = {for (final e in _decodeEntries(legacy)) e.id: e};
      } else {
        await root.create(recursive: true);
        final index = File('${root.path}/folders.json');
        final (fs, entries) = await _read(root);
        final pending = File('${root.path}/.legacy-migration');
        if (!await index.exists() &&
            path == null &&
            (entries.isEmpty || await pending.exists())) {
          await pending.writeAsString('v1', flush: true);
          for (final e in _decodeEntries(legacy)) {
            if (!entries.containsKey(e.id)) {
              await _write(_file(root, e.id), e.toJson());
              entries[e.id] = e;
            }
          }
          fs.addAll(_decodeFolders(prefs.getString(_foldersKey) ?? '[]'));
          await _write(index, fs);
          await pending.delete();
        }
        folders = fs;
        _known = entries;
      }
    } on FileSystemException catch (error) {
      // A removable drive or an Android document grant may disappear between sessions.
      // Preserve both the unavailable library and its migration backup.
      recoveryMessage = '原存档目录无法读取，暂用本地恢复存储：$error';
      folders = _decodeFolders(
        prefs.getString(_recoveryFoldersKey) ??
            prefs.getString(_foldersKey) ??
            '[]',
      );
      _known = {
        for (final e in _decodeEntries(
          prefs.getString(_recoveryEntriesKey) ?? legacy,
        ))
          e.id: e,
      };
      await prefs.setString(_recoveryMessageKey, recoveryMessage!);
      root = null;
    }
    _root = root;
    isCustomArchivePath = root != null && path != null;
    _ready = true;
  }

  Future<List<CallbookArchiveEntry>> loadArchives() => _serial(() async {
    await _initialize();
    return _known.values.toList();
  });
  Future<void> saveArchives(List<CallbookArchiveEntry> entries) =>
      _serial(() async {
        await _initialize();
        final next = {for (final e in entries) e.id: e};
        final root = _root;
        if (root == null) {
          await (await SharedPreferences.getInstance()).setString(
            recoveryMessage == null ? _archivesKey : _recoveryEntriesKey,
            jsonEncode(entries),
          );
        } else {
          for (final e in next.values) {
            if (!identical(e, _known[e.id])) {
              await _write(_file(root, e.id), e.toJson());
            }
          }
          for (final id in _known.keys.where((id) => !next.containsKey(id))) {
            final file = _file(root, id);
            if (await file.exists()) await file.delete();
          }
        }
        _known = next;
      });
  Future<void> saveFolders(List<CallbookFolder> next) => _serial(() async {
    await _initialize();
    if (_root == null) {
      await (await SharedPreferences.getInstance()).setString(
        recoveryMessage == null ? _foldersKey : _recoveryFoldersKey,
        jsonEncode(next),
      );
    } else {
      await _write(File('${_root!.path}/folders.json'), next);
    }
    folders = List.of(next);
  });
  Future<void> changeArchiveRootPath(
    String? targetPath, {
    required bool migrate,
  }) => _serial(() async {
    await _initialize();
    if (AppPlatform.isWeb) throw UnsupportedError('当前平台使用浏览器本地存储');
    final root = targetPath == null
        ? await _defaultRoot()
        : Directory(targetPath).absolute;
    final err = await validateWritableDirectory(root.path);
    if (err != null) throw FileSystemException(err);
    final (fs, entries) = await _read(root);
    if (migrate) {
      final byId = {for (final f in fs) f.id: f};
      for (final f in folders) {
        if (byId.containsKey(f.id) && jsonEncode(byId[f.id]) != jsonEncode(f)) {
          throw StateError('目标文件夹冲突：${f.name}');
        }
        byId[f.id] = f;
      }
      for (final e in _known.values) {
        if (entries.containsKey(e.id) &&
            jsonEncode(entries[e.id]) != jsonEncode(e)) {
          throw StateError('目标存档冲突：${e.name}');
        }
      }
      for (final e in _known.values) {
        if (!entries.containsKey(e.id)) await _write(_file(root, e.id), e);
        entries[e.id] = e;
      }
      fs
        ..clear()
        ..addAll(byId.values);
    }
    await _write(File('${root.path}/folders.json'), fs);
    final prefs = await SharedPreferences.getInstance();
    if (targetPath == null) {
      await prefs.remove(_archiveRootPathKey);
    } else {
      await prefs.setString(_archiveRootPathKey, root.path);
    }
    _root = root;
    await prefs.remove(_recoveryMessageKey);
    recoveryMessage = null;
    isCustomArchivePath = targetPath != null;
    folders = fs;
    _known = entries;
  });

  Future<ArchiveSessionState?> loadArchiveSession() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_archiveSessionKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      return ArchiveSessionState.fromJson(
        jsonDecode(raw) as Map<String, dynamic>,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> saveArchiveSession(ArchiveSessionState session) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_archiveSessionKey, jsonEncode(session.toJson()));
  }
}

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../api/lk_client.dart';
import '../api/store.dart';
import '../reader/reader_bookmarks.dart';
import 'custom_ssml_tts.dart';
import 'reader_font_service.dart';
import 'reader_tts_preferences.dart';

/// 配置备份文件解析预览信息。
@immutable
class SettingsBackupPreview {
  const SettingsBackupPreview({
    required this.version,
    required this.exportedAt,
    required this.appVersion,
    required this.settingsCount,
    required this.readerCount,
    required this.bookmarkCount,
    required this.hasGlass,
    required this.hasTts,
    required this.hasCustomTtsMetadata,
    required this.customFontName,
  });

  final int version;
  final String exportedAt;
  final String appVersion;
  final int settingsCount;
  final int readerCount;
  final int bookmarkCount;
  final bool hasGlass;
  final bool hasTts;
  final bool hasCustomTtsMetadata;
  final String? customFontName;

  int get totalCategories =>
      (settingsCount > 0 ? 1 : 0) +
      (readerCount > 0 ? 1 : 0) +
      (hasGlass ? 1 : 0) +
      (bookmarkCount > 0 ? 1 : 0) +
      (hasTts ? 1 : 0) +
      (hasCustomTtsMetadata ? 1 : 0);
}

/// 配置恢复执行结果。
@immutable
class SettingsBackupRestoreResult {
  const SettingsBackupRestoreResult({
    required this.restoredSettings,
    required this.restoredReaderPrefs,
    required this.restoredBookmarks,
    required this.restoredGlass,
    required this.restoredTts,
    required this.restoredCustomTtsMetadata,
    this.missingCustomFontName,
  });

  final int restoredSettings;
  final int restoredReaderPrefs;
  final int restoredBookmarks;
  final bool restoredGlass;
  final bool restoredTts;
  final bool restoredCustomTtsMetadata;
  final String? missingCustomFontName;
}

enum _PrefValueType { boolType, intType, doubleType, stringType, stringListType }

/// 本地配置备份与恢复服务（仅覆盖非敏感偏好、排版、玻璃参数、本地书签与听书配置，绝不导出账号凭据或密钥）。
class SettingsBackupService {
  SettingsBackupService._();

  static const String schemaId = 'yomiru.settings_backup';
  static const int currentVersion = 1;
  static const int maxBackupBytes = 5 * 1024 * 1024;

  static final RegExp _forbiddenKeyPattern = RegExp(
    r'secret|token|password|cookie|authorization|security_?key|credential|api_?key|session',
    caseSensitive: false,
  );

  static const Map<String, _PrefValueType> _appSettingSchema =
      <String, _PrefValueType>{
    'theme_mode': _PrefValueType.stringType,
    'pure_black_dark': _PrefValueType.boolType,
    'theme_seed_color': _PrefValueType.intType,
    'liquid_glass_bottom_bar_enabled': _PrefValueType.boolType,
    'data_saver_mode': _PrefValueType.boolType,
    'animations_enabled': _PrefValueType.boolType,
    'landscape_enabled': _PrefValueType.boolType,
    'dynamic_feed_mode': _PrefValueType.stringType,
    'cover_blur_mode': _PrefValueType.stringType,
    'hide_brave_books': _PrefValueType.boolType,
    'grid_column_count': _PrefValueType.intType,
    'home_channel_order': _PrefValueType.stringListType,
    'reader_enhanced_content_style': _PrefValueType.boolType,
    'auto_check_update_enabled': _PrefValueType.boolType,
    'feed_list': _PrefValueType.boolType,
    'shelf_sort_v1': _PrefValueType.stringType,
    'shelf_filter_v1': _PrefValueType.stringType,
  };

  static const Map<String, _PrefValueType> _glassSchema =
      <String, _PrefValueType>{
    'glass_blur': _PrefValueType.doubleType,
    'glass_tint': _PrefValueType.doubleType,
    'glass_refraction': _PrefValueType.doubleType,
    'glass_highlight': _PrefValueType.doubleType,
    'glass_bar_width': _PrefValueType.doubleType,
    'glass_bar_height': _PrefValueType.doubleType,
    'glass_floating_height': _PrefValueType.doubleType,
    'glass_keep_visible_on_scroll': _PrefValueType.boolType,
  };

  static const Map<String, _PrefValueType> _readerSchema =
      <String, _PrefValueType>{
    'r_font': _PrefValueType.doubleType,
    'r_lh': _PrefValueType.doubleType,
    'r_para_spacing': _PrefValueType.doubleType,
    'r_letter_spacing': _PrefValueType.doubleType,
    'r_word_spacing': _PrefValueType.doubleType,
    'r_indent': _PrefValueType.doubleType,
    'r_justify': _PrefValueType.boolType,
    'r_bold': _PrefValueType.boolType,
    'r_font_weight': _PrefValueType.stringType,
    'r_auto_margin': _PrefValueType.boolType,
    'r_margin_h': _PrefValueType.doubleType,
    'r_custom_margins': _PrefValueType.boolType,
    'r_mt': _PrefValueType.doubleType,
    'r_mb': _PrefValueType.doubleType,
    'r_ml': _PrefValueType.doubleType,
    'r_mr': _PrefValueType.doubleType,
    'r_col_mode': _PrefValueType.stringType,
    'r_text_color': _PrefValueType.intType,
    'r_bg': _PrefValueType.intType,
    'r_bg_sys': _PrefValueType.boolType,
    'r_keep_on': _PrefValueType.boolType,
    'r_hide_bar': _PrefValueType.boolType,
    'r_tap_turn': _PrefValueType.boolType,
    'r_vol_turn': _PrefValueType.boolType,
    'r_ind': _PrefValueType.boolType,
    'r_ind_top': _PrefValueType.doubleType,
    'r_ind_bottom': _PrefValueType.doubleType,
    'r_ind_side': _PrefValueType.doubleType,
    'r_ind_align': _PrefValueType.doubleType,
    'r_ind_top_size': _PrefValueType.doubleType,
    'r_ind_bot_size': _PrefValueType.doubleType,
    'r_ind_size': _PrefValueType.doubleType,
    'r_trad': _PrefValueType.boolType,
    'r_simp': _PrefValueType.boolType,
    'r_paged': _PrefValueType.boolType,
  };

  /// 导出当前非敏感配置为格式化的 JSON 字符串。
  static Future<String> exportBackupJson({String? appVersion}) async {
    final prefs = await SharedPreferences.getInstance();
    final uid = LKClient.shared.session.uid;
    final accountKey = ReaderTtsPreferences.accountKeyForUid(uid);

    final settings = _readAllowlisted(prefs, _appSettingSchema);
    final glass = _readAllowlisted(prefs, _glassSchema);
    final reader = _readAllowlisted(prefs, _readerSchema);

    // 导出当前账号（或游客）本地书签
    final bookmarks = <Map<String, Object?>>[];
    final bookmarkPrefix = 'reader_bookmarks_v1_${uid}_';
    for (final key in prefs.getKeys()) {
      if (!key.startsWith(bookmarkPrefix)) continue;
      final raw = prefs.getString(key);
      if (raw == null || raw.isEmpty) continue;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is! List) continue;
        for (final entry in decoded) {
          final parsed = ReaderBookmark.fromJson(entry);
          if (parsed != null) {
            bookmarks.add(parsed.toJson());
          }
        }
      } catch (_) {}
    }

    // 导出当前账号的听书偏好（不含任何凭据）
    final ttsPrefs = await ReaderTtsPreferences.loadOrNull(accountKey);

    // 导出当前账号的自定义 TTS 元数据（不含密钥/Token，二次剥离敏感字段）
    Map<String, Object?>? customTtsMetadata;
    final rawCustomMeta =
        prefs.getString(ReaderTtsPreferences.customMetadataKey(accountKey));
    if (rawCustomMeta != null && rawCustomMeta.isNotEmpty) {
      try {
        final decoded = decodeCustomTtsMetadata(rawCustomMeta);
        customTtsMetadata = _stripSensitiveMap(decoded);
      } catch (_) {}
    }

    await ReaderFontService.instance.ensureLoaded();
    final selectedFont = ReaderFontService.instance.selectedFont;

    final payload = <String, Object?>{
      'schema': schemaId,
      'version': currentVersion,
      'exportedAt': DateTime.now().toUtc().toIso8601String(),
      if (appVersion != null && appVersion.trim().isNotEmpty)
        'appVersion': appVersion.trim(),
      'settings': settings,
      'glass': glass,
      'reader': reader,
      'bookmarks': bookmarks,
      if (ttsPrefs != null) 'tts': ttsPrefs.toJson(),
      if (customTtsMetadata != null && customTtsMetadata.isNotEmpty)
        'customTtsMetadata': customTtsMetadata,
      if (selectedFont != null)
        'customFont': <String, Object?>{
          'selectedFontId': selectedFont.id,
          'selectedFontName': selectedFont.name,
        },
    };
    return const JsonEncoder.withIndent('  ').convert(payload);
  }

  /// 校验备份文件并返回可读摘要，格式不合法时抛出 [FormatException]。
  static SettingsBackupPreview inspectBackupJson(String rawJson) {
    final map = _decodeBackupRoot(rawJson);
    final version = (map['version'] as num).toInt();
    final settings = _extractAllowedSubmap(map['settings'], _appSettingSchema);
    final glass = _extractAllowedSubmap(map['glass'], _glassSchema);
    final reader = _extractAllowedSubmap(map['reader'], _readerSchema);
    final bookmarks = _extractBookmarks(map['bookmarks']);
    final hasTts = map['tts'] is Map && (map['tts'] as Map).isNotEmpty;
    final hasCustomMeta = map['customTtsMetadata'] is Map &&
        (map['customTtsMetadata'] as Map).isNotEmpty;
    String? customFontName;
    final fontRaw = map['customFont'];
    if (fontRaw is Map) {
      final candidate = (fontRaw['selectedFontName'] ?? '').toString().trim();
      if (candidate.isNotEmpty) customFontName = candidate;
    }

    return SettingsBackupPreview(
      version: version,
      exportedAt: (map['exportedAt'] ?? '').toString(),
      appVersion: (map['appVersion'] ?? '').toString(),
      settingsCount: settings.length,
      readerCount: reader.length,
      bookmarkCount: bookmarks.length,
      hasGlass: glass.isNotEmpty,
      hasTts: hasTts,
      hasCustomTtsMetadata: hasCustomMeta,
      customFontName: customFontName,
    );
  }

  /// 将校验通过的备份写入本机并刷新运行时状态（绝不改动账号会话或安全存储）。
  static Future<SettingsBackupRestoreResult> restoreBackupJson(
    String rawJson,
  ) async {
    final map = _decodeBackupRoot(rawJson);
    final prefs = await SharedPreferences.getInstance();
    final uid = LKClient.shared.session.uid;
    final accountKey = ReaderTtsPreferences.accountKeyForUid(uid);

    final settings = _extractAllowedSubmap(map['settings'], _appSettingSchema);
    final glass = _extractAllowedSubmap(map['glass'], _glassSchema);
    final reader = _extractAllowedSubmap(map['reader'], _readerSchema);
    final bookmarks = _extractBookmarks(map['bookmarks']);

    final restoredSettings =
        await _writeAllowlisted(prefs, settings, _appSettingSchema);
    final restoredGlassCount =
        await _writeAllowlisted(prefs, glass, _glassSchema);
    final restoredReader =
        await _writeAllowlisted(prefs, reader, _readerSchema);

    // 合并恢复书签并映射到当前账号 UID，避免覆盖尚未备份的已有书签
    var restoredBookmarks = 0;
    if (bookmarks.isNotEmpty) {
      final grouped = <(int, int), List<ReaderBookmark>>{};
      for (final bm in bookmarks) {
        grouped.putIfAbsent((bm.bookId, bm.chapterId), () => []).add(bm);
      }
      for (final entry in grouped.entries) {
        final (bookId, chapterId) = entry.key;
        final key = 'reader_bookmarks_v1_${uid}_${bookId}_$chapterId';
        final existing = <ReaderBookmark>[];
        final rawExisting = prefs.getString(key);
        if (rawExisting != null && rawExisting.isNotEmpty) {
          try {
            final decoded = jsonDecode(rawExisting);
            if (decoded is List) {
              for (final item in decoded) {
                final parsed = ReaderBookmark.fromJson(item);
                if (parsed != null) existing.add(parsed);
              }
            }
          } catch (_) {}
        }
        final existingIds = existing.map((b) => b.id).toSet();
        var addedForChapter = 0;
        for (final bm in entry.value) {
          if (existingIds.add(bm.id)) {
            existing.add(bm);
            addedForChapter++;
          }
        }
        if (addedForChapter > 0 || !prefs.containsKey(key)) {
          await prefs.setString(
            key,
            jsonEncode(existing.map((b) => b.toJson()).toList(growable: false)),
          );
        }
        restoredBookmarks += addedForChapter;
      }
    }

    var restoredTts = false;
    final ttsRaw = map['tts'];
    if (ttsRaw is Map && ttsRaw.isNotEmpty) {
      final parsedTts = ReaderTtsPreferences.fromJson(
        Map<Object?, Object?>.from(ttsRaw),
      );
      await ReaderTtsPreferences.save(parsedTts, accountKey: accountKey);
      restoredTts = true;
    }

    var restoredCustomMeta = false;
    final customMetaRaw = map['customTtsMetadata'];
    if (customMetaRaw is Map && customMetaRaw.isNotEmpty) {
      final sanitized = _stripSensitiveMap(customMetaRaw);
      if (sanitized.isNotEmpty) {
        final encoded = jsonEncode(sanitized);
        // 校验可由现有自定义 TTS 解析器安全读取
        try {
          decodeCustomTtsMetadata(encoded);
          await prefs.setString(
            ReaderTtsPreferences.customMetadataKey(accountKey),
            encoded,
          );
          restoredCustomMeta = true;
        } catch (_) {}
      }
    }

    // 仅刷新全局偏好内存状态，绝不触碰安全存储或当前会话
    await LKStore.reloadPreferencesOnly();
    if (restoredCustomMeta && !restoredTts) {
      ReaderTtsPreferences.revision.value++;
    }

    String? missingFontName;
    final fontRaw = map['customFont'];
    if (fontRaw is Map) {
      final fontId = (fontRaw['selectedFontId'] ?? '').toString().trim();
      final fontName = (fontRaw['selectedFontName'] ?? '').toString().trim();
      if (fontId.isNotEmpty || fontName.isNotEmpty) {
        final matched = await ReaderFontService.instance.selectFontByIdOrName(
          id: fontId.isEmpty ? null : fontId,
          name: fontName.isEmpty ? null : fontName,
        );
        if (!matched && fontName.isNotEmpty) {
          missingFontName = fontName;
        }
      }
    }

    return SettingsBackupRestoreResult(
      restoredSettings: restoredSettings,
      restoredReaderPrefs: restoredReader,
      restoredBookmarks: restoredBookmarks,
      restoredGlass: restoredGlassCount > 0,
      restoredTts: restoredTts,
      restoredCustomTtsMetadata: restoredCustomMeta,
      missingCustomFontName: missingFontName,
    );
  }

  static Map<String, dynamic> _decodeBackupRoot(String rawJson) {
    if (rawJson.trim().isEmpty) {
      throw const FormatException('备份文件内容为空');
    }
    if (utf8.encode(rawJson).length > maxBackupBytes) {
      throw const FormatException('备份文件过大（上限 5 MB）');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(rawJson);
    } catch (_) {
      throw const FormatException('备份文件不是有效的 JSON 格式');
    }
    if (decoded is! Map) {
      throw const FormatException('备份文件结构无效');
    }
    final map = Map<String, dynamic>.from(decoded);
    if (map['schema'] != schemaId) {
      throw const FormatException('不是有效的 Yomiru 配置备份文件');
    }
    final version = map['version'];
    if (version is! num || version.toInt() < 1 || version.toInt() > currentVersion) {
      throw const FormatException('当前应用版本暂不支持该备份文件版本');
    }
    return map;
  }

  static Map<String, Object?> _readAllowlisted(
    SharedPreferences prefs,
    Map<String, _PrefValueType> schema,
  ) {
    final out = <String, Object?>{};
    for (final entry in schema.entries) {
      final key = entry.key;
      if (!prefs.containsKey(key) || _forbiddenKeyPattern.hasMatch(key)) {
        continue;
      }
      final val = switch (entry.value) {
        _PrefValueType.boolType => prefs.getBool(key),
        _PrefValueType.intType => prefs.getInt(key),
        _PrefValueType.doubleType => prefs.getDouble(key),
        _PrefValueType.stringType => prefs.getString(key),
        _PrefValueType.stringListType => prefs.getStringList(key),
      };
      if (val != null) {
        out[key] = val;
      }
    }
    return out;
  }

  static Map<String, Object?> _extractAllowedSubmap(
    Object? raw,
    Map<String, _PrefValueType> schema,
  ) {
    if (raw is! Map) return const <String, Object?>{};
    final out = <String, Object?>{};
    for (final entry in schema.entries) {
      final key = entry.key;
      if (!raw.containsKey(key) || _forbiddenKeyPattern.hasMatch(key)) continue;
      final value = raw[key];
      if (value == null) continue;
      switch (entry.value) {
        case _PrefValueType.boolType:
          if (value is bool) out[key] = value;
        case _PrefValueType.intType:
          if (value is int) {
            out[key] = value;
          } else if (value is num && value.isFinite) {
            out[key] = value.toInt();
          }
        case _PrefValueType.doubleType:
          if (value is num && value.isFinite) {
            out[key] = value.toDouble();
          }
        case _PrefValueType.stringType:
          if (value is String) out[key] = value;
        case _PrefValueType.stringListType:
          if (value is List) {
            out[key] = value.whereType<String>().toList(growable: false);
          }
      }
    }
    return out;
  }

  static Future<int> _writeAllowlisted(
    SharedPreferences prefs,
    Map<String, Object?> values,
    Map<String, _PrefValueType> schema,
  ) async {
    var count = 0;
    for (final entry in values.entries) {
      final type = schema[entry.key];
      if (type == null || _forbiddenKeyPattern.hasMatch(entry.key)) continue;
      final value = entry.value;
      final wrote = switch (type) {
        _PrefValueType.boolType when value is bool =>
          await prefs.setBool(entry.key, value),
        _PrefValueType.intType when value is int =>
          await prefs.setInt(entry.key, value),
        _PrefValueType.doubleType when value is double =>
          await prefs.setDouble(entry.key, value),
        _PrefValueType.stringType when value is String =>
          await prefs.setString(entry.key, value),
        _PrefValueType.stringListType when value is List<String> =>
          await prefs.setStringList(entry.key, value),
        _ => false,
      };
      if (wrote) count++;
    }
    return count;
  }

  static List<ReaderBookmark> _extractBookmarks(Object? raw) {
    if (raw is! List) return const <ReaderBookmark>[];
    final out = <ReaderBookmark>[];
    for (final item in raw) {
      final parsed = ReaderBookmark.fromJson(item);
      if (parsed != null) out.add(parsed);
    }
    return out;
  }

  static Map<String, Object?> _stripSensitiveMap(Map<dynamic, dynamic> source) {
    final result = <String, Object?>{};
    for (final entry in source.entries) {
      final key = entry.key.toString();
      if (_forbiddenKeyPattern.hasMatch(key)) continue;
      final value = entry.value;
      if (value is Map) {
        result[key] = _stripSensitiveMap(value);
      } else if (value is List) {
        result[key] = value
            .map((e) => e is Map ? _stripSensitiveMap(e) : e)
            .toList(growable: false);
      } else if (value == null || value is num || value is bool || value is String) {
        result[key] = value;
      }
    }
    return result;
  }
}

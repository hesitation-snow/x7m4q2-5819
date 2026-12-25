import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 用户导入的本地阅读字体元数据（字体文件保存在应用支持目录，不受清除缓存影响）。
@immutable
class ReaderCustomFont {
  const ReaderCustomFont({
    required this.id,
    required this.name,
    required this.fileName,
    required this.format,
    required this.sizeBytes,
    required this.importedAtMs,
  });

  final String id;
  final String name;
  final String fileName;
  final String format; // 'ttf' | 'otf'
  final int sizeBytes;
  final int importedAtMs;

  String get familyName => 'yomiru_custom_font_$id';

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'name': name,
        'fileName': fileName,
        'format': format,
        'sizeBytes': sizeBytes,
        'importedAtMs': importedAtMs,
      };

  static ReaderCustomFont? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = (raw['id'] ?? '').toString().trim();
    final name = (raw['name'] ?? '').toString().trim();
    final fileName = (raw['fileName'] ?? '').toString().trim();
    final format = (raw['format'] ?? '').toString().trim().toLowerCase();
    final size = raw['sizeBytes'] is num
        ? (raw['sizeBytes'] as num).toInt()
        : (int.tryParse('${raw['sizeBytes'] ?? ''}') ?? 0);
    final importedAt = raw['importedAtMs'] is num
        ? (raw['importedAtMs'] as num).toInt()
        : (int.tryParse('${raw['importedAtMs'] ?? ''}') ?? 0);
    if (id.isEmpty ||
        name.isEmpty ||
        fileName.isEmpty ||
        fileName.contains('/') ||
        fileName.contains('\\') ||
        fileName.contains('..') ||
        (format != 'ttf' && format != 'otf')) {
      return null;
    }
    return ReaderCustomFont(
      id: id,
      name: name,
      fileName: fileName,
      format: format,
      sizeBytes: size < 0 ? 0 : size,
      importedAtMs: importedAt < 0 ? 0 : importedAt,
    );
  }
}

/// 本地自定义字体（TTF / OTF）导入、注册与切换管理服务。
class ReaderFontService {
  ReaderFontService._();

  static final ReaderFontService instance = ReaderFontService._();

  static const String manifestPrefsKey = 'reader_custom_fonts_v1';
  static const String selectedFontPrefsKey = 'reader_selected_font_id_v1';
  static const int maxFontBytes = 40 * 1024 * 1024; // 40 MB
  static const String defaultFontLabel = '系统默认';

  /// 当前生效的字体 family 名称，`null` 表示使用系统默认字体。
  final ValueNotifier<String?> activeFontFamily = ValueNotifier<String?>(null);

  /// 已导入的自定义字体列表。
  final ValueNotifier<List<ReaderCustomFont>> installedFonts =
      ValueNotifier<List<ReaderCustomFont>>(const <ReaderCustomFont>[]);

  /// 字体注册版本号：每当新字体完成引擎注册时递增，驱动字体面板即时刷新字形预览。
  final ValueNotifier<int> loadedFontsRevision = ValueNotifier<int>(0);

  String? _selectedFontId;
  bool _initialized = false;
  Future<void>? _initFuture;
  final Set<String> _loadedFamilies = <String>{};

  @visibleForTesting
  Future<Directory> Function()? supportDirectoryOverride;

  @visibleForTesting
  Future<void> Function(String familyName, Uint8List bytes)?
      registerFontOverride;

  String? get selectedFontId => _selectedFontId;

  ReaderCustomFont? get selectedFont {
    final id = _selectedFontId;
    if (id == null || id.isEmpty) return null;
    for (final font in installedFonts.value) {
      if (font.id == id) return font;
    }
    return null;
  }

  String get activeFontLabel => selectedFont?.name ?? defaultFontLabel;

  /// 根据文件魔数判断是否为受支持的 TTF / OTF 字体文件，返回 `'ttf'` / `'otf'` 或 `null`。
  static String? detectFontFormat(Uint8List bytes) {
    if (bytes.length < 12) return null;
    // TrueType (Windows / Android / iOS): 00 01 00 00
    final isTrueTypeSfnt = bytes[0] == 0x00 &&
        bytes[1] == 0x01 &&
        bytes[2] == 0x00 &&
        bytes[3] == 0x00;
    // Apple TrueType: 'true' (74 72 75 65)
    final isAppleTrueType = bytes[0] == 0x74 &&
        bytes[1] == 0x72 &&
        bytes[2] == 0x75 &&
        bytes[3] == 0x65;
    if (isTrueTypeSfnt || isAppleTrueType) {
      return 'ttf';
    }
    // OpenType CFF: 'OTTO' (4F 54 54 4F)
    final isOpenType = bytes[0] == 0x4F &&
        bytes[1] == 0x54 &&
        bytes[2] == 0x54 &&
        bytes[3] == 0x4F;
    if (isOpenType) {
      return 'otf';
    }
    return null;
  }

  /// 针对常见非支持字体容器（TTC / WOFF / WOFF2）返回更明确的提示文案。
  static String unsupportedFormatMessage(Uint8List bytes) {
    if (bytes.length >= 4) {
      final isTtc = bytes[0] == 0x74 &&
          bytes[1] == 0x74 &&
          bytes[2] == 0x63 &&
          bytes[3] == 0x66; // 'ttcf'
      if (isTtc) {
        return '暂不支持 TTC 字体合集，请导入单文件 TTF 或 OTF 字体';
      }
      final isWoff = bytes[0] == 0x77 &&
          bytes[1] == 0x4F &&
          bytes[2] == 0x46 &&
          (bytes[3] == 0x46 || bytes[3] == 0x32); // 'wOFF' / 'wOF2'
      if (isWoff) {
        return '暂不支持 WOFF / WOFF2 网页字体，请导入 TTF 或 OTF 字体';
      }
    }
    return '暂仅支持有效的 TTF 或 OTF 字体文件';
  }

  static String deriveDisplayName(String fileName) {
    final base = p.basenameWithoutExtension(fileName).trim();
    final cleaned = base
        .replaceAll(RegExp(r'[_]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (cleaned.isEmpty) return '自定义字体';
    return cleaned.length > 48 ? cleaned.substring(0, 48).trimRight() : cleaned;
  }

  static String formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  Future<Directory> _fontsDirectory() async {
    final base = await (supportDirectoryOverride ??
        getApplicationSupportDirectory)();
    final dir = Directory(p.join(base.path, 'reader_fonts'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<void> init() {
    if (_initialized) return Future<void>.value();
    return _initFuture ??= _loadInternal().whenComplete(() {
      _initFuture = null;
    });
  }

  Future<void> ensureLoaded() => init();

  /// 重新从存储加载清单并同步选中状态（用于配置恢复或测试隔离）。
  Future<void> reload() async {
    _initialized = false;
    _initFuture = null;
    await init();
  }

  Future<void> _loadInternal() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final rawManifest = prefs.getString(manifestPrefsKey);
      final parsed = <ReaderCustomFont>[];
      if (rawManifest != null && rawManifest.isNotEmpty) {
        try {
          final decoded = jsonDecode(rawManifest);
          if (decoded is List) {
            for (final item in decoded) {
              final font = ReaderCustomFont.fromJson(item);
              if (font != null) parsed.add(font);
            }
          }
        } catch (_) {}
      }

      final dir = await _fontsDirectory();
      final valid = <ReaderCustomFont>[];
      var pruned = false;
      for (final font in parsed) {
        final file = File(p.join(dir.path, font.fileName));
        if (await file.exists()) {
          valid.add(font);
        } else {
          pruned = true;
        }
      }
      if (pruned) {
        await _persistManifest(prefs, valid);
      }

      installedFonts.value = List<ReaderCustomFont>.unmodifiable(valid);

      final savedSelected = prefs.getString(selectedFontPrefsKey)?.trim();
      ReaderCustomFont? active;
      if (savedSelected != null && savedSelected.isNotEmpty) {
        for (final font in valid) {
          if (font.id == savedSelected) {
            active = font;
            break;
          }
        }
      }

      if (active != null) {
        try {
          await _registerFontFile(active, dir);
          _selectedFontId = active.id;
          activeFontFamily.value = active.familyName;
        } catch (_) {
          _selectedFontId = null;
          activeFontFamily.value = null;
          await prefs.remove(selectedFontPrefsKey);
        }
      } else {
        _selectedFontId = null;
        activeFontFamily.value = null;
        if (savedSelected != null && savedSelected.isNotEmpty) {
          await prefs.remove(selectedFontPrefsKey);
        }
      }
      _initialized = true;
    } catch (_) {
      _selectedFontId = null;
      activeFontFamily.value = null;
      _initialized = true;
    }
  }

  /// 确保所有已安装字体均注册到引擎中，便于字体选择面板实时预览每款字体的字形。
  Future<void> ensureAllFontsRegisteredForPreview() async {
    await ensureLoaded();
    final dir = await _fontsDirectory();
    for (final font in installedFonts.value) {
      if (_loadedFamilies.contains(font.familyName)) continue;
      try {
        await _registerFontFile(font, dir);
      } catch (_) {}
    }
  }

  /// 导入本地 TTF / OTF 字体文件，校验后持久化并自动设为当前阅读字体。
  Future<ReaderCustomFont> importFontFile(
    String sourcePath, {
    String? displayName,
    bool selectAfterImport = true,
  }) async {
    await ensureLoaded();
    final sourceFile = File(sourcePath);
    if (!await sourceFile.exists()) {
      throw const FormatException('所选字体文件不存在');
    }
    final fileSize = await sourceFile.length();
    if (fileSize <= 0) {
      throw const FormatException('所选字体文件为空');
    }
    if (fileSize > maxFontBytes) {
      throw const FormatException('字体文件过大（上限 40 MB）');
    }

    final bytes = await sourceFile.readAsBytes();
    final format = detectFontFormat(bytes);
    if (format == null) {
      throw FormatException(unsupportedFormatMessage(bytes));
    }

    final dir = await _fontsDirectory();
    final duplicate = await _findIdenticalInstalledFont(dir, bytes);
    if (duplicate != null) {
      if (selectAfterImport) {
        await selectFont(duplicate.id);
      }
      return duplicate;
    }

    final id = _generateFontId();
    final fileName = '$id.$format';
    final rawName =
        (displayName != null && displayName.trim().isNotEmpty)
            ? displayName.trim()
            : p.basename(sourcePath);
    final label = _dedupeName(deriveDisplayName(rawName));

    final targetFile = File(p.join(dir.path, fileName));
    await targetFile.writeAsBytes(bytes, flush: true);

    final entry = ReaderCustomFont(
      id: id,
      name: label,
      fileName: fileName,
      format: format,
      sizeBytes: bytes.length,
      importedAtMs: DateTime.now().millisecondsSinceEpoch,
    );

    try {
      await _registerFontBytes(entry.familyName, bytes);
    } catch (_) {
      if (await targetFile.exists()) {
        await targetFile.delete().catchError((_) => targetFile);
      }
      throw const FormatException('字体解析或加载失败，请确认文件完整未损坏');
    }

    final prefs = await SharedPreferences.getInstance();
    final updated = <ReaderCustomFont>[...installedFonts.value, entry];
    await _persistManifest(prefs, updated);
    installedFonts.value = List<ReaderCustomFont>.unmodifiable(updated);

    if (selectAfterImport) {
      _selectedFontId = entry.id;
      await prefs.setString(selectedFontPrefsKey, entry.id);
      activeFontFamily.value = entry.familyName;
    }

    return entry;
  }

  /// 切换当前阅读字体；传入 `null` 恢复系统默认。
  Future<void> selectFont(String? fontId) async {
    await ensureLoaded();
    final prefs = await SharedPreferences.getInstance();
    final normalized = fontId?.trim();
    if (normalized == null || normalized.isEmpty) {
      _selectedFontId = null;
      await prefs.remove(selectedFontPrefsKey);
      activeFontFamily.value = null;
      return;
    }

    ReaderCustomFont? target;
    for (final font in installedFonts.value) {
      if (font.id == normalized) {
        target = font;
        break;
      }
    }
    if (target == null) {
      throw const FormatException('未找到所选字体');
    }

    final dir = await _fontsDirectory();
    await _registerFontFile(target, dir);
    _selectedFontId = target.id;
    await prefs.setString(selectedFontPrefsKey, target.id);
    activeFontFamily.value = target.familyName;
  }

  /// 根据名称匹配并应用已导入的字体（供配置恢复使用），返回是否命中。
  Future<bool> selectFontByIdOrName({String? id, String? name}) async {
    await ensureLoaded();
    if (id != null && id.trim().isNotEmpty) {
      for (final font in installedFonts.value) {
        if (font.id == id.trim()) {
          await selectFont(font.id);
          return true;
        }
      }
    }
    if (name != null && name.trim().isNotEmpty) {
      final targetName = name.trim().toLowerCase();
      for (final font in installedFonts.value) {
        if (font.name.trim().toLowerCase() == targetName) {
          await selectFont(font.id);
          return true;
        }
      }
    }
    return false;
  }

  /// 重命名已导入的自定义字体（仅修改展示名称，不改动底层字体文件与 family 标识）。
  Future<ReaderCustomFont> renameFont(String fontId, String newName) async {
    await ensureLoaded();
    final cleaned = newName.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (cleaned.isEmpty) {
      throw const FormatException('字体名称不能为空');
    }
    final clipped =
        cleaned.length > 48 ? cleaned.substring(0, 48).trimRight() : cleaned;
    final current = installedFonts.value;
    final index = current.indexWhere((font) => font.id == fontId);
    if (index < 0) {
      throw const FormatException('未找到所选字体');
    }
    final old = current[index];
    if (old.name == clipped) return old;
    final updatedFont = ReaderCustomFont(
      id: old.id,
      name: clipped,
      fileName: old.fileName,
      format: old.format,
      sizeBytes: old.sizeBytes,
      importedAtMs: old.importedAtMs,
    );
    final updatedList = List<ReaderCustomFont>.of(current)
      ..[index] = updatedFont;
    final prefs = await SharedPreferences.getInstance();
    await _persistManifest(prefs, updatedList);
    installedFonts.value = List<ReaderCustomFont>.unmodifiable(updatedList);
    return updatedFont;
  }

  /// 删除已导入的自定义字体；若当前正使用该字体则自动恢复为系统默认。
  Future<void> deleteFont(String fontId) async {
    await ensureLoaded();
    ReaderCustomFont? target;
    for (final font in installedFonts.value) {
      if (font.id == fontId) {
        target = font;
        break;
      }
    }
    if (target == null) return;

    final dir = await _fontsDirectory();
    final file = File(p.join(dir.path, target.fileName));
    if (await file.exists()) {
      await file.delete().catchError((_) => file);
    }
    _loadedFamilies.remove(target.familyName);

    final prefs = await SharedPreferences.getInstance();
    final remaining = installedFonts.value
        .where((font) => font.id != fontId)
        .toList(growable: false);
    await _persistManifest(prefs, remaining);
    installedFonts.value = List<ReaderCustomFont>.unmodifiable(remaining);

    if (_selectedFontId == fontId) {
      _selectedFontId = null;
      await prefs.remove(selectedFontPrefsKey);
      activeFontFamily.value = null;
    }
  }

  Future<void> _registerFontFile(ReaderCustomFont font, Directory dir) async {
    if (_loadedFamilies.contains(font.familyName)) return;
    final file = File(p.join(dir.path, font.fileName));
    if (!await file.exists()) {
      throw const FormatException('字体文件已丢失');
    }
    final bytes = await file.readAsBytes();
    if (detectFontFormat(bytes) == null) {
      throw const FormatException('字体文件已损坏');
    }
    await _registerFontBytes(font.familyName, bytes);
  }

  Future<void> _registerFontBytes(String familyName, Uint8List bytes) async {
    if (_loadedFamilies.contains(familyName)) return;
    final override = registerFontOverride;
    if (override != null) {
      await override(familyName, bytes);
    } else {
      final loader = FontLoader(familyName);
      loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
      await loader.load();
    }
    _loadedFamilies.add(familyName);
    loadedFontsRevision.value++;
  }

  Future<ReaderCustomFont?> _findIdenticalInstalledFont(
    Directory dir,
    Uint8List incomingBytes,
  ) async {
    for (final font in installedFonts.value) {
      if (font.sizeBytes != incomingBytes.length) continue;
      final file = File(p.join(dir.path, font.fileName));
      try {
        if (!await file.exists()) continue;
        final existingBytes = await file.readAsBytes();
        if (_bytesEqual(existingBytes, incomingBytes)) {
          return font;
        }
      } catch (_) {}
    }
    return null;
  }

  static bool _bytesEqual(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  Future<void> _persistManifest(
    SharedPreferences prefs,
    List<ReaderCustomFont> fonts,
  ) async {
    await prefs.setString(
      manifestPrefsKey,
      jsonEncode(fonts.map((f) => f.toJson()).toList(growable: false)),
    );
  }

  String _dedupeName(String base) {
    final existing = installedFonts.value.map((f) => f.name).toSet();
    if (!existing.contains(base)) return base;
    for (var i = 2; i < 100; i++) {
      final candidate = '$base ($i)';
      if (!existing.contains(candidate)) return candidate;
    }
    return '$base (${DateTime.now().millisecondsSinceEpoch % 1000})';
  }

  int _idCounter = 0;
  String _generateFontId() {
    _idCounter++;
    return '${DateTime.now().microsecondsSinceEpoch}_$_idCounter';
  }

  @visibleForTesting
  void resetForTesting() {
    _initialized = false;
    _initFuture = null;
    _selectedFontId = null;
    _loadedFamilies.clear();
    installedFonts.value = const <ReaderCustomFont>[];
    activeFontFamily.value = null;
    loadedFontsRevision.value = 0;
    supportDirectoryOverride = null;
    registerFontOverride = null;
  }
}

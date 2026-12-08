import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path_provider/path_provider.dart';

import 'models.dart';

/// 当前设备的正文缓存。
///
/// 缓存存放在应用私有目录，仅保存已经成功取得阅读权限的章节正文。
/// 它不是安全存储，也不保存 security_key、cookie 或其他会话凭据。
class ReaderContentCache {
  static const _directoryName = 'reader_content_cache';
  static const _indexFileName = 'index.json';
  static final RegExp _chapterFilePattern = RegExp(r'^chapter_(\d+)_(\d+)\.json$');
  static const _defaultMaxEntries = 500;
  static const _defaultMaxBytes = 50 * 1024 * 1024;
  static const _maxMemoryEntries = 12;

  @visibleForTesting
  static int? maxEntriesForTesting;

  @visibleForTesting
  static int? maxBytesForTesting;

  static int get _maxEntries => maxEntriesForTesting ?? _defaultMaxEntries;
  static int get _maxBytes => maxBytesForTesting ?? _defaultMaxBytes;

  static Future<Directory>? _directoryFuture;
  static int _writesSincePrune = 0;
  static int _generation = 0;
  static int _clearingCount = 0;
  static Map<String, ({int at, int bytes})>? _diskIndex;
  static final LinkedHashMap<String, LKChapterDetail> _memory =
      LinkedHashMap<String, LKChapterDetail>();

  /// Changes whenever the user clears reader caches.
  static int get generation => _generation;

  /// UID 0 is the anonymous/public cache scope. Never share a logged-in
  /// account's chapter cache with that scope or with another UID.
  static String _memoryKey(int ownerUid, int bookId, int chapterId) =>
      '$ownerUid:$bookId:$chapterId';

  static void _remember(
      int ownerUid, int bookId, int chapterId, LKChapterDetail detail) {
    final key = _memoryKey(ownerUid, bookId, chapterId);
    _memory.remove(key);
    _memory[key] = detail;
    while (_memory.length > _maxMemoryEntries) {
      _memory.remove(_memory.keys.first);
    }
  }

  static Future<Directory> _directory() =>
      _directoryFuture ??= _createDirectory().catchError((Object error) {
        _directoryFuture = null;
        throw error;
      });

  static Future<Directory> _createDirectory() async {
    final root = await getApplicationSupportDirectory();
    final dir =
        Directory('${root.path}${Platform.pathSeparator}$_directoryName');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  static File _file(Directory dir, int ownerUid, int chapterId) => File(
      '${dir.path}${Platform.pathSeparator}chapter_${ownerUid}_$chapterId.json');

  /// Read a cache entry within one account scope. UID 0 is anonymous/public.
  /// Invalid, mismatched, or locked preview entries are ignored.
  static Future<LKChapterDetail?> read(int bookId, int chapterId,
      {required int ownerUid}) async {
    if (ownerUid < 0 || bookId <= 0 || chapterId <= 0 || _clearingCount > 0) {
      return null;
    }
    final generation = _generation;
    final key = _memoryKey(ownerUid, bookId, chapterId);
    final memory = _memory.remove(key);
    if (memory != null) {
      _memory[key] = memory;
      return memory;
    }
    File? targetFile;
    try {
      final dir = await _directory();
      if (generation != _generation || _clearingCount > 0) return null;
      final file = _file(dir, ownerUid, chapterId);
      targetFile = file;
      if (!file.existsSync()) return null;
      final decoded = jsonDecode(file.readAsStringSync());
      if (generation != _generation || _clearingCount > 0) return null;
      if (decoded is! Map<String, dynamic> ||
          decoded['detail'] is! Map<String, dynamic>) {
        _deleteCorruptFileSync(file, ownerUid, chapterId);
        return null;
      }
      if (decoded['owner_uid'] != ownerUid || decoded['book_id'] != bookId) {
        return null;
      }
      final raw = decoded['detail'] as Map<String, dynamic>;
      final detail = LKChapterDetail.fromCacheJson(raw);
      if (detail.chapterId != chapterId ||
          (detail.locked && !detail.unlocked)) {
        return null;
      }
      if (generation != _generation || _clearingCount > 0) return null;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final name = _fileName(ownerUid, chapterId);
      final existing = _diskIndex?[name];
      if (existing != null) {
        _diskIndex![name] = (at: nowMs, bytes: existing.bytes);
      }
      // 访问时更新时间,让清理策略保留最近阅读的正文。
      try {
        file.setLastModifiedSync(DateTime.now());
      } catch (_) {}
      _remember(ownerUid, bookId, chapterId, detail);
      return detail;
    } on FormatException {
      if (targetFile != null &&
          generation == _generation &&
          _clearingCount == 0) {
        _deleteCorruptFileSync(targetFile, ownerUid, chapterId);
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  static String _fileName(int ownerUid, int chapterId) =>
      'chapter_${ownerUid}_$chapterId.json';

  static void _deleteCorruptFileSync(
      File file, int ownerUid, int chapterId) {
    try {
      if (file.existsSync()) file.deleteSync();
      final dir = file.parent;
      final index = _loadOrRebuildIndexSync(dir);
      if (index.remove(_fileName(ownerUid, chapterId)) != null) {
        _saveIndexSync(dir, index);
      }
    } catch (_) {}
  }

  /// 删除指定账号与章节的正文缓存（例如权限回收或试读状态变更时）。
  static Future<void> delete(int bookId, int chapterId,
      {required int ownerUid}) async {
    if (ownerUid < 0 || bookId <= 0 || chapterId <= 0) return;
    _memory.remove(_memoryKey(ownerUid, bookId, chapterId));
    if (_clearingCount > 0) return;
    final generation = _generation;
    try {
      final dir = await _directory();
      if (generation != _generation || _clearingCount > 0) return;
      final file = _file(dir, ownerUid, chapterId);
      if (file.existsSync()) file.deleteSync();
      final index = _loadOrRebuildIndexSync(dir);
      if (index.remove(_fileName(ownerUid, chapterId)) != null) {
        _saveIndexSafelySync(dir, index);
      }
    } catch (_) {}
  }

  /// Validate the cached entry before skipping a prefetch. A truncated file or
  /// a mismatched book id must not permanently block a fresh network copy.
  static Future<bool> contains(int bookId, int chapterId,
      {required int ownerUid}) async {
    if (ownerUid < 0 || bookId <= 0 || chapterId <= 0) return false;
    if (_memory.containsKey(_memoryKey(ownerUid, bookId, chapterId))) {
      return true;
    }
    return await read(bookId, chapterId, ownerUid: ownerUid) != null;
  }

  /// 只缓存公开内容或已经解锁的付费章节,避免把未授权试读内容持久化。
  static Future<void> write(int bookId, LKChapterDetail detail,
      {required int ownerUid, int? expectedGeneration}) async {
    if (ownerUid < 0 ||
        bookId <= 0 ||
        detail.chapterId <= 0 ||
        _clearingCount > 0) {
      return;
    }
    final generation = expectedGeneration ?? _generation;
    if (generation != _generation) return;
    try {
      if (detail.locked && !detail.unlocked) {
        _memory.remove(_memoryKey(ownerUid, bookId, detail.chapterId));
        final dir = await _directory();
        if (generation != _generation || _clearingCount > 0) return;
        final file = _file(dir, ownerUid, detail.chapterId);
        if (file.existsSync()) file.deleteSync();
        final index = _loadOrRebuildIndexSync(dir);
        if (index.remove(_fileName(ownerUid, detail.chapterId)) != null) {
          _saveIndexSafelySync(dir, index);
        }
        return;
      }
      // 空响应可能只是服务端暂时没有返回正文,不覆盖已有有效缓存。
      if (detail.bodyText.isEmpty &&
          (detail.bodyHtml == null || detail.bodyHtml!.isEmpty)) {
        return;
      }
      if (generation != _generation || _clearingCount > 0) return;
      _remember(ownerUid, bookId, detail.chapterId, detail);
      final encoded = jsonEncode({
        'version': 2,
        'owner_uid': ownerUid,
        'book_id': bookId,
        'saved_at': DateTime.now().toUtc().toIso8601String(),
        'detail': detail.toCacheJson(),
      });
      final entryBytes = utf8.encode(encoded).length;
      final dir = await _directory();
      if (generation != _generation || _clearingCount > 0) return;
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final file = _file(dir, ownerUid, detail.chapterId);
      final tempFile = File('${file.path}.tmp.$generation');
      try {
        tempFile.writeAsStringSync(encoded);
        if (generation != _generation || _clearingCount > 0) {
          if (tempFile.existsSync()) tempFile.deleteSync();
          return;
        }
        try {
          tempFile.renameSync(file.path);
        } on FileSystemException {
          if (file.existsSync()) file.deleteSync();
          tempFile.renameSync(file.path);
        }
      } finally {
        if (tempFile.existsSync()) {
          try {
            tempFile.deleteSync();
          } catch (_) {}
        }
      }
      if (generation != _generation || _clearingCount > 0) return;
      final entryName = _fileName(ownerUid, detail.chapterId);
      final index = _loadOrRebuildIndexSync(dir);
      index[entryName] =
          (at: DateTime.now().millisecondsSinceEpoch, bytes: entryBytes);
      _writesSincePrune++;
      final overLimit = index.length > _maxEntries ||
          index.values.fold<int>(0, (s, e) => s + e.bytes) > _maxBytes;
      if (overLimit || _writesSincePrune >= 5) {
        _writesSincePrune = 0;
        _pruneSafelySync(dir, index);
      }
    } catch (_) {
      // 缓存失败不应影响正常在线阅读。
    }
  }

  static Future<int> count() async {
    if (_clearingCount > 0) return 0;
    try {
      final dir = await _directory();
      if (!dir.existsSync()) return 0;
      var total = 0;
      for (final entity in dir.listSync(followLinks: false)) {
        if (entity is File && _isChapterFile(entity)) total++;
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  static Future<int> sizeBytes() async {
    if (_clearingCount > 0) return 0;
    try {
      final dir = await _directory();
      if (!dir.existsSync()) return 0;
      var total = 0;
      for (final entity in dir.listSync(followLinks: false)) {
        if (entity is File && _isChapterFile(entity)) {
          total += entity.lengthSync();
        }
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  static bool _isChapterFile(File file) {
    final name = file.uri.pathSegments.isEmpty
        ? file.path.split(Platform.pathSeparator).last
        : file.uri.pathSegments.last;
    return name.startsWith('chapter_') && name.endsWith('.json');
  }

  static Future<void> clear({bool throwOnError = false}) async {
    _memory.clear();
    _diskIndex = <String, ({int at, int bytes})>{};
    _writesSincePrune = 0;
    _directoryFuture = null;
    _generation++;
    _clearingCount++;
    try {
      final root = await getApplicationSupportDirectory();
      final dir =
          Directory('${root.path}${Platform.pathSeparator}$_directoryName');
      if (dir.existsSync()) dir.deleteSync(recursive: true);
      _diskIndex = <String, ({int at, int bytes})>{};
      _directoryFuture = null;
      _writesSincePrune = 0;
    } catch (_) {
      if (throwOnError) rethrow;
      // 清理失败不影响其他设置和阅读功能。
    } finally {
      _clearingCount--;
    }
  }

  static Map<String, ({int at, int bytes})> _loadOrRebuildIndexSync(
      Directory dir) {
    if (_diskIndex != null) return _diskIndex!;
    final indexFile = File('${dir.path}${Platform.pathSeparator}$_indexFileName');
    if (indexFile.existsSync()) {
      try {
        final decoded = jsonDecode(indexFile.readAsStringSync());
        if (decoded is Map) {
          final loaded = <String, ({int at, int bytes})>{};
          for (final entry in decoded.entries) {
            if (entry.key is! String || entry.value is! Map) continue;
            final v = entry.value as Map;
            final at = (v['at'] as num?)?.toInt() ?? 0;
            final bytes = (v['bytes'] as num?)?.toInt() ?? 0;
            if (at > 0 && bytes >= 0) {
              loaded[entry.key as String] = (at: at, bytes: bytes);
            }
          }
          return _diskIndex = loaded;
        }
      } catch (_) {}
    }
    final rebuilt = <String, ({int at, int bytes})>{};
    try {
      if (dir.existsSync()) {
        for (final entity in dir.listSync(followLinks: false)) {
          if (entity is! File || !_isChapterFile(entity)) continue;
          try {
            final stat = entity.statSync();
            final name = entity.uri.pathSegments.isEmpty
                ? entity.path.split(Platform.pathSeparator).last
                : entity.uri.pathSegments.last;
            rebuilt[name] =
                (at: stat.modified.millisecondsSinceEpoch, bytes: stat.size);
          } catch (_) {}
        }
      }
    } catch (_) {}
    return _diskIndex = rebuilt;
  }

  static void _saveIndexSync(
      Directory dir, Map<String, ({int at, int bytes})> index) {
    final indexFile = File('${dir.path}${Platform.pathSeparator}$_indexFileName');
    final temp = File('${indexFile.path}.tmp.$_generation');
    final payload = jsonEncode({
      for (final e in index.entries)
        e.key: {'at': e.value.at, 'bytes': e.value.bytes},
    });
    try {
      temp.writeAsStringSync(payload);
      if (indexFile.existsSync()) indexFile.deleteSync();
      temp.renameSync(indexFile.path);
    } finally {
      if (temp.existsSync()) {
        try {
          temp.deleteSync();
        } catch (_) {}
      }
    }
  }

  static void _saveIndexSafelySync(
      Directory dir, Map<String, ({int at, int bytes})> index) {
    try {
      if (dir.existsSync()) _saveIndexSync(dir, index);
    } catch (_) {}
  }

  static void _pruneSync(
      Directory dir, Map<String, ({int at, int bytes})> index) {
    if (!dir.existsSync()) return;
    // 清理遗留的过期临时文件
    final staleCutoff = DateTime.now().subtract(const Duration(minutes: 5));
    for (final entity in dir.listSync(followLinks: false)) {
      if (entity is File && entity.path.contains('.tmp.')) {
        try {
          final s = entity.statSync();
          if (s.modified.isBefore(staleCutoff)) {
            entity.deleteSync();
          }
        } catch (_) {}
      }
    }

    var totalBytes = index.values.fold<int>(0, (sum, e) => sum + e.bytes);
    if (index.length > _maxEntries || totalBytes > _maxBytes) {
      final oldestFirst = index.entries.toList()
        ..sort((a, b) => a.value.at.compareTo(b.value.at));
      for (final entry in oldestFirst) {
        if (index.length <= _maxEntries && totalBytes <= _maxBytes) break;
        final file = File('${dir.path}${Platform.pathSeparator}${entry.key}');
        try {
          if (file.existsSync()) file.deleteSync();
        } catch (_) {}
        index.remove(entry.key);
        totalBytes -= entry.value.bytes;
        final m = _chapterFilePattern.firstMatch(entry.key);
        if (m != null) {
          final uid = int.tryParse(m.group(1)!);
          final cid = int.tryParse(m.group(2)!);
          if (uid != null && cid != null) {
            _memory
                .removeWhere((k, _) => k.startsWith('$uid:') && k.endsWith(':$cid'));
          }
        }
      }
    }
    _saveIndexSafelySync(dir, index);
  }

  static void _pruneSafelySync(
      Directory dir, Map<String, ({int at, int bytes})> index) {
    try {
      _pruneSync(dir, index);
    } catch (_) {
      // 后台清理失败不影响正文缓存与阅读。
    }
  }
}

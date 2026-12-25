import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// 从系统文件选择器选中的本地文件（已复制到应用临时暂存目录）。
@immutable
class PickedDocumentFile {
  const PickedDocumentFile({
    required this.path,
    required this.name,
    required this.sizeBytes,
  });

  final String path;
  final String name;
  final int sizeBytes;
}

/// 复用 `moe.yutro.yomiru/epub_export` 原生通道提供文档保存与本地文件选取能力。
class NativeDocumentBridge {
  NativeDocumentBridge._();

  static const MethodChannel channel =
      MethodChannel('moe.yutro.yomiru/epub_export');

  @visibleForTesting
  static Future<bool?> Function({
    required String filePath,
    required String fileName,
    required String mimeType,
  })? saveDocumentOverride;

  @visibleForTesting
  static Future<PickedDocumentFile?> Function({
    required List<String> allowedExtensions,
    required List<String> mimeTypes,
    required int maxBytes,
  })? pickFileOverride;

  @visibleForTesting
  static Future<Directory> Function()? tempDirectoryOverride;

  static Future<Directory> _resolveTempDir() =>
      (tempDirectoryOverride ?? getTemporaryDirectory)();

  static bool _isBackupTempFileName(String name) =>
      name.startsWith('yomiru_backup_') && name.endsWith('.json');

  /// 统计导入文件暂存目录（`picked_files/`）与本地备份临时导出文件占用的字节数。
  static Future<int> tempStagingSizeBytes() async {
    try {
      final tempDir = await _resolveTempDir();
      var total = 0;
      final pickedDir = Directory(p.join(tempDir.path, 'picked_files'));
      if (await pickedDir.exists()) {
        await for (final entity
            in pickedDir.list(recursive: true, followLinks: false)) {
          if (entity is File) {
            try {
              total += await entity.length();
            } catch (_) {}
          }
        }
      }
      if (await tempDir.exists()) {
        await for (final entity in tempDir.list(followLinks: false)) {
          if (entity is File &&
              _isBackupTempFileName(p.basename(entity.path))) {
            try {
              total += await entity.length();
            } catch (_) {}
          }
        }
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// 清理 `picked_files/` 暂存目录与旧的本地备份临时文件（不会触碰已导入的字体目录）。
  static Future<void> clearTempStagingFiles({Duration? minAge}) async {
    try {
      final tempDir = await _resolveTempDir();
      final cutoff = minAge == null ? null : DateTime.now().subtract(minAge);
      final pickedDir = Directory(p.join(tempDir.path, 'picked_files'));
      if (await pickedDir.exists()) {
        if (cutoff == null) {
          await pickedDir.delete(recursive: true);
        } else {
          await for (final entity
              in pickedDir.list(recursive: true, followLinks: false)) {
            if (entity is File) {
              try {
                final modified = await entity.lastModified();
                if (modified.isBefore(cutoff)) {
                  await entity.delete();
                }
              } catch (_) {}
            }
          }
        }
      }
      if (await tempDir.exists()) {
        await for (final entity in tempDir.list(followLinks: false)) {
          if (entity is File &&
              _isBackupTempFileName(p.basename(entity.path))) {
            try {
              if (cutoff == null ||
                  (await entity.lastModified()).isBefore(cutoff)) {
                await entity.delete();
              }
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
  }

  static Future<bool?> saveDocument({
    required String filePath,
    required String fileName,
    required String mimeType,
  }) async {
    final override = saveDocumentOverride;
    if (override != null) {
      return override(
        filePath: filePath,
        fileName: fileName,
        mimeType: mimeType,
      );
    }
    if (!Platform.isAndroid && !Platform.isIOS) {
      return null;
    }
    return channel.invokeMethod<bool>('saveDocument', <String, Object?>{
      'filePath': filePath,
      'fileName': fileName,
      'mimeType': mimeType,
    });
  }

  static Future<PickedDocumentFile?> pickFile({
    List<String> allowedExtensions = const <String>[],
    List<String> mimeTypes = const <String>[],
    int maxBytes = 50 * 1024 * 1024,
  }) async {
    final override = pickFileOverride;
    if (override != null) {
      return override(
        allowedExtensions: allowedExtensions,
        mimeTypes: mimeTypes,
        maxBytes: maxBytes,
      );
    }
    if (!Platform.isAndroid && !Platform.isIOS) {
      throw UnsupportedError('当前平台暂不支持系统文件选择器');
    }
    final raw = await channel.invokeMethod<dynamic>(
      'pickFile',
      <String, Object?>{
        'allowedExtensions': allowedExtensions,
        'mimeTypes': mimeTypes,
        'maxBytes': maxBytes,
      },
    );
    if (raw == null) return null;
    if (raw is! Map) {
      throw const FormatException('系统文件选择器返回格式无效');
    }
    final path = (raw['path'] ?? '').toString().trim();
    if (path.isEmpty) return null;
    final name = (raw['name'] ?? '').toString().trim();
    final size = raw['size'] is num
        ? (raw['size'] as num).toInt()
        : (int.tryParse('${raw['size'] ?? ''}') ?? 0);
    return PickedDocumentFile(
      path: path,
      name: name.isEmpty ? path.split(RegExp(r'[\\/]')).last : name,
      sizeBytes: size,
    );
  }
}

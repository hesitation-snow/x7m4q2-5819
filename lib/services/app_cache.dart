import 'package:flutter/painting.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

import '../api/epub_catalog.dart';
import '../api/lk_client.dart';
import '../api/reader_cache.dart';
import '../api/store.dart';
import '../reader/reader_speech_session.dart';
import 'avatar_cache.dart';
import 'illustration_cache.dart';
import 'native_document_bridge.dart';
import 'epub/epub_download_service.dart';

/// 统一清理可重新生成或从网络下载的缓存。
class YomiruAppCache {
  const YomiruAppCache._();

  static Map<String, Future<void> Function()> allGroupHandlers() => {
        '小说正文': () => ReaderContentCache.clear(throwOnError: true),
        '网络响应': () => LKClient.shared.clearResponseCache(throwOnError: true),
        '页面数据': LKStore.clearContentCaches,
        '图片': DefaultCacheManager().emptyCache,
        '头像与勋章': SmallImagePreloads.clear,
        '小说插画': YomiruIllustrationCache.clear,
        '听书音频缓存': () => SpeechAudioCache.clearAll(throwOnError: true),
        '书籍导出缓存': EpubDownloadService.clearAllTempFiles,
        '导入与备份暂存': NativeDocumentBridge.clearTempStagingFiles,
      };

  static Future<void> clearAll() async {
    try {
      EpubCatalog.reset();
      await clearGroups(allGroupHandlers());
    } finally {
      // 磁盘清理后同步丢弃当前进程中已经解码的图片。
      PaintingBinding.instance.imageCache
        ..clear()
        ..clearLiveImages();
    }
  }

  static Future<Map<String, int>> groupSizes() async {
    final entries = await Future.wait<MapEntry<String, int>>([
      ReaderContentCache.sizeBytes().then((v) => MapEntry('小说正文', v)),
      LKClient.shared
          .responseCacheSizeBytes()
          .then((v) => MapEntry('网络响应', v)),
      LKStore.contentCacheSizeBytes().then((v) => MapEntry('页面数据', v)),
      _cacheManagerSize(DefaultCacheManager()).then((v) => MapEntry('图片', v)),
      Future.wait<int>([
        _cacheManagerSize(YomiruAvatarCache.manager),
        _cacheManagerSize(YomiruMedalCache.manager),
      ]).then((list) => MapEntry('头像与勋章', list[0] + list[1])),
      _cacheManagerSize(YomiruIllustrationCache.manager)
          .then((v) => MapEntry('小说插画', v)),
      SpeechAudioCache.sizeBytes().then((v) => MapEntry('听书音频缓存', v)),
      EpubDownloadService.calculateTempSizeBytes()
          .then((v) => MapEntry('书籍导出缓存', v)),
      NativeDocumentBridge.tempStagingSizeBytes()
          .then((v) => MapEntry('导入与备份暂存', v)),
    ]);
    return Map<String, int>.fromEntries(entries);
  }

  /// Finish every group even if another fails; report only failed categories.
  static Future<void> clearGroups(
      Map<String, Future<void> Function()> groups) async {
    final failed = <String>[];
    await Future.wait(groups.entries.map((entry) async {
      try {
        await entry.value();
      } catch (_) {
        failed.add(entry.key);
      }
    }));
    if (failed.isNotEmpty) throw CacheClearException(failed);
  }

  static Future<int> sizeBytes() async {
    final sizes = await Future.wait<int>([
      ReaderContentCache.sizeBytes(),
      _cacheManagerSize(DefaultCacheManager()),
      _cacheManagerSize(YomiruAvatarCache.manager),
      _cacheManagerSize(YomiruMedalCache.manager),
      _cacheManagerSize(YomiruIllustrationCache.manager),
      LKClient.shared.responseCacheSizeBytes(),
      LKStore.contentCacheSizeBytes(),
      SpeechAudioCache.sizeBytes(),
      EpubDownloadService.calculateTempSizeBytes(),
      NativeDocumentBridge.tempStagingSizeBytes(),
    ]);
    return sizes.fold<int>(0, (total, size) => total + size);
  }

  static Future<int> _cacheManagerSize(CacheManager manager) async {
    try {
      return await manager.store.getCacheSize();
    } catch (_) {
      return 0;
    }
  }
}

class CacheClearException implements Exception {
  CacheClearException(this.groups);
  final List<String> groups;
  @override
  String toString() => '${groups.join('、')}未完全清除，请稍后重试';
}

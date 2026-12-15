import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../../api/lk_api.dart';
import '../../api/lk_client.dart';
import '../../api/models.dart';
import '../illustration_cache.dart';
import '../illustration_identity.dart';
import 'epub_builder.dart';
import 'epub_models.dart';

/// 严格限制网络并发数的信号量调度器
@visibleForTesting
class ConcurrencyLimiter {
  final int maxConcurrent;
  int _running = 0;
  final Queue<Completer<void>> _queue = Queue();

  ConcurrencyLimiter(this.maxConcurrent) : assert(maxConcurrent > 0);

  int get currentRunning => _running;

  Future<T> run<T>(Future<T> Function() block) async {
    while (_running >= maxConcurrent) {
      final completer = Completer<void>();
      _queue.add(completer);
      await completer.future;
    }
    _running++;
    try {
      return await block();
    } finally {
      _running--;
      if (_queue.isNotEmpty) {
        _queue.removeFirst().complete();
      }
    }
  }
}

/// 用于平滑计算与格式化实时下载网速的测速器
class _SpeedTracker {
  int _bytesInWindow = 0;
  DateTime _windowStartTime = DateTime.now();
  DateTime _lastByteTime = DateTime.now();
  double _smoothSpeed = 0.0;

  void addBytes(int bytes) {
    if (bytes <= 0) return;
    _bytesInWindow += bytes;
    final now = DateTime.now();
    _lastByteTime = now;
    final elapsedMs = now.difference(_windowStartTime).inMilliseconds;
    if (elapsedMs >= 400) {
      final currentInstantSpeed = (_bytesInWindow * 1000.0) / elapsedMs;
      if (_smoothSpeed == 0.0) {
        _smoothSpeed = currentInstantSpeed;
      } else {
        _smoothSpeed = _smoothSpeed * 0.6 + currentInstantSpeed * 0.4;
      }
      _bytesInWindow = 0;
      _windowStartTime = now;
    }
  }

  void reset() {
    _bytesInWindow = 0;
    _windowStartTime = DateTime.now();
    _lastByteTime = DateTime.now();
    _smoothSpeed = 0.0;
  }

  double get speedBytesPerSec {
    final now = DateTime.now();
    if (now.difference(_lastByteTime).inMilliseconds > 2500) {
      _smoothSpeed = 0.0;
      _bytesInWindow = 0;
    }
    return _smoothSpeed;
  }

  String get speedText {
    final speed = speedBytesPerSec;
    if (speed <= 0) return '';
    if (speed < 1024) {
      return '${speed.toStringAsFixed(0)} B/s';
    } else if (speed < 1024 * 1024) {
      return '${(speed / 1024).toStringAsFixed(1)} KB/s';
    } else {
      return '${(speed / (1024 * 1024)).toStringAsFixed(1)} MB/s';
    }
  }
}

/// 独立的 EPUB 后台下载与制作调度服务
///
/// 特性：
/// 1. 脱离页面生命周期，切页与退出后仍在后台运行；
/// 2. 同时只允许制作一本书；
/// 3. 网络请求并发严格限制 <= 2；
/// 4. 章节正文与图片流式写入独立任务目录，绝不污染阅读器 50 章上限缓存；
/// 5. 绑定登录账号，换号与注销时自动停止并保护鉴权数据。
class EpubDownloadService {
  static final EpubDownloadService shared = EpubDownloadService._();

  EpubDownloadService._()
      : _testTaskDirectory = null,
        _testChapterDetail = null,
        _testBeforeCheckpoint = null,
        _chapterTimeout = const Duration(seconds: 40) {
    LKClient.sessionRev.addListener(_onSessionRevChanged);
  }

  @visibleForTesting
  EpubDownloadService.forTesting({
    required Future<Directory> Function(int) taskDirectory,
    required Future<LKChapterDetail> Function(int, int) chapterDetail,
    Future<void> Function(EpubDownloadTask)? beforeCheckpoint,
    this._chapterTimeout = const Duration(seconds: 40),
  })  : _testTaskDirectory = taskDirectory,
        _testChapterDetail = chapterDetail,
        _testBeforeCheckpoint = beforeCheckpoint;

  final Future<Directory> Function(int)? _testTaskDirectory;
  final Future<LKChapterDetail> Function(int, int)? _testChapterDetail;
  final Future<void> Function(EpubDownloadTask)? _testBeforeCheckpoint;
  final Duration _chapterTimeout;
  Future<void> _checkpointTail = Future<void>.value();
  Future<void>? _activeRun;
  Future<void>? _metadataPreparation;
  Future<void>? _pauseCheckpoint;
  bool _resuming = false;
  bool _canceling = false;
  int _taskGeneration = 0;
  EpubTaskPhase? _pausedFrom;

  void _launch(Future<void> Function() run) {
    final future = run();
    _activeRun = future;
    unawaited(future.whenComplete(() {
      if (identical(_activeRun, future)) _activeRun = null;
    }));
  }

  @visibleForTesting
  Future<void> waitForIdleForTesting() async {
    await _activeRun;
    await _checkpointTail;
  }

  @visibleForTesting
  void startDownloadForTesting(EpubDownloadTask task) {
    _taskGeneration++;
    currentTask.value = task;
    _isPausedFlag = false;
    _isCanceledFlag = false;
    _resetImageTaskState();
    _launch(() => _runDownloadPhase(task));
  }

  /// 状态通知器，驱动所有观察者 UI 响应
  final ValueNotifier<EpubDownloadTask?> currentTask = ValueNotifier(null);

  /// 网络请求并发限制器：多线程并发支持（最多 6 个网络并发）
  final ConcurrencyLimiter _networkSemaphore = ConcurrencyLimiter(6);

  final _SpeedTracker _speedTracker = _SpeedTracker();
  int _downloadedIllustrationsCount = 0;

  int _boundUid = 0;
  bool _isPausedFlag = false;
  bool _isCanceledFlag = false;
  http.Client? _downloadHttpClient;
  final Map<String, String> _imageMap = {};
  final Map<String, String> _claimedFileNames = {};
  String? _imageMapPath;
  Future<void> _imageMapWriteTail = Future<void>.value();
  final Map<String, Future<bool>> _inFlightImageDownloads = {};
  int _activeIllustrationChapters = 0;
  String? _activePackagingOutputPath;

  static Future<void> _writeStringAtomic(File target, String content) async {
    await target.parent.create(recursive: true);
    final temp = File(
        '${target.path}.tmp.${DateTime.now().microsecondsSinceEpoch}');
    try {
      await temp.writeAsString(content, flush: true);
      if (await target.exists()) {
        await target.delete();
      }
      await temp.rename(target.path);
    } finally {
      if (await temp.exists()) {
        await temp.delete().catchError((_) => temp);
      }
    }
  }

  http.Client _acquireDownloadClient() => _downloadHttpClient ??= http.Client();

  void _closeDownloadClient() {
    final client = _downloadHttpClient;
    _downloadHttpClient = null;
    client?.close();
  }

  void _resetImageTaskState() {
    _imageMap.clear();
    _claimedFileNames.clear();
    _imageMapPath = null;
    _inFlightImageDownloads.clear();
    _activeIllustrationChapters = 0;
  }

  String _uniqueIllustrationFileName(String cleanUrl) {
    final cacheKey = illustrationCacheKey(cleanUrl);
    final baseName = getIllustrationFileName(cleanUrl);
    final owner = _claimedFileNames[baseName];
    if (owner == null || owner == cacheKey) {
      _claimedFileNames[baseName] = cacheKey;
      return baseName;
    }
    final dotIdx = baseName.lastIndexOf('.');
    final stem = dotIdx > 0 ? baseName.substring(0, dotIdx) : baseName;
    final ext = dotIdx > 0 ? baseName.substring(dotIdx) : '.jpg';
    final hash =
        (cacheKey.hashCode & 0x7FFFFFFF).toRadixString(16).padLeft(8, '0');
    final unique = '${stem}_$hash$ext';
    _claimedFileNames[unique] = cacheKey;
    return unique;
  }

  Future<void> _ensureImageMapLoaded(File mapFile) async {
    if (_imageMapPath == mapFile.path) return;
    _imageMap.clear();
    _imageMapPath = mapFile.path;
    if (await mapFile.exists()) {
      try {
        final decoded = jsonDecode(await mapFile.readAsString());
        if (decoded is Map) {
          for (final entry in decoded.entries) {
            if (entry.key is String && entry.value is String) {
              final cleanUrl = entry.key as String;
              final fileName = entry.value as String;
              _imageMap[cleanUrl] = fileName;
              _claimedFileNames[fileName] = illustrationCacheKey(cleanUrl);
            }
          }
        }
      } catch (_) {}
    }
  }

  Future<void> _persistImageMap(File mapFile, int generation) {
    final snapshot = Map<String, String>.from(_imageMap);
    final next = _imageMapWriteTail.then((_) async {
      if (_taskGeneration != generation || _isCanceledFlag) return;
      try {
        if (!await mapFile.parent.exists()) return;
        await _writeStringAtomic(mapFile, jsonEncode(snapshot));
      } catch (_) {}
    });
    _imageMapWriteTail = next;
    return next;
  }

  void _onSessionRevChanged() {
    final task = currentTask.value;
    if (task == null) return;

    final currentUid = LKClient.shared.session.uid;
    final effectiveOwner = _boundUid > 0 ? _boundUid : task.ownerUid;
    if (effectiveOwner <= 0) return;

    final accountSwitched = currentUid != effectiveOwner;
    final loggedOut = !LKClient.shared.session.isLoggedIn;
    if (!accountSwitched && !loggedOut) return;

    if (task.phase == EpubTaskPhase.completed ||
        task.phase == EpubTaskPhase.failed ||
        task.phase == EpubTaskPhase.canceled) {
      final outPath = task.outputPath;
      currentTask.value = null;
      _resetImageTaskState();
      if (outPath != null && outPath.isNotEmpty) {
        unawaited(File(outPath).delete().catchError((_) => File(outPath)));
      }
      unawaited(_deleteTaskDirectory(task.bookId, ownerUid: task.ownerUid));
      unawaited(clearAllTempFiles(includeActiveTask: true));
      return;
    }

    if (accountSwitched) {
      _handleAccountChanged('登录账号已切换，制作任务已停止');
    } else if (loggedOut) {
      _handleAccountChanged('已退出登录，制作任务已停止');
    }
  }

  @visibleForTesting
  static String sanitizeExportFileName({
    required String title,
    required bool exportIncomplete,
    required bool exportAsTxt,
    int maxBytes = 240,
  }) {
    var cleanTitle = title
        .replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '')
        .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')
        .trim();
    if (cleanTitle.isEmpty) {
      cleanTitle = 'export';
    }
    final incompleteSuffix = exportIncomplete ? '_不完整版' : '';
    final ext = exportAsTxt ? 'txt' : 'epub';
    final tail = '$incompleteSuffix.$ext';
    final tailBytes = utf8.encode(tail).length;
    final budget = maxBytes - tailBytes;
    if (budget <= 0) {
      return tail.startsWith('.') ? 'export$tail' : tail;
    }
    final buffer = StringBuffer();
    var usedBytes = 0;
    for (final rune in cleanTitle.runes) {
      final ch = String.fromCharCode(rune);
      final chBytes = utf8.encode(ch).length;
      if (usedBytes + chBytes > budget) break;
      buffer.write(ch);
      usedBytes += chBytes;
    }
    final safeBase = buffer.toString().trimRight();
    return '${safeBase.isEmpty ? 'export' : safeBase}$tail';
  }

  void _handleAccountChanged(String reason) {
    final task = currentTask.value;
    if (task == null || task.isTerminal || _canceling) return;
    _canceling = true;
    final cleanupGeneration = ++_taskGeneration;
    final packagingOutput = _activePackagingOutputPath;
    _activePackagingOutputPath = null;
    _isPausedFlag = false;
    _isCanceledFlag = true;
    _closeDownloadClient();
    _resetImageTaskState();
    currentTask.value = task.copyWith(
      phase: EpubTaskPhase.failed,
      statusMessage: reason,
    );
    unawaited(_cleanupTaskDirectoryAfterStop(
      task,
      cleanupGeneration: cleanupGeneration,
      packagingOutput: packagingOutput,
    ));
  }

  Future<void> _cleanupTaskDirectoryAfterStop(
    EpubDownloadTask task, {
    required int cleanupGeneration,
    String? packagingOutput,
  }) async {
    try {
      await _pauseCheckpoint;
      await _metadataPreparation;
      await _activeRun;
      await _imageMapWriteTail;
      await _checkpointTail;
      if (packagingOutput != null && packagingOutput.isNotEmpty) {
        final outFile = File(packagingOutput);
        if (await outFile.exists()) {
          await outFile.delete().catchError((_) => outFile);
        }
      }
      if (_taskGeneration == cleanupGeneration) {
        await _deleteTaskDirectory(task.bookId, ownerUid: task.ownerUid);
        await clearAllTempFiles(includeActiveTask: true);
      }
    } finally {
      if (_taskGeneration == cleanupGeneration) {
        _canceling = false;
      }
    }
  }

  /// 检查当前是否有正在进行的任务
  bool get hasActiveTask {
    final t = currentTask.value;
    return t != null && t.isRunning;
  }

  /// 启动书籍制作任务
  Future<void> startTask({
    required LKBook book,
    required List<LKVolume> selectedVolumes,
    required EpubExportOptions options,
  }) async {
    if (hasActiveTask ||
        currentTask.value?.isPaused == true ||
        _activeRun != null ||
        _metadataPreparation != null ||
        _canceling) {
      throw StateError('已有正在制作的任务，请等待完成或取消后再试');
    }

    _taskGeneration++;
    _isPausedFlag = false;
    _isCanceledFlag = false;
    _closeDownloadClient();
    _resetImageTaskState();
    _boundUid = LKClient.shared.session.uid;

    final task = EpubDownloadTask(
      bookId: book.bookId,
      bookTitle: book.title,
      authorName: book.authorName,
      coverUrl: book.coverUrl,
      summary: book.summary,
      publisherUid: book.publisherUid,
      ownerUid: _boundUid,
      options: options,
      selectedVolumes: selectedVolumes,
      phase: EpubTaskPhase.fetchingCatalog,
      statusMessage: '正在刷新目录…',
    );

    currentTask.value = task;

    // 异步在后台启动流程，不阻塞调用方
    _launch(() => _runPipeline(task));
  }

  /// 暂停当前任务
  Future<void> pauseTask() async {
    final task = currentTask.value;
    if (task == null || !task.isRunning) return;

    _pausedFrom = task.phase;
    _isPausedFlag = true;
    _speedTracker.reset();
    final paused = task.copyWith(
      phase: EpubTaskPhase.paused,
      statusMessage: '制作已暂停',
      speedText: '',
      currentIllustrationIndex: 0,
      currentIllustrationTotal: 0,
    );
    final checkpoint = _saveTaskCheckpoint(paused);
    _pauseCheckpoint = checkpoint;
    currentTask.value = paused;
    await checkpoint;
  }

  /// 继续当前任务
  Future<void> resumeTask() async {
    final task = currentTask.value;
    if (task == null || task.phase != EpubTaskPhase.paused) return;

    final currentUid = LKClient.shared.session.uid;
    if (task.ownerUid > 0 && currentUid != task.ownerUid) {
      _handleAccountChanged('登录账号已切换，无法恢复非当前账号创建的任务');
      return;
    } else if (task.ownerUid > 0 && !LKClient.shared.session.isLoggedIn) {
      _handleAccountChanged('已退出登录，无法恢复制作任务');
      return;
    }

    if (_resuming) return;
    _resuming = true;
    try {
      // Keep the pause flag set until every old worker and checkpoint has
      // settled. A second resume cannot start another generation meanwhile.
      await _pauseCheckpoint;
      await _metadataPreparation;
      await _activeRun;
      final latest = currentTask.value;
      if (latest == null ||
          latest.phase != EpubTaskPhase.paused ||
          _isCanceledFlag) {
        return;
      }
      final uid = LKClient.shared.session.uid;
      if (latest.ownerUid > 0 &&
          (uid != latest.ownerUid || !LKClient.shared.session.isLoggedIn)) {
        _handleAccountChanged('登录账号已切换或退出，制作任务已停止');
        return;
      }
      _isPausedFlag = false;
      _speedTracker.reset();
      _boundUid = latest.ownerUid;
      if (_pausedFrom == EpubTaskPhase.fetchingCatalog) {
        currentTask.value = latest.copyWith(
            phase: EpubTaskPhase.fetchingCatalog, statusMessage: '继续刷新目录…');
        _launch(() => _runPipeline(currentTask.value!));
      } else if (_pausedFrom == EpubTaskPhase.editingMetadata) {
        currentTask.value = latest.copyWith(
            phase: EpubTaskPhase.editingMetadata, statusMessage: '请确认封面与文件标题');
      } else if (_pausedFrom == EpubTaskPhase.packaging) {
        currentTask.value = latest.copyWith(
            phase: EpubTaskPhase.packaging, statusMessage: '继续制作文件…');
        _launch(() => _runPackagingPhase(currentTask.value!));
      } else {
        currentTask.value = latest.copyWith(
          phase: EpubTaskPhase.downloadingContent,
          statusMessage: '继续下载正文…',
          failedChapters: latest.failedChapters.isEmpty
              ? null
              : const <int, String>{},
        );
        _launch(() => _resumeDownload(currentTask.value!));
      }
    } finally {
      _resuming = false;
    }
  }

  Future<void> _resumeDownload(EpubDownloadTask task) async {
    final taskDir =
        await _getTaskDirectory(task.bookId, ownerUid: task.ownerUid);
    if (_isCanceledFlag || _isPausedFlag) return;
    await _downloadCover(task, taskDir);
    if (_isCanceledFlag || _isPausedFlag) return;
    await _runDownloadPhase(task);
  }

  /// 取消当前任务并删除临时文件
  Future<void> cancelTask() async {
    final task = currentTask.value;
    if (task == null || _canceling) return;
    _canceling = true;
    _taskGeneration++;

    _isCanceledFlag = true;
    _isPausedFlag = false;
    _speedTracker.reset();
    _closeDownloadClient();
    _resetImageTaskState();

    currentTask.value = task.copyWith(
      phase: EpubTaskPhase.canceled,
      statusMessage: '任务已取消',
      speedText: '',
      currentIllustrationIndex: 0,
      currentIllustrationTotal: 0,
    );

    try {
      final packagingOutput = _activePackagingOutputPath;
      await _pauseCheckpoint;
      await _metadataPreparation;
      await _activeRun;
      await _imageMapWriteTail;
      await _checkpointTail;
      await _deleteTaskDirectory(task.bookId, ownerUid: task.ownerUid);
      if (packagingOutput != null && packagingOutput.isNotEmpty) {
        final outFile = File(packagingOutput);
        if (await outFile.exists()) {
          await outFile.delete().catchError((_) => outFile);
        }
      }
    } finally {
      _canceling = false;
    }
  }

  /// 重试失败章节
  Future<void> retryFailedChapters() async {
    final task = currentTask.value;
    if (task == null ||
        task.phase != EpubTaskPhase.paused ||
        task.failedChapters.isEmpty ||
        _resuming) {
      return;
    }
    _resuming = true;
    try {
      await _activeRun;
      if (_isCanceledFlag || currentTask.value?.phase != EpubTaskPhase.paused) {
        return;
      }
      final latest = currentTask.value!;

      final clearedFailed = <int, String>{};
      currentTask.value = latest.copyWith(
        failedChapters: clearedFailed,
        phase: EpubTaskPhase.downloadingContent,
        statusMessage: '正在重试失败章节…',
      );

      _isPausedFlag = false;
      _isCanceledFlag = false;
      _launch(() => _runDownloadPhase(currentTask.value!));
    } finally {
      _resuming = false;
    }
  }

  /// 显式选择导出已完成内容（部分章节缺失的不完整版），先进入封面与标题确认
  Future<void> exportCompletedContent() async {
    final task = currentTask.value;
    if (task == null ||
        task.phase != EpubTaskPhase.paused ||
        task.completedCount == 0 ||
        _metadataPreparation != null ||
        _resuming) {
      return;
    }
    final preparation = _prepareCompletedContentExport();
    _metadataPreparation = preparation;
    try {
      await preparation;
    } finally {
      if (identical(_metadataPreparation, preparation)) {
        _metadataPreparation = null;
      }
    }
  }

  Future<void> _prepareCompletedContentExport() async {
    final task = currentTask.value;
    if (task == null ||
        task.phase != EpubTaskPhase.paused ||
        task.completedCount == 0) {
      return;
    }
    final generation = _taskGeneration;
    _resuming = true;
    try {
      await _activeRun;
      final latest = currentTask.value;
      if (_taskGeneration != generation ||
          _isCanceledFlag ||
          latest == null ||
          latest.isTerminal ||
          latest.completedCount == 0) {
        return;
      }
      _isPausedFlag = false;
      await _enterEditingMetadataPhase(latest, exportIncomplete: true);
    } finally {
      _resuming = false;
    }
  }

  /// 用户确认封面与标题后，正式进入 Isolate 打包阶段
  Future<void> confirmMetadataAndPackage({
    String? customTitle,
    String? customCoverPath,
    bool useDefaultCover = false,
  }) async {
    if (_metadataPreparation != null) return;
    final preparation = _prepareMetadataAndPackage(
      customTitle: customTitle,
      customCoverPath: customCoverPath,
      useDefaultCover: useDefaultCover,
    );
    _metadataPreparation = preparation;
    try {
      await preparation;
    } finally {
      if (identical(_metadataPreparation, preparation)) {
        _metadataPreparation = null;
      }
    }
  }

  Future<void> _prepareMetadataAndPackage({
    String? customTitle,
    String? customCoverPath,
    bool useDefaultCover = false,
  }) async {
    final task = currentTask.value;
    if (task == null || task.phase != EpubTaskPhase.editingMetadata) return;

    final taskDir =
        await _getTaskDirectory(task.bookId, ownerUid: task.ownerUid);
    if (_isCanceledFlag ||
        _isPausedFlag ||
        !identical(currentTask.value, task)) {
      return;
    }

    // 如果指定了自定义封面路径，且不是 cover.jpg 本身，安全将其拷贝覆盖至 cover.jpg
    final targetCover = File('${taskDir.path}/cover.jpg');
    final origCover = File('${taskDir.path}/original_cover.jpg');
    final chosenCover =
        useDefaultCover ? null : (customCoverPath ?? task.customCoverPath);

    String? persistedCoverPath;
    if (chosenCover != null &&
        chosenCover.isNotEmpty &&
        chosenCover != targetCover.path) {
      final src = File(chosenCover);
      if (await src.exists()) {
        try {
          if (!await origCover.exists() && await targetCover.exists()) {
            await targetCover.copy(origCover.path);
          }
          await src.copy(targetCover.path);
          persistedCoverPath = chosenCover;
        } catch (_) {}
      }
    } else {
      // 恢复为默认原始封面
      if (await origCover.exists()) {
        try {
          await origCover.copy(targetCover.path);
        } catch (_) {}
      }
      if (await targetCover.exists()) {
        persistedCoverPath = targetCover.path;
      }
    }

    if (_isCanceledFlag ||
        _isPausedFlag ||
        !identical(currentTask.value, task)) {
      return;
    }
    final finalTitle = (customTitle != null && customTitle.trim().isNotEmpty)
        ? customTitle.trim()
        : task.customTitle;

    final updated = task.copyWith(
      customTitle: finalTitle,
      customCoverPath: persistedCoverPath,
      clearCustomCoverPath: persistedCoverPath == null,
      phase: EpubTaskPhase.packaging,
      statusMessage:
          task.options.exportAsTxt ? '正在生成 TXT 文件…' : '正在生成 EPUB 文件…',
    );
    currentTask.value = updated;
    if (_isCanceledFlag ||
        _isPausedFlag ||
        !identical(currentTask.value, updated)) {
      return;
    }
    await _saveTaskCheckpoint(updated);
    if (_isCanceledFlag ||
        _isPausedFlag ||
        !identical(currentTask.value, updated)) {
      return;
    }
    _launch(() => _runPackagingPhase(updated));
  }

  /// 完整调度管线：阶段 1 -> 阶段 2 -> 阶段 3 -> 阶段 4
  Future<void> _runPipeline(EpubDownloadTask initialTask) async {
    try {
      // 1. 获取任务目录并准备结构（新任务先清理上次同书残留，防止串用旧章节/插画）
      final taskDir = await _getTaskDirectory(initialTask.bookId,
          ownerUid: initialTask.ownerUid);
      if (initialTask.completedChapterIds.isEmpty &&
          initialTask.chapters.isEmpty &&
          await taskDir.exists()) {
        try {
          await taskDir.delete(recursive: true);
        } catch (_) {}
      }
      await taskDir.create(recursive: true);
      await Directory('${taskDir.path}/chapters').create(recursive: true);
      await Directory('${taskDir.path}/images').create(recursive: true);

      if (_isCanceledFlag || _isPausedFlag) return;
      // 阶段 1: 刷新并拉取全量目录
      final catalogChapters = await _fetchCompleteCatalog(initialTask);
      if (_isCanceledFlag || _isPausedFlag) return;
      if (catalogChapters.isEmpty) {
        currentTask.value = currentTask.value?.copyWith(
          phase: EpubTaskPhase.failed,
          statusMessage: '所选卷下未包含有效章节',
        );
        return;
      }

      final taskWithCatalog = initialTask.copyWith(
        chapters: catalogChapters,
        phase: EpubTaskPhase.downloadingContent,
        statusMessage: '开始下载正文与插画…',
      );
      currentTask.value = taskWithCatalog;
      await _saveTaskCheckpoint(taskWithCatalog);

      // 下载封面（若存在）
      if (_isCanceledFlag || _isPausedFlag) return;
      await _downloadCover(taskWithCatalog, taskDir);

      // 阶段 2: 下载正文与插画
      if (_isCanceledFlag || _isPausedFlag) return;
      await _runDownloadPhase(taskWithCatalog);
    } catch (e) {
      if (_isCanceledFlag || _isPausedFlag) return;
      currentTask.value = currentTask.value?.copyWith(
        phase: EpubTaskPhase.failed,
        statusMessage: '制作失败: $e',
      );
    }
  }

  /// 阶段 1: 全量分页获取目录、去重并按官方顺序排序
  Future<List<EpubChapterItem>> _fetchCompleteCatalog(
      EpubDownloadTask task) async {
    final allCollectedChapters = <EpubChapterItem>[];
    final seenChapterIds = <int>{};

    const maxCatalogPages = 200;
    for (final volume in task.selectedVolumes) {
      if (_isCanceledFlag || _isPausedFlag) return const [];
      var page = 1;
      var hasMore = true;

      while (hasMore && page <= maxCatalogPages) {
        if (_isCanceledFlag || _isPausedFlag) return const [];
        final chapterPage = await _networkSemaphore.run(() => LKApi.chapterPage(
              task.bookId,
              volume.volumeId,
              page,
              pageSize: 50,
              forceRefresh: true,
            ));

        for (final ch in chapterPage.items) {
          if (ch.chapterId > 0 && seenChapterIds.add(ch.chapterId)) {
            allCollectedChapters.add(EpubChapterItem(
              chapterId: ch.chapterId,
              chapterNo: ch.chapterNo,
              title: ch.title,
              volumeId: volume.volumeId,
              volumeTitle: volume.title,
              locked: ch.locked,
              unlocked: ch.unlocked,
              braveRequired: ch.braveOnly,
            ));
          }
        }

        hasMore = chapterPage.hasMore && chapterPage.items.isNotEmpty;
        page++;
      }
    }

    return allCollectedChapters;
  }

  static bool _isValidImageHeader(
    List<int> bytes, {
    required String contentMime,
  }) {
    if (bytes.length < 4) return false;
    // JPEG: FF D8 FF
    if (bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) return true;
    // PNG: 89 50 4E 47 0D 0A 1A 0A
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47 &&
        bytes[4] == 0x0D &&
        bytes[5] == 0x0A &&
        bytes[6] == 0x1A &&
        bytes[7] == 0x0A) {
      return true;
    }
    // GIF: GIF8
    if (bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x38) {
      return true;
    }
    // WebP: RIFF....WEBP
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return true;
    }
    // BMP: BM
    if (bytes[0] == 0x42 && bytes[1] == 0x4D) return true;
    // AVIF / HEIF ISO BMFF: ....ftyp
    if (bytes.length >= 12 &&
        bytes[4] == 0x66 &&
        bytes[5] == 0x74 &&
        bytes[6] == 0x79 &&
        bytes[7] == 0x70) {
      return true;
    }
    // ICO: 00 00 01 00
    if (bytes[0] == 0x00 &&
        bytes[1] == 0x00 &&
        bytes[2] == 0x01 &&
        bytes[3] == 0x00) {
      return true;
    }
    // SVG XML text
    if (contentMime == 'image/svg+xml' || contentMime.isEmpty) {
      final head =
          utf8.decode(bytes.take(512).toList(), allowMalformed: true).trimLeft().toLowerCase();
      if (head.startsWith('<svg') ||
          (head.startsWith('<?xml') && head.contains('<svg'))) {
        return true;
      }
    }
    return false;
  }

  /// 带流式分块测速与 25s 超时的图片下载，完成后同步缓存到 YomiruIllustrationCache
  Future<bool> _downloadImageToDisk(
    String url,
    File destFile, {
    void Function(int chunkBytes)? onBytes,
  }) async {
    final client = _acquireDownloadClient();
    final tempFile = File(
        '${destFile.path}.part.${DateTime.now().microsecondsSinceEpoch}');
    IOSink? sink;
    try {
      final downloaded = await _networkSemaphore.run<bool>(() async {
        final request = http.Request('GET', Uri.parse(url));
        request.headers['User-Agent'] =
            'Mozilla/5.0 (Linux; Android 12) AppleWebKit/537.36 LKFlutter';
        final response =
            await client.send(request).timeout(const Duration(seconds: 25));
        if (response.statusCode != 200) {
          await response.stream.drain<void>().catchError((_) {});
          return false;
        }

        final rawContentType = response.headers['content-type'] ?? '';
        final contentMime =
            rawContentType.split(';').first.trim().toLowerCase();
        if (contentMime.isNotEmpty &&
            !contentMime.startsWith('image/') &&
            contentMime != 'application/octet-stream' &&
            contentMime != 'binary/octet-stream') {
          await response.stream.drain<void>().catchError((_) {});
          return false;
        }

        final activeSink = tempFile.openWrite();
        sink = activeSink;
        var wroteBytes = 0;
        final headerProbe = <int>[];
        await for (final chunk
            in response.stream.timeout(const Duration(seconds: 25))) {
          if (_isCanceledFlag || _isPausedFlag) {
            await activeSink.close();
            sink = null;
            if (await tempFile.exists()) await tempFile.delete();
            return false;
          }
          if (headerProbe.length < 512) {
            final need = 512 - headerProbe.length;
            headerProbe.addAll(chunk.take(need));
          }
          activeSink.add(chunk);
          wroteBytes += chunk.length;
          onBytes?.call(chunk.length);
        }
        await activeSink.flush();
        await activeSink.close();
        sink = null;

        if (wroteBytes > 0 &&
            _isValidImageHeader(headerProbe, contentMime: contentMime)) {
          if (await destFile.exists()) {
            await destFile.delete();
          }
          await tempFile.rename(destFile.path);
          try {
            final fileBytes = await destFile.readAsBytes();
            await YomiruIllustrationCache.manager.putFile(
              url,
              fileBytes,
              key: YomiruIllustrationCache.keyFor(url),
            );
          } catch (_) {}
          return true;
        }
        if (await tempFile.exists()) {
          await tempFile.delete();
        }
        return false;
      });
      if (downloaded) return true;
      if (await tempFile.exists()) {
        try {
          await tempFile.delete();
        } catch (_) {}
      }
      return false;
    } catch (_) {
      try {
        await sink?.close();
      } catch (_) {}
      sink = null;
      if (await tempFile.exists()) {
        try {
          await tempFile.delete();
        } catch (_) {}
      }
      return false;
    }
  }

  /// 下载封面
  Future<void> _downloadCover(EpubDownloadTask task, Directory taskDir) async {
    if (task.coverUrl.trim().isEmpty) return;
    try {
      final coverFile = File('${taskDir.path}/cover.jpg');
      if (await coverFile.exists()) return;

      await _downloadImageToDisk(task.coverUrl, coverFile, onBytes: (chunk) {
        _speedTracker.addBytes(chunk);
      });
      final origCover = File('${taskDir.path}/original_cover.jpg');
      if (await coverFile.exists() && !await origCover.exists()) {
        try {
          await coverFile.copy(origCover.path);
        } catch (_) {}
      }
    } catch (_) {
      // 封面下载失败不阻断全书制作
    }
  }

  /// 阶段 2: 逐章流式下载正文与插画
  Future<void> _runDownloadPhase(EpubDownloadTask task) async {
    final taskDir =
        await _getTaskDirectory(task.bookId, ownerUid: task.ownerUid);
    final completed = Set<int>.from(task.completedChapterIds);
    final failed = Map<int, String>.from(task.failedChapters);
    final imagesDir = Directory('${taskDir.path}/images');
    _downloadedIllustrationsCount = await imagesDir.exists()
        ? (await imagesDir.list().where((e) => e is File).toList()).length
        : 0;

    Future<void> downloadSingleChapter(EpubChapterItem ch) async {
      if (_isCanceledFlag || _isPausedFlag) return;

      final curSpeed = _speedTracker.speedText;
      currentTask.value = currentTask.value?.copyWith(
        currentChapterTitle: ch.title,
        statusMessage: curSpeed.isNotEmpty
            ? '正在下载: ${ch.title} · $curSpeed'
            : '正在下载: ${ch.title}',
        speedText: curSpeed,
        illustrationDownloadedCount: _downloadedIllustrationsCount,
      );

      try {
        final chFile = File('${taskDir.path}/chapters/${ch.chapterId}.json');
        LKChapterDetail detail;
        var fetchedFromNetwork = false;
        if (await chFile.exists()) {
          try {
            final json =
                jsonDecode(await chFile.readAsString()) as Map<String, dynamic>;
            detail = LKChapterDetail(
              chapterId: (json['chapter_id'] as num?)?.toInt() ?? ch.chapterId,
              chapterNo: (json['chapter_no'] as num?)?.toInt() ?? ch.chapterNo,
              title: (json['title'] ?? ch.title).toString(),
              bodyText: (json['body_text'] ?? '').toString(),
              bodyHtml: json['body_html'] as String?,
            );
          } catch (_) {
            detail = await _fetchChapterWithRetry(task.bookId, ch.chapterId);
            fetchedFromNetwork = true;
            _speedTracker.addBytes(utf8.encode(detail.bodyText).length +
                (detail.bodyHtml != null
                    ? utf8.encode(detail.bodyHtml!).length
                    : 0));
          }
        } else {
          detail = await _fetchChapterWithRetry(task.bookId, ch.chapterId);
          fetchedFromNetwork = true;
          _speedTracker.addBytes(utf8.encode(detail.bodyText).length +
              (detail.bodyHtml != null
                  ? utf8.encode(detail.bodyHtml!).length
                  : 0));
        }

        // 若从旧缓存恢复且需要下载插画，但缓存章节没有 bodyHtml，则向服务端刷新一次
        if (!fetchedFromNetwork &&
            task.options.includeIllustrations &&
            (detail.bodyHtml == null || detail.bodyHtml!.isEmpty)) {
          try {
            final refreshed =
                await _fetchChapterWithRetry(task.bookId, ch.chapterId);
            _speedTracker.addBytes(utf8.encode(refreshed.bodyText).length +
                (refreshed.bodyHtml != null
                    ? utf8.encode(refreshed.bodyHtml!).length
                    : 0));
            if (refreshed.bodyHtml != null && refreshed.bodyHtml!.isNotEmpty) {
              detail = refreshed;
            }
          } catch (_) {}
        }

        if (_isCanceledFlag || _isPausedFlag) return;

        // 写入独立章节文件
        await _writeStringAtomic(
            chFile,
            jsonEncode({
              'chapter_id': detail.chapterId,
              'chapter_no': detail.chapterNo,
              'title': detail.title,
              'body_text': detail.bodyText,
              'body_html': detail.bodyHtml,
            }));

        if (_isCanceledFlag || _isPausedFlag) return;

        // 处理插画（若开启）
        if (task.options.includeIllustrations) {
          await _processChapterIllustrations(detail, taskDir);
        }

        if (_isCanceledFlag || _isPausedFlag) return;
        completed.add(ch.chapterId);
        failed.remove(ch.chapterId);

        currentTask.value = currentTask.value?.copyWith(
          completedChapterIds: Set<int>.of(completed),
          failedChapters: Map<int, String>.of(failed),
          illustrationDownloadedCount: _downloadedIllustrationsCount,
          speedText: _speedTracker.speedText,
        );
      } catch (e) {
        if (_isCanceledFlag || _isPausedFlag) return;
        // 如果是 429 频率限制，主动暂停且不将该章计入失败，以便恢复后继续重试。
        if (_isRateLimitError(e)) {
          _pausedFrom = EpubTaskPhase.downloadingContent;
          _isPausedFlag = true;
          _speedTracker.reset();
          final paused = currentTask.value?.copyWith(
            phase: EpubTaskPhase.paused,
            statusMessage: '服务端访问过于频繁（429），已自动暂停，请稍后继续',
            speedText: '',
            currentIllustrationIndex: 0,
            currentIllustrationTotal: 0,
          );
          if (paused != null) {
            final checkpoint = _saveTaskCheckpoint(paused);
            _pauseCheckpoint = checkpoint;
            currentTask.value = paused;
            await checkpoint;
          }
          return;
        }
        final errorMsg = _friendlyErrorMessage(e);
        failed[ch.chapterId] = errorMsg;

        currentTask.value = currentTask.value?.copyWith(
          failedChapters: Map<int, String>.of(failed),
          illustrationDownloadedCount: _downloadedIllustrationsCount,
          speedText: _speedTracker.speedText,
        );
      }
    }

    final pendingChapters = task.chapters
        .where((ch) =>
            !completed.contains(ch.chapterId) &&
            !failed.containsKey(ch.chapterId))
        .toList();

    int nextChapterIndex = 0;
    Future<void> chapterWorker() async {
      while (nextChapterIndex < pendingChapters.length) {
        if (_isCanceledFlag || _isPausedFlag) return;
        final ch = pendingChapters[nextChapterIndex++];
        await downloadSingleChapter(ch);
      }
    }

    const maxConcurrentChapters = 3;
    final workerCount = pendingChapters.isEmpty
        ? 0
        : maxConcurrentChapters.clamp(1, pendingChapters.length);
    try {
      if (workerCount > 0) {
        await Future.wait([
          for (int i = 0; i < workerCount; i++) chapterWorker(),
        ]);
      }
      await _imageMapWriteTail;
    } finally {
      _closeDownloadClient();
    }

    if (_isCanceledFlag || _isPausedFlag) return;
    await _saveTaskCheckpoint(currentTask.value!);
    if (_isCanceledFlag || _isPausedFlag) return;

    // 检查是否所有章节都处理完毕
    if (completed.length == task.totalChapters) {
      // 全量正文与插画下载完成，进入封面与标题编辑阶段
      await _enterEditingMetadataPhase(currentTask.value!);
    } else {
      // 存在部分失败章节
      _pausedFrom = EpubTaskPhase.downloadingContent;
      _isPausedFlag = true;
      _speedTracker.reset();
      final updated = currentTask.value!.copyWith(
        phase: EpubTaskPhase.paused,
        statusMessage: '正文下载暂未全部完成（${failed.length} 章失败）',
        speedText: '',
        currentIllustrationIndex: 0,
        currentIllustrationTotal: 0,
      );
      currentTask.value = updated;
      await _saveTaskCheckpoint(updated);
    }
  }

  /// 带退避重试的章节获取
  Future<LKChapterDetail> _fetchChapterWithRetry(
      int bookId, int chapterId) async {
    int attempts = 0;
    const maxAttempts = 3;

    while (true) {
      attempts++;
      try {
        return await _networkSemaphore.run(() =>
            (_testChapterDetail ?? LKApi.chapterDetail)(bookId, chapterId)
                .timeout(_chapterTimeout));
      } catch (e) {
        final accessRestricted = e is LKException && e.accessRestricted;
        if (accessRestricted ||
            attempts >= maxAttempts ||
            _isRateLimitError(e)) {
          rethrow;
        }
        if (_isPausedFlag || _isCanceledFlag) rethrow;
        // 指数退避：1s, 2s, 4s
        await Future.delayed(Duration(seconds: 1 << (attempts - 1)));
      }
    }
  }

  /// 处理本章插画（复用缓存，或带流式测速与超时下载并落盘）
  Future<void> _processChapterIllustrations(
    LKChapterDetail detail,
    Directory taskDir,
  ) async {
    final html = detail.bodyHtml ?? '';
    final text = detail.bodyText;
    final urls = <String>{};
    if (html.isNotEmpty) {
      urls.addAll(YomiruIllustrationCache.extractImageUrls(html));
    }
    if (text.contains('<img')) {
      urls.addAll(YomiruIllustrationCache.extractImageUrls(text));
    }
    if (urls.isEmpty) return;

    final imagesDir = Directory('${taskDir.path}/images');
    if (!await imagesDir.exists()) {
      await imagesDir.create(recursive: true);
    }
    final generation = _taskGeneration;
    final mapFile = File('${taskDir.path}/image_map.json');
    await _ensureImageMapLoaded(mapFile);

    final urlList = urls.toList();
    final totalInChapter = urlList.length;
    DateTime lastThrottledUpdate = DateTime.now();
    int nextImageIdx = 0;
    int processedCount = 0;

    Future<bool> fetchIllustrationFile(String cleanUrl, File destFile) async {
      if (await destFile.exists()) return false;
      try {
        // 1. 优先尝试从本地已有插画缓存管理器复制文件（离线秒开）
        final cached =
            await YomiruIllustrationCache.manager.cachedFile(cleanUrl);
        if (cached != null && await File(cached.file.path).exists()) {
          await File(cached.file.path).copy(destFile.path);
          return true;
        }
      } catch (_) {}

      if (await destFile.exists()) return false;
      // 2. 带流式测速与 25s 超时的下载
      return _downloadImageToDisk(
        cleanUrl,
        destFile,
        onBytes: (chunkBytes) {
          _speedTracker.addBytes(chunkBytes);
          final now = DateTime.now();
          if (now.difference(lastThrottledUpdate).inMilliseconds >= 300) {
            lastThrottledUpdate = now;
            final liveSpeed = _speedTracker.speedText;
            currentTask.value = currentTask.value?.copyWith(
              currentIllustrationIndex:
                  (processedCount + 1).clamp(1, totalInChapter),
              currentIllustrationTotal: totalInChapter,
              illustrationDownloadedCount: _downloadedIllustrationsCount,
              speedText: liveSpeed,
              statusMessage: liveSpeed.isNotEmpty
                  ? '正在下载插画 (${processedCount + 1}/$totalInChapter): ${detail.title} · $liveSpeed'
                  : '正在下载插画 (${processedCount + 1}/$totalInChapter): ${detail.title}',
            );
          }
        },
      );
    }

    Future<void> illustrationWorker() async {
      while (nextImageIdx < totalInChapter) {
        if (_isCanceledFlag || _isPausedFlag) return;
        final i = nextImageIdx++;
        final rawUrl = urlList[i];
        final cleanUrl = rawUrl.replaceAll('&amp;', '&').trim();
        if (cleanUrl.isEmpty) continue;
        final fileName = _uniqueIllustrationFileName(cleanUrl);
        final destFile = File('${imagesDir.path}/$fileName');

        final curSpeed = _speedTracker.speedText;
        currentTask.value = currentTask.value?.copyWith(
          currentIllustrationIndex:
              (processedCount + 1).clamp(1, totalInChapter),
          currentIllustrationTotal: totalInChapter,
          illustrationDownloadedCount: _downloadedIllustrationsCount,
          speedText: curSpeed,
          statusMessage: curSpeed.isNotEmpty
              ? '正在下载插画 (${processedCount + 1}/$totalInChapter): ${detail.title} · $curSpeed'
              : '正在下载插画 (${processedCount + 1}/$totalInChapter): ${detail.title}',
        );

        bool isNewDownload = false;
        final dedupKey = '${taskDir.path}/$fileName';
        final existingFlight = _inFlightImageDownloads[dedupKey];
        if (existingFlight != null) {
          await existingFlight;
        } else {
          final flight = fetchIllustrationFile(cleanUrl, destFile);
          _inFlightImageDownloads[dedupKey] = flight;
          try {
            isNewDownload = await flight;
          } finally {
            if (identical(_inFlightImageDownloads[dedupKey], flight)) {
              _inFlightImageDownloads.remove(dedupKey);
            }
          }
        }

        if (_isCanceledFlag || _isPausedFlag) return;
        if (await destFile.exists()) {
          if (_isCanceledFlag || _isPausedFlag) return;
          if (isNewDownload) {
            _downloadedIllustrationsCount++;
          }
          _imageMap[rawUrl] = fileName;
          _imageMap[cleanUrl] = fileName;
          _imageMap[illustrationCacheKey(cleanUrl)] = fileName;
          _imageMap[fileName] = fileName;
          processedCount++;

          currentTask.value = currentTask.value?.copyWith(
            currentIllustrationIndex: processedCount.clamp(1, totalInChapter),
            currentIllustrationTotal: totalInChapter,
            illustrationDownloadedCount: _downloadedIllustrationsCount,
            speedText: _speedTracker.speedText,
          );
        }
      }
    }

    const maxImgConcurrency = 3;
    final imgWorkers = maxImgConcurrency.clamp(1, totalInChapter);
    _activeIllustrationChapters++;
    try {
      await Future.wait([
        for (int w = 0; w < imgWorkers; w++) illustrationWorker(),
      ]);

      if (_isCanceledFlag || _isPausedFlag) return;
      await _persistImageMap(mapFile, generation);
      if (_isCanceledFlag || _isPausedFlag) return;
    } finally {
      _activeIllustrationChapters =
          (_activeIllustrationChapters - 1).clamp(0, 1 << 20);
      if (_activeIllustrationChapters == 0 &&
          !_isCanceledFlag &&
          !_isPausedFlag) {
        // 仅当全部并发插画章节均完成时，重置当前插画进度指示。
        currentTask.value = currentTask.value?.copyWith(
          currentIllustrationIndex: 0,
          currentIllustrationTotal: 0,
          illustrationDownloadedCount: _downloadedIllustrationsCount,
          speedText: _speedTracker.speedText,
        );
      }
    }
  }

  /// 阶段 3: 准备封面与标题自选数据，进入编辑阶段
  Future<void> _enterEditingMetadataPhase(
    EpubDownloadTask task, {
    bool exportIncomplete = false,
  }) async {
    final generation = _taskGeneration;
    bool stillCurrent() =>
        _taskGeneration == generation &&
        !_isCanceledFlag &&
        !_isPausedFlag &&
        currentTask.value?.bookId == task.bookId;
    if (!stillCurrent()) return;
    _speedTracker.reset();
    final taskDir =
        await _getTaskDirectory(task.bookId, ownerUid: task.ownerUid);
    if (!stillCurrent()) return;

    // 收集所有已落盘的插画文件路径
    final illustrationPaths = <String>[];
    final imagesDir = Directory('${taskDir.path}/images');
    final imagesExist = await imagesDir.exists();
    if (!stillCurrent()) return;
    if (imagesExist) {
      final entries =
          (await imagesDir.list().where((e) => e is File).toList())
              .cast<File>();
      if (!stillCurrent()) return;
      entries.sort((a, b) => a.path.compareTo(b.path));
      for (final f in entries) {
        illustrationPaths.add(f.path);
      }
    }

    // 预设默认封面（如果存在）
    final defaultCoverFile = File('${taskDir.path}/cover.jpg');
    final defaultCoverExists = await defaultCoverFile.exists();
    if (!stillCurrent()) return;
    final defaultCoverPath = defaultCoverExists ? defaultCoverFile.path : null;

    // 计算预设标题："书名  [卷名]"
    final presetTitle =
        computeDefaultEpubTitle(task.bookTitle, task.selectedVolumes);

    final updated = task.copyWith(
      options: exportIncomplete
          ? task.options.copyWith(exportIncomplete: true)
          : task.options,
      phase: EpubTaskPhase.editingMetadata,
      customTitle: task.customTitle ?? presetTitle,
      customCoverPath: task.customCoverPath ?? defaultCoverPath,
      availableIllustrationPaths: illustrationPaths,
      illustrationDownloadedCount: illustrationPaths.length,
      currentIllustrationIndex: 0,
      currentIllustrationTotal: 0,
      speedText: '',
      statusMessage:
          task.options.exportAsTxt ? '正文下载完成，请确认文件标题' : '正文与插画下载完成，请确认封面与文件标题',
    );
    if (!stillCurrent()) return;
    currentTask.value = updated;
    if (!stillCurrent()) return;
    await _saveTaskCheckpoint(updated);
  }

  /// 阶段 4: Isolate 中执行 EPUB 3 标准容器打包或直接导出 TXT 纯文本
  Future<void> _runPackagingPhase(EpubDownloadTask task) async {
    try {
      _speedTracker.reset();
      final taskDir =
          await _getTaskDirectory(task.bookId, ownerUid: task.ownerUid);
      if (_isCanceledFlag || _isPausedFlag) return;
      final exportsDir = await _getExportsDirectory();
      if (_isCanceledFlag || _isPausedFlag) return;
      await exportsDir.create(recursive: true);
      if (_isCanceledFlag || _isPausedFlag) return;

      // 文件名清洗，避免特殊符号及超长标题导致文件系统 ENAMETOOLONG（优先使用自定义/预设有效标题）
      final effectiveTitle = task.effectiveTitle;
      final isTxt = task.options.exportAsTxt;
      final fileName = sanitizeExportFileName(
        title: effectiveTitle,
        exportIncomplete: task.options.exportIncomplete,
        exportAsTxt: isTxt,
      );
      final outputPath = '${exportsDir.path}/$fileName';
      final tempOutputPath = '$outputPath.tmp';
      _activePackagingOutputPath = tempOutputPath;

      try {
        if (isTxt) {
          currentTask.value = currentTask.value?.copyWith(
            phase: EpubTaskPhase.packaging,
            statusMessage: '正在生成 TXT 文本…',
            speedText: '',
            currentIllustrationIndex: 0,
            currentIllustrationTotal: 0,
          );

          if (_isCanceledFlag || _isPausedFlag) return;
          final sizeBytes = await _buildTxtFile(
            task,
            taskDir,
            tempOutputPath,
            shouldAbort: () => _isCanceledFlag || _isPausedFlag,
          );

          if (_isCanceledFlag || _isPausedFlag) return;
          await _commitTempOutputFile(tempOutputPath, outputPath);
          // 阶段 4: TXT 制作完成
          currentTask.value = currentTask.value?.copyWith(
            phase: EpubTaskPhase.completed,
            statusMessage: '制作完成',
            outputPath: outputPath,
            outputSizeBytes: sizeBytes,
          );

          await _checkpointTail;
          _resetImageTaskState();
          await _deleteTaskDirectory(task.bookId, ownerUid: task.ownerUid);
          return;
        }

        currentTask.value = currentTask.value?.copyWith(
          phase: EpubTaskPhase.packaging,
          statusMessage: '正在打包 EPUB 3 容器…',
          speedText: '',
          currentIllustrationIndex: 0,
          currentIllustrationTotal: 0,
        );

        if (_isCanceledFlag || _isPausedFlag) return;
        final buildContext = EpubBuildContext(
          taskDir: taskDir.path,
          outputPath: tempOutputPath,
          bookId: task.bookId,
          bookTitle: effectiveTitle,
          authorName: task.authorName,
          summary: task.summary,
          publisherUid: task.publisherUid,
          exporterUid: task.ownerUid,
          includeIllustrations: task.options.includeIllustrations,
          exportIncomplete: task.options.exportIncomplete,
          chapters: task.chapters,
          completedChapterIds: task.completedChapterIds.toList(),
          coverImagePath: task.customCoverPath,
        );

        final sizeBytes = await EpubBuilder.packageInIsolate(buildContext);

        if (_isCanceledFlag || _isPausedFlag) return;
        await _commitTempOutputFile(tempOutputPath, outputPath);
        // 阶段 4: 完成
        currentTask.value = currentTask.value?.copyWith(
          phase: EpubTaskPhase.completed,
          statusMessage: '制作完成',
          outputPath: outputPath,
          outputSizeBytes: sizeBytes,
        );

        await _checkpointTail;
        _resetImageTaskState();
        await _deleteTaskDirectory(task.bookId, ownerUid: task.ownerUid);
      } finally {
        final tempFile = File(tempOutputPath);
        if (await tempFile.exists()) {
          await tempFile.delete().catchError((_) => tempFile);
        }
      }
    } catch (e) {
      if (_isCanceledFlag || _isPausedFlag) return;
      currentTask.value = currentTask.value?.copyWith(
        phase: EpubTaskPhase.failed,
        statusMessage: '打包失败: $e',
      );
    } finally {
      _activePackagingOutputPath = null;
    }
  }

  static Future<void> _commitTempOutputFile(
      String tempPath, String finalPath) async {
    final tempFile = File(tempPath);
    if (!await tempFile.exists()) {
      throw FileSystemException('导出临时文件不存在', tempPath);
    }
    final finalFile = File(finalPath);
    if (await finalFile.exists()) {
      await finalFile.delete();
    }
    await tempFile.rename(finalPath);
  }

  /// 构建标准排版的 UTF-8 纯文本 TXT 文件（流式写入，避免整本字符串常驻内存）
  static Future<int> _buildTxtFile(
    EpubDownloadTask task,
    Directory taskDir,
    String outputPath, {
    bool Function()? shouldAbort,
  }) async {
    final chaptersDir = Directory('${taskDir.path}/chapters');
    final outFile = File(outputPath);
    await outFile.parent.create(recursive: true);
    final tempFile = File(
        '${outFile.path}.tmp.${DateTime.now().microsecondsSinceEpoch}');
    IOSink? sink;
    var aborted = false;
    try {
      sink = tempFile.openWrite(encoding: utf8);

      // 1. 书籍元数据头部
      sink.writeln(task.effectiveTitle);
      sink.writeln('作者：${task.authorName}');
      if (task.summary.trim().isNotEmpty) {
        sink.writeln();
        sink.writeln('【简介】');
        sink.writeln(task.summary.trim());
      }
      sink.writeln();
      sink.writeln('========================================');
      sink.writeln();

      // 2. 遍历各卷各章节
      int? currentVolId;
      for (final ch in task.chapters) {
        if (shouldAbort?.call() == true) {
          aborted = true;
          break;
        }
        if (!task.completedChapterIds.contains(ch.chapterId)) {
          continue;
        }
        final chFile = File('${chaptersDir.path}/${ch.chapterId}.json');
        if (!await chFile.exists()) continue;

        String chTitle = ch.title;
        String bodyText = '';
        try {
          final json =
              jsonDecode(await chFile.readAsString()) as Map<String, dynamic>;
          chTitle = (json['title'] ?? ch.title).toString().trim();
          bodyText = (json['body_text'] ?? '').toString();
        } catch (_) {
          continue;
        }

        // 如果跨卷，输出分卷标题
        if (ch.volumeId != currentVolId) {
          currentVolId = ch.volumeId;
          if (ch.volumeTitle.trim().isNotEmpty) {
            sink.writeln();
            sink.writeln('========================================');
            sink.writeln(ch.volumeTitle.trim());
            sink.writeln('========================================');
            sink.writeln();
          }
        }

        // 章节标题
        sink.writeln(chTitle);
        sink.writeln('----------------------------------------');
        sink.writeln();

        // 正文内容（清理多余空行，保持规范段落）
        final cleanText =
            bodyText.replaceAll('\r\n', '\n').replaceAll('\r', '\n').trim();
        if (cleanText.isNotEmpty) {
          sink.writeln(cleanText);
        }
        sink.writeln();
        sink.writeln();
      }

      if (aborted || shouldAbort?.call() == true) {
        await sink.close();
        sink = null;
        return 0;
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (await outFile.exists()) {
        await outFile.delete();
      }
      await tempFile.rename(outFile.path);
      return await outFile.length();
    } finally {
      if (sink != null) {
        try {
          await sink.close();
        } catch (_) {}
      }
      if (await tempFile.exists()) {
        await tempFile.delete().catchError((_) => tempFile);
      }
    }
  }

  bool _isRateLimitError(dynamic e) {
    if (e is LKException && e.code == 429) return true;
    final msg = e.toString().toLowerCase();
    return msg.contains('429') || msg.contains('频繁') || msg.contains('限流');
  }

  String _friendlyErrorMessage(dynamic e) {
    if (e is LKException) {
      if (e.accessRestricted || e.code == 403) return '无权限或需要勇者等级';
      return e.message;
    }
    return e.toString();
  }

  Future<Directory> _getTaskDirectory(int bookId, {int? ownerUid}) async {
    if (_testTaskDirectory != null) return _testTaskDirectory(bookId);
    final temp = await getTemporaryDirectory();
    final uid = ownerUid ?? currentTask.value?.ownerUid ?? _boundUid;
    return Directory('${temp.path}/epub_maker/tasks/${uid}_$bookId');
  }

  Future<Directory> _getExportsDirectory() async {
    final temp = await getTemporaryDirectory();
    return Directory('${temp.path}/epub_maker/exports');
  }

  Future<void> _deleteTaskDirectory(int bookId, {int? ownerUid}) async {
    try {
      final taskDir = await _getTaskDirectory(bookId, ownerUid: ownerUid);
      if (await taskDir.exists()) {
        await taskDir.delete(recursive: true);
      }
    } catch (_) {}
  }

  Future<void> _saveTaskCheckpoint(EpubDownloadTask task) {
    // Queue snapshots in invocation order, so a slow earlier write cannot
    // overwrite the paused snapshot or truncate a concurrent write.
    final next = _checkpointTail.then((_) async {
      try {
        await _testBeforeCheckpoint?.call(task);
        final taskDir =
            await _getTaskDirectory(task.bookId, ownerUid: task.ownerUid);
        if (!await taskDir.exists()) return;
        final file = File('${taskDir.path}/meta.json');
        await _writeStringAtomic(file, jsonEncode(task.toJson()));
      } catch (_) {}
    });
    _checkpointTail = next;
    return next;
  }

  /// 清除 EPUB 制作产生的临时任务和导出文件。
  /// 当 [includeActiveTask] 为 false（例如设置页全量清缓存）时，保留正在运行、暂停、
  /// 编辑元数据或刚刚完成的活跃任务文件，避免误删。
  static Future<void> clearAllTempFiles(
      {bool includeActiveTask = false, bool throwOnError = false}) async {
    try {
      final temp = await getTemporaryDirectory();
      final makerDir = Directory('${temp.path}/epub_maker');
      if (!await makerDir.exists()) return;
      final activeTask = includeActiveTask ? null : shared.currentTask.value;
      final preserveActiveDir = activeTask != null && !activeTask.isTerminal;
      final preserveExportPath = activeTask != null &&
              (activeTask.phase == EpubTaskPhase.completed ||
                  activeTask.phase == EpubTaskPhase.packaging)
          ? (activeTask.outputPath ?? shared._activePackagingOutputPath)
          : null;
      if (activeTask == null ||
          (!preserveActiveDir &&
              (preserveExportPath == null || preserveExportPath.isEmpty))) {
        await makerDir.delete(recursive: true);
        return;
      }

      final activeTaskFolderName =
          '${activeTask.ownerUid}_${activeTask.bookId}';
      final tasksDir = Directory('${makerDir.path}/tasks');
      if (await tasksDir.exists()) {
        await for (final entity in tasksDir.list(followLinks: false)) {
          final name = entity.uri.pathSegments
              .where((s) => s.isNotEmpty)
              .lastOrNull;
          if (preserveActiveDir && name == activeTaskFolderName) continue;
          await entity.delete(recursive: true).catchError((_) => entity);
        }
      }
      final exportsDir = Directory('${makerDir.path}/exports');
      if (await exportsDir.exists()) {
        await for (final entity in exportsDir.list(followLinks: false)) {
          if (preserveExportPath != null &&
              entity.path == preserveExportPath) {
            continue;
          }
          await entity.delete(recursive: true).catchError((_) => entity);
        }
      }
      await for (final entity in makerDir.list(followLinks: false)) {
        final name =
            entity.uri.pathSegments.where((s) => s.isNotEmpty).lastOrNull;
        if (name == 'tasks' || name == 'exports') continue;
        await entity.delete(recursive: true).catchError((_) => entity);
      }
    } catch (e) {
      debugPrint('[EpubDownloadService] clearAllTempFiles failed: $e');
      if (throwOnError) rethrow;
    }
  }

  /// 计算 EPUB 制作所占用的临时缓存体积
  static Future<int> calculateTempSizeBytes() async {
    try {
      final temp = await getTemporaryDirectory();
      final makerDir = Directory('${temp.path}/epub_maker');
      if (!await makerDir.exists()) return 0;
      var total = 0;
      await for (final entity
          in makerDir.list(recursive: true, followLinks: false)) {
        if (entity is File) {
          total += await entity.length();
        }
      }
      return total;
    } catch (_) {
      return 0;
    }
  }
}

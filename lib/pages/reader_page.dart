import '../reader/layout_cache.dart';
import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import '../widgets/instant_page_swipe.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_open_chinese_convert/flutter_open_chinese_convert.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../api/lk_api.dart';
import '../api/lk_client.dart';
import '../api/models.dart';
import '../api/reader_cache.dart';
import '../api/reading_session.dart';
import '../services/reading_progress_reporter.dart';

import '../api/store.dart';
import '../services/app_theme.dart';
import '../widgets/common.dart';
import '../widgets/content_state_view.dart';
import '../reader/scroll_layout_index.dart';
import '../reader/pagination_key.dart';
import 'catalog_paging.dart';
import 'login_page.dart';
import '../reader/reading_position.dart';
import '../reader/reader_bookmarks.dart';
import '../reader/reader_tts_core.dart';
import '../reader/speech_segments.dart';
import '../reader/reader_language_segments.dart';
import '../reader/reader_speech_session.dart';
import '../reader/reader_tts_resume.dart';
import '../reader/reader_speech_synthesizers.dart';
import '../services/edge_speech.dart';
import '../services/listening_now.dart';
import '../services/speech_chapter_loader.dart';
import '../services/system_tts.dart';
import '../services/custom_ssml_tts.dart';
import 'custom_tts_settings_page.dart';
import '../services/reader_audio_handler.dart';
import '../services/reader_audio_bootstrap.dart';
import '../services/reader_font_service.dart';
import '../services/reader_tts_preferences.dart';
import '../widgets/reader_font_sheet.dart';
import '../widgets/reader_listening_sheet.dart';
import '../widgets/tts_settings_sections.dart';
import 'comments_page.dart';
import 'media_viewer_page.dart';
import 'reader_catalog_sheet.dart';
import '../services/illustration_cache.dart';
import '../services/illustration_identity.dart';
import '../services/app_motion.dart';
import '../reader/reader_indent.dart';
import '../services/reader_volume_keys.dart';
import '../services/reader_system_ui.dart';
import '../services/slider_haptics.dart';
import '../widgets/reader_device_status.dart';
import '../widgets/reader_indicators.dart';
import '../reader/indicator_position.dart';
import '../reader/structured_content.dart';
import '../reader/reader_typography.dart';
import '../widgets/reader_typography_sheet.dart';
import '../widgets/reader_text_color_picker.dart';
import '../widgets/reader_settings_section.dart';
import '../widgets/m3_controls.dart';
import '../widgets/m3_menu_sheet.dart';

final RegExp _readerFootnoteDefinitionPattern =
    RegExp(r'^[\s\u3000]*\[\s*([^\]]+?)\s*\]\s*(.*)$', dotAll: true);
final RegExp _readerFootnoteReferencePattern = RegExp(r'\[\s*([^\]]+?)\s*\]');

/// 正文块:文本(可含链接区间)或插画
class _BodyBlock {
  final String? image;
  double? aspect; // 插画宽高比(width/height),用于翻页模式精确命中区域与滚动模式自适应高度
  final String text;

  /// 链接区间 (start, end, url),相对于 [text] 的下标
  final List<(int, int, String)> links;

  /// 结构化正文模型（开启原文格式时提供）
  final StructuredBlock? structured;

  _BodyBlock.text(this.text, [this.links = const []])
      : image = null,
        aspect = null,
        structured = null;

  _BodyBlock.image(this.image, {this.aspect})
      : text = '',
        links = const [],
        structured = null;

  _BodyBlock.structured(StructuredBlock block)
      : image = block.imageUrl,
        aspect = block.imageAspect,
        text = block.text,
        links = block.extractLinks(),
        structured = block;

  bool get isDivider => structured?.isDivider ?? false;
  TextAlign? get textAlign => structured?.align;
  double get indent => structured?.indent ?? 0.0;
  bool get isHeading => structured?.isHeading ?? false;
}

@visibleForTesting
Future<List<({String? image, String text, double? aspect})>>
    parseReaderHtmlForTesting(String html) async {
  final blocks = await _ReaderPageState._parseHtmlOffMainIsolate(html);
  return blocks
      .map((block) =>
          (image: block.image, text: block.text, aspect: block.aspect))
      .toList(growable: false);
}

class _ChapterParseArgs {
  final String content;
  final bool indent;
  const _ChapterParseArgs(this.content, this.indent);
}

/// 翻页模式:一页内的条目(切分后的文本/插画/分割线)
class _PageItem {
  final String? image;
  final double? aspect;
  final String text;
  final List<(int, int, String)> links;
  final int blockIndex;
  final int startOffset;
  final int endOffset;
  final StructuredBlock? structured;
  final bool isDivider;

  _PageItem.text(
    this.text,
    this.links, {
    required this.blockIndex,
    required this.startOffset,
    required this.endOffset,
    this.structured,
  })  : image = null,
        aspect = null,
        isDivider = false;

  _PageItem.image(this.image, {this.aspect, required this.blockIndex})
      : text = '',
        startOffset = 0,
        endOffset = 0,
        links = const [],
        structured = null,
        isDivider = false;

  _PageItem.divider({required this.blockIndex})
      : image = null,
        aspect = null,
        text = '',
        startOffset = 0,
        endOffset = 0,
        links = const [],
        structured = null,
        isDivider = true;
}

/// 保留内部名称，避免把正文分页代码和 UI 细节耦合到具体模型名称。
typedef _ReadingAnchor = ReadingPosition;

/// 翻页模式:一页
class _Page {
  final List<_PageItem> items;
  final List<_PageItem>? rightItems;
  final bool chapterEnd; // 章末导航页
  final bool unlockCard; // 付费解锁卡片页
  _Page(this.items,
      {this.rightItems, this.chapterEnd = false, this.unlockCard = false});

  bool get isDoubleColumn => rightItems != null;
}

Iterable<_PageItem> _pageAllItems(_Page page) sync* {
  yield* page.items;
  if (page.rightItems != null) {
    yield* page.rightItems!;
  }
}

/// 阅读器(LightNovelReader + Apple Books 风格):
/// - 全屏沉浸,点击唤出,滑动隐藏,小齿轮设置
/// - 设置面板三页签:外观/排版/操作
/// - 点击翻页 / 音量键翻页 / 保持常亮 / 隐藏状态栏 / 指示器
class ReaderPage extends StatefulWidget {
  @visibleForTesting
  static Duration ttsFollowAutoResumeDelay = const Duration(seconds: 6);

  final int bookId;
  final String bookTitle;
  final String bookCoverUrl;
  final int chapterId;
  final String chapterTitle;
  final int volumeId;
  final bool autoStartTts;
  final String initialTtsSource;
  final bool initialChrome;

  const ReaderPage(
      {super.key,
      required this.bookId,
      required this.bookTitle,
      this.bookCoverUrl = '',
      required this.chapterId,
      required this.chapterTitle,
      required this.volumeId,
      this.autoStartTts = false,
      this.initialTtsSource = 'online',
      this.initialChrome = true});

  @override
  State<ReaderPage> createState() => _ReaderPageState();
}

class _ReaderPageState extends State<ReaderPage>
    with WidgetsBindingObserver, RouteAware {
  static bool _ttsNotificationPermissionChecked = false;
  static const int _parsedChapterCacheLimit = 8;
  static final LinkedHashMap<String, List<_BodyBlock>> _parsedChapterCache =
      LinkedHashMap<String, List<_BodyBlock>>();
  static int _parsedCacheGeneration = ReaderContentCache.generation;
  String _title = '';
  List<_BodyBlock> _blocks = [_BodyBlock.text('加载中…')];
  Map<String, String> _footnoteDefinitions = const {};
  int? _prevId;
  String? _prevTitle;
  int? _prevVolumeId;
  int? _nextId;
  String? _nextTitle;
  int? _nextVolumeId;
  bool _locked = false;
  bool _unlocked = false;
  bool _loading = true;
  String? _loadError;
  bool _accessRestricted = false;
  bool _cachedRefreshFailed = false;
  bool _isUserInteracting = false;
  Timer? _userInteractionSettleTimer;
  LKChapterDetail? _pendingRefreshDetail;
  int _pendingRefreshSerial = -1;
  int? _pendingRefreshCacheOwnerUid;
  int _pendingRefreshCacheGeneration = -1;
  Size? _lastViewport;
  ReaderPaginationKey? _builtPagedKey;
  double? _lastTextScale;
  int _loadSerial = 0;
  late bool _chrome = widget.initialChrome;
  int _pagedSeekSerial = 0;
  int? _pendingPageTarget;
  static const _exitConfirmationDuration = Duration(seconds: 2);
  Timer? _exitConfirmationTimer;
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? _exitPrompt;
  bool _exitInFlight = false;

  /// 章节真实所在卷(详情接口返回,入口传的 volumeId 可能是默认卷,不可靠)
  int _effectiveVolumeId = 0;
  bool _unlocking = false;
  int _coinPrice = 0;
  int _coins = -1; // -1 表示余额未知
  bool _paged = false;
  final PageController _pageController = PageController();
  List<_Page> _pages = [_Page(const [], chapterEnd: true)];
  int _pageIndex = 0;
  bool _chapterSwitching = false;
  double _pagedOverscrollAccum = 0;
  int _pagedOverscrollDir = 0;
  _ReadingAnchor? _pendingPagedAnchor;
  int? _pendingPositionTransitionId;
  bool _restoringPagedProgress = false;

  /// 翻页模式分页缓存键(内容/尺寸变化时重建分页)
  ReaderPaginationKey? _pagedKey;
  final _pageLayouts = ReaderLayoutCache<ReaderPaginationKey, List<_Page>>();
  final _scrollLayouts = ReaderLayoutCache<String, ReaderScrollLayoutIndex>();

  /// 已参与分页的正文块(内容变化检测)

  // 偏好与排版
  double _fontSize = 17;
  ReaderTypography _typography = const ReaderTypography();

  int _bg = 0;
  bool _bgChosen = false;
  int? _customTextColorValue;

  /// 外观:跟随系统深浅色
  bool _bgFollowSystem = true;
  bool _keepOn = false;
  bool _hideBar = false;
  late final ReaderSystemUi _systemUi;
  bool _tapTurn = false;
  bool _volumeTurn = false;
  bool _readerForeground = true;
  bool _volumeTurnBusy = false;
  late final ReaderVolumeKeys _volumeKeys;
  ModalRoute<dynamic>? _observedRoute;
  bool _indicators = true;
  IndicatorPosition _indicatorPosition = const IndicatorPosition();
  bool _isEditingIndicators = false;
  IndicatorPosition _savedIndicatorPosition = const IndicatorPosition();
  bool _traditional = false;
  bool _simplified = false;

  /// 缓存的章节详情(切换简繁时本地重解析,不重新请求)
  LKChapterDetail? _detail;
  LKChapterDetail? _parsedDetail;
  int _parsedMode = -1;
  bool? _parsedEnhanced;
  bool? _parsedIndent;
  List<_BodyBlock>? _parsedBlocks;
  late final Future<void> _prefsReady;

  Future<void>? _adjacentResolutionFuture;
  final Set<int> _prefetchingChapterIds = <int>{};
  final Set<String> _manuallyLoadedImages = <String>{};
  final Set<String> _diskCachedImages = <String>{};
  Future<void>? _catalogWarmFuture;
  Future<List<LKVolume>>? _volumesFuture;
  List<LKVolume>? _volumesCache;
  final Map<String, Future<LKChapterPage>> _chapterPageFutures = {};
  final Map<String, LKChapterPage> _chapterPageCache = {};

  final _sc = ScrollController();
  final _shareButtonKey = GlobalKey();
  List<GlobalKey> _scrollTextKeys = const [];
  List<double> _blockProgressOffsets = const [0, 1];
  ReaderScrollLayoutIndex? _scrollLayoutIndex;
  String _scrollLayoutIndexKey = '';
  // Only retain the current fallback measurement, never a whole chapter of
  // native paragraphs. Its key includes content, typography and viewport.
  TextPainter? _anchorPainter;
  String? _anchorPainterKey;

  void _clearAnchorPainter() {
    _anchorPainter?.dispose();
    _anchorPainter = null;
    _anchorPainterKey = null;
  }

  final ReadingPositionController _positionController =
      ReadingPositionController();
  late final SystemTts _systemTts;
  late final NativeSystemTtsService _ttsPlatform;
  late final ReaderTtsController _ttsController;
  List<SystemTtsVoice> _ttsVoices = const [];
  List<SystemTtsEngine> _ttsEngines = const [];
  bool _ttsEnginesLoading = false;
  String? _ttsEngineError;
  String? _ttsEngineId;
  final Map<String, String> _ttsVoiceByLanguage = <String, String>{};
  final Map<String, String> _edgeVoiceByLanguage = <String, String>{};
  bool _ttsVoicesLoading = false;
  String? _ttsVoiceError;
  String? _ttsPreferredSystemVoiceId;
  String? _ttsSettingsLoadedForAccount;
  double _ttsDraftRate = 1.0;
  final Object _ttsMediaOwnerKey = Object();
  final Object _speechSessionOwnerKey = Object();
  ReaderSpeechSession? _speechSession;
  bool _speechHandedToBackground = false;
  CustomSsmlTts? _activeSpeechClient;
  SpeechSynthesisConfig? _activeSpeechConfig;
  String _speechAccountId = '';
  Future<void> Function()? _adoptedSpeechRelease;
  bool get _isListeningActive =>
      (_speechSession != null && !_speechSession!.isStopped) ||
      _ttsController.status == TtsPlaybackStatus.playing ||
      _ttsController.status == TtsPlaybackStatus.paused;
  String _ttsSourceMode = 'online';
  ReaderLanguageFilter _ttsLanguageFilter = ReaderLanguageFilter.automatic;
  Duration _ttsSegmentInterval = Duration.zero;
  PlaybackSleepTimer _ttsSleepTimer = PlaybackSleepTimer.none;
  bool _ttsContinuousChapter = false;
  String? _ttsSessionError;
  int _speechStartRevision = 0;
  bool _speechStarting = false;
  CustomSsmlTtsConfig? _customSpeechProfile;
  String? _customSpeechProfileError;
  bool _mediaServiceRetrying = false;
  bool _speechAutoAdvanceHandled = false;
  int? _backgroundChapterId;
  String _backgroundChapterTitle = '';
  int? _backgroundVolumeId;
  bool _autoTtsStarted = false;
  String? _lastSpeechScrollKey;
  bool _ttsFollowPaused = false;
  Timer? _ttsFollowResumeTimer;
  bool _programmaticPageJump = false;
  String _bookCoverUrl = '';
  bool _bookCoverResolving = false;
  final ValueNotifier<int> _ttsUiRevision = ValueNotifier<int>(0);
  final SliderHapticFeedback _progressSliderHaptics = SliderHapticFeedback();
  int _ttsContentRevision = 0;
  bool _readerInputActive = true;

  void _refreshTtsSheet() {
    if (mounted) _ttsUiRevision.value++;
  }

  int _positionRestoreSerial = 0;
  int _scrollProgressGeneration = 0;
  bool _restoringScrollAnchor = false;
  bool _progressUpdateScheduled = false;
  Timer? _positionPersistTimer;
  // 尚未读取并应用本章的位置时，任何临时布局位置都不可持久化。
  bool _positionRestored = false;
  double _scrollLayoutWidth = 0;
  bool _scrollLayoutLockedBody = false;
  double? _immersiveHeight;
  double? _immersiveWidth;

  /// 正文文字区域的指针跟踪。
  /// SelectionArea 会优先处理文字手势，这里用 Listener 旁路记录短按，
  /// 让点到文字时仍按翻页规则工作，同时保留长按选择复制。
  Offset? _textPointerStart;
  DateTime? _textPointerDownAt;
  bool _textPointerMoved = false;
  bool _textPointerHandled = false;
  bool _suppressNextTextTap = false;
  int _textTapSerial = 0;

  static int _activeWakelockOwners = 0;
  bool _holdingWakelock = false;
  final Set<String> _aspectListeningUrls = {};
  final List<(ImageStream, ImageStreamListener)> _imageAspectListeners = [];

  void _syncWakelock(bool enable) {
    if (enable && !_holdingWakelock) {
      _holdingWakelock = true;
      _activeWakelockOwners++;
      unawaited(WakelockPlus.enable().catchError((_) {}));
    } else if (!enable && _holdingWakelock) {
      _holdingWakelock = false;
      if (_activeWakelockOwners > 0) _activeWakelockOwners--;
      if (_activeWakelockOwners == 0) {
        unawaited(WakelockPlus.disable().catchError((_) {}));
      }
    }
  }

  /// 滚动进度通知(正文指示器实时刷新,无需整页重建)
  final ValueNotifier<double> _progressN = ValueNotifier<double>(0);
  Timer? _readingReportTimer;
  bool _finishingReadingSession = false;

  static const _presets = [
    (Color(0xFFFFFFFF), Color(0xFF333333), '白'),
    (Color(0xFFF7F1E3), Color(0xFF3D362A), '米黄'),
    (Color(0xFF2A2D34), Color(0xFFC9CDD6), '深灰'),
    (Color(0xFF000000), Color(0xFF9AA0A6), '纯黑'),
  ];

  bool get _sysDark => Theme.of(context).brightness == Brightness.dark;
  int get _bgEff => _bgFollowSystem ? (_sysDark ? 2 : 0) : _bg;
  Color get _bgColor => _presets[_bgEff].$1;
  Color get _textColor => _customTextColorValue != null
      ? Color(_customTextColorValue!)
      : _presets[_bgEff].$2;
  bool get _isDarkBg => _bgEff >= 2;

  _ReadingAnchor? get _logicalAnchor => _positionController.value;
  List<int> _illustrationIndexes = const [];
  String _lastIllustrationWarmKey = '';
  int _illustrationWarmSerial = 0;

  /// 进度始终从正文锚点推导，避免“百分比”和真实位置分别维护后漂移。
  double get _progress {
    final anchor = _positionController.value;
    return anchor == null ? 0 : _progressForAnchor(anchor);
  }

  void _syncProgressUi(_ReadingAnchor anchor, {bool updateSession = true}) {
    final progress = _progressForAnchor(anchor);
    _progressN.value = progress;
    if (updateSession) {
      LKReadingSession.shared
          .update(volumeId: _effectiveVolumeId, progress: progress);
    }
  }

  bool _publishPosition(_ReadingAnchor anchor,
      {int? transitionId,
      bool updateSession = true,
      bool persist = true,
      bool syncUi = true}) {
    final normalized = _normalizeAnchor(anchor);
    final accepted =
        _positionController.update(normalized, transitionId: transitionId);
    if (!accepted) return false;
    if (syncUi) {
      _syncProgressUi(normalized, updateSession: updateSession);
    }
    if (persist) _schedulePositionPersist();
    _warmNearbyIllustrations();
    return true;
  }

  bool _completePositionTransition(int transitionId, _ReadingAnchor anchor) {
    final normalized = _normalizeAnchor(anchor);
    final accepted =
        _positionController.completeTransition(transitionId, normalized);
    if (!accepted) return false;
    _syncProgressUi(normalized);
    _schedulePositionPersist();
    return true;
  }

  void _schedulePositionPersist() {
    _positionPersistTimer?.cancel();
    _positionPersistTimer = Timer(const Duration(milliseconds: 300), _savePos);
  }

  @override
  void initState() {
    super.initState();
    _bookCoverUrl = widget.bookCoverUrl.trim();
    _ttsSourceMode = widget.initialTtsSource;
    _ttsContinuousChapter = widget.autoStartTts;
    _systemUi = ReaderSystemUi();
    _systemTts = SystemTts();
    _ttsPlatform = NativeSystemTtsService(_systemTts, deferOwnership: true);
    _ttsController = ReaderTtsController(_ttsPlatform);
    _ttsController.addListener(_onTtsChanged);
    WidgetsBinding.instance.addObserver(this);
    _title = widget.chapterTitle;
    _effectiveVolumeId = widget.volumeId;
    _volumeKeys = ReaderVolumeKeys(
        onTurn: (forward) {
          unawaited(_turnByVolume(forward));
        },
        isEligible: () =>
            mounted &&
            _volumeTurn &&
            !_isListeningActive &&
            _readerForeground &&
            !_loading &&
            _loadError == null &&
            _observedRoute?.isCurrent == true &&
            FocusManager.instance.primaryFocus?.context
                    ?.findAncestorStateOfType<EditableTextState>() ==
                null);
    FocusManager.instance.addListener(_syncVolumeKeys);
    _sc.addListener(_onScroll);
    LKStore.enhancedContentStyleEnabled
        .addListener(_onEnhancedContentStyleChanged);
    ReaderFontService.instance.activeFontFamily
        .addListener(_onReaderFontChanged);
    unawaited(ReaderFontService.instance.ensureLoaded());
    _prefsReady = _loadPrefs();
    LKClient.sessionRev.addListener(_onAccountChanged);
    ReaderTtsPreferences.revision.addListener(_onTtsPreferencesRevision);
    _load();
  }

  Uri? _mediaArtUri() {
    if (LKStore.dataSaverMode.value) return null;
    final trimmed = _bookCoverUrl.trim();
    if (trimmed.isEmpty) return null;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme) return null;
    if (uri.scheme != 'http' &&
        uri.scheme != 'https' &&
        uri.scheme != 'file') {
      return null;
    }
    return uri;
  }

  Future<void> _ensureBookCoverUrl() async {
    if (_bookCoverUrl.isNotEmpty || _bookCoverResolving || widget.bookId <= 0) {
      return;
    }
    _bookCoverResolving = true;
    try {
      final book = await LKApi.bookDetail(
        widget.bookId,
        requestTimeout: const Duration(seconds: 6),
      );
      final resolved = book.coverUrl.trim();
      if (resolved.isEmpty) return;
      _bookCoverUrl = resolved;
      final artUri = _mediaArtUri();
      _speechSession?.updateArtUri(artUri);
      final handler = activeReaderAudioHandler;
      if (handler != null &&
          (handler.speechSessionOwnerKey == _speechSessionOwnerKey ||
              handler.ttsOwnerKey == _ttsMediaOwnerKey)) {
        handler.updateMediaArtUri(artUri);
      }
      if (ListeningNow.instance.active &&
          ListeningNow.instance.bookId == widget.bookId) {
        ListeningNow.instance.updateCoverUrl(
          _bookCoverUrl,
          bookId: widget.bookId,
        );
      }
      if (mounted &&
          _speechSession == null &&
          (_ttsController.status == TtsPlaybackStatus.playing ||
              _ttsController.status == TtsPlaybackStatus.paused)) {
        _syncTtsMediaSession();
      }
    } catch (_) {
    } finally {
      _bookCoverResolving = false;
    }
  }

  void _syncTtsMediaSession() {
    final handler = activeReaderAudioHandler;
    if (handler == null || !mounted) return;
    final status = _ttsController.status;
    final active = status == TtsPlaybackStatus.playing ||
        status == TtsPlaybackStatus.paused;
    if (active && handler.ttsOwnerKey != _ttsMediaOwnerKey) {
      handler.bindTtsOwner(
        ownerKey: _ttsMediaOwnerKey,
        callbacks: TtsMediaCallbacks(
          onPlay: _ttsController.resume,
          onPause: _ttsController.pause,
          onStop: _ttsController.stop,
          onPrevious: _ttsController.previous,
          onNext: _ttsController.next,
        ),
      );
    }
    if (handler.ttsOwnerKey == _ttsMediaOwnerKey) {
      final segment = _ttsController.currentSegment;
      unawaited(handler.publishTtsState(
        ownerKey: _ttsMediaOwnerKey,
        title: widget.bookTitle,
        author: _title,
        artUri: _mediaArtUri(),
        segment: segment?.text,
        status: switch (status) {
          TtsPlaybackStatus.playing => 'playing',
          TtsPlaybackStatus.paused => 'paused',
          TtsPlaybackStatus.completed => 'completed',
          TtsPlaybackStatus.error => 'error',
          _ => 'stopped',
        },
      ));
      if (!active) handler.disposeTtsOwner(_ttsMediaOwnerKey);
    }
  }

  void _onTtsChanged() {
    _syncTtsMediaSession();
    final status = _ttsController.status;
    final segment = _ttsController.currentSegment;
    if (_speechSession == null &&
        status == TtsPlaybackStatus.playing &&
        segment != null) {
      final key = _speechSegmentScrollKey(segment);
      if (key != _lastSpeechScrollKey) {
        _lastSpeechScrollKey = key;
        if (!_ttsFollowPaused) {
          _followSpeechSegment(segment);
        }
      }
      if (_positionRestored) {
        _publishPosition(ReadingPosition.text(
          blockIndex: segment.blockIndex,
          offset: segment.startOffset,
        ));
      }
    } else if (_speechSession == null &&
        status != TtsPlaybackStatus.playing &&
        status != TtsPlaybackStatus.paused) {
      _lastSpeechScrollKey = null;
      _clearTtsFollowPause(notify: false);
    }
    // stop() may notify synchronously while reader content is being replaced
    // inside setState. Schedule the reader highlight update outside that call.
    scheduleMicrotask(() {
      if (mounted) setState(() {});
    });
  }

  bool _isTtsBlockHighlighted(int index) {
    final speech = _speechSession;
    if (speech != null &&
        (speech.isPlaying || speech.isPaused || speech.isLoading)) {
      return speech.currentSegment?.blockIndex == index;
    }
    final status = _ttsController.status;
    if (status != TtsPlaybackStatus.playing &&
        status != TtsPlaybackStatus.paused) {
      return false;
    }
    return _ttsController.currentSegment?.blockIndex == index;
  }

  void _onAccountChanged() {
    if (!mounted) return;
    unawaited(_disposeSpeechSession(clearAccountCache: true));
    unawaited(_ttsController.stop());
    _detail = null;
    _parsedDetail = null;
    _parsedBlocks = null;
    _readingReportTimer?.cancel();
    _ttsFollowResumeTimer?.cancel();
    _ttsFollowResumeTimer = null;
    _readingReportTimer = null;
    setState(() => _applyBlocks(const []));
    unawaited(_load());
  }

  void _onEnhancedContentStyleChanged() {
    if (!mounted || _detail == null) return;
    final currentAnchor =
        _positionController.value ?? _anchorForProgress(_progress);
    _renderDetail(_detail!,
        restore: _progress,
        restorePosition: true,
        savedPosition: currentAnchor);
  }

  void _onReaderFontChanged() {
    if (!mounted) return;
    _scrollLayouts.clear();
    _scrollLayoutIndexKey = '';
    _pageLayouts.clear();
    _pagedKey = null;
    if (_detail != null) {
      final currentAnchor =
          _positionController.value ?? _anchorForProgress(_progress);
      setState(() {
        if (_paged) {
          final transitionId = _positionController.beginTransition();
          _pendingPositionTransitionId = transitionId;
          _pendingPagedAnchor = currentAnchor;
        }
      });
      if (!_paged && _sc.hasClients) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !_paged && _sc.hasClients) {
            unawaited(_restoreScrollAnchor(currentAnchor,
                animate: false, retainAnchor: true));
          }
        });
      }
    } else {
      setState(() {});
    }
  }

  void _onScroll() {
    if (!_sc.hasClients) return;
    if (!_positionRestored ||
        _paged ||
        _restoringScrollAnchor ||
        _progressUpdateScheduled) {
      return;
    }
    final generation = _scrollProgressGeneration;
    _progressUpdateScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _progressUpdateScheduled = false;
      if (!mounted ||
          !_positionRestored ||
          _paged ||
          _restoringScrollAnchor ||
          generation != _scrollProgressGeneration) {
        return;
      }
      final anchor = _captureScrollAnchor();
      if (anchor == null) return;
      final next = _progressForAnchor(anchor);
      if ((next - _progress).abs() < 0.0005) return;
      _publishPosition(anchor);
    });
  }

  double _blockProgressWeight(_BodyBlock block) {
    if (block.image != null) return 400;
    return block.text.isEmpty ? 1 : block.text.length.toDouble();
  }

  double _scrollContentWidth([double? viewportWidth]) {
    final width = viewportWidth ??
        (_scrollLayoutWidth > 0
            ? _scrollLayoutWidth
            : MediaQuery.sizeOf(context).width);
    return (width - _bodyPadding.left - _bodyPadding.right)
        .clamp(1.0, 2000.0)
        .toDouble();
  }

  bool _isLockedText(_BodyBlock block, bool lockedBody) {
    return lockedBody && block.links.isEmpty && block.text == '(本章暂无内容)';
  }

  String _scrollTextContent(_BodyBlock block, {required bool lockedBody}) {
    return _isLockedText(block, lockedBody) ? '本章需要轻币解锁' : block.text;
  }

  TextSpan _scrollTextSpan(_BodyBlock block,
      {required bool lockedBody, List<GestureRecognizer>? recognizers}) {
    final hint = _isLockedText(block, lockedBody);
    if (hint) {
      return TextSpan(
        style: _bodyTextStyle,
        children: const [TextSpan(text: '本章需要轻币解锁')],
      );
    }
    if (block.structured != null) {
      return block.structured!.buildTextSpan(
        baseStyle: _bodyTextStyle,
        linkColor: _linkColor,
        backgroundColor: _bgColor,
        onLinkTap: (url) {
          _suppressNextTextTap = true;
          _openLink(url);
        },
        onFootnoteTap: _showFootnote,
        recognizers: recognizers,
        forMeasurement: false,
      );
    }
    return withReaderIndent(
      TextSpan(
          style: _bodyTextStyle,
          children: _spansFor(block, recognizers: recognizers)),
      _bodyTextStyle,
    );
  }

  Widget _structuredTextWidget(
    StructuredBlock block,
    TextSpan span, {
    Key? textKey,
    required TextAlign textAlign,
  }) =>
      StructuredRubyText(
        textKey: textKey,
        block: block,
        span: span,
        baseStyle: _bodyTextStyle,
        linkColor: _linkColor,
        backgroundColor: _bgColor,
        textDirection: TextDirection.ltr,
        textScaler: _readerTextScaler,
        locale: _readerLocale,
        textAlign: textAlign,
        onFootnoteTap: _showFootnote,
      );

  TextPainter _scrollTextPainter(int index,
      {double? viewportWidth, bool? lockedBody}) {
    final block = _blocks[index];
    final isLocked = _isLockedText(
      block,
      lockedBody ?? _scrollLayoutLockedBody,
    );
    final maxWidth = (block.indent > 0)
        ? (_scrollContentWidth(viewportWidth) - block.indent)
            .clamp(1.0, 2000.0)
            .toDouble()
        : _scrollContentWidth(viewportWidth);

    final TextSpan span;
    if (isLocked) {
      span = TextSpan(style: _bodyTextStyle, text: '本章需要轻币解锁');
    } else if (block.structured != null) {
      span = block.structured!.buildTextSpan(
        baseStyle: _bodyTextStyle,
        linkColor: _linkColor,
        backgroundColor: _bgColor,
        forMeasurement: true,
      );
    } else {
      final displayText = _scrollTextContent(
        block,
        lockedBody: lockedBody ?? _scrollLayoutLockedBody,
      );
      span = withReaderIndent(
          TextSpan(style: _bodyTextStyle, text: displayText), _bodyTextStyle);
    }

    final painter = TextPainter(
      text: span,
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
      locale: Localizations.maybeLocaleOf(context),
      textAlign:
          _effectiveTextAlign(block.textAlign, isHeading: block.isHeading),
    );
    setReaderIndentDimensions(painter);
    return painter..layout(maxWidth: maxWidth);
  }

  double _scrollImageHeight(_BodyBlock block, double contentWidth) {
    final aspect =
        block.aspect ?? YomiruIllustrationCache.getAspect(block.image ?? '');
    if (aspect != null && aspect > 0) {
      return (contentWidth / aspect).clamp(1.0, 10000.0).toDouble();
    }
    // 未提供原图比例时保留一个适中的初始高度，一旦图片头数据或解码完成便会自动贴合真实高度
    return (contentWidth * 1.35).clamp(180.0, 720.0).toDouble();
  }

  /// 仅包含影响几何排版的样式指纹（不含 color），避免改文字颜色或主题触发全章重排。
  String get _bodyLayoutStyleKey {
    final s = _bodyTextStyle;
    final boldText = MediaQuery.boldTextOf(context);
    return '${s.fontFamily ?? ''}|${s.fontWeight?.value ?? ''}|'
        '${s.fontStyle?.index ?? ''}|${s.fontSize}|${s.height}|'
        '${s.letterSpacing}|${s.wordSpacing}|$boldText';
  }

  String _scrollLayoutKey(double viewportWidth, bool lockedBody) {
    final scale = MediaQuery.textScalerOf(context).scale(_fontSize);
    final pad = _bodyPadding;
    return 'v4_typography|${identityHashCode(_blocks)}|$viewportWidth|${_readerLocale ?? ''}|'
        '${_fontSize.toStringAsFixed(2)}|${_typography.lineHeight.toStringAsFixed(2)}|'
        '${_typography.paragraphSpacing.toStringAsFixed(2)}|${_typography.letterSpacing.toStringAsFixed(2)}|'
        '${_typography.wordSpacing.toStringAsFixed(2)}|${_typography.firstLineIndentChars.toStringAsFixed(2)}|'
        '${_typography.justify}|'
        '${pad.left}|${pad.top}|${pad.right}|${pad.bottom}|$lockedBody|'
        '$scale|$_bodyLayoutStyleKey';
  }

  void _ensureScrollLayoutIndex(double viewportWidth, bool lockedBody) {
    final key = _scrollLayoutKey(viewportWidth, lockedBody);
    if (_scrollLayoutIndexKey == key &&
        _scrollLayoutIndex?.length == _blocks.length) {
      return;
    }

    _scrollLayoutIndexKey = key;
    _clearAnchorPainter();
    _scrollLayoutIndex = _scrollLayouts.resolve(key, () {
      final contentWidth = _scrollContentWidth(viewportWidth);
      final extents = <double>[];
      for (var index = 0; index < _blocks.length; index++) {
        final block = _blocks[index];
        if (block.image != null) {
          extents.add(_scrollImageHeight(block, contentWidth) + 20);
          continue;
        }
        if (block.isDivider) {
          extents.add(24 + _typography.paragraphSpacing);
          continue;
        }
        final painter = _scrollTextPainter(
          index,
          viewportWidth: viewportWidth,
          lockedBody: lockedBody,
        );
        extents.add(painter.height.clamp(1.0, 100000.0).toDouble() +
            _typography.paragraphSpacing);
        painter.dispose();
      }
      return ReaderScrollLayoutIndex(
        itemExtents: extents,
        leadingPadding: _bodyPadding.top,
      );
    });
  }

  double _scrollTextCaretOffset(int index, int textOffset,
      {double? viewportWidth, bool? lockedBody}) {
    final painter = _scrollTextPainter(
      index,
      viewportWidth: viewportWidth,
      lockedBody: lockedBody,
    );
    final displayLength = _scrollTextContent(
      _blocks[index],
      lockedBody: lockedBody ?? _scrollLayoutLockedBody,
    ).length;
    final safeOffset = textOffset.clamp(0, displayLength);
    final result = painter
        .getOffsetForCaret(TextPosition(offset: safeOffset), Rect.zero)
        .dy;
    painter.dispose();
    return result;
  }

  _ReadingAnchor _snapAnchorToScrollLine(_ReadingAnchor rawAnchor) {
    final anchor = _normalizeAnchor(rawAnchor);
    if (_blocks.isEmpty || _blocks[anchor.blockIndex].image != null) {
      return anchor;
    }
    final block = _blocks[anchor.blockIndex];
    final offset = (anchor.textOffset ??
            (block.text.length * anchor.blockFraction).round())
        .clamp(0, block.text.length);
    final painter = _scrollTextPainter(anchor.blockIndex);
    final line = painter.getLineBoundary(TextPosition(offset: offset));
    painter.dispose();
    return ReadingPosition.text(
      blockIndex: anchor.blockIndex,
      offset: line.start.clamp(0, block.text.length),
    );
  }

  /// 精确布局索引是滚动位置的唯一像素来源，不读取 maxScrollExtent 的
  /// 中间估值，也不依赖目标子项是否已经挂载。
  double? _scrollOffsetForAnchor(_ReadingAnchor rawAnchor) {
    final layout = _scrollLayoutIndex;
    if (layout == null || layout.length != _blocks.length || _blocks.isEmpty) {
      return null;
    }
    final anchor = _normalizeAnchor(rawAnchor);
    final index = anchor.blockIndex.clamp(0, _blocks.length - 1);
    final contentWidth = _scrollContentWidth();
    final block = _blocks[index];
    double localOffset;
    if (block.image != null) {
      localOffset = 10 +
          _scrollImageHeight(block, contentWidth) *
              anchor.blockFraction.clamp(0.0, 1.0).toDouble();
    } else {
      final text = _scrollTextContent(
        block,
        lockedBody: _scrollLayoutLockedBody,
      );
      final textOffset = anchor.textOffset == null
          ? (text.length * anchor.blockFraction.clamp(0.0, 1.0)).round()
          : anchor.textOffset!.clamp(0, text.length);
      localOffset = _scrollTextCaretOffset(index, textOffset);
    }
    return layout.scrollOffsetForItem(index, localOffset: localOffset);
  }

  static bool _sameSpeakableBlocks(List<_BodyBlock> a, List<_BodyBlock> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final left = a[i];
      final right = b[i];
      if (left.isDivider != right.isDivider ||
          (left.image != null) != (right.image != null) ||
          left.text != right.text) {
        return false;
      }
    }
    return true;
  }

  void _applyBlocks(List<_BodyBlock> blocks) {
    if (!_sameSpeakableBlocks(_blocks, blocks)) {
      _ttsContentRevision++;
      unawaited(_disposeSpeechSession());
      if (_ttsController.status == TtsPlaybackStatus.playing ||
          _ttsController.status == TtsPlaybackStatus.paused) {
        unawaited(_ttsController.stop());
      }
      scheduleMicrotask(_refreshTtsSheet);
    }
    _blocks = blocks;
    final footnotes = <String, String>{};
    for (final block in blocks) {
      final match = _readerFootnoteDefinitionPattern.firstMatch(block.text);
      final reference = match?.group(1)?.trim();
      final definition = match?.group(2)?.trim();
      if (reference != null &&
          reference.isNotEmpty &&
          definition != null &&
          definition.isNotEmpty) {
        footnotes.putIfAbsent(reference, () => definition);
      }
    }
    _footnoteDefinitions = Map.unmodifiable(footnotes);
    _pageLayouts.clear();
    _scrollLayouts.clear();
    _scrollLayoutIndexKey = '';
    _scrollLayoutIndex = null;
    _scrollTextKeys = List<GlobalKey>.generate(
      blocks.length,
      (i) => GlobalKey(debugLabel: 'reader-text-$i'),
      growable: false,
    );
    final offsets = <double>[0];
    for (final block in blocks) {
      offsets.add(offsets.last + _blockProgressWeight(block));
    }
    if (offsets.last <= 0) offsets[offsets.length - 1] = 1;
    _blockProgressOffsets = offsets;
    _checkChapterIllustrations(blocks);
  }

  void _checkChapterIllustrations(List<_BodyBlock> blocks) {
    _illustrationIndexes = [
      for (var i = 0; i < blocks.length; i++)
        if (blocks[i].image != null) i
    ];
    _lastIllustrationWarmKey = '';
    final urls = blocks
        .map((b) => b.image)
        .whereType<String>()
        .where((u) => u.isNotEmpty)
        .toList(growable: false);
    if (urls.isEmpty) return;

    // 1. 同步加载内存中已标记为磁盘存在的插画，并同步解析已知插画宽高比
    var needsLayoutRefresh = false;
    for (final b in blocks) {
      final u = b.image;
      if (u == null) continue;
      if (YomiruIllustrationCache.isKnownCached(u)) {
        _diskCachedImages.add(u);
      }
      if (b.aspect == null) {
        final cachedAspect = YomiruIllustrationCache.getAspect(u);
        if (cachedAspect != null) {
          b.aspect = cachedAspect;
          needsLayoutRefresh = true;
        }
      }
    }
    if (needsLayoutRefresh) {
      _scrollLayouts.clear();
      _scrollLayoutIndexKey = '';
    }

    // 2. 异步检测其余磁盘缓存，解析宽高比并触发刷新
    unawaited(() async {
      final cached = await YomiruIllustrationCache.filterCached(urls);
      if (!mounted) return;
      var updated = false;
      var aspectUpdated = false;
      if (cached.isNotEmpty) {
        _diskCachedImages.addAll(cached);
        updated = true;
      }
      final targets = blocks
          .where((b) => b.image != null && b.aspect == null)
          .toList(growable: false);
      if (targets.isNotEmpty) {
        final aspects = await Future.wait(
          targets.map((b) => YomiruIllustrationCache.resolveAspect(b.image!)),
        );
        if (!mounted) return;
        for (var i = 0; i < targets.length; i++) {
          final aspect = aspects[i];
          if (aspect != null && targets[i].aspect == null) {
            targets[i].aspect = aspect;
            updated = true;
            aspectUpdated = true;
          }
        }
      }
      if (aspectUpdated) {
        final anchor =
            !_paged && _sc.hasClients ? _captureScrollAnchor() : null;
        _scrollLayouts.clear();
        _scrollLayoutIndexKey = '';
        if (anchor != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && !_paged && _sc.hasClients) {
              unawaited(_restoreScrollAnchor(anchor,
                  animate: false, retainAnchor: true));
            }
          });
        }
      }
      if (updated && mounted) {
        setState(() {});
      }
    }());

    // 3. 只预取实际阅读位置附近的插画，不遍历下载整章。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || LKStore.dataSaverMode.value) return;
      _warmNearbyIllustrations();
    });
  }

  void _warmNearbyIllustrations() {
    if (!mounted ||
        _illustrationIndexes.isEmpty ||
        LKStore.dataSaverMode.value) {
      return;
    }
    final anchor = _logicalAnchor?.blockIndex ?? 0;
    final next = _illustrationIndexes.indexWhere((index) => index >= anchor);
    final offset = next < 0 ? _illustrationIndexes.length - 1 : next;
    final urls = _illustrationIndexes
        .skip(offset)
        .take(2)
        .map((index) => _blocks[index].image!)
        .toList();
    final width = imageCacheDimension(
        context,
        _paged
            ? MediaQuery.sizeOf(context).width -
                _bodyPadding.left -
                _bodyPadding.right
            : _scrollContentWidth());
    final key =
        '${YomiruIllustrationCache.generation}:$width:${urls.join('|')}';
    if (_lastIllustrationWarmKey == key) return;
    _lastIllustrationWarmKey = key;
    final serial = ++_illustrationWarmSerial;
    bool isCurrent() =>
        mounted &&
        serial == _illustrationWarmSerial &&
        !LKStore.dataSaverMode.value;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!isCurrent()) return;
      await YomiruIllustrationCache.prefetchUrls(urls, isCurrent: isCurrent);
      if (!mounted || !isCurrent()) return;
      YomiruIllustrationCache.precache(context, urls,
          maxWidth: width, isCurrent: isCurrent);
    });
  }

  /// 将旧百分比/旧布局产生的锚点限制到当前正文，并把文本位置统一成
  /// Flutter 使用的 UTF-16 偏移。这样字体、窗口尺寸变化后仍能指向同一字。
  _ReadingAnchor _normalizeAnchor(_ReadingAnchor anchor) {
    if (_blocks.isEmpty) return const _ReadingAnchor(0, 0);
    final index = anchor.blockIndex.clamp(0, _blocks.length - 1);
    final block = _blocks[index];
    if (block.image != null) {
      return ReadingPosition.image(
        blockIndex: index,
        fraction: anchor.blockFraction.clamp(0.0, 1.0).toDouble(),
      );
    }
    final length = block.text.length;
    if (length == 0) return ReadingPosition.text(blockIndex: index, offset: 0);
    final offset = anchor.textOffset == null
        ? (length * anchor.blockFraction.clamp(0.0, 1.0)).round()
        : anchor.textOffset!.clamp(0, length);
    return ReadingPosition.text(blockIndex: index, offset: offset);
  }

  double _progressForAnchor(_ReadingAnchor anchor) {
    if (_blocks.isEmpty || _blockProgressOffsets.length != _blocks.length + 1) {
      return 0;
    }
    final index = anchor.blockIndex.clamp(0, _blocks.length - 1);
    final start = _blockProgressOffsets[index];
    final end = _blockProgressOffsets[index + 1];
    final block = _blocks[index];
    final fraction = anchor.textOffset == null || block.text.isEmpty
        ? anchor.blockFraction
        : anchor.textOffset!.clamp(0, block.text.length).toDouble() /
            block.text.length;
    final position =
        start + (end - start) * fraction.clamp(0.0, 1.0).toDouble();
    return (position / _blockProgressOffsets.last).clamp(0.0, 1.0);
  }

  _ReadingAnchor _anchorForProgress(double rawProgress) {
    if (_blocks.isEmpty || _blockProgressOffsets.length != _blocks.length + 1) {
      return const _ReadingAnchor(0, 0);
    }
    final progress = rawProgress.clamp(0.0, 1.0).toDouble();
    final target = _blockProgressOffsets.last * progress;
    var low = 0;
    var high = _blocks.length - 1;
    while (low < high) {
      final mid = (low + high) >> 1;
      if (_blockProgressOffsets[mid + 1] < target) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    final start = _blockProgressOffsets[low];
    final end = _blockProgressOffsets[low + 1];
    final fraction = end <= start ? 0.0 : (target - start) / (end - start);
    final block = _blocks[low];
    final normalizedFraction = fraction.clamp(0.0, 1.0).toDouble();
    if (block.image != null || block.text.isEmpty) {
      return _ReadingAnchor(low, normalizedFraction);
    }
    return ReadingPosition.text(
      blockIndex: low,
      offset: (block.text.length * normalizedFraction).round(),
    );
  }

  _ReadingAnchor? _captureScrollAnchor() {
    try {
      return _captureScrollAnchorUnsafe();
    } catch (_) {
      // 渲染树在滚动/切换模式的同一帧内可能正在拆装，位置采样失败
      // 不应把一个内部 RenderObject 异常升级成阅读器崩溃。
      return null;
    }
  }

  _ReadingAnchor? _captureScrollAnchorUnsafe() {
    final layout = _scrollLayoutIndex;
    if (_blocks.isEmpty ||
        layout == null ||
        layout.length != _blocks.length ||
        !_sc.hasClients) {
      return null;
    }
    if ((_sc.position.maxScrollExtent > 0 &&
            _sc.offset >= _sc.position.maxScrollExtent - 1) ||
        _sc.offset >= layout.scrollContentEnd - 1) {
      return _ReadingAnchor(_blocks.length - 1, 1);
    }
    final location = layout.locate(_sc.offset);
    final index = location.index.clamp(0, _blocks.length - 1);
    final block = _blocks[index];
    if (block.image != null) {
      final imageHeight = _scrollImageHeight(block, _scrollContentWidth());
      final imageOffset =
          (location.localOffset - 10).clamp(0.0, imageHeight).toDouble();
      return ReadingPosition.image(
        blockIndex: index,
        fraction: imageHeight <= 0 ? 0 : imageOffset / imageHeight,
      );
    }

    final textObject =
        _scrollTextKeys[index].currentContext?.findRenderObject();
    final textRender = textObject is RenderParagraph ? textObject : null;
    final localY = location.localOffset.clamp(
      0.0,
      textRender != null && textRender.attached && textRender.hasSize
          ? textRender.size.height
          : layout.itemExtents[index],
    );
    int offset;
    if (textRender != null && textRender.attached && textRender.hasSize) {
      offset = textRender.getPositionForOffset(Offset(0.5, localY)).offset;
    } else {
      final key = '$_scrollLayoutIndexKey|$index';
      if (_anchorPainterKey != key || _anchorPainter == null) {
        _clearAnchorPainter();
        _anchorPainter = _scrollTextPainter(index);
        _anchorPainterKey = key;
      }
      final painter = _anchorPainter!;
      offset = painter.getPositionForOffset(Offset(0.5, localY)).offset;
    }
    return ReadingPosition.text(
      blockIndex: index,
      offset: offset.clamp(0, block.text.length),
    );
  }

  _ReadingAnchor? _anchorForPage(int rawPageIndex) {
    if (_blocks.isEmpty || _pages.isEmpty) return null;
    final pageIndex = rawPageIndex.clamp(0, _pages.length - 1);
    final page = _pages[pageIndex];
    if (page.items.isNotEmpty) {
      final item = page.items.first;
      final blockIndex = item.blockIndex.clamp(0, _blocks.length - 1);
      if (item.image != null) {
        return ReadingPosition.imagePage(blockIndex: blockIndex);
      }
      final length = _blocks[blockIndex].text.length;
      return length <= 0
          ? _ReadingAnchor(blockIndex, 0)
          : ReadingPosition.text(
              blockIndex: blockIndex, offset: item.startOffset);
    }
    if (page.chapterEnd || pageIndex >= _pages.length - 1) {
      final last = _blocks.length - 1;
      return _blocks[last].image != null
          ? ReadingPosition.image(blockIndex: last, fraction: 1)
          : ReadingPosition.text(
              blockIndex: last, offset: _blocks[last].text.length);
    }
    for (var i = pageIndex - 1; i >= 0; i--) {
      final allItems = _pageAllItems(_pages[i]).toList(growable: false);
      if (allItems.isEmpty) continue;
      final item = allItems.last;
      final blockIndex = item.blockIndex.clamp(0, _blocks.length - 1);
      final length = _blocks[blockIndex].text.length;
      if (item.image != null) {
        return ReadingPosition.image(blockIndex: blockIndex, fraction: 1);
      }
      return length <= 0
          ? _ReadingAnchor(blockIndex, 1)
          : ReadingPosition.text(
              blockIndex: blockIndex, offset: item.endOffset);
    }
    return const _ReadingAnchor(0, 0);
  }

  int? _pageForAnchor(_ReadingAnchor anchor, [List<_Page>? source]) {
    final pages = source ?? _pages;
    if (_blocks.isEmpty || pages.isEmpty) return null;
    final blockIndex = anchor.blockIndex.clamp(0, _blocks.length - 1);
    final block = _blocks[blockIndex];
    final offset = anchor.textOffset == null
        ? (block.text.length * anchor.blockFraction.clamp(0.0, 1.0)).round()
        : anchor.textOffset!.clamp(0, block.text.length);
    int? nearestPage;
    for (var pageIndex = 0; pageIndex < pages.length; pageIndex++) {
      for (final item in _pageAllItems(pages[pageIndex])) {
        if (item.blockIndex < blockIndex) continue;
        nearestPage ??= pageIndex;
        if (item.blockIndex > blockIndex) return nearestPage;
        if (item.image != null ||
            (offset >= item.startOffset && offset < item.endOffset) ||
            (offset == block.text.length && item.endOffset == offset)) {
          return pageIndex;
        }
      }
    }
    return nearestPage ?? (pages.length - 1);
  }

  bool _anchorsClose(_ReadingAnchor first, _ReadingAnchor second) {
    final a = _normalizeAnchor(first);
    final b = _normalizeAnchor(second);
    if (a.blockIndex != b.blockIndex) return false;
    final block = _blocks[a.blockIndex];
    if (block.image != null) {
      return (a.blockFraction - b.blockFraction).abs() <= 0.01;
    }
    return ((a.textOffset ?? 0) - (b.textOffset ?? 0)).abs() <= 2;
  }

  Future<void> _restoreScrollAnchor(_ReadingAnchor anchor,
      {bool animate = false,
      bool retainAnchor = false,
      int? transitionId}) async {
    final targetAnchor = _snapAnchorToScrollLine(anchor);
    final targetProgress = _progressForAnchor(targetAnchor);
    final serial = ++_positionRestoreSerial;
    final generation = ++_scrollProgressGeneration;
    _restoringScrollAnchor = true;
    var confirmed = false;
    _ReadingAnchor? actual;
    double? pendingOffset;
    try {
      for (var attempt = 0; attempt < 6; attempt++) {
        if (!mounted ||
            _paged ||
            serial != _positionRestoreSerial ||
            generation != _scrollProgressGeneration) {
          return;
        }
        final layout = _scrollLayoutIndex;
        if (!_sc.hasClients ||
            layout == null ||
            layout.length != _blocks.length) {
          await WidgetsBinding.instance.endOfFrame;
          continue;
        }

        final exactOffset =
            pendingOffset ?? _scrollOffsetForAnchor(targetAnchor);
        pendingOffset = null;
        if (exactOffset == null) {
          await WidgetsBinding.instance.endOfFrame;
          continue;
        }
        final target = exactOffset
            .clamp(_sc.position.minScrollExtent, _sc.position.maxScrollExtent)
            .toDouble();
        if (animate && attempt == 0 && !AppMotion.isDisabled(context)) {
          await _sc.animateTo(
            target,
            duration: const Duration(milliseconds: 240),
            curve: Curves.easeOutCubic,
          );
        } else {
          _sc.jumpTo(target);
        }
        await WidgetsBinding.instance.endOfFrame;
        if (!mounted || serial != _positionRestoreSerial) return;

        actual = _captureScrollAnchor();
        if (actual == null) continue;
        if (_anchorsClose(actual, targetAnchor) ||
            (_progressForAnchor(actual) - targetProgress).abs() <= 0.0005) {
          confirmed = true;
          return;
        }

        // 理论上精确索引一次即可落位；系统字体的字形取整若产生亚像素
        // 差异，再根据实际字符进度作一次闭环校正。
        final correction = (targetProgress - _progressForAnchor(actual)) *
            layout.contentExtent;
        final corrected = (_sc.offset + correction)
            .clamp(_sc.position.minScrollExtent, _sc.position.maxScrollExtent)
            .toDouble();
        if ((corrected - _sc.offset).abs() < 0.5) break;
        pendingOffset = corrected;
      }
    } catch (_) {
      // 页面关闭或滚动手势接管时停止恢复，不向用户显示内部定位错误。
    } finally {
      if (mounted && serial == _positionRestoreSerial) {
        _restoringScrollAnchor = false;
        actual = _captureScrollAnchor() ?? actual;
        // 只有闭环验证通过后才提交目标锚点；失败时提交真实落点，UI、
        // 阅读记录和持久化位置始终来自同一份事实。
        final effectiveAnchor = confirmed && retainAnchor
            ? targetAnchor
            : (actual ??
                (confirmed
                    ? targetAnchor
                    : _positionController.value ?? targetAnchor));
        if (transitionId == null) {
          _publishPosition(effectiveAnchor);
        } else {
          _completePositionTransition(transitionId, effectiveAnchor);
        }
      } else if (mounted && transitionId != null) {
        _positionController.cancelTransition(transitionId);
      }
    }
  }

  @override
  void deactivate() {
    _readerInputActive = false;
    super.deactivate();
  }

  @override
  void activate() {
    super.activate();
    _readerInputActive = true;
  }

  @override
  void dispose() {
    _readerInputActive = false;
    LKClient.sessionRev.removeListener(_onAccountChanged);
    ReaderTtsPreferences.revision.removeListener(_onTtsPreferencesRevision);
    _exitConfirmationTimer?.cancel();
    readerRouteObserver.unsubscribe(this);
    FocusManager.instance.removeListener(_syncVolumeKeys);
    LKStore.enhancedContentStyleEnabled
        .removeListener(_onEnhancedContentStyleChanged);
    ReaderFontService.instance.activeFontFamily
        .removeListener(_onReaderFontChanged);
    _volumeKeys.dispose();
    // 让所有未完成的异步恢复回调失效，避免在 PositionController 已经
    // dispose 后仍然提交位置。
    _positionRestoreSerial++;
    _scrollProgressGeneration++;
    _readingReportTimer?.cancel();
    _ttsFollowResumeTimer?.cancel();
    _ttsFollowResumeTimer = null;
    if (!_finishingReadingSession) {
      LKReadingSession.shared.pause();
      unawaited(_reportReadingProgress(force: true));
    }
    WidgetsBinding.instance.removeObserver(this);
    _positionPersistTimer?.cancel();
    _userInteractionSettleTimer?.cancel();
    _savePos();
    _sc.dispose();
    _clearAnchorPainter();
    _pageController.dispose();
    _progressN.dispose();
    _positionController.dispose();
    final keepSpeaking = _speechSession != null && !_speechSession!.isStopped;
    if (keepSpeaking) {
      _handSpeechToBackground();
    } else if (!_speechHandedToBackground) {
      unawaited(_disposeSpeechSession());
      unawaited(_ttsPlatform.dispose());
    }
    activeReaderAudioHandler?.disposeTtsOwner(_ttsMediaOwnerKey);
    for (final (stream, listener) in _imageAspectListeners) {
      stream.removeListener(listener);
    }
    _imageAspectListeners.clear();
    _aspectListeningUrls.clear();
    _ttsController.removeListener(_onTtsChanged);
    _ttsController.dispose();
    _ttsUiRevision.dispose();
    _syncWakelock(false);
    _systemUi.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _resetExitConfirmation();
    }
    _readerForeground = state == AppLifecycleState.resumed;
    _refreshTtsSheet();
    _volumeKeys.sync(force: _readerForeground);
    switch (state) {
      case AppLifecycleState.resumed:
        _applyImmersive();
        if (_observedRoute?.isCurrent != false) {
          _syncWakelock(_keepOn);
          LKReadingSession.shared.resume();
          _startReadingReportTimer();
        }
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _syncBackgroundAdvancedChapterIfNeeded();
        });
      case AppLifecycleState.inactive:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        _syncWakelock(false);
        LKReadingSession.shared.pause();
        unawaited(_reportReadingProgress(force: true));
        if (state == AppLifecycleState.paused) {
          unawaited(_syncCloudHistory());
        }
      case AppLifecycleState.hidden:
        _syncWakelock(false);
        LKReadingSession.shared.pause();
        unawaited(_reportReadingProgress(force: true));
    }
  }

  void _startReadingReportTimer() {
    if (_readingReportTimer != null || !LKClient.shared.session.isLoggedIn) {
      assert(() {
        debugPrint(
            '[Yomiru reading] report timer not started: not logged in or already running');
        return true;
      }());
      return;
    }
    assert(() {
      debugPrint('[Yomiru reading] report timer started');
      return true;
    }());
    _readingReportTimer = Timer.periodic(const Duration(seconds: 60), (_) {
      unawaited(_reportReadingProgress());
    });
  }

  Future<void> _finishReadingSession() async {
    if (_finishingReadingSession) return;
    _finishingReadingSession = true;
    _readingReportTimer?.cancel();
    _ttsFollowResumeTimer?.cancel();
    _ttsFollowResumeTimer = null;
    _readingReportTimer = null;
    LKReadingSession.shared.pause();
    await _reportReadingProgress(force: true);
  }

  Future<void> _reportReadingProgress({bool force = false}) async {
    try {
      await ReadingProgressReporter.shared.flush(force: force);
    } catch (e) {
      // 阅读上报失败不打断阅读；下一次心跳或离开阅读器时重试。
      assert(() {
        debugPrint('[Yomiru reading] report failed: $e');
        return true;
      }());
    }
  }

  void _resetExitConfirmation() {
    _exitConfirmationTimer?.cancel();
    _exitConfirmationTimer = null;
    _exitPrompt?.close();
    _exitPrompt = null;
  }

  Future<void> _requestExit(Object? result) async {
    if (_isEditingIndicators) {
      setState(() {
        _isEditingIndicators = false;
        _indicatorPosition = _savedIndicatorPosition;
      });
      _applyImmersive();
      return;
    }
    if (_exitInFlight || ModalRoute.of(context)?.isCurrent != true) return;
    if (_loading || _loadError != null) {
      await _exitReader(result);
      return;
    }
    if (_exitConfirmationTimer?.isActive != true) {
      _exitPrompt = showLkSnackBar(
        context,
        '再按一次返回退出阅读',
        tone: LkNoticeTone.info,
        duration: _exitConfirmationDuration,
        margin: EdgeInsets.fromLTRB(16, 0, 16, _chrome ? 104 : 38),
      );
      _exitConfirmationTimer =
          Timer(_exitConfirmationDuration, _resetExitConfirmation);
      return;
    }
    await _exitReader(result);
  }

  Future<void> _syncCloudHistory({bool flushPending = false}) async {
    final uid = LKClient.shared.session.uid;
    if (!LKClient.shared.session.isLoggedIn || uid <= 0) return;
    if (_locked && !_unlocked) return;
    if (_detail == null) return;
    final bookId = widget.bookId;
    final volumeId = _effectiveVolumeId;
    final chapterId = widget.chapterId;
    final progress = (_progress * 100).round().clamp(0, 100);
    try {
      await LKApi.saveHistory(bookId, volumeId, chapterId, progress);
      if (flushPending) {
        await PendingHistorySyncStore.flush(uid, LKApi.saveHistory);
      }
    } catch (_) {
      await PendingHistorySyncStore.enqueue(
        uid: uid,
        bookId: bookId,
        volumeId: volumeId,
        chapterId: chapterId,
        progress: progress,
      );
    }
  }

  Future<void> _exitReader(Object? result) async {
    if (_exitInFlight || ModalRoute.of(context)?.isCurrent != true) return;
    _exitInFlight = true;
    _resetExitConfirmation();
    final route = ModalRoute.of(context);
    _savePos();
    unawaited(_syncCloudHistory());
    unawaited(_finishReadingSession());
    if (!mounted) return;
    if (route?.isCurrent == true) {
      Navigator.of(context).pop(result);
    } else {
      _exitInFlight = false;
    }
  }

  /// 保存与排版无关的正文进度，切换滚动/翻页模式仍指向同一段内容。
  void _savePos() {
    final anchor = _positionController.value;
    final frac = _progress;
    if (_positionRestored && anchor != null) {
      unawaited(ReaderPrefs.saveReadingProgress(widget.chapterId, frac, anchor));
    }
  }

  Future<void> _loadPrefs() async {
    final prefs = await ReaderPrefs.loadAll();
    final tradChanged =
        _traditional != prefs.traditional || _simplified != prefs.simplified;
    if (!mounted) return;
    setState(() {
      _fontSize = prefs.fontSize;
      _typography = prefs.typography;
      _customTextColorValue = prefs.textColor;
      if (prefs.bgPreset >= 0) {
        _bg = prefs.bgPreset;
        _bgChosen = true;
        // 选过具体预设的老用户保持固定;新用户默认跟随系统
        _bgFollowSystem = prefs.bgFollowSystem;
      }
      _keepOn = prefs.keepScreenOn;
      _hideBar = prefs.hideStatusBar;
      _tapTurn = prefs.tapTurnPage;
      _volumeTurn = ReaderVolumeKeys.supported && prefs.volumeTurnPage;
      _indicators = prefs.showIndicators;
      _indicatorPosition = prefs.indicatorPosition;
      _traditional = prefs.traditional;
      _simplified = prefs.simplified;
      _paged = prefs.pagedMode;
    });
    // 偏好到达后,若章节已加载且简繁状态有变化,则本地重解析
    if (tradChanged && _detail != null) {
      await _reparseCurrentDetail();
    }
    _syncWakelock(_keepOn);
    _applyImmersive();
  }

  void _applyTypography(ReaderTypography t,
      {bool persist = true, double? fontSize}) {
    final changed =
        _typography != t || (fontSize != null && fontSize != _fontSize);
    if (!changed) {
      if (persist) {
        ReaderPrefs.saveTypography(t);
        if (fontSize != null) ReaderPrefs.setFontSize(fontSize);
      }
      return;
    }
    final transitionId = _positionController.beginTransition();
    final anchor = _paged
        ? (_pendingPagedAnchor ??
            _positionController.value ??
            _anchorForProgress(_progress))
        : (_restoringScrollAnchor ? _logicalAnchor : _captureScrollAnchor()) ??
            _logicalAnchor ??
            _anchorForProgress(_progress);
    _positionRestoreSerial++;
    _scrollProgressGeneration++;
    _publishPosition(anchor,
        transitionId: transitionId, persist: false, syncUi: false);

    final oldIndent = _typography.firstLineIndentChars;
    final willReparse = oldIndent != t.firstLineIndentChars && _detail != null;

    setState(() {
      _typography = t;
      if (fontSize != null) _fontSize = fontSize;
      _pendingPagedAnchor = _paged ? anchor : null;
      _pendingPositionTransitionId = _paged ? transitionId : null;
      _restoringPagedProgress = _paged;
      if (!willReparse) {
        _pageLayouts.clear();
        _scrollLayouts.clear();
        _scrollLayoutIndexKey = '';
        _scrollLayoutIndex = null;
        _pagedKey = null;
      }
    });

    if (persist) {
      ReaderPrefs.saveTypography(t);
      if (fontSize != null) ReaderPrefs.setFontSize(fontSize);
    }

    if (willReparse) {
      _parsedDetail = null;
      _parsedBlocks = null;
      _parsedIndent = null;
      unawaited(
          _reparseCurrentDetail(anchor: anchor, transitionId: transitionId));
      return;
    }

    if (_paged) {
      _pendingPagedAnchor = anchor;
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (_positionController.transitionId != transitionId) return;
        unawaited(_restoreScrollAnchor(anchor,
            retainAnchor: true, transitionId: transitionId));
      });
    }
  }

  Future<void> _reparseCurrentDetail(
      {_ReadingAnchor? anchor, int? transitionId}) async {
    final detail = _detail;
    if (detail == null) return;
    anchor ??=
        _paged ? _logicalAnchor : (_captureScrollAnchor() ?? _logicalAnchor);
    final blocks = await _parseBlocks(detail);
    if (!mounted || _detail?.hasSameContent(detail) != true) return;
    if (transitionId != null &&
        _positionController.transitionId != transitionId) {
      return;
    }
    final target = anchor;
    setState(() {
      _applyBlocks(blocks);
      if (_paged && target != null) {
        _builtPagedKey = null;
        _pagedKey = null;
        _pendingPagedAnchor = target;
        _pendingPositionTransitionId = transitionId;
        _restoringPagedProgress = true;
      }
    });
    if (!_paged && target != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            !_paged &&
            (transitionId == null ||
                _positionController.transitionId == transitionId)) {
          unawaited(_restoreScrollAnchor(_normalizeAnchor(target),
              retainAnchor: true, transitionId: transitionId));
        }
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final size = MediaQuery.sizeOf(context);
    final scale = MediaQuery.textScalerOf(context).scale(16);
    final changed = _lastViewport != null &&
        (_lastViewport != size || _lastTextScale != scale);
    _lastViewport = size;
    _lastTextScale = scale;
    if (changed &&
        !_loading &&
        _loadError == null &&
        _positionRestored &&
        _blocks.isNotEmpty) {
      final anchor = _logicalAnchor ?? _anchorForProgress(_progress);
      final transition = _positionController.beginTransition();
      _positionRestoreSerial++;
      _scrollProgressGeneration++;
      if (_paged) {
        _builtPagedKey = null;
        _pagedKey = null;
        _pendingPagedAnchor = anchor;
        _pendingPositionTransitionId = transition;
        _restoringPagedProgress = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted ||
              !_paged ||
              _positionController.transitionId != transition) {
            return;
          }
          // If no pagination rebuild claimed the transition, release the lock so
          // ReadingPositionController cannot remain stuck mid-transition.
          if (_pendingPositionTransitionId == transition &&
              _restoringPagedProgress &&
              _builtPagedKey == _pagedKey) {
            _pendingPositionTransitionId = null;
            _pendingPagedAnchor = null;
            _restoringPagedProgress = false;
            _completePositionTransition(transition, anchor);
          }
        });
      } else {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted &&
              !_paged &&
              _positionController.transitionId == transition) {
            unawaited(_restoreScrollAnchor(anchor,
                retainAnchor: true, transitionId: transition));
          }
        });
      }
    }
    final route = ModalRoute.of(context);
    if (_observedRoute != route) {
      readerRouteObserver.unsubscribe(this);
      _observedRoute = route;
      if (route != null) readerRouteObserver.subscribe(this, route);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncVolumeKeys();
    });
    if (!_bgChosen) {
      _bg = Theme.of(context).brightness == Brightness.dark ? 2 : 0;
    }
  }

  void _applyImmersive() {
    // 开启“隐藏系统状态栏”时：
    // 阅读状态（_chrome == false）隐藏系统状态栏；
    // 唤起控制栏/设置菜单（_chrome == true）时显示系统状态栏，同时正文排版保持无状态栏全屏布局不变。
    _systemUi.apply(_hideBar && !_chrome);
  }

  void _syncVolumeKeys() => _volumeKeys.sync();
  @override
  void didPush() => _syncVolumeKeys();
  @override
  void didPushNext() {
    _resetExitConfirmation();
    _syncWakelock(false);
    _syncVolumeKeys();
    LKReadingSession.shared.pause();
    unawaited(_reportReadingProgress(force: true));
  }

  @override
  void didPopNext() {
    _resetExitConfirmation();
    _syncWakelock(_keepOn);
    _syncVolumeKeys();
    _applyImmersive();
    if (_readerForeground) {
      LKReadingSession.shared.resume();
      _startReadingReportTimer();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncBackgroundAdvancedChapterIfNeeded();
    });
  }

  @override
  void didPop() => _syncVolumeKeys();

  Future<void> _turnByVolume(bool forward) async {
    if (_volumeTurnBusy || !_volumeKeys.isEligible()) return;
    _volumeTurnBusy = true;
    if (_chrome) {
      setState(() => _chrome = false);
      _applyImmersive();
    }
    try {
      if (_paged
          ? (forward ? _pageIndex >= _pages.length - 1 : _pageIndex <= 0)
          : (_sc.hasClients &&
              (forward
                  ? _sc.offset >= _sc.position.maxScrollExtent - 1
                  : _sc.offset <= 1))) {
        final id = forward ? _nextId : _prevId;
        if (id != null && !_chapterSwitching) {
          await _open(id, (forward ? _nextTitle : _prevTitle) ?? '',
              volumeId: forward ? _nextVolumeId : _prevVolumeId);
        }
      } else {
        if (forward) {
          await _pageDown();
        } else {
          await _pageUp();
        }
      }
    } finally {
      _volumeTurnBusy = false;
    }
  }

  /// UID 0 is the anonymous/public cache scope. A logged-in session without a
  /// valid UID must not fall back to that shared scope.
  int? get _readerCacheOwnerUid {
    final session = LKClient.shared.session;
    if (!session.isLoggedIn) return 0;
    return session.uid > 0 ? session.uid : null;
  }

  // ==================== 加载与解析 ====================

  Future<void> _load() async {
    if (_detail == null) {
      _positionRestored = false;
      _positionPersistTimer?.cancel();
    }
    final loadSerial = ++_loadSerial;
    unawaited(_disposeSpeechSession());
    if (_ttsController.status == TtsPlaybackStatus.playing ||
        _ttsController.status == TtsPlaybackStatus.paused) {
      unawaited(_ttsController.stop());
    }
    _ttsContentRevision++;
    scheduleMicrotask(_refreshTtsSheet);
    setState(() {
      _loading = true;
      _loadError = null;
      _accessRestricted = false;
      _cachedRefreshFailed = false;
      _pendingRefreshDetail = null;
    });
    final cacheOwnerUid = _readerCacheOwnerUid;
    final cacheGeneration = ReaderContentCache.generation;
    // 阅读位置和正文缓存互不依赖，并行读取可以缩短命中缓存时的首屏等待。
    final localStateFuture = Future.wait<Object?>([
      ReaderPrefs.readPosition(widget.chapterId),
      ReaderPrefs.readPosFrac(widget.chapterId),
      cacheOwnerUid == null
          ? Future<LKChapterDetail?>.value(null)
          : ReaderContentCache.read(widget.bookId, widget.chapterId,
              ownerUid: cacheOwnerUid),
    ]);
    // Preferences and local content are read concurrently, but parsing waits
    // for the selected script mode so a cached chapter is rendered only once.
    await _prefsReady;
    final localState = await localStateFuture;
    final savedPosition = localState[0] as ReadingPosition?;
    final savedFrac = localState[1] as double;
    final restore = (savedFrac > 0.02 && savedFrac < 0.98) ? savedFrac : 0.0;
    final effectiveSavedPosition =
        (widget.autoStartTts || savedFrac >= 0.98) ? null : savedPosition;
    final effectiveRestore = widget.autoStartTts ? 0.0 : restore;

    // 先展示本机已经读过的正文,避免每次打开都等待网络。
    final cached = localState[2] as LKChapterDetail?;
    if (!mounted || loadSerial != _loadSerial) return;
    if (_readerCacheOwnerUid != cacheOwnerUid ||
        ReaderContentCache.generation != cacheGeneration) {
      unawaited(_load());
      return;
    }
    if (cached != null) {
      await _renderDetail(cached,
          restore: effectiveRestore,
          restorePosition: true,
          savedPosition: _backgroundListeningAnchor() ?? effectiveSavedPosition);
      if (!mounted || loadSerial != _loadSerial) return;
      if (_readerCacheOwnerUid != cacheOwnerUid ||
          ReaderContentCache.generation != cacheGeneration) {
        unawaited(_load());
        return;
      }
      setState(() => _loading = false);
      _resolveAdjacentOrPrefetch();
      _reclaimBackgroundSpeechIfNeeded();
      _startAutoTtsIfNeeded();

      // 缓存只负责快速展示,仍在后台向服务端刷新,防止正文过期。
      unawaited(_refreshFromNetwork(effectiveRestore,
          cacheOwnerUid: cacheOwnerUid,
          cacheGeneration: cacheGeneration,
          savedPosition: effectiveSavedPosition));
      return;
    }

    // 没有缓存时保持原来的在线加载流程。
    await _refreshFromNetwork(effectiveRestore,
        initialLoad: true,
        cacheOwnerUid: cacheOwnerUid,
        cacheGeneration: cacheGeneration,
        savedPosition: effectiveSavedPosition);
  }

  Future<void> _refreshFromNetwork(double restore,
      {bool initialLoad = false,
      required int? cacheOwnerUid,
      required int cacheGeneration,
      ReadingPosition? savedPosition}) async {
    final serial = _loadSerial;
    final accountRevision = LKClient.sessionRev.value;
    try {
      final d = await LKApi.chapterDetail(widget.bookId, widget.chapterId);
      if (!mounted ||
          serial != _loadSerial ||
          accountRevision != LKClient.sessionRev.value) {
        return;
      }
      if (_readerCacheOwnerUid != cacheOwnerUid ||
          ReaderContentCache.generation != cacheGeneration) {
        unawaited(_load());
        return;
      }
      final old = _detail;
      // 权限回收校验：缓存曾可读但服务端已转为锁定未解锁时，立即删除失效缓存并更新锁定态。
      if (!initialLoad &&
          old != null &&
          (!old.locked || old.unlocked) &&
          d.locked &&
          !d.unlocked &&
          cacheOwnerUid != null) {
        unawaited(ReaderContentCache.delete(widget.bookId, widget.chapterId,
            ownerUid: cacheOwnerUid));
      }
      if (!initialLoad && old != null && _isSemanticallySameDetail(old, d)) {
        // 正文没有实质变化时只刷新锁定状态、标题和前后章信息,避免重排版。
        _updateDetailState(d);
        setState(() => _loading = false);
        if (cacheOwnerUid != null) {
          unawaited(ReaderContentCache.write(widget.bookId, d,
              ownerUid: cacheOwnerUid, expectedGeneration: cacheGeneration));
        }
        if (d.locked && !d.unlocked) _refreshCoins();
        unawaited(_syncCloudHistory(flushPending: true));
        _resolveAdjacentOrPrefetch();
        return;
      }
      if (!initialLoad && _isUserInteracting && old != null) {
        _pendingRefreshDetail = d;
        _pendingRefreshSerial = serial;
        _pendingRefreshCacheOwnerUid = cacheOwnerUid;
        _pendingRefreshCacheGeneration = cacheGeneration;
        if (cacheOwnerUid != null) {
          unawaited(ReaderContentCache.write(widget.bookId, d,
              ownerUid: cacheOwnerUid, expectedGeneration: cacheGeneration));
        }
        return;
      }
      await _applyRefreshedDetail(
        d,
        initialLoad: initialLoad,
        restore: restore,
        savedPosition: savedPosition,
        serial: serial,
        cacheOwnerUid: cacheOwnerUid,
        cacheGeneration: cacheGeneration,
      );
    } catch (e) {
      // 有缓存时网络失败不覆盖正文;只有首次加载失败或服务端明确回收访问权限时才显示错误并清除失效缓存。
      if (!mounted ||
          serial != _loadSerial ||
          accountRevision != LKClient.sessionRev.value ||
          _readerCacheOwnerUid != cacheOwnerUid) {
        return;
      }
      if (!initialLoad && e is LKException && e.accessRestricted) {
        if (cacheOwnerUid != null) {
          unawaited(ReaderContentCache.delete(widget.bookId, widget.chapterId,
              ownerUid: cacheOwnerUid));
        }
        if (mounted) {
          setState(() {
            _loadError = e.message;
            _accessRestricted = true;
            _applyBlocks(const []);
            _loading = false;
          });
        }
        return;
      }
      if (!initialLoad && mounted) setState(() => _cachedRefreshFailed = true);
      if (initialLoad && mounted) {
        setState(() {
          _loadError = e is LKException ? e.message : '正文加载失败，请检查网络后重试。';
          _accessRestricted = e is LKException && e.accessRestricted;
          _applyBlocks(const []);
          _loading = false;
        });
      }
    }
  }

  Future<void> _applyRefreshedDetail(
    LKChapterDetail d, {
    required bool initialLoad,
    required double restore,
    required ReadingPosition? savedPosition,
    required int serial,
    required int? cacheOwnerUid,
    required int cacheGeneration,
  }) async {
    final accountRevision = LKClient.sessionRev.value;
    final old = _detail;
    final activeSpeechBlock = _speechSession?.currentSegment?.blockIndex ??
        _ttsController.currentSegment?.blockIndex;
    final shouldResumeSpeech = !initialLoad &&
        (_speechStarting ||
            (_speechSession != null &&
                !_speechSession!.isStopped &&
                !_speechSession!.isPaused) ||
            (_speechSession == null &&
                _ttsController.status == TtsPlaybackStatus.playing));
    if (old == null || !_isSemanticallySameDetail(old, d)) {
      // 首次在线加载恢复上次进度;缓存刷新时不打断用户当前阅读位置。
      await _renderDetail(d,
          restore: restore,
          restorePosition: initialLoad && old == null,
          savedPosition:
              (initialLoad && old == null ? _backgroundListeningAnchor() : null) ??
                  savedPosition);
    } else {
      // 正文没有变化时只刷新锁定状态、标题和前后章信息,避免重排版。
      _updateDetailState(d);
    }
    if (!mounted ||
        serial != _loadSerial ||
        accountRevision != LKClient.sessionRev.value ||
        _readerCacheOwnerUid != cacheOwnerUid) {
      return;
    }
    setState(() => _loading = false);
    if (shouldResumeSpeech &&
        !_speechStarting &&
        _speechSession == null &&
        _ttsController.status != TtsPlaybackStatus.playing &&
        _blocks.isNotEmpty) {
      final resumeBlock = activeSpeechBlock != null
          ? activeSpeechBlock.clamp(0, _blocks.length - 1)
          : 0;
      unawaited(_startSpeechSession(startBlock: resumeBlock));
    }
    if (initialLoad) {
      _reclaimBackgroundSpeechIfNeeded();
      _startAutoTtsIfNeeded();
    }

    // 只缓存公开正文或当前账号已解锁的付费正文。
    if (cacheOwnerUid != null) {
      unawaited(ReaderContentCache.write(widget.bookId, d,
          ownerUid: cacheOwnerUid, expectedGeneration: cacheGeneration));
    }
    if (d.locked && !d.unlocked) _refreshCoins();
    unawaited(_syncCloudHistory(flushPending: true));
    _resolveAdjacentOrPrefetch();
  }

  static final RegExp _cdnUrlPattern = RegExp(
      r'''https://api\.lightnovel\.fun/upload-files/images/\d{6}/[a-fA-F0-9]{24,64}\.(?:jpe?g|png|webp|gif|avif)\?[^"'\s<>]+''');
  static final RegExp _multiWsPattern = RegExp(r'\s+');

  bool _isSemanticallySameDetail(LKChapterDetail a, LKChapterDetail b) {
    if (a.locked != b.locked || a.unlocked != b.unlocked) return false;
    if (a.hasSameContent(b)) return true;
    String normText(String s) => s.trim().replaceAll(_multiWsPattern, ' ');
    String normHtml(String? s) {
      if (s == null) return '';
      return s
          .replaceAllMapped(
              _cdnUrlPattern, (m) => illustrationCacheKey(m.group(0)!))
          .trim()
          .replaceAll(_multiWsPattern, ' ');
    }

    return normText(a.bodyText) == normText(b.bodyText) &&
        normHtml(a.bodyHtml) == normHtml(b.bodyHtml);
  }

  void _markUserInteractingStart() {
    _userInteractionSettleTimer?.cancel();
    _userInteractionSettleTimer = null;
    _isUserInteracting = true;
  }

  void _scheduleUserInteractingEnd() {
    _userInteractionSettleTimer?.cancel();
    _userInteractionSettleTimer = Timer(const Duration(milliseconds: 250), () {
      _isUserInteracting = false;
      final pending = _pendingRefreshDetail;
      if (pending == null || !mounted) return;
      final serial = _pendingRefreshSerial;
      final ownerUid = _pendingRefreshCacheOwnerUid;
      final gen = _pendingRefreshCacheGeneration;
      _pendingRefreshDetail = null;
      if (serial != _loadSerial ||
          _readerCacheOwnerUid != ownerUid ||
          ReaderContentCache.generation != gen) {
        return;
      }
      unawaited(_applyRefreshedDetail(
        pending,
        initialLoad: false,
        restore: 0,
        savedPosition: null,
        serial: serial,
        cacheOwnerUid: ownerUid,
        cacheGeneration: gen,
      ));
    });
  }

  Future<void> _renderDetail(LKChapterDetail d,
      {required double restore,
      required bool restorePosition,
      ReadingPosition? savedPosition}) async {
    final accountRevision = LKClient.sessionRev.value;
    final serial = _loadSerial;
    final blocks = await _parseBlocks(d);
    if (!mounted ||
        serial != _loadSerial ||
        accountRevision != LKClient.sessionRev.value) {
      return;
    }
    final existingAnchor = restorePosition
        ? null
        : (_paged
            ? _logicalAnchor
            : (_captureScrollAnchor() ?? _logicalAnchor));
    final remappedAnchor = (existingAnchor != null && _blocks.isNotEmpty)
        ? _remapAnchorAfterRefresh(existingAnchor, _blocks, blocks)
        : existingAnchor;
    final transitionId = _positionController.transitioning
        ? _positionController.transitionId
        : null;
    _updateDetailState(d, blocks: blocks);
    if (LKClient.shared.session.isLoggedIn && (!d.locked || d.unlocked)) {
      LKReadingSession.shared.begin(
        bookId: widget.bookId,
        volumeId: d.volumeId > 0 ? d.volumeId : widget.volumeId,
        chapterId: widget.chapterId,
        accountId: LKClient.shared.session.uid,
        accountRevision: LKClient.sessionRev.value,
      );
      assert(() {
        debugPrint(
            '[Yomiru reading] session started: book=${widget.bookId} chapter=${widget.chapterId}');
        return true;
      }());
      _startReadingReportTimer();
    }
    if (restorePosition || remappedAnchor != null) {
      final anchor = _normalizeAnchor(
          remappedAnchor ?? savedPosition ?? _anchorForProgress(restore));
      final accepted =
          _publishPosition(anchor, transitionId: transitionId, persist: false);
      if (accepted && restorePosition) _positionRestored = true;
      // 保存值对应正文逻辑位置，不直接换算尚未稳定的滚动总高度。
      if (_paged) {
        _pendingPagedAnchor = anchor;
        _pendingPositionTransitionId = transitionId;
        _restoringPagedProgress = true;
      } else if (_progress > 0 || transitionId != null) {
        unawaited(_restoreScrollAnchor(anchor,
            retainAnchor: true, transitionId: transitionId));
      }
    }
  }

  _ReadingAnchor _remapAnchorAfterRefresh(
    _ReadingAnchor oldAnchor,
    List<_BodyBlock> oldBlocks,
    List<_BodyBlock> newBlocks,
  ) {
    if (oldBlocks.isEmpty || newBlocks.isEmpty) return oldAnchor;
    final oldIdx = oldAnchor.blockIndex.clamp(0, oldBlocks.length - 1);
    final oldBlock = oldBlocks[oldIdx];
    final minIdx = (oldIdx - 5).clamp(0, newBlocks.length - 1);
    final maxIdx = (oldIdx + 5).clamp(0, newBlocks.length - 1);
    final candidateOrder = <int>[];
    for (var d = 0; d <= 5; d++) {
      if (oldIdx + d <= maxIdx) candidateOrder.add(oldIdx + d);
      if (d > 0 && oldIdx - d >= minIdx) candidateOrder.add(oldIdx - d);
    }

    if (oldBlock.image != null) {
      final targetKey = illustrationCacheKey(oldBlock.image!);
      for (final idx in candidateOrder) {
        final cand = newBlocks[idx].image;
        if (cand != null && illustrationCacheKey(cand) == targetKey) {
          return ReadingPosition.image(
            blockIndex: idx,
            fraction: oldAnchor.blockFraction,
          );
        }
      }
      return oldAnchor;
    }

    final oldNorm = oldBlock.text.trim();
    if (oldNorm.isEmpty) return oldAnchor;
    for (final idx in candidateOrder) {
      if (newBlocks[idx].image != null) continue;
      if (newBlocks[idx].text.trim() == oldNorm) {
        return ReadingPosition.text(
          blockIndex: idx,
          offset: (oldAnchor.textOffset ?? 0).clamp(0, newBlocks[idx].text.length),
        );
      }
    }
    final probe =
        oldNorm.length > 24 ? oldNorm.substring(oldNorm.length - 24) : oldNorm;
    if (probe.length >= 6) {
      for (final idx in candidateOrder) {
        if (newBlocks[idx].image != null) continue;
        if (newBlocks[idx].text.contains(probe)) {
          return ReadingPosition.text(
            blockIndex: idx,
            offset: (oldAnchor.textOffset ?? 0)
                .clamp(0, newBlocks[idx].text.length),
          );
        }
      }
    }
    return oldAnchor;
  }

  void _updateDetailState(LKChapterDetail d, {List<_BodyBlock>? blocks}) {
    final wasLockedBody = _locked && !_unlocked;
    final isLockedBody = d.locked && !d.unlocked;
    if (_detail != null && wasLockedBody != isLockedBody) {
      _ttsContentRevision++;
      unawaited(_disposeSpeechSession());
      if (_ttsController.status == TtsPlaybackStatus.playing ||
          _ttsController.status == TtsPlaybackStatus.paused) {
        unawaited(_ttsController.stop());
      }
      scheduleMicrotask(_refreshTtsSheet);
    }
    _detail = d;
    if (!mounted) return;
    setState(() {
      _title = d.title.isEmpty ? _title : d.title;
      if (blocks != null) _applyBlocks(blocks);
      _locked = d.locked;
      _unlocked = d.unlocked;
      _coinPrice = d.coinPrice;
      _effectiveVolumeId = d.volumeId > 0 ? d.volumeId : widget.volumeId;
      _prevId = d.prevChapterId;
      _prevTitle = d.prevTitle;
      _prevVolumeId = d.prevVolumeId;
      _nextId = d.nextChapterId;
      _nextTitle = d.nextTitle;
      _nextVolumeId = d.nextVolumeId;
    });
  }

  void _resolveAdjacentOrPrefetch() {
    if (_prevId == null || _nextId == null) {
      if (_adjacentResolutionFuture != null) return;
      final task = _resolveAdjacent();
      _adjacentResolutionFuture = task;
      unawaited(task.whenComplete(() {
        if (identical(_adjacentResolutionFuture, task)) {
          _adjacentResolutionFuture = null;
        }
        if (mounted) {
          unawaited(_prefetchAdjacentChapters());
          unawaited(_warmCatalogContext());
        }
      }));
    } else {
      unawaited(_prefetchAdjacentChapters());
      unawaited(_warmCatalogContext());
    }
  }

  /// 串行预取后续最多 5 章正文（省流量模式最多 1 章）及上一章，并在非省流模式下预热下一章插画。
  Future<void> _prefetchAdjacentChapters() async {
    final cacheOwnerUid = _readerCacheOwnerUid;
    if (cacheOwnerUid == null) return;
    final cacheGeneration = ReaderContentCache.generation;
    bool validContext() =>
        mounted &&
        _readerCacheOwnerUid == cacheOwnerUid &&
        ReaderContentCache.generation == cacheGeneration;

    final maxForward = LKStore.dataSaverMode.value ? 1 : 5;
    final seen = <int>{widget.chapterId};
    int? cursorId = _nextId;
    for (var step = 0; step < maxForward && cursorId != null; step++) {
      if (!validContext()) return;
      final currentId = cursorId;
      if (!seen.add(currentId)) break;
      final detail = await _prefetchChapter(currentId);
      if (!validContext()) return;
      if (step == 0 && detail != null && !LKStore.dataSaverMode.value) {
        unawaited(_warmNextChapterIllustrations(detail));
      }
      cursorId = detail?.nextChapterId;
    }
    final prevId = _prevId;
    if (prevId != null && seen.add(prevId) && validContext()) {
      await _prefetchChapter(prevId);
    }
  }

  static final RegExp _imgSrcAttrRe = RegExp(
      r'''<img\b[^>]*\bsrc\s*=\s*["']([^"']+)["']''',
      caseSensitive: false);

  Future<void> _warmNextChapterIllustrations(LKChapterDetail detail) async {
    if (!mounted ||
        LKStore.dataSaverMode.value ||
        (detail.locked && !detail.unlocked)) {
      return;
    }
    final html = detail.bodyHtml;
    if (html == null || html.isEmpty) return;
    final urls = <String>[];
    for (final m in _imgSrcAttrRe.allMatches(html)) {
      final raw = (m.group(1) ?? '').trim();
      final uri = Uri.tryParse(raw);
      if (uri != null &&
          (uri.scheme == 'https' || uri.scheme == 'http') &&
          uri.host.isNotEmpty) {
        urls.add(raw);
        if (urls.length >= 2) break;
      }
    }
    if (urls.isEmpty) return;
    final cacheGeneration = YomiruIllustrationCache.generation;
    await YomiruIllustrationCache.prefetchUrls(
      urls,
      isCurrent: () =>
          mounted &&
          YomiruIllustrationCache.generation == cacheGeneration &&
          !LKStore.dataSaverMode.value,
    );
  }

  Future<LKChapterDetail?> _prefetchChapter(int chapterId) async {
    if (!_prefetchingChapterIds.add(chapterId)) return null;
    try {
      final cacheOwnerUid = _readerCacheOwnerUid;
      if (cacheOwnerUid == null) return null;
      final cacheGeneration = ReaderContentCache.generation;
      final existing = await ReaderContentCache.read(widget.bookId, chapterId,
          ownerUid: cacheOwnerUid);
      if (existing != null) {
        return existing;
      }
      final d = await LKApi.chapterDetail(widget.bookId, chapterId);
      if (!mounted ||
          _readerCacheOwnerUid != cacheOwnerUid ||
          ReaderContentCache.generation != cacheGeneration) {
        return null;
      }
      await ReaderContentCache.write(widget.bookId, d,
          ownerUid: cacheOwnerUid, expectedGeneration: cacheGeneration);
      return d;
    } catch (_) {
      // 预取失败不影响当前章节阅读。
      return null;
    } finally {
      _prefetchingChapterIds.remove(chapterId);
    }
  }

  /// Warm the exact catalog page used by the current chapter. The catalog
  /// sheet then reuses LKApi's in-flight/persistent response cache on first open.
  Future<void> _warmCatalogContext() {
    final existing = _catalogWarmFuture;
    if (existing != null) return existing;
    final task = () async {
      try {
        final detail = _detail;
        if (detail == null || _effectiveVolumeId <= 0) return;
        final page = detail.chapterNo > 0
            ? catalogPageForChapter(
                chapterNo: detail.chapterNo,
                // 章节序号足以定位服务端分页，不必为取得卷总数先拉完整目录。
                total: 0,
                pageSize: 50,
              )
            : 1;
        await _chapterPageAt(_effectiveVolumeId, page);
      } catch (_) {
        // Catalog warming is opportunistic and never blocks the reader.
      }
    }();
    _catalogWarmFuture = task;
    return task.whenComplete(() {
      if (identical(_catalogWarmFuture, task)) _catalogWarmFuture = null;
    });
  }

  /// 按正文锚点恢复滚动位置，不依赖仍会变化的懒加载总高度。
  /// 拉取轻币余额(失败静默,余额显示保持未知)
  Future<void> _refreshCoins() async {
    try {
      final c = await LKApi.myCoins();
      if (mounted && _locked && !_unlocked) setState(() => _coins = c);
    } catch (_) {}
  }

  Future<LKChapterPage> _chapterPageAt(int volumeId, int page) async {
    final normalizedPage = page < 1 ? 1 : page;
    final key = '$volumeId:$normalizedPage';
    final cached = _chapterPageCache[key];
    if (cached != null) return cached;
    final existing = _chapterPageFutures[key];
    if (existing != null) return existing;
    final future = LKApi.chapterPage(widget.bookId, volumeId, normalizedPage);
    _chapterPageFutures[key] = future;
    try {
      final result = await future;
      _chapterPageCache[key] = result;
      return result;
    } finally {
      if (identical(_chapterPageFutures[key], future)) {
        _chapterPageFutures.remove(key);
      }
    }
  }

  /// 拉取全书全部卷
  Future<List<LKVolume>> _allVolumes() async {
    final cached = _volumesCache;
    if (cached != null) return cached;
    final existing = _volumesFuture;
    if (existing != null) return existing;
    final future = LKApi.allVolumes(widget.bookId);
    _volumesFuture = future;
    try {
      final volumes = await future;
      _volumesCache = volumes;
      return volumes;
    } finally {
      if (identical(_volumesFuture, future)) _volumesFuture = null;
    }
  }

  void _usePreviousChapter(LKChapter chapter, int volumeId) {
    _prevId = chapter.chapterId;
    _prevTitle = chapter.title;
    _prevVolumeId = volumeId;
  }

  void _useNextChapter(LKChapter chapter, int volumeId) {
    _nextId = chapter.chapterId;
    _nextTitle = chapter.title;
    _nextVolumeId = volumeId;
  }

  Future<LKChapter?> _firstChapter(LKVolume volume) async {
    final page = await _chapterPageAt(volume.volumeId, 1);
    return page.items.isEmpty ? null : page.items.first;
  }

  Future<LKChapter?> _lastChapter(LKVolume volume) async {
    final pageCount = catalogPageCount(volume.chapterCount, 50);
    final page =
        await _chapterPageAt(volume.volumeId, pageCount > 0 ? pageCount : 1);
    return page.items.isEmpty ? null : page.items.last;
  }

  /// 服务端缺少 navigation 时，只请求当前章节附近的分页来补齐前后章。
  /// 即使单卷包含上千章，也不会为了两个相邻章节下载完整目录。
  Future<void> _resolveAdjacent() async {
    final serial = _loadSerial;
    try {
      final detail = _detail;
      final chapterNo = detail?.chapterNo ?? 0;
      if (chapterNo <= 0) return;
      final volumes = await _allVolumes();
      if (!mounted || serial != _loadSerial) return;
      final volumeIndex =
          volumes.indexWhere((v) => v.volumeId == _effectiveVolumeId);
      if (volumeIndex < 0) return;
      final volume = volumes[volumeIndex];
      final sourcePage = catalogPageForChapter(
        chapterNo: chapterNo,
        total: volume.chapterCount,
        pageSize: 50,
      );
      final page = await _chapterPageAt(volume.volumeId, sourcePage);
      if (!mounted || serial != _loadSerial) return;
      final chapterIndex =
          page.items.indexWhere((c) => c.chapterId == widget.chapterId);
      if (chapterIndex < 0) return;

      Future<void> resolvePrev() async {
        if (_prevId != null) return;
        if (chapterIndex > 0) {
          _usePreviousChapter(page.items[chapterIndex - 1], volume.volumeId);
        } else if (sourcePage > 1) {
          final previousPage =
              await _chapterPageAt(volume.volumeId, sourcePage - 1);
          if (!mounted || serial != _loadSerial) return;
          if (previousPage.items.isNotEmpty) {
            _usePreviousChapter(previousPage.items.last, volume.volumeId);
          }
        } else if (volumeIndex > 0) {
          final previous = await _lastChapter(volumes[volumeIndex - 1]);
          if (!mounted || serial != _loadSerial) return;
          if (previous != null) {
            _usePreviousChapter(previous, volumes[volumeIndex - 1].volumeId);
          }
        }
      }

      Future<void> resolveNext() async {
        if (_nextId != null) return;
        if (chapterIndex < page.items.length - 1) {
          _useNextChapter(page.items[chapterIndex + 1], volume.volumeId);
        } else {
          final pageCount = catalogPageCount(
              page.total > 0 ? page.total : volume.chapterCount, 50);
          if (page.hasMore || sourcePage < pageCount) {
            final nextPage =
                await _chapterPageAt(volume.volumeId, sourcePage + 1);
            if (!mounted || serial != _loadSerial) return;
            if (nextPage.items.isNotEmpty) {
              _useNextChapter(nextPage.items.first, volume.volumeId);
            }
          } else if (volumeIndex < volumes.length - 1) {
            final next = await _firstChapter(volumes[volumeIndex + 1]);
            if (!mounted || serial != _loadSerial) return;
            if (next != null) {
              _useNextChapter(next, volumes[volumeIndex + 1].volumeId);
            }
          }
        }
      }

      await Future.wait([resolvePrev(), resolveNext()]);
      if (mounted && serial == _loadSerial) setState(() {});
    } catch (_) {}
  }

  int get _scriptMode => _traditional
      ? 1
      : _simplified
          ? 2
          : 0;

  Future<List<_BodyBlock>> _parseBlocks(
    LKChapterDetail d, {
    int depth = 0,
  }) async {
    final mode = _scriptMode;
    final enhanced = LKStore.enhancedContentStyleEnabled.value;
    final indent = _typography.firstLineIndentChars > 0;
    if (_parsedMode == mode &&
        _parsedEnhanced == enhanced &&
        _parsedIndent == indent &&
        _parsedDetail?.hasSameContent(d) == true &&
        _parsedBlocks != null) {
      return _parsedBlocks!;
    }

    if (_parsedCacheGeneration != ReaderContentCache.generation) {
      _parsedChapterCache.clear();
      _parsedCacheGeneration = ReaderContentCache.generation;
    }
    final source = d.bodyHtml?.isNotEmpty == true ? d.bodyHtml! : d.bodyText;
    final cacheKey =
        'v4_enhanced:${d.chapterId}:$mode:$enhanced:$indent:${source.length}:${source.hashCode}';
    final shared = _parsedChapterCache.remove(cacheKey);
    if (shared != null) {
      _parsedChapterCache[cacheKey] = shared;
      _parsedDetail = d;
      _parsedMode = mode;
      _parsedEnhanced = enhanced;
      _parsedIndent = indent;
      _parsedBlocks = shared;
      return shared;
    }

    List<_BodyBlock> blocks = const [];
    if (enhanced) {
      var html = d.bodyHtml;
      if (html != null && html.isNotEmpty) {
        List<StructuredBlock> structuredBlocks;
        if (html.length < 12000) {
          structuredBlocks =
              StructuredContentParser.parseHtml(html, firstLineIndent: indent);
        } else {
          structuredBlocks = await compute(
            _parseStructuredHtmlOffMain,
            _ChapterParseArgs(html, indent),
            debugLabel: 'Yomiru structured HTML parser',
          );
        }
        if (mode == 1 || mode == 2) {
          structuredBlocks = await StructuredContentParser.convertBlocks(
            structuredBlocks,
            mode,
          );
        }
        blocks =
            structuredBlocks.map(_BodyBlock.structured).toList(growable: false);
      }
      if (blocks.isEmpty) {
        var text = d.bodyText;
        if (mode == 1) {
          text = await ChineseConverter.convert(text, S2T());
        } else if (mode == 2) {
          text = await ChineseConverter.convert(text, T2S());
        }
        final structuredBlocks =
            StructuredContentParser.parseText(text, firstLineIndent: indent);
        blocks =
            structuredBlocks.map(_BodyBlock.structured).toList(growable: false);
      }
    } else {
      var html = d.bodyHtml;
      if (html != null && html.isNotEmpty) {
        // 简繁转换(整章一次转换;OpenCC 不影响 HTML 标签/实体)
        if (mode == 1) {
          html = await ChineseConverter.convert(html, S2T());
        } else if (mode == 2) {
          html = await ChineseConverter.convert(html, T2S());
        }
        blocks = await _parseHtmlOffMainIsolate(html, indent: indent);
      }
      if (blocks.isEmpty) {
        var text = d.bodyText;
        if (mode == 1) {
          text = await ChineseConverter.convert(text, S2T());
        } else if (mode == 2) {
          text = await ChineseConverter.convert(text, T2S());
        }
        blocks = await _parseTextOffMainIsolate(text, indent: indent);
      }
    }

    // A rapid script-mode or style change supersedes this parse instead of briefly
    // showing content produced for the previous selection.
    if (depth < 2 &&
        (mode != _scriptMode ||
            enhanced != LKStore.enhancedContentStyleEnabled.value)) {
      return _parseBlocks(d, depth: depth + 1);
    }
    final result = List<_BodyBlock>.unmodifiable(
        blocks.isEmpty ? [_BodyBlock.text('(本章暂无内容)')] : blocks);
    _parsedDetail = d;
    _parsedMode = mode;
    _parsedEnhanced = enhanced;
    _parsedIndent = indent;
    _parsedBlocks = result;
    _parsedChapterCache[cacheKey] = result;
    while (_parsedChapterCache.length > _parsedChapterCacheLimit) {
      _parsedChapterCache.remove(_parsedChapterCache.keys.first);
    }
    return result;
  }

  static List<StructuredBlock> _parseStructuredHtmlOffMain(
          _ChapterParseArgs args) =>
      StructuredContentParser.parseHtml(args.content,
          firstLineIndent: args.indent);

  static Future<List<_BodyBlock>> _parseHtmlOffMainIsolate(String html,
          {bool indent = false}) =>
      html.length < 12000
          ? Future.value(_parseHtmlBlocks(html, indent: indent))
          : compute(_parseHtmlBlocksOffMain, _ChapterParseArgs(html, indent),
              debugLabel: 'Yomiru chapter HTML parser');

  static Future<List<_BodyBlock>> _parseTextOffMainIsolate(String text,
          {bool indent = false}) =>
      text.length < 12000
          ? Future.value(_parseTextBlocks(text, indent: indent))
          : compute(_parseTextBlocksOffMain, _ChapterParseArgs(text, indent),
              debugLabel: 'Yomiru chapter text parser');

  static List<_BodyBlock> _parseHtmlBlocksOffMain(_ChapterParseArgs args) =>
      _parseHtmlBlocks(args.content, indent: args.indent);

  static List<_BodyBlock> _parseTextBlocksOffMain(_ChapterParseArgs args) =>
      _parseTextBlocks(args.content, indent: args.indent);

  static List<_BodyBlock> _parseHtmlBlocks(String html, {bool indent = false}) {
    final blocks = <_BodyBlock>[];
    var pos = 0;
    for (final m in _imageTagRe.allMatches(html)) {
      _addTextBlocks(blocks, html.substring(pos, m.start), indent: indent);
      final tag = m.group(0)!;
      final w = _imageWidthRe.firstMatch(tag)?.group(1);
      final h = _imageHeightRe.firstMatch(tag)?.group(1);
      final wi = int.tryParse(w ?? '') ?? 0;
      final hi = int.tryParse(h ?? '') ?? 0;
      final imageUrl = m.group(1)!.trim();
      final imageUri = Uri.tryParse(imageUrl);
      if (imageUri != null &&
          imageUri.scheme == 'https' &&
          imageUri.host.isNotEmpty) {
        final cachedAspect = YomiruIllustrationCache.getAspect(imageUrl);
        blocks.add(_BodyBlock.image(imageUrl,
            aspect: (wi > 0 && hi > 0) ? wi / hi : cachedAspect));
      }
      pos = m.end;
    }
    _addTextBlocks(blocks, html.substring(pos), indent: indent);
    return blocks;
  }

  static List<_BodyBlock> _parseTextBlocks(String text, {bool indent = false}) {
    final blocks = <_BodyBlock>[];
    _addTextBlocks(blocks, text, indent: indent);
    return blocks;
  }

  static final RegExp _aTagRe = RegExp(
      r'''<a\s+[^>]*href\s*=\s*["']([^"']+)["'][^>]*>(.*?)</a>''',
      caseSensitive: false, dotAll: true);
  static final RegExp _imageTagRe = RegExp(
      r'''<img[^>]*src\s*=\s*["']([^"']+)["'][^>]*>''',
      caseSensitive: false);
  static final RegExp _imageWidthRe = RegExp(
      r'''(?:img-width|width)\s*=\s*["'](\d+)["']''',
      caseSensitive: false);
  static final RegExp _imageHeightRe = RegExp(
      r'''(?:img-height|height)\s*=\s*["'](\d+)["']''',
      caseSensitive: false);
  static final RegExp _resourceTagRe = RegExp(r'\[res\][^[]+\[/res\]');
  static final RegExp _lineBreakTagRe =
      RegExp(r'<br\s*/?>', caseSensitive: false);
  static final RegExp _paragraphEndTagRe =
      RegExp(r'</p>', caseSensitive: false);
  static final RegExp _htmlTagRe = RegExp(r'<[^>]+>');
  static final RegExp _trailingUrlPunctuationRe =
      RegExp(r'[。，！？；、,;:!?)）】』」]+$');
  static final RegExp _urlRe = RegExp(r"(?:https?://|www\.)[^\s<>"
      "'（）()\[\]「」『』]+"); // ignore: unnecessary_string_escapes

  static void _addTextBlocks(List<_BodyBlock> blocks, String seg,
      {bool indent = false}) {
    var t = seg
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&apos;', "'")
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        // 正文里的资源占位符(如 [res]0,369356[/res])不展示
        .replaceAll(_resourceTagRe, '')
        .replaceAll(_lineBreakTagRe, '\n')
        .replaceAll(_paragraphEndTagRe, '\n');
    final paras =
        t.split('\n').map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    for (var p in paras) {
      if (indent) {
        if (!p.startsWith('\u3000') && !p.startsWith('  ')) {
          p = '\u3000\u3000$p';
        }
      } else {
        while (p.startsWith('\u3000') || p.startsWith(' ')) {
          p = p.substring(1);
        }
      }
      final blk = _paraBlock(p);
      // 纯标签段落(<p> 等)去掉标签后为空,跳过,否则翻页模式会出现空白页
      if (blk.text.isNotEmpty) _appendTextBlockChunks(blocks, blk);
    }
  }

  static const int _maxTextBlockLength = 8000;

  /// 极少数页面会把整章正文放在一个超长段落里。拆成有限大小的块后，
  /// 滚动模式仍可懒加载，翻页模式也不会为一整段几十万字一次性排版。
  static void _appendTextBlockChunks(
      List<_BodyBlock> blocks, _BodyBlock block) {
    if (block.text.length <= _maxTextBlockLength) {
      blocks.add(block);
      return;
    }
    var start = 0;
    while (start < block.text.length) {
      var end =
          (start + _maxTextBlockLength).clamp(0, block.text.length).toInt();
      if (end < block.text.length) {
        // 英文段落尽量在空白处分割；中文没有空白时直接按 UTF-16
        // 边界分割，并确保不把 surrogate pair 拆开。
        for (var i = end; i > start + (_maxTextBlockLength ~/ 2); i--) {
          final code = block.text.codeUnitAt(i - 1);
          if (code == 0x20 || code == 0x09) {
            end = i;
            break;
          }
        }
        if (end < block.text.length &&
            end > 0 &&
            block.text.codeUnitAt(end - 1) >= 0xD800 &&
            block.text.codeUnitAt(end - 1) <= 0xDBFF &&
            block.text.codeUnitAt(end) >= 0xDC00 &&
            block.text.codeUnitAt(end) <= 0xDFFF) {
          end++;
        }
      }
      final chunkLinks = <(int, int, String)>[];
      for (final (linkStart, linkEnd, url) in block.links) {
        if (linkEnd <= start || linkStart >= end) continue;
        final localStart = (linkStart < start ? start : linkStart) - start;
        final localEnd = (linkEnd > end ? end : linkEnd) - start;
        if (localEnd > localStart) {
          chunkLinks.add((localStart, localEnd, url));
        }
      }
      blocks.add(_BodyBlock.text(
          block.text.substring(start, end), List.unmodifiable(chunkLinks)));
      start = end;
    }
  }

  /// 把一段(可能含 <a> 与裸 URL 的)文本解析成带链接区间的正文块
  static _BodyBlock _paraBlock(String raw) {
    final buf = StringBuffer();
    final links = <(int, int, String)>[];
    var pos = 0;
    for (final m in _aTagRe.allMatches(raw)) {
      _appendScanningUrls(buf, links, raw.substring(pos, m.start));
      final label = m.group(2)!.replaceAll(_htmlTagRe, '').trim();
      final url = (m.group(1) ?? '').trim();
      if (label.isNotEmpty && url.isNotEmpty) {
        links.add((buf.length, buf.length + label.length, url));
        buf.write(label);
      }
      pos = m.end;
    }
    _appendScanningUrls(buf, links, raw.substring(pos));
    return _BodyBlock.text(buf.toString(), links);
  }

  /// 去标签后,扫描裸 URL(www./http/https),附加为链接区间
  static void _appendScanningUrls(
      StringBuffer buf, List<(int, int, String)> links, String seg) {
    final clean = seg.replaceAll(_htmlTagRe, '');
    var pos = 0;
    for (final m in _urlRe.allMatches(clean)) {
      if (m.start > pos) buf.write(clean.substring(pos, m.start));
      var u = m.group(0)!;
      // 去掉结尾误吞的中文标点
      u = u.replaceFirst(_trailingUrlPunctuationRe, '');
      links.add((buf.length, buf.length + u.length, u));
      buf.write(u);
      pos = m.end;
    }
    if (pos < clean.length) buf.write(clean.substring(pos));
  }

  Future<void> _open(
    int chapterId,
    String title, {
    int? volumeId,
    bool autoTts = false,
    String? ttsSource,
  }) async {
    if (_chapterSwitching) return;
    if (!mounted || ModalRoute.of(context)?.isCurrent == false) return;
    _chapterSwitching = true;
    _resetExitConfirmation();
    _ttsContentRevision++;
    _refreshTtsSheet();
    try {
      await _disposeSpeechSession();
    } catch (_) {}
    if (_ttsController.status == TtsPlaybackStatus.playing ||
        _ttsController.status == TtsPlaybackStatus.paused) {
      try {
        await _ttsController.stop();
      } catch (_) {}
    }
    try {
      unawaited(_finishReadingSession());
      if (!mounted || ModalRoute.of(context)?.isCurrent == false) {
        _chapterSwitching = false;
        return;
      }
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(
            builder: (_) => ReaderPage(
                  bookId: widget.bookId,
                  bookTitle: widget.bookTitle,
                  bookCoverUrl: _bookCoverUrl,
                  chapterId: chapterId,
                  chapterTitle: title,
                  volumeId: volumeId ?? _effectiveVolumeId,
                  autoStartTts: autoTts,
                  initialTtsSource: ttsSource ?? _ttsSourceMode,
                  initialChrome: _chrome,
                )),
      );
    } catch (_) {
      _chapterSwitching = false;
      rethrow;
    }
  }

  /// 付费解锁:试读内容下方的解锁卡片直接调用,不再弹窗确认
  Future<void> _unlock() async {
    if (_unlocking) return;
    setState(() => _unlocking = true);
    try {
      await LKApi.unlockChapter(widget.chapterId);
      if (!mounted) return;
      showLkError(context, '解锁成功');
      await _load();
    } catch (e) {
      if (mounted) showLkError(context, e);
    } finally {
      if (mounted) setState(() => _unlocking = false);
    }
  }

  Color get _linkColor =>
      _isDarkBg ? const Color(0xFF7EB6FF) : const Color(0xFF2F6FBF);

  String? _footnoteDefinition(String reference) {
    return _footnoteDefinitions[reference.trim()];
  }

  void _showFootnote(String reference) {
    _suppressNextTextTap = true;
    final note = _footnoteDefinition(reference);
    if (note == null || note.isEmpty) {
      showLkError(context, '没有找到对应注释');
      return;
    }
    final noteText = note;

    showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      sheetAnimationStyle: AppMotion.style(context),
      backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      clipBehavior: Clip.antiAlias,
      builder: (sheetContext) {
        final screenHeight = MediaQuery.sizeOf(sheetContext).height;
        final scheme = Theme.of(sheetContext).colorScheme;
        return SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: screenHeight * 0.62),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                M3SheetHeader(
                  title: '注释 [$reference]',
                  icon: Icons.notes_rounded,
                  onClose: () => Navigator.pop(sheetContext),
                ),
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(22, 8, 22, 24),
                    child: Text(
                      noteText,
                      style: TextStyle(
                        color: scheme.onSurface,
                        fontSize: 16,
                        height: 1.65,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// 正文内链接:系统浏览器打开
  Future<void> _openLink(String url) async {
    var u = url.trim();
    if (u.startsWith('//')) {
      u = 'https:$u';
    } else if (!RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*:').hasMatch(u)) {
      u = 'https://$u';
    }
    try {
      final uri = Uri.tryParse(u);
      if (uri == null ||
          (uri.scheme != 'http' && uri.scheme != 'https') ||
          uri.host.isEmpty) {
        if (mounted) showLkError(context, '链接协议不受支持');
        return;
      }
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok && mounted) showLkError(context, '无法打开链接');
    } catch (e) {
      if (mounted) showLkError(context, '无法打开链接: $e');
    }
  }

  /// 全屏查看插画(可缩放、可保存到相册)
  void _showImageViewer(String url) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => MediaViewerPage(
          url: url,
          urls: _blocks
              .where((b) => b.image != null)
              .map((b) => b.image!)
              .toList(),
          cacheManager: YomiruIllustrationCache.manager,
        ),
      ),
    );
  }

  // ==================== 翻页 ====================

  Future<void> _pageUp() async {
    if (_paged) {
      await _turnPrev();
      return;
    }
    if (!_sc.hasClients) return;
    final h = MediaQuery.of(context).size.height;
    await AppMotion.scrollTo(context, _sc,
        (_sc.offset - h * 0.85).clamp(0.0, _sc.position.maxScrollExtent),
        curve: Curves.easeOut);
  }

  Future<void> _pageDown() async {
    if (_paged) {
      await _turnNext();
      return;
    }
    if (!_sc.hasClients) return;
    final h = MediaQuery.of(context).size.height;
    await AppMotion.scrollTo(context, _sc,
        (_sc.offset + h * 0.85).clamp(0.0, _sc.position.maxScrollExtent),
        curve: Curves.easeOut);
  }

  List<TtsSegment> _allTtsSegments() => splitSpeechSegments(
        _blocks.indexed
            .where(
                (entry) => !entry.$2.isDivider && entry.$2.text != '(本章暂无内容)')
            .map((entry) => SpeechTextBlock(
                  blockIndex: entry.$1,
                  text: entry.$2.structured?.speakableText ?? entry.$2.text,
                  image: entry.$2.image,
                )),
      )
          .map((segment) => TtsSegment(
                blockIndex: segment.blockIndex,
                startOffset: segment.startOffset,
                endOffset: segment.endOffset,
                text: segment.text,
              ))
          .toList(growable: false);

  List<TtsSegment> _currentTtsSegments() {
    final rawAnchor = _paged
        ? (_logicalAnchor ?? _anchorForPage(_pageIndex))
        : (_restoringScrollAnchor
            ? (_logicalAnchor ?? _captureScrollAnchor())
            : (_captureScrollAnchor() ?? _logicalAnchor));
    return _speechSegmentsFromAnchor(_allTtsSegments(), rawAnchor);
  }

  List<TtsSegment> _speechSegmentsFromAnchor(
    List<TtsSegment> source,
    ReadingPosition? rawAnchor,
  ) {
    if (source.isEmpty) return source;
    if (rawAnchor == null) return source;
    final anchor = _normalizeAnchor(rawAnchor);
    if (anchor.blockIndex < 0 || anchor.blockIndex >= _blocks.length) {
      return source;
    }
    final block = _blocks[anchor.blockIndex];
    final speakText = block.structured?.speakableText ?? block.text;
    var offset = block.structured?.speakableOffsetForTextOffset(
          anchor.textOffset ?? 0,
        ) ??
        (anchor.textOffset ?? 0).clamp(0, speakText.length);
    if (offset > 0 &&
        offset < speakText.length &&
        speakText.codeUnitAt(offset - 1) >= 0xd800 &&
        speakText.codeUnitAt(offset - 1) <= 0xdbff &&
        speakText.codeUnitAt(offset) >= 0xdc00 &&
        speakText.codeUnitAt(offset) <= 0xdfff) {
      offset--;
    }
    final index = source.indexWhere((segment) =>
        segment.blockIndex > anchor.blockIndex ||
        (segment.blockIndex == anchor.blockIndex &&
            segment.endOffset > offset));
    if (index < 0) return const [];
    final segment = source[index];
    if (segment.blockIndex != anchor.blockIndex ||
        offset <= segment.startOffset ||
        offset >= segment.endOffset) {
      return source.skip(index).toList(growable: false);
    }
    final safeEnd = segment.endOffset.clamp(offset, speakText.length);
    final trimmed = TtsSegment(
      blockIndex: segment.blockIndex,
      startOffset: offset,
      endOffset: safeEnd,
      text: speakText.substring(offset, safeEnd),
    );
    return [trimmed, ...source.skip(index + 1)];
  }

  Future<void> _loadTtsEngines() async {
    if (!_isAndroidPlatform || _ttsEnginesLoading) return;
    setState(() {
      _ttsEnginesLoading = true;
      _ttsEngineError = null;
    });
    _refreshTtsSheet();
    try {
      final engines = await _systemTts.getEngines();
      if (!mounted) return;
      setState(() {
        _ttsEngines = engines;
        _ttsEnginesLoading = false;
        if (_ttsEngineId != null &&
            !engines.any((engine) => engine.id == _ttsEngineId)) {
          _ttsEngineId = null;
          _ttsPreferredSystemVoiceId = null;
        }
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _ttsEnginesLoading = false;
        _ttsEngineError = error.toString();
      });
    } finally {
      _refreshTtsSheet();
    }
  }

  Future<void> _loadTtsVoices() async {
    if (_ttsVoicesLoading) return;
    setState(() {
      _ttsVoicesLoading = true;
      _ttsVoiceError = null;
    });
    _refreshTtsSheet();
    try {
      final voices = await _systemTts.getVoices();
      if (!mounted) return;
      final selectedId = _ttsPreferredSystemVoiceId ?? _ttsPlatform.voiceId;
      final selectedVoice =
          voices.where((voice) => voice.id == selectedId).firstOrNull ??
              voices
                  .where((voice) =>
                      voice.locale?.toLowerCase().startsWith('zh') == true)
                  .firstOrNull ??
              voices.firstOrNull;
      setState(() {
        _ttsVoices = voices;
        _ttsVoicesLoading = false;
        _ttsVoiceError = null;
        _ttsPreferredSystemVoiceId = selectedVoice?.id;
        _ttsPlatform.selectVoice(selectedVoice);
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _ttsVoicesLoading = false;
        _ttsVoiceError = error.toString();
      });
    } finally {
      _refreshTtsSheet();
    }
  }

  void _startAutoTtsIfNeeded() {
    if (!widget.autoStartTts ||
        _autoTtsStarted ||
        _speechSession != null ||
        !mounted ||
        _loading ||
        _loadError != null ||
        !_positionRestored) {
      return;
    }
    _autoTtsStarted = true;
    unawaited(
        _loadTtsPreferences().then((_) => _startSpeechSession(startBlock: 0)));
  }

  bool _savingOwnTtsPrefs = false;

  void _onTtsPreferencesRevision() {
    if (_savingOwnTtsPrefs || !mounted) return;
    _ttsSettingsLoadedForAccount = null;
    unawaited(_loadTtsPreferences());
  }

  String _currentTtsAccountKey() => ReaderTtsPreferences.currentAccountKey();

  String _customTtsMetadataKey(String accountKey) =>
      ReaderTtsPreferences.customMetadataKey(accountKey);

  String _customTtsCredentialKey(String accountKey) =>
      ReaderTtsPreferences.customCredentialKey(accountKey);

  Future<void> _loadTtsPreferences() async {
    final accountKey = _currentTtsAccountKey();
    if (_ttsSettingsLoadedForAccount == accountKey) return;
    final loaded = await ReaderTtsPreferences.loadOrNull(accountKey);
    if (!mounted || accountKey != _currentTtsAccountKey()) return;
    if (loaded == null) {
      _ttsSettingsLoadedForAccount = accountKey;
      return;
    }
    setState(() {
      _ttsSourceMode = loaded.sourceMode;
      _ttsDraftRate = loaded.rate;
      _ttsSegmentInterval = loaded.segmentInterval;
      _ttsLanguageFilter = loaded.languageFilter;
      _ttsSleepTimer = loaded.sleepTimer;
      _ttsContinuousChapter = loaded.continuousChapter;
      _ttsPreferredSystemVoiceId = loaded.systemVoiceId;
      _ttsEngineId = loaded.systemEngineId;
      _ttsVoiceByLanguage
        ..clear()
        ..addAll(loaded.systemVoiceByLanguage);
      _edgeVoiceByLanguage
        ..clear()
        ..addAll(loaded.edgeVoiceByLanguage);
    });
    _ttsSettingsLoadedForAccount = accountKey;
    _refreshTtsSheet();
  }

  Future<void> _saveTtsPreferences() async {
    final accountKey = _currentTtsAccountKey();
    final prefs = ReaderTtsPreferences(
      sourceMode: _ttsSourceMode,
      rate: _ttsDraftRate,
      systemVoiceId: _ttsPlatform.voiceId ?? _ttsPreferredSystemVoiceId,
      systemEngineId: _ttsEngineId,
      systemVoiceByLanguage: _ttsVoiceByLanguage,
      edgeVoiceByLanguage: _edgeVoiceByLanguage,
      languageFilter: _ttsLanguageFilter,
      segmentInterval: _ttsSegmentInterval,
      sleepTimer: _ttsSleepTimer,
      continuousChapter: _ttsContinuousChapter,
    );
    _savingOwnTtsPrefs = true;
    try {
      await ReaderTtsPreferences.save(prefs, accountKey: accountKey);
    } finally {
      _savingOwnTtsPrefs = false;
    }
  }

  String _speechSegmentScrollKey(TtsSegment segment) =>
      '${segment.blockIndex}:${segment.startOffset}:${segment.endOffset}';

  double? _scrollCenteredOffsetForSegment(
    TtsSegment segment, {
    required double viewportHeight,
  }) {
    final layout = _scrollLayoutIndex;
    if (layout == null ||
        layout.length != _blocks.length ||
        _blocks.isEmpty ||
        viewportHeight <= 0) {
      return null;
    }
    final index = segment.blockIndex.clamp(0, _blocks.length - 1);
    final block = _blocks[index];
    double segmentTop = 0;
    double segmentBottom = layout.itemExtents[index];
    if (block.image != null) {
      final imageHeight = _scrollImageHeight(block, _scrollContentWidth());
      segmentTop = 10;
      segmentBottom = 10 + imageHeight;
    } else if (!block.isDivider) {
      final painter = _scrollTextPainter(index);
      try {
        final plainLength = painter.text?.toPlainText().length ??
            _scrollTextContent(
              block,
              lockedBody: _scrollLayoutLockedBody,
            ).length;
        final safeStart = segment.startOffset.clamp(0, plainLength);
        final safeEnd = segment.endOffset.clamp(safeStart, plainLength);
        final boxes = safeEnd > safeStart
            ? painter.getBoxesForSelection(
                TextSelection(baseOffset: safeStart, extentOffset: safeEnd),
              )
            : const <TextBox>[];
        if (boxes.isNotEmpty) {
          var minTop = boxes.first.top;
          var maxBottom = boxes.first.bottom;
          for (var i = 1; i < boxes.length; i++) {
            final box = boxes[i];
            if (box.top < minTop) minTop = box.top;
            if (box.bottom > maxBottom) maxBottom = box.bottom;
          }
          segmentTop = minTop;
          segmentBottom = maxBottom;
        } else {
          final caretTop = painter
              .getOffsetForCaret(TextPosition(offset: safeStart), Rect.zero)
              .dy;
          segmentTop = caretTop;
          segmentBottom = (caretTop + painter.preferredLineHeight)
              .clamp(caretTop, painter.height)
              .toDouble();
        }
      } finally {
        painter.dispose();
      }
    }
    return layout.centeredScrollOffsetForRange(
      rawIndex: index,
      segmentTop: segmentTop,
      segmentBottom: segmentBottom,
      viewportHeight: viewportHeight,
    );
  }

  Future<void> _scrollSpeechSegmentToCenter(
    TtsSegment segment, {
    bool animate = true,
  }) async {
    final serial = ++_positionRestoreSerial;
    final generation = ++_scrollProgressGeneration;
    _restoringScrollAnchor = true;
    try {
      for (var attempt = 0; attempt < 4; attempt++) {
        if (!mounted ||
            _paged ||
            serial != _positionRestoreSerial ||
            generation != _scrollProgressGeneration) {
          return;
        }
        final layout = _scrollLayoutIndex;
        if (!_sc.hasClients ||
            layout == null ||
            layout.length != _blocks.length ||
            _sc.position.viewportDimension <= 0) {
          await WidgetsBinding.instance.endOfFrame;
          continue;
        }
        final desiredOffset = _scrollCenteredOffsetForSegment(
          segment,
          viewportHeight: _sc.position.viewportDimension,
        );
        if (desiredOffset == null) {
          await WidgetsBinding.instance.endOfFrame;
          continue;
        }
        final target = desiredOffset
            .clamp(_sc.position.minScrollExtent, _sc.position.maxScrollExtent)
            .toDouble();
        if ((_sc.offset - target).abs() < 1.0) {
          return;
        }
        if (animate && !AppMotion.isDisabled(context)) {
          await _sc.animateTo(
            target,
            duration: const Duration(milliseconds: 280),
            curve: Curves.easeOutCubic,
          );
        } else {
          _sc.jumpTo(target);
        }
        await WidgetsBinding.instance.endOfFrame;
        return;
      }
    } catch (_) {
      // 页面关闭或用户主动滚动接管时安静退出，不影响朗读。
    } finally {
      if (mounted && serial == _positionRestoreSerial) {
        _restoringScrollAnchor = false;
      }
    }
  }

  TtsSegment? _activeSpokenSegment() {
    final speech = _speechSession;
    if (speech != null && !speech.isStopped) {
      return speech.currentSegment;
    }
    final status = _ttsController.status;
    if (status == TtsPlaybackStatus.playing ||
        status == TtsPlaybackStatus.paused) {
      return _ttsController.currentSegment;
    }
    return null;
  }

  void _clearTtsFollowPause({bool notify = true}) {
    _ttsFollowResumeTimer?.cancel();
    _ttsFollowResumeTimer = null;
    if (!_ttsFollowPaused) return;
    if (notify && mounted) {
      setState(() => _ttsFollowPaused = false);
    } else {
      _ttsFollowPaused = false;
    }
  }

  void _scheduleTtsFollowAutoResume() {
    _ttsFollowResumeTimer?.cancel();
    if (!_ttsFollowPaused || !_isListeningActive || !mounted) {
      _ttsFollowResumeTimer = null;
      return;
    }
    _ttsFollowResumeTimer = Timer(ReaderPage.ttsFollowAutoResumeDelay, () {
      if (!mounted || !_ttsFollowPaused || !_isListeningActive) return;
      _resumeTtsAutoFollow();
    });
  }

  void _pauseTtsAutoFollow({bool scheduleAutoResume = true}) {
    if (!_isListeningActive) return;
    if (!_ttsFollowPaused) {
      if (mounted) {
        setState(() => _ttsFollowPaused = true);
      } else {
        _ttsFollowPaused = true;
      }
    }
    if (scheduleAutoResume) {
      _scheduleTtsFollowAutoResume();
    } else {
      _ttsFollowResumeTimer?.cancel();
      _ttsFollowResumeTimer = null;
    }
  }

  void _resumeTtsAutoFollow({bool animate = true}) {
    _clearTtsFollowPause();
    final segment = _activeSpokenSegment();
    if (segment == null) return;
    _lastSpeechScrollKey = _speechSegmentScrollKey(segment);
    _followSpeechSegment(segment, animate: animate);
  }

  void _followSpeechSegment(TtsSegment segment, {bool animate = true}) {
    final anchor = ReadingPosition.text(
      blockIndex: segment.blockIndex,
      offset: segment.startOffset,
    );
    if (_paged) {
      final target = _pageForAnchor(anchor);
      if (target != null && _pageController.hasClients) {
        if (target != _pageIndex) {
          _programmaticPageJump = true;
          try {
            _pageController.jumpToPage(target);
          } finally {
            _programmaticPageJump = false;
          }
        }
      } else {
        _pendingPagedAnchor = anchor;
      }
    } else {
      unawaited(_scrollSpeechSegmentToCenter(segment, animate: animate));
    }
  }

  void _bindSpeechChapterAdvance(ReaderSpeechSession speech) {
    speech.canAutoAdvanceChapter = () =>
        mounted &&
        identical(_speechSession, speech) &&
        _ttsContinuousChapter &&
        _ttsSleepTimer != PlaybackSleepTimer.chapterEnd &&
        (!_readerForeground || ModalRoute.of(context)?.isCurrent == false);
    speech.onChapterCompleted = () => _advanceSpeechChapterInBackground(speech);
    speech.onSleepTimerExpired = () {
      if (!mounted) return;
      if (_ttsSleepTimer != PlaybackSleepTimer.none) {
        setState(() => _ttsSleepTimer = PlaybackSleepTimer.none);
        _refreshTtsSheet();
        unawaited(_saveTtsPreferences());
      }
    };
  }

  Future<bool> _advanceSpeechChapterInBackground(
      ReaderSpeechSession speech) async {
    final config = _activeSpeechConfig;
    final accountRevision = LKClient.sessionRev.value;
    bool stillCurrent() =>
        mounted &&
        identical(_speechSession, speech) &&
        !speech.isStopped &&
        !speech.isPaused &&
        _ttsContinuousChapter &&
        _ttsSleepTimer != PlaybackSleepTimer.chapterEnd &&
        _activeSpeechConfig != null &&
        accountRevision == LKClient.sessionRev.value;
    if (!stillCurrent() || config == null) return false;

    final result = await SpeechChapterLoader.loadNextChapter(
      bookId: widget.bookId,
      currentChapterId: _backgroundChapterId ?? widget.chapterId,
      currentVolumeId: _backgroundVolumeId ?? _effectiveVolumeId,
      nextChapterId: _nextId,
      nextChapterTitle: _nextTitle ?? '',
      nextVolumeId: _nextVolumeId,
      languageFilter: _ttsLanguageFilter,
      cacheOwnerUid: _readerCacheOwnerUid,
      isCurrent: stillCurrent,
    );
    if (!stillCurrent()) return false;

    switch (result.status) {
      case SpeechNextChapterStatus.locked:
        _ttsSessionError = result.message;
        setState(() {});
        _refreshTtsSheet();
        return false;
      case SpeechNextChapterStatus.noNext:
      case SpeechNextChapterStatus.cancelled:
        return false;
      case SpeechNextChapterStatus.loaded:
        final next = result.chapter!;
        _backgroundChapterId = next.chapterId;
        _backgroundChapterTitle = next.title;
        _backgroundVolumeId = next.volumeId;
        _nextId = next.nextChapterId;
        _nextTitle = next.nextChapterTitle;
        _nextVolumeId = next.nextVolumeId;
        _speechAutoAdvanceHandled = false;
        _ttsSessionError = null;
        if (_speechAccountId.isNotEmpty && next.segments.isNotEmpty) {
          final first = next.segments.first;
          unawaited(
            ReaderTtsResumeStore.save(
              accountId: _speechAccountId,
              bookId: widget.bookId,
              chapterId: next.chapterId,
              position: ReadingPosition.text(
                blockIndex: first.blockIndex,
                offset: first.startOffset,
              ),
            ),
          );
        }
        if (LKClient.shared.session.isLoggedIn) {
          unawaited(
            LKApi.saveHistory(widget.bookId, next.volumeId, next.chapterId, 0)
                .catchError((_) {}),
          );
        }
        await speech.start(
          next.segments,
          accountId: _speechAccountId,
          config: config,
          languageFilter: _ttsLanguageFilter,
          title: widget.bookTitle,
          artist: next.title,
          artUri: _mediaArtUri(),
        );
        return !speech.isStopped;
    }
  }

  void _syncBackgroundAdvancedChapterIfNeeded() {
    final targetId = _backgroundChapterId;
    if (!mounted ||
        _chapterSwitching ||
        targetId == null ||
        targetId == widget.chapterId) {
      return;
    }
    if (!_readerForeground || ModalRoute.of(context)?.isCurrent == false) {
      return;
    }
    final speech = _speechSession;
    final targetTitle =
        _backgroundChapterTitle.isNotEmpty ? _backgroundChapterTitle : _title;
    final targetVolumeId = _backgroundVolumeId ?? _effectiveVolumeId;
    if (speech != null && !speech.isStopped) {
      _handSpeechToBackground();
    }
    unawaited(_open(
      targetId,
      targetTitle,
      volumeId: targetVolumeId,
      autoTts: false,
      ttsSource: _ttsSourceMode,
    ));
  }

  void _onSpeechSessionChanged() {
    if (!mounted) return;
    final session = _speechSession;
    final segment = session?.currentSegment;
    final backgroundChapterActive =
        _backgroundChapterId != null && _backgroundChapterId != widget.chapterId;
    if (!backgroundChapterActive) {
      if (session != null &&
          (session.isPlaying || session.isLoading) &&
          segment != null) {
        final key = _speechSegmentScrollKey(segment);
        if (key != _lastSpeechScrollKey) {
          _lastSpeechScrollKey = key;
          if (!_ttsFollowPaused) {
            _followSpeechSegment(segment);
          }
        }
      } else if (session == null || session.isStopped) {
        _lastSpeechScrollKey = null;
        _clearTtsFollowPause(notify: false);
      }
      if (segment != null && _positionRestored) {
        final anchor = ReadingPosition.text(
          blockIndex: segment.blockIndex,
          offset: segment.startOffset,
        );
        _publishPosition(anchor);
        if (_speechAccountId.isNotEmpty) {
          unawaited(ReaderTtsResumeStore.save(
            accountId: _speechAccountId,
            bookId: widget.bookId,
            chapterId: widget.chapterId,
            position: anchor,
          ));
        }
      }
    } else if (segment != null && _speechAccountId.isNotEmpty) {
      final anchor = ReadingPosition.text(
        blockIndex: segment.blockIndex,
        offset: segment.startOffset,
      );
      unawaited(ReaderTtsResumeStore.save(
        accountId: _speechAccountId,
        bookId: widget.bookId,
        chapterId: _backgroundChapterId!,
        position: anchor,
      ));
    }
    _ttsUiRevision.value++;
    setState(() {});
    if (session == null ||
        !session.isCompleted ||
        !_ttsContinuousChapter ||
        _ttsSleepTimer == PlaybackSleepTimer.chapterEnd ||
        _speechAutoAdvanceHandled ||
        _nextId == null) {
      return;
    }
    _speechAutoAdvanceHandled = true;
    final nextId = _nextId!;
    final nextTitle = _nextTitle ?? '';
    final nextVolumeId = _nextVolumeId;
    unawaited(_open(
      nextId,
      nextTitle,
      volumeId: nextVolumeId,
      autoTts: true,
      ttsSource: _ttsSourceMode,
    ));
  }

  ReadingPosition? _backgroundListeningAnchor() {
    if (!ListeningNow.instance.matchesChapter(
      bookId: widget.bookId,
      chapterId: widget.chapterId,
      accountId: _currentTtsAccountKey(),
    )) {
      return null;
    }
    final segment = ListeningNow.instance.session?.currentSegment;
    return segment == null
        ? null
        : ReadingPosition.text(
            blockIndex: segment.blockIndex,
            offset: segment.startOffset,
          );
  }

  void _reclaimBackgroundSpeechIfNeeded() {
    if (!mounted ||
        _speechSession != null ||
        _loading ||
        _loadError != null ||
        !_positionRestored ||
        _blocks.isEmpty) {
      return;
    }
    final accountKey = _currentTtsAccountKey();
    final transfer = ListeningNow.instance.take(
      bookId: widget.bookId,
      chapterId: widget.chapterId,
      accountId: accountKey,
    );
    if (transfer == null) return;

    _speechHandedToBackground = false;
    final session = transfer.session;
    final config = transfer.config;
    _speechSession = session;
    _activeSpeechConfig = config;
    _speechAccountId =
        transfer.accountId.isNotEmpty ? transfer.accountId : accountKey;
    _adoptedSpeechRelease = transfer.releaseResources;
    if (_bookCoverUrl.isEmpty && transfer.coverUrl.trim().isNotEmpty) {
      _bookCoverUrl = transfer.coverUrl.trim();
    }
    _speechAutoAdvanceHandled = false;
    _backgroundChapterId = null;
    _backgroundChapterTitle = '';
    _backgroundVolumeId = null;
    _lastSpeechScrollKey = null;
    _ttsSessionError = session.error;
    _ttsContinuousChapter = transfer.continuousChapter;
    _ttsLanguageFilter = transfer.languageFilter;
    session.removeListener(_onSpeechSessionChanged);
    session.addListener(_onSpeechSessionChanged);
    _bindSpeechChapterAdvance(session);
    activeReaderAudioHandler?.bindSpeechSessionControls(
      ownerKey: _speechSessionOwnerKey,
      callbacks: TtsMediaCallbacks(
        onPlay: session.onHandlerPlay,
        onPause: session.onHandlerPaused,
        onStop: session.onHandlerStopped,
        onPrevious: session.onHandlerPrevious,
        onNext: session.onHandlerNext,
        onError: session.reportPlaybackError,
      ),
    );

    final configMode = config == null
        ? null
        : switch (config.source) {
            'system' => 'system',
            'edge' => 'online',
            'custom' => 'custom',
            _ => null,
          };
    if (configMode != null) _ttsSourceMode = configMode;
    if (config != null && config.source != 'edge') {
      _ttsDraftRate = config.rate;
    }
    _ttsSegmentInterval = session.segmentInterval;
    _ttsSleepTimer = session.sleepTimer;
    unawaited(_loadTtsPreferences().then((_) {
      if (!mounted || !identical(_speechSession, session)) return;
      setState(() {
        if (configMode != null) _ttsSourceMode = configMode;
        if (config != null && config.source != 'edge') {
          _ttsDraftRate = config.rate;
        }
        _ttsSegmentInterval = session.segmentInterval;
        _ttsSleepTimer = session.sleepTimer;
      });
      _refreshTtsSheet();
    }));

    _ttsUiRevision.value++;
    setState(() {});

    final segment = session.currentSegment;
    _clearTtsFollowPause(notify: false);
    if (segment != null) {
      _lastSpeechScrollKey = _speechSegmentScrollKey(segment);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !identical(_speechSession, session)) return;
        final current = session.currentSegment ?? segment;
        _lastSpeechScrollKey = _speechSegmentScrollKey(current);
        if (!_ttsFollowPaused) {
          _followSpeechSegment(current, animate: false);
        }
      });
    }
  }

  void _handSpeechToBackground() {
    final session = _speechSession;
    if (session == null) return;
    _speechHandedToBackground = true;
    session.removeListener(_onSpeechSessionChanged);
    session.canAutoAdvanceChapter = null;
    session.onChapterCompleted = null;
    session.onSleepTimerExpired = null;
    _speechSession = null;
    final client = _activeSpeechClient;
    final config = _activeSpeechConfig;
    final accountId = _speechAccountId;
    final previousRelease = _adoptedSpeechRelease;
    final ownerKey = _speechSessionOwnerKey;
    _activeSpeechClient = null;
    _activeSpeechConfig = null;
    _adoptedSpeechRelease = null;
    final platform = _ttsPlatform;
    if (_bookCoverUrl.isEmpty) {
      unawaited(_ensureBookCoverUrl());
    }
    final activeChapterId = _backgroundChapterId ?? widget.chapterId;
    final activeChapterTitle =
        _backgroundChapterTitle.isNotEmpty ? _backgroundChapterTitle : _title;
    final activeVolumeId = _backgroundVolumeId ?? _effectiveVolumeId;
    // Keep only non-trivial platform cleanup when this page owns it; flatten
    // repeated handoffs so releaseResources never chains deeper over time.
    final releases = <Future<void> Function()>[
      if (previousRelease != null) previousRelease,
      () async {
        client?.close();
        await platform.dispose();
      },
    ];
    ListeningNow.instance.adopt(
      session: session,
      bookTitle: widget.bookTitle,
      chapterTitle: activeChapterTitle,
      bookId: widget.bookId,
      chapterId: activeChapterId,
      volumeId: activeVolumeId,
      coverUrl: _bookCoverUrl,
      config: config,
      accountId: accountId,
      nextChapterId: _nextId,
      nextChapterTitle: _nextTitle ?? '',
      nextVolumeId: _nextVolumeId,
      continuousChapter: _ttsContinuousChapter,
      languageFilter: _ttsLanguageFilter,
      releaseResources: () async {
        final handler = activeReaderAudioHandler;
        if (handler?.speechSessionOwnerKey == ownerKey) {
          handler?.unbindSpeechSessionControls(ownerKey);
        }
        for (final release in releases) {
          try {
            await release();
          } catch (_) {}
        }
      },
    );
  }

  Future<void> _stopSpeechPlayback() async {
    ++_speechStartRevision;
    _speechStarting = false;
    _clearTtsFollowPause(notify: false);
    final speech = _speechSession;
    if (speech != null) {
      await speech.stop();
    } else {
      await _ttsController.stop();
    }
    if (_ttsSleepTimer != PlaybackSleepTimer.none) {
      _ttsSleepTimer = PlaybackSleepTimer.none;
      unawaited(_saveTtsPreferences());
    }
    if (mounted) {
      setState(() {});
      _refreshTtsSheet();
    }
  }

  Future<void> _disposeSpeechSession({
    bool clearAccountCache = false,
    bool invalidateStart = true,
  }) async {
    if (invalidateStart) {
      ++_speechStartRevision;
      _speechStarting = false;
    }
    _ttsFollowResumeTimer?.cancel();
    _ttsFollowResumeTimer = null;
    _ttsFollowPaused = false;
    final session = _speechSession;
    final client = _activeSpeechClient;
    final account = _speechAccountId;
    final adoptedRelease = _adoptedSpeechRelease;
    // Detach synchronously: an old dispose must never close a newly started
    // session or the new page's HTTP client after its first await.
    _speechSession = null;
    _activeSpeechClient = null;
    _activeSpeechConfig = null;
    _adoptedSpeechRelease = null;
    session?.removeListener(_onSpeechSessionChanged);
    session?.canAutoAdvanceChapter = null;
    session?.onChapterCompleted = null;
    session?.onSleepTimerExpired = null;
    final handler = activeReaderAudioHandler;
    final ownsHandler = !_speechHandedToBackground &&
        handler?.speechSessionOwnerKey == _speechSessionOwnerKey;
    if (ownsHandler) {
      handler?.unbindSpeechSessionControls(_speechSessionOwnerKey);
    }
    if (session != null) {
      if (ownsHandler) {
        try {
          await session.stop();
        } catch (_) {}
      }
      session.dispose();
      if (clearAccountCache && account.isNotEmpty) {
        try {
          await session.clearAccount(account);
        } catch (_) {}
      }
    }
    client?.close();
    try {
      await adoptedRelease?.call();
    } catch (_) {}
  }

  Future<void> _toggleTtsAtBlock(int blockIndex) async {
    _clearTtsFollowPause();
    final speech = _speechSession;
    if (speech != null && speech.currentSegment?.blockIndex == blockIndex) {
      if (speech.isPaused) {
        _lastSpeechScrollKey = null;
        await speech.resume();
      } else if (speech.isPlaying) {
        await speech.pause();
      } else if (speech.isLoading) {
        final segment = speech.currentSegment;
        if (segment != null) _followSpeechSegment(segment);
      } else {
        await _startSpeechSession(startBlock: blockIndex);
      }
      return;
    }
    if (speech == null &&
        _ttsController.currentSegment?.blockIndex == blockIndex) {
      if (_ttsController.status == TtsPlaybackStatus.paused) {
        _lastSpeechScrollKey = null;
        await _ttsController.resume();
        return;
      }
      if (_ttsController.status == TtsPlaybackStatus.playing) {
        await _ttsController.pause();
        return;
      }
    }
    if (speech != null && !speech.isStopped) await speech.stop();
    if (_ttsController.status == TtsPlaybackStatus.playing ||
        _ttsController.status == TtsPlaybackStatus.paused) {
      await _ttsController.stop();
    }
    await _startSpeechSession(startBlock: blockIndex);
  }

  Future<void> _startSpeechSession(
      {int? startBlock, bool preferSavedResume = false}) async {
    if ((_speechStarting && startBlock == null) || !mounted) return;
    final revision = ++_speechStartRevision;
    _clearTtsFollowPause(notify: false);
    setState(() {
      _speechStarting = true;
      _ttsSessionError = null;
    });
    _refreshTtsSheet();
    try {
      await _startSpeechSessionImpl(
        startBlock: startBlock,
        preferSavedResume: preferSavedResume,
        startRevision: revision,
      );
    } catch (error) {
      if (mounted && revision == _speechStartRevision) {
        _ttsSessionError = error.toString();
        setState(() {});
        _refreshTtsSheet();
      }
    } finally {
      if (mounted && revision == _speechStartRevision) {
        setState(() => _speechStarting = false);
        _refreshTtsSheet();
      }
    }
  }

  bool get _isAndroidPlatform =>
      defaultTargetPlatform == TargetPlatform.android;

  bool get _isTtsPlatformSupported =>
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;

  Future<void> _startSpeechSessionImpl({
    int? startBlock,
    bool preferSavedResume = false,
    required int startRevision,
  }) async {
    if (!_isTtsPlatformSupported) {
      showFloatingPrompt(context, '当前版本的音频文件合成支持 Android 与 iOS');
      return;
    }
    await _loadTtsPreferences();
    if (!mounted || startRevision != _speechStartRevision) return;
    if (activeReaderAudioHandler == null) {
      try {
        await ensureReaderAudioHandler().timeout(const Duration(seconds: 5));
      } catch (_) {}
      if (!mounted || startRevision != _speechStartRevision) return;
    }
    final handler = activeReaderAudioHandler;
    final accountKey = _currentTtsAccountKey();
    final accountRevision = LKClient.sessionRev.value;
    final contentRevision = _ttsContentRevision;
    bool current() =>
        mounted &&
        startRevision == _speechStartRevision &&
        accountRevision == LKClient.sessionRev.value &&
        contentRevision == _ttsContentRevision;
    final allSegments = _allTtsSegments();
    if (allSegments.isEmpty) {
      if (mounted) showFloatingPrompt(context, '本章没有可朗读内容');
      return;
    }
    final savedResume = startBlock == null && preferSavedResume
        ? await ReaderTtsResumeStore.read(
            accountId: accountKey,
            bookId: widget.bookId,
            chapterId: widget.chapterId,
          )
        : null;
    if (!current()) return;
    final resumedSegments = savedResume == null
        ? const <TtsSegment>[]
        : _speechSegmentsFromAnchor(allSegments, savedResume);
    var segments = () {
      if (startBlock != null) {
        final fromBlock = allSegments
            .where((segment) => segment.blockIndex >= startBlock)
            .toList(growable: false);
        return fromBlock.isNotEmpty ? fromBlock : allSegments;
      }
      if (resumedSegments.isNotEmpty) {
        return resumedSegments;
      }
      final currentSegments = _currentTtsSegments();
      final completedLast = _speechSession?.isCompleted == true
          ? _speechSession!.currentSegment
          : (_speechSession == null &&
                  _ttsController.status == TtsPlaybackStatus.completed)
              ? _ttsController.currentSegment
              : null;
      final isAtCompletedTail = currentSegments.isEmpty ||
          (completedLast != null &&
              currentSegments.length == 1 &&
              currentSegments.first.blockIndex == completedLast.blockIndex &&
              currentSegments.first.startOffset == completedLast.startOffset);
      return isAtCompletedTail ? allSegments : currentSegments;
    }();
    var filteredSegments = const ReaderLanguageSegments()
        .filter(segments, filter: _ttsLanguageFilter);
    if (filteredSegments.isEmpty &&
        startBlock == null &&
        segments.length < allSegments.length) {
      final allFiltered = const ReaderLanguageSegments()
          .filter(allSegments, filter: _ttsLanguageFilter);
      if (allFiltered.isNotEmpty) {
        segments = allSegments;
        filteredSegments = allFiltered;
      }
    }
    if (filteredSegments.isEmpty) {
      if (mounted) showFloatingPrompt(context, '当前语言筛选下没有可朗读内容');
      return;
    }
    if (ListeningNow.instance.active) {
      await ListeningNow.instance.stop();
    }
    if (handler == null) {
      if (_ttsSourceMode == 'system') {
        await _ttsController.setRate(_ttsDraftRate);
        if (!current()) return;
        _lastSpeechScrollKey = null;
        await _ttsController.play(filteredSegments);
      } else if (mounted) {
        showFloatingPrompt(context, '音频服务尚未初始化');
      }
      return;
    }
    if (!_ttsNotificationPermissionChecked) {
      _ttsNotificationPermissionChecked = true;
      try {
        final notificationsAllowed =
            await _systemTts.requestNotificationPermission();
        if (!notificationsAllowed && mounted) {
          showFloatingPrompt(context, '未开启通知时，锁屏媒体控件可能不可见');
        }
      } catch (_) {
        if (mounted) showFloatingPrompt(context, '通知权限状态未确认，仍会尝试启动听书');
      }
    }
    await _disposeSpeechSession(invalidateStart: false);
    if (!current()) return;
    await _ttsController.stop();
    if (!current()) return;
    handler.disposeTtsOwner(_ttsMediaOwnerKey);

    late final SpeechAudioSynthesizer synthesizer;
    late final SpeechSynthesisConfig config;
    CustomSsmlTts? pendingCustomClient;
    try {
      if (_ttsSourceMode == 'system') {
        if (_isAndroidPlatform) {
          if (_ttsEngines.isEmpty) await _loadTtsEngines();
          if (!current()) return;
          if (_ttsEngineId != null) {
            try {
              await _systemTts.setEngine(_ttsEngineId!);
            } catch (error) {
              _ttsSessionError = error.toString();
              if (current()) {
                setState(() {});
                _refreshTtsSheet();
              }
              return;
            }
          }
        }
        if (_ttsVoices.isEmpty) await _loadTtsVoices();
        if (!current()) return;
        synthesizer = SystemFileSpeechSynthesizer(_systemTts);
        config = systemSpeechConfig(
          engineId: _ttsEngineId,
          voice: _ttsPlatform.voiceId ?? 'default',
          language: _ttsPlatform.locale ?? 'zh-CN',
          rate: _ttsDraftRate,
          availableVoices: _ttsVoices,
          voiceByLanguage: _ttsVoiceByLanguage,
        );
        await handler.setPlaybackRate(1.0);
      } else if (_ttsSourceMode == 'online') {
        synthesizer = EdgeFileSpeechSynthesizer();
        config = edgeSpeechConfig(voiceByLanguage: _edgeVoiceByLanguage);
        await handler.setPlaybackRate(_ttsDraftRate);
      } else {
        final preferences = await SharedPreferences.getInstance();
        if (!current()) return;
        final metadataJson =
            preferences.getString(_customTtsMetadataKey(accountKey));
        if (metadataJson == null || metadataJson.isEmpty) {
          if (mounted) showFloatingPrompt(context, '请先配置自定义语音接口');
          return;
        }
        final metadata = decodeCustomTtsMetadata(metadataJson);
        final savedConfig =
            speechConfigFromCustomMetadata(metadata, rate: _ttsDraftRate);
        config = SpeechSynthesisConfig(
          source: 'custom',
          voice: savedConfig.voice,
          language: savedConfig.language,
          rate: savedConfig.rate,
          options: savedConfig.options,
          fileExtension: savedConfig.fileExtension,
        );
        pendingCustomClient = CustomSsmlTts(
          credentialStorageKey: _customTtsCredentialKey(accountKey),
        );
        synthesizer = ConfiguredCustomSpeechSynthesizer(
          client: pendingCustomClient,
        );
        await handler.setPlaybackRate(1.0);
      }

      if (!current()) {
        pendingCustomClient?.close();
        pendingCustomClient = null;
        return;
      }
      _activeSpeechClient = pendingCustomClient;
      pendingCustomClient = null;
    } catch (_) {
      pendingCustomClient?.close();
      pendingCustomClient = null;
      rethrow;
    }
    final speech = ReaderSpeechSession(
      handler: handler,
      synthesizer: synthesizer,
    )
      ..setSegmentInterval(_ttsSegmentInterval)
      ..setSleepTimer(_ttsSleepTimer);
    _speechHandedToBackground = false;
    _speechAccountId = accountKey;
    _speechSession = speech;
    _activeSpeechConfig = config;
    _speechAutoAdvanceHandled = false;
    _backgroundChapterId = null;
    _backgroundChapterTitle = '';
    _backgroundVolumeId = null;
    _lastSpeechScrollKey = null;
    _ttsSessionError = null;
    speech.removeListener(_onSpeechSessionChanged);
    speech.addListener(_onSpeechSessionChanged);
    _bindSpeechChapterAdvance(speech);
    handler.bindSpeechSessionControls(
      ownerKey: _speechSessionOwnerKey,
      callbacks: TtsMediaCallbacks(
        onPlay: speech.onHandlerPlay,
        onPause: speech.onHandlerPaused,
        onStop: speech.onHandlerStopped,
        onPrevious: speech.onHandlerPrevious,
        onNext: speech.onHandlerNext,
        onError: speech.reportPlaybackError,
      ),
    );
    _ttsUiRevision.value++;
    setState(() {});
    if (_bookCoverUrl.isEmpty) {
      unawaited(_ensureBookCoverUrl());
    }
    try {
      await speech.start(
        segments,
        accountId: accountKey,
        config: config,
        languageFilter: _ttsLanguageFilter,
        title: widget.bookTitle,
        artist: _title,
        artUri: _mediaArtUri(),
      );
    } catch (error) {
      _ttsSessionError = error.toString();
      if (current()) {
        setState(() {});
        _refreshTtsSheet();
      }
    }
  }

  Future<void> _applySystemSpeechVoice() async {
    final speech = _speechSession;
    if (speech != null &&
        _activeSpeechConfig?.source == 'system' &&
        !speech.isStopped) {
      final config = systemSpeechConfig(
        engineId: _ttsEngineId,
        voice: _ttsPlatform.voiceId ?? 'default',
        language: _ttsPlatform.locale ?? 'zh-CN',
        rate: _ttsDraftRate,
        availableVoices: _ttsVoices,
        voiceByLanguage: _ttsVoiceByLanguage,
      );
      _activeSpeechConfig = config;
      await speech.updateConfig(config);
    } else if (_ttsController.status == TtsPlaybackStatus.playing ||
        _ttsController.status == TtsPlaybackStatus.paused) {
      await _ttsController.stop();
    }
    await _saveTtsPreferences();
    _refreshTtsSheet();
  }

  Future<void> _applyEdgeVoices() async {
    final speech = _speechSession;
    final config = edgeSpeechConfig(voiceByLanguage: _edgeVoiceByLanguage);
    if (speech != null &&
        _activeSpeechConfig?.source == 'edge' &&
        !speech.isStopped) {
      _activeSpeechConfig = config;
      try {
        await speech.updateConfig(config);
      } catch (error) {
        _ttsSessionError = error.toString();
      }
    }
    await _saveTtsPreferences();
    _refreshTtsSheet();
  }

  Future<void> _updateSpeechRate(double rate) async {
    _ttsDraftRate = rate;
    if (_ttsSourceMode == 'online') {
      try {
        await activeReaderAudioHandler?.setPlaybackRate(rate);
      } catch (error) {
        _ttsSessionError = error.toString();
      }
      unawaited(_saveTtsPreferences());
      if (mounted) setState(() {});
      return;
    }
    final session = _speechSession;
    final current = _activeSpeechConfig;
    if (session != null && current != null && !session.isStopped) {
      final next = SpeechSynthesisConfig(
        source: current.source,
        voice: current.voice,
        language: current.language,
        rate: rate,
        options: current.options,
        fileExtension: current.fileExtension,
      );
      _activeSpeechConfig = next;
      try {
        await session.updateConfig(next);
      } catch (error) {
        _ttsSessionError = error.toString();
      }
    } else {
      await _ttsController.setRate(rate);
    }
    unawaited(_saveTtsPreferences());
    if (mounted) setState(() {});
  }

  Future<void> _retryReaderAudioService() async {
    if (_mediaServiceRetrying || !mounted) return;
    _mediaServiceRetrying = true;
    _refreshTtsSheet();
    try {
      await _disposeSpeechSession();
      await _ttsController.stop();
      if (!mounted) return;
      await ensureReaderAudioHandler().timeout(const Duration(seconds: 15));
      _ttsSessionError = null;
    } catch (_) {
      if (mounted) _ttsSessionError = '媒体服务连接失败，请检查应用后台权限后重试。';
    } finally {
      _mediaServiceRetrying = false;
      _refreshTtsSheet();
    }
  }

  Future<void> _loadCustomSpeechProfile() async {
    final account = _currentTtsAccountKey();
    final preferences = await SharedPreferences.getInstance();
    if (!mounted || account != _currentTtsAccountKey()) return;
    final raw = preferences.getString(_customTtsMetadataKey(account));
    try {
      _customSpeechProfile = raw == null || raw.isEmpty
          ? null
          : CustomSsmlTtsConfig.fromMetadata(decodeCustomTtsMetadata(raw));
      _customSpeechProfileError = null;
    } catch (_) {
      _customSpeechProfile = null;
      _customSpeechProfileError = '已保存的服务配置无效，请重新配置。';
    }
    _refreshTtsSheet();
  }

  Future<void> _openCustomTtsSettings() async {
    await _disposeSpeechSession();
    await _ttsController.stop();
    if (!mounted) return;
    final preferences = await SharedPreferences.getInstance();
    if (!mounted) return;
    var mediaHandler = activeReaderAudioHandler;
    if (mediaHandler == null && _isTtsPlatformSupported) {
      try {
        mediaHandler = await ensureReaderAudioHandler()
            .timeout(const Duration(seconds: 3));
      } catch (_) {
        mediaHandler = activeReaderAudioHandler;
      }
    }
    if (!mounted) return;
    final accountKey = _currentTtsAccountKey();
    final service = CustomSsmlTts(
      credentialStorageKey: _customTtsCredentialKey(accountKey),
    );
    try {
      await Navigator.of(context).push<void>(MaterialPageRoute<void>(
        builder: (_) => CustomTtsSettingsPage(
          tts: service,
          preferences: preferences,
          metadataStorageKey: _customTtsMetadataKey(accountKey),
          createPlayer: () {
            final currentHandler = activeReaderAudioHandler ?? mediaHandler;
            if (currentHandler != null) {
              return AudioHandlerCustomTtsPreviewPlayer(
                ReaderAudioHandlerTtsAdapter(currentHandler),
              );
            }
            return _UnavailableReaderCustomPreviewPlayer();
          },
        ),
      ));
    } finally {
      service.close();
      if (mounted) await _loadCustomSpeechProfile();
    }
  }

  Future<void> _prepareSystemSpeechOptions() async {
    if (_isAndroidPlatform) {
      if (_ttsEngines.isEmpty) await _loadTtsEngines();
      if (!mounted || _ttsSourceMode != 'system') return;
      if (_ttsEngineId != null) {
        try {
          await _systemTts.setEngine(_ttsEngineId!);
        } catch (error) {
          if (mounted) setState(() => _ttsEngineError = error.toString());
          _refreshTtsSheet();
          return;
        }
      }
    }
    if (mounted && _ttsSourceMode == 'system' && _ttsVoices.isEmpty) {
      await _loadTtsVoices();
    }
  }

  Future<void> _showTtsSheet() async {
    if (!_isTtsPlatformSupported) {
      showFloatingPrompt(context, '听书功能目前支持 Android 与 iOS');
      return;
    }
    if (_loading ||
        _loadError != null ||
        _blocks.isEmpty ||
        !_positionRestored) {
      showFloatingPrompt(context, '正文加载完成后可开始朗读');
      return;
    }
    final accountRevision = LKClient.sessionRev.value;
    final contentRevision = _ttsContentRevision;
    bool validContent() =>
        mounted &&
        accountRevision == LKClient.sessionRev.value &&
        contentRevision == _ttsContentRevision &&
        !_loading &&
        _loadError == null &&
        _positionRestored;
    await _loadTtsPreferences();
    if (!validContent()) return;
    await _loadCustomSpeechProfile();
    if (_ttsSourceMode == 'system') {
      unawaited(_prepareSystemSpeechOptions());
    }
    if (!mounted || !validContent()) return;
    if (_activeSpeechConfig != null && _activeSpeechConfig!.source != 'edge') {
      _ttsDraftRate = _activeSpeechConfig!.rate;
    }
    var changingSource = false;
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      sheetAnimationStyle: AppMotion.style(context),
      backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28))),
      clipBehavior: Clip.antiAlias,
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setSheet) => ValueListenableBuilder<int>(
          valueListenable: _ttsUiRevision,
          builder: (context, _, __) => AnimatedBuilder(
            animation: _ttsController,
            builder: (context, _) {
              if (!validContent()) {
                return SafeArea(
                    child: ListTile(
                  title: const Text('章节内容或账户已变化，请重新打开朗读'),
                  trailing: IconButton(
                    tooltip: '关闭朗读',
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(sheetContext),
                  ),
                ));
              }
              final speech = _speechSession;
              final segment =
                  speech?.currentSegment ?? _ttsController.currentSegment;
              final status = speech == null
                  ? (_ttsSessionError == null
                      ? _ttsController.status
                      : TtsPlaybackStatus.error)
                  : (speech.isPlaying ||
                          (speech.isLoading && !speech.isBuffering))
                      ? TtsPlaybackStatus.playing
                      : speech.isPaused
                          ? TtsPlaybackStatus.paused
                          : speech.isCompleted
                              ? TtsPlaybackStatus.completed
                              : speech.error != null || _ttsSessionError != null
                                  ? TtsPlaybackStatus.error
                                  : TtsPlaybackStatus.stopped;
              final position = speech?.position ?? _ttsController.position;
              final segmentCount =
                  speech?.segmentCount ?? _ttsController.segmentCount;
              final error =
                  speech?.error ?? _ttsSessionError ?? _ttsController.error;
              final loading = _speechStarting || speech?.isBuffering == true;
              final playing = status == TtsPlaybackStatus.playing;
              final preparing = status == TtsPlaybackStatus.idle ||
                  status == TtsPlaybackStatus.stopped ||
                  status == TtsPlaybackStatus.completed ||
                  status == TtsPlaybackStatus.error;
              final statusText = loading
                  ? '正在准备语音…'
                  : status == TtsPlaybackStatus.playing
                      ? '正在朗读 · 第 ${position + 1}/$segmentCount 段'
                      : status == TtsPlaybackStatus.paused
                          ? '已暂停 · 第 ${position + 1}/$segmentCount 段'
                          : status == TtsPlaybackStatus.completed
                              ? '本章朗读完成'
                              : status == TtsPlaybackStatus.error
                                  ? '朗读失败：$error'
                                  : '准备就绪 · 从当前阅读位置开始';
              return ReaderListeningSheet(
                onClose: () => Navigator.pop(sheetContext),
                controls: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    IconButton.filledTonal(
                      tooltip: '上一段',
                      onPressed: validContent() &&
                              _readerForeground &&
                              (playing || status == TtsPlaybackStatus.paused) &&
                              segment != null &&
                              position > 0
                          ? () {
                              if (validContent()) {
                                _clearTtsFollowPause();
                                final speech = _speechSession;
                                unawaited(speech != null
                                    ? speech.previous()
                                    : _ttsController.previous());
                              }
                            }
                          : null,
                      icon: const Icon(Icons.skip_previous_rounded),
                    ),
                    const SizedBox(width: 8),
                    IconButton.filled(
                      iconSize: 32,
                      style:
                          IconButton.styleFrom(minimumSize: const Size(64, 56)),
                      tooltip: playing
                          ? '暂停朗读'
                          : status == TtsPlaybackStatus.paused
                              ? '恢复朗读'
                              : '从当前位置朗读',
                      onPressed: loading ||
                              (_ttsSourceMode == 'system' &&
                                  _ttsVoicesLoading) ||
                              !validContent()
                          ? null
                          : () async {
                              if (!validContent() || !_readerForeground) {
                                return;
                              }
                              final speech = _speechSession;
                              if (playing) {
                                if (speech != null) {
                                  await speech.pause();
                                } else {
                                  await _ttsController.pause();
                                }
                              } else if (status == TtsPlaybackStatus.paused) {
                                _clearTtsFollowPause();
                                _lastSpeechScrollKey = null;
                                if (speech != null) {
                                  await speech.resume();
                                } else {
                                  await _ttsController.resume();
                                }
                              } else if (preparing) {
                                await _startSpeechSession();
                              }
                            },
                      icon: Icon(playing
                          ? Icons.pause_rounded
                          : Icons.play_arrow_rounded),
                    ),
                    const SizedBox(width: 8),
                    IconButton.filledTonal(
                      tooltip: '下一段',
                      onPressed: validContent() &&
                              _readerForeground &&
                              (playing ||
                                  status == TtsPlaybackStatus.paused ||
                                  status == TtsPlaybackStatus.error) &&
                              segment != null &&
                              position + 1 < segmentCount
                          ? () {
                              if (validContent()) {
                                _clearTtsFollowPause();
                                final speech = _speechSession;
                                unawaited(speech != null
                                    ? speech.next()
                                    : _ttsController.next());
                              }
                            }
                          : null,
                      icon: const Icon(Icons.skip_next_rounded),
                    ),
                    const SizedBox(width: 8),
                    IconButton.filledTonal(
                      tooltip: '停止朗读',
                      onPressed: !loading &&
                              (status == TtsPlaybackStatus.idle ||
                                  status == TtsPlaybackStatus.stopped)
                          ? null
                          : _stopSpeechPlayback,
                      icon: const Icon(Icons.stop_rounded),
                    ),
                  ],
                ),
                content: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      ListeningPlaybackCard(
                        title: '${widget.bookTitle} · $_title',
                        status: statusText,
                        position: position,
                        segmentCount: segmentCount,
                        text: segment?.text,
                        loading: loading,
                        hasError: status == TtsPlaybackStatus.error,
                      ),
                      if (activeReaderAudioHandler == null) ...[
                        const SizedBox(height: 12),
                        AppSettingsGroup(
                          children: [
                            ListTile(
                              leading:
                                  const AppSettingIcon(Icons.info_outline_rounded),
                              title: const Text('媒体服务尚未连接'),
                              subtitle: const Text(
                                  '系统朗读使用兼容模式；连接后可使用预缓存、睡眠定时及完整后台控制。'),
                              trailing: TextButton(
                                onPressed: _mediaServiceRetrying
                                    ? null
                                    : _retryReaderAudioService,
                                child: Text(
                                    _mediaServiceRetrying ? '连接中…' : '重连'),
                              ),
                            ),
                          ],
                        ),
                      ],
                      const SizedBox(height: 14),
                      ListeningRateControl(
                        rate: _ttsDraftRate,
                        onChanged: (value) =>
                            setSheet(() => _ttsDraftRate = value),
                        onChangeEnd: (value) {
                          if (validContent()) {
                            unawaited(_updateSpeechRate(value));
                          }
                        },
                      ),
                      ListeningSection(
                          title: '语音来源',
                          child: ListeningSourcePicker(
                            value: _ttsSourceMode,
                            enabled: !changingSource,
                            onChanged: (source) async {
                              if (changingSource || source == _ttsSourceMode) {
                                return;
                              }
                              setSheet(() => changingSource = true);
                              try {
                                await _disposeSpeechSession();
                                await _ttsController.stop();
                                if (!sheetContext.mounted) return;
                                setSheet(() {
                                  _ttsSourceMode = source;
                                  _ttsSessionError = null;
                                });
                                unawaited(_saveTtsPreferences());
                                if (source == 'system') {
                                  if (_isAndroidPlatform) {
                                    final engineTask = _ttsEngines.isEmpty
                                        ? _loadTtsEngines()
                                        : Future<void>.value();
                                    setSheet(() {});
                                    await engineTask;
                                  }
                                  try {
                                    if (_isAndroidPlatform &&
                                        _ttsEngineId != null) {
                                      await _systemTts.setEngine(_ttsEngineId!);
                                    }
                                    if (_ttsVoices.isEmpty) {
                                      await _loadTtsVoices();
                                    }
                                  } catch (error) {
                                    if (mounted) {
                                      setState(() =>
                                          _ttsEngineError = error.toString());
                                    }
                                  }
                                  if (sheetContext.mounted) setSheet(() {});
                                }
                              } finally {
                                if (sheetContext.mounted) {
                                  setSheet(() => changingSource = false);
                                }
                              }
                            },
                          )),
                      if (changingSource) ...[
                        const SizedBox(height: 8),
                        const MotionLinearProgressIndicator(minHeight: 2),
                      ],
                      const SizedBox(height: 18),
                      if (_ttsSourceMode == 'system')
                        TtsSystemVoicesSection(
                          isAndroid: _isAndroidPlatform,
                          isSupported: _isTtsPlatformSupported,
                          showEnginePicker: _isAndroidPlatform,
                          engines: _ttsEngines,
                          enginesLoading: _ttsEnginesLoading,
                          engineError: _ttsEngineError,
                          selectedEngineId: _ttsEngineId,
                          onRetryEngines: () async {
                            final task = _loadTtsEngines();
                            setSheet(() {});
                            await task;
                            if (sheetContext.mounted) setSheet(() {});
                          },
                          onEngineSelected: (id) async {
                            if (id == (_ttsEngineId ?? 'default')) return;
                            await _disposeSpeechSession();
                            await _ttsController.stop();
                            try {
                              await _systemTts.setEngine(id);
                              if (!mounted || !sheetContext.mounted) return;
                              setState(() {
                                _ttsEngineId = id == 'default' ? null : id;
                                _ttsVoices = const [];
                                _ttsPreferredSystemVoiceId = null;
                                _ttsVoiceByLanguage.clear();
                              });
                              _ttsPlatform.selectVoice(null);
                              await _saveTtsPreferences();
                              await _loadTtsVoices();
                              if (sheetContext.mounted) setSheet(() {});
                            } catch (error) {
                              if (!mounted) return;
                              setState(() => _ttsEngineError = error.toString());
                              if (sheetContext.mounted) setSheet(() {});
                            }
                          },
                          voices: _ttsVoices,
                          voicesLoading: _ttsVoicesLoading,
                          voiceError: _ttsVoiceError,
                          selectedVoiceId: _ttsPlatform.voiceId,
                          onRetryVoices: () async {
                            final task = _loadTtsVoices();
                            setSheet(() {});
                            await task;
                            if (sheetContext.mounted) setSheet(() {});
                          },
                          onVoiceSelected: (voice) {
                            setSheet(() {
                              _ttsPlatform.selectVoice(voice);
                              _ttsPreferredSystemVoiceId = voice.id;
                            });
                            unawaited(_applySystemSpeechVoice());
                          },
                          voiceByLanguage: _ttsVoiceByLanguage,
                          perLanguageEnabled: activeReaderAudioHandler != null,
                          onLanguageVoiceChanged: (language, voiceId) {
                            setSheet(() {
                              if (voiceId == null || voiceId.isEmpty) {
                                _ttsVoiceByLanguage.remove(language);
                              } else {
                                _ttsVoiceByLanguage[language] = voiceId;
                              }
                            });
                            unawaited(_applySystemSpeechVoice());
                          },
                        ),
                      if (_ttsSourceMode == 'online')
                        TtsOnlineVoicesSection(
                          edgeVoiceByLanguage: _edgeVoiceByLanguage,
                          onVoiceChanged: (language, voiceId) {
                            setSheet(() {
                              if (voiceId == null || voiceId.isEmpty) {
                                _edgeVoiceByLanguage.remove(language);
                              } else {
                                _edgeVoiceByLanguage[language] = voiceId;
                              }
                            });
                            unawaited(_applyEdgeVoices());
                          },
                        ),
                      if (_ttsSourceMode == 'custom')
                        TtsCustomVoiceSection(
                          profile: _customSpeechProfile,
                          profileError: _customSpeechProfileError,
                          onConfigure: () => unawaited(_openCustomTtsSettings()),
                        ),
                      const SizedBox(height: 18),
                      TtsPlaybackSettingsSection(
                        languageFilter: _ttsLanguageFilter,
                        onLanguageFilterChanged: (value) async {
                          await _disposeSpeechSession();
                          await _ttsController.stop();
                          if (!sheetContext.mounted) return;
                          setSheet(() => _ttsLanguageFilter = value);
                          unawaited(_saveTtsPreferences());
                        },
                        segmentInterval: _ttsSegmentInterval,
                        onSegmentIntervalChanged: (interval) {
                          setSheet(() => _ttsSegmentInterval = interval);
                          _speechSession?.setSegmentInterval(interval);
                          unawaited(_saveTtsPreferences());
                        },
                        sleepTimer: _ttsSleepTimer,
                        onSleepTimerChanged: (value) {
                          setSheet(() => _ttsSleepTimer = value);
                          _speechSession?.setSleepTimer(value);
                          unawaited(_saveTtsPreferences());
                        },
                        continuousChapter: _ttsContinuousChapter,
                        onContinuousChapterChanged: (value) {
                          setSheet(() => _ttsContinuousChapter = value);
                          unawaited(_saveTtsPreferences());
                        },
                        mediaControlsEnabled: activeReaderAudioHandler != null,
                      ),
                      const SizedBox(height: 16),
                      const AppSettingsGroup(
                        children: [
                          ListTile(
                            leading:
                                AppSettingIcon(Icons.info_outline_rounded),
                            title: Text('后台与锁屏播放'),
                            subtitle: Text(
                              '支持在后台与锁屏通过媒体通知控制播放。',
                            ),
                          ),
                        ],
                      ),
                    ]),
              );
            },
          ),
        ),
      ),
    );
  }

  Future<void> _showBookmarks() async {
    if (_loading ||
        _loadError != null ||
        _blocks.isEmpty ||
        !_positionRestored) {
      showFloatingPrompt(context, '正文加载完成后可使用书签');
      return;
    }
    final session = LKClient.shared.session;
    final loggedIn = session.isLoggedIn;
    if (loggedIn && session.uid <= 0) {
      showFloatingPrompt(context, '账户信息尚未就绪，暂时无法使用书签');
      return;
    }
    final uid = loggedIn ? session.uid : 0;
    final revision = LKClient.sessionRev.value;
    bool sameAccount() =>
        mounted &&
        loggedIn == session.isLoggedIn &&
        (!loggedIn || uid == session.uid) &&
        revision == LKClient.sessionRev.value;
    List<ReaderBookmark> items;
    try {
      items = await ReaderBookmarkStore.list(
          uid: uid, bookId: widget.bookId, chapterId: widget.chapterId);
    } catch (_) {
      if (mounted) showFloatingPrompt(context, '读取书签失败');
      return;
    }
    if (!sameAccount()) return;
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      sheetAnimationStyle: AppMotion.style(context),
      backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28))),
      clipBehavior: Clip.antiAlias,
      builder: (sheetContext) => ValueListenableBuilder<int>(
        valueListenable: LKClient.sessionRev,
        builder: (sheetContext, _, __) {
          if (!sameAccount()) {
            return SafeArea(
              top: false,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  M3SheetHeader(
                    title: '本章书签',
                    icon: Icons.bookmark_outline_rounded,
                    onClose: () => Navigator.pop(sheetContext),
                  ),
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 4, 16, 20),
                    child: AppSettingsGroup(
                      children: [
                        ListTile(
                          leading: AppSettingIcon(Icons.swap_horiz_rounded),
                          title: Text('账户已切换'),
                          subtitle: Text('请重新打开书签面板查看当前账户书签'),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            );
          }
          return StatefulBuilder(builder: (sheetContext, setSheet) {
            final theme = Theme.of(sheetContext);
            final scheme = theme.colorScheme;
            return SafeArea(
                top: false,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                      maxHeight: MediaQuery.sizeOf(sheetContext).height * .72),
                  child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        M3SheetHeader(
                            title: '本章书签',
                            icon: Icons.bookmark_outline_rounded,
                            onClose: () => Navigator.pop(sheetContext)),
                        Padding(
                            padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                            child: Text('书签仅保存在本机，按当前账户隔离',
                                style: theme.textTheme.bodySmall?.copyWith(
                                    color: scheme.onSurfaceVariant))),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: Material(
                            color: scheme.primaryContainer
                                .withValues(alpha: .55),
                            borderRadius: BorderRadius.circular(16),
                            clipBehavior: Clip.antiAlias,
                            child: ListTile(
                                leading: const AppSettingIcon(
                                    Icons.bookmark_add_outlined),
                                title: const Text('保存当前位置'),
                                subtitle: const Text('记录当前阅读位置，随时一键回跳'),
                                trailing: Icon(Icons.add_rounded,
                                    color: scheme.primary),
                                onTap: () async {
                                  if (!sameAccount()) {
                                    Navigator.pop(sheetContext);
                                    return;
                                  }
                                  final raw = _paged
                                      ? (_logicalAnchor ??
                                          _anchorForPage(_pageIndex))
                                      : (_captureScrollAnchor() ??
                                          _logicalAnchor);
                                  if (raw == null || _blocks.isEmpty) return;
                                  final position = _normalizeAnchor(raw);
                                  final block = _blocks[position.blockIndex];
                                  final slice = _safeUtf16BookmarkSlice(
                                    block.text,
                                    position.textOffset ?? 0,
                                  );
                                  if (block.image == null &&
                                      slice.snippet.isEmpty) {
                                    showFloatingPrompt(
                                        context, '此位置没有可保存的正文');
                                    return;
                                  }
                                  final now = DateTime.now();
                                  final bookmark = ReaderBookmark(
                                      id: '${now.microsecondsSinceEpoch}',
                                      bookId: widget.bookId,
                                      chapterId: widget.chapterId,
                                      chapterTitle: _title,
                                      position: position,
                                      context: slice.snippet,
                                      contextOffset: slice.contextOffset,
                                      createdAt: now,
                                      imageFingerprint: block.image == null
                                          ? null
                                          : bookmarkImageFingerprint(
                                              block.image!));
                                  try {
                                    await ReaderBookmarkStore.add(
                                        uid: uid, bookmark: bookmark);
                                    if (!mounted ||
                                        !sameAccount() ||
                                        !sheetContext.mounted) {
                                      return;
                                    }
                                    setSheet(() => items = [...items, bookmark]);
                                    showFloatingPrompt(context, '已保存本地书签');
                                  } catch (_) {
                                    if (mounted && sameAccount()) {
                                      showFloatingPrompt(
                                          context, '保存书签失败');
                                    }
                                  }
                                }),
                          ),
                        ),
                        Flexible(
                            child: items.isEmpty
                                ? Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                        24, 28, 24, 32),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Container(
                                          width: 48,
                                          height: 48,
                                          alignment: Alignment.center,
                                          decoration: BoxDecoration(
                                            color: scheme.surfaceContainerHigh,
                                            shape: BoxShape.circle,
                                          ),
                                          child: Icon(
                                            Icons.bookmark_border_rounded,
                                            color: scheme.onSurfaceVariant,
                                            size: 22,
                                          ),
                                        ),
                                        const SizedBox(height: 10),
                                        Text('本章暂无书签',
                                            style: theme.textTheme.bodyMedium
                                                ?.copyWith(
                                                    fontWeight: FontWeight.w600)),
                                        const SizedBox(height: 4),
                                        Text('点上方按钮保存当前段落',
                                            style: theme.textTheme.bodySmall
                                                ?.copyWith(
                                                    color: scheme
                                                        .onSurfaceVariant)),
                                      ],
                                    ),
                                  )
                                : ListView.separated(
                                    padding: const EdgeInsets.fromLTRB(
                                        16, 12, 16, 16),
                                    shrinkWrap: true,
                                    separatorBuilder: (_, __) =>
                                        const SizedBox(height: 8),
                                    itemCount: items.length,
                                    itemBuilder: (ctx, i) {
                                      final bookmark =
                                          items[items.length - 1 - i];
                                      final date = bookmark.createdAt.toLocal();
                                      final time =
                                          '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')} ${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';
                                      return Material(
                                        color: scheme.surfaceContainerLow,
                                        shape: RoundedRectangleBorder(
                                          borderRadius:
                                              BorderRadius.circular(16),
                                          side: BorderSide(
                                            color: scheme.outlineVariant
                                                .withValues(alpha: .25),
                                          ),
                                        ),
                                        clipBehavior: Clip.antiAlias,
                                        child: ListTile(
                                          leading: const AppSettingIcon(
                                              Icons.bookmark_rounded),
                                          title: Text(
                                              bookmark.context.isEmpty
                                                  ? '插画'
                                                  : bookmark.context,
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis),
                                          subtitle: Text(
                                              '${bookmark.chapterTitle} · $time'),
                                          trailing: IconButton(
                                              tooltip: '删除书签',
                                              icon: const Icon(
                                                  Icons.delete_outline_rounded),
                                              onPressed: () async {
                                                if (!sameAccount()) {
                                                  Navigator.pop(sheetContext);
                                                  return;
                                                }
                                                try {
                                                  await ReaderBookmarkStore
                                                      .delete(
                                                          uid: uid,
                                                          bookId: widget.bookId,
                                                          chapterId:
                                                              widget.chapterId,
                                                          id: bookmark.id);
                                                  if (!sameAccount() ||
                                                      !sheetContext.mounted) {
                                                    return;
                                                  }
                                                  setSheet(() => items = items
                                                      .where((item) =>
                                                          item.id !=
                                                          bookmark.id)
                                                      .toList());
                                                  if (mounted) {
                                                    showLkSnackBar(
                                                      context,
                                                      '已删除书签',
                                                      duration: const Duration(
                                                          seconds: 4),
                                                      action: SnackBarAction(
                                                        label: '撤销',
                                                        onPressed: () async {
                                                          if (!sameAccount()) {
                                                            return;
                                                          }
                                                          try {
                                                            await ReaderBookmarkStore
                                                                .add(
                                                              uid: uid,
                                                              bookmark:
                                                                  bookmark,
                                                            );
                                                            final refreshed =
                                                                await ReaderBookmarkStore
                                                                    .list(
                                                              uid: uid,
                                                              bookId:
                                                                  widget.bookId,
                                                              chapterId: widget
                                                                  .chapterId,
                                                            );
                                                            if (sheetContext
                                                                    .mounted &&
                                                                sameAccount()) {
                                                              setSheet(() =>
                                                                  items =
                                                                      refreshed);
                                                            }
                                                          } catch (_) {}
                                                        },
                                                      ),
                                                    );
                                                  }
                                                } catch (_) {
                                                  if (mounted &&
                                                      sameAccount()) {
                                                    showFloatingPrompt(
                                                        context, '删除书签失败');
                                                  }
                                                }
                                              }),
                                          onTap: () {
                                            if (!sameAccount()) {
                                              Navigator.pop(sheetContext);
                                              return;
                                            }
                                            final position = resolveBookmark(
                                                bookmark,
                                                _blocks
                                                    .map((b) => (
                                                          text: b.text,
                                                          image: b.image
                                                        ))
                                                    .toList());
                                            if (position == null) {
                                              showFloatingPrompt(
                                                  context, '正文已变化，书签位置失效');
                                              return;
                                            }
                                            Navigator.pop(sheetContext);
                                            unawaited(_seekToProgress(
                                                _progressForAnchor(position),
                                                position: position));
                                          },
                                        ),
                                      );
                                    })),
                      ]),
                ));
          });
        },
      ),
    );
  }

  /// 从底部阅读进度条跳转到本章指定位置。
  Future<void> _seekToProgress(double rawValue,
      {ReadingPosition? position}) async {
    final value = rawValue.clamp(0.0, 1.0).toDouble();
    final requestedAnchor = position == null
        ? _anchorForProgress(value)
        : _normalizeAnchor(position);
    unawaited(HapticFeedback.selectionClick());

    if (_paged) {
      final target = _pageForAnchor(requestedAnchor);
      if (target == null) return;
      final transitionId = _positionController.beginTransition();
      final seekSerial = ++_pagedSeekSerial;
      _pendingPageTarget = null;
      _restoringPagedProgress = true;
      try {
        // PageView 正在挂载时最多等待数帧。进度跳转只提交真实页，不能先
        // 显示目标百分比、随后再被异步 onPageChanged 覆盖。
        for (var attempt = 0;
            attempt < 6 && mounted && !_pageController.hasClients;
            attempt++) {
          await WidgetsBinding.instance.endOfFrame;
        }
        if (!mounted ||
            !_paged ||
            !_pageController.hasClients ||
            transitionId != _positionController.transitionId) {
          _positionController.cancelTransition(transitionId);
          return;
        }
        try {
          await AppMotion.pageTo(
            context,
            _pageController,
            target,
            milliseconds: 240,
            curve: Curves.easeOutCubic,
          );
        } catch (_) {
          // 页面在动画期间关闭时无需显示错误。
        }
        await WidgetsBinding.instance.endOfFrame;
        if (!mounted ||
            !_paged ||
            transitionId != _positionController.transitionId) {
          _positionController.cancelTransition(transitionId);
          return;
        }

        final actualPage = (_pageController.page ?? target.toDouble())
            .round()
            .clamp(0, _pages.length - 1)
            .toInt();
        final reachedTarget = actualPage == target;
        final effectiveAnchor = reachedTarget
            // 目标落在独占一页的插画内部时，保留滑块所选的块内比例；
            // 图片加载前后都不会再退回插画页起点。
            ? requestedAnchor
            : (_anchorForPage(actualPage) ?? requestedAnchor);
        if (_pageIndex != actualPage) {
          setState(() => _pageIndex = actualPage);
        }
        _completePositionTransition(transitionId, effectiveAnchor);
      } finally {
        if (mounted && seekSerial == _pagedSeekSerial) {
          _restoringPagedProgress = false;
        }
      }
      return;
    }
    final anchor = _snapAnchorToScrollLine(requestedAnchor);
    final transitionId = _positionController.beginTransition();
    _publishPosition(anchor,
        transitionId: transitionId, persist: false, syncUi: false);
    await _restoreScrollAnchor(
      anchor,
      animate: true,
      retainAnchor: true,
      transitionId: transitionId,
    );
  }

  /// 在滚动/翻页模式之间切换时保留同一章节进度。
  void _changeReadingMode(bool paged, StateSetter setSheet) {
    if (paged == _paged) return;
    final transitionId = _positionController.beginTransition();
    final capturedAnchor = _paged
        ? (_logicalAnchor ?? _anchorForPage(_pageIndex))
        : (_captureScrollAnchor() ?? _logicalAnchor);
    final anchor =
        _normalizeAnchor(capturedAnchor ?? _anchorForProgress(_progress));
    _publishPosition(anchor,
        transitionId: transitionId, persist: false, syncUi: false);
    // 取消仍在排队的旧滚动位置恢复，避免它在模式来回切换后覆盖新位置。
    _positionRestoreSerial++;
    _scrollProgressGeneration++;
    setState(() {
      _paged = paged;
      _pendingPageTarget = null;
      _pagedKey = null;
      _pendingPositionTransitionId = paged ? transitionId : null;
      _pendingPagedAnchor = paged ? anchor : null;
      _restoringPagedProgress = paged;
    });
    setSheet(() {});
    unawaited(ReaderPrefs.setPagedMode(paged));
    _schedulePositionPersist();

    if (!paged) {
      // 滚动布局索引要在下一帧按当前窗口与字体建立，之后精确定位。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_paged) {
          unawaited(_restoreScrollAnchor(anchor,
              retainAnchor: true, transitionId: transitionId));
        }
      });
    }
    // 切入翻页模式时由 _buildPages 使用正文锚点定位目标页。
  }

  // ==================== 设置面板(三页签) ====================

  void _showSettings() {
    showModalBottomSheet<void>(
      sheetAnimationStyle: AppMotion.style(context),
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28))),
      clipBehavior: Clip.antiAlias,
      builder: (sheetCtx) {
        final scheme = Theme.of(sheetCtx).colorScheme;
        final isDark = Theme.of(sheetCtx).brightness == Brightness.dark;
        return StatefulBuilder(
          builder: (_, setSheet) => DefaultTabController(
            animationDuration: AppMotion.duration(context, 300),
            length: 3,
            child: SizedBox(
              height: (MediaQuery.of(sheetCtx).size.height * 0.82)
                  .clamp(0.0, 720.0),
              child: SafeArea(
                  top: false,
                  child: Column(children: [
                    M3SheetHeader(
                      title: '阅读设置',
                      icon: Icons.tune_rounded,
                      closeTooltip: '关闭阅读设置',
                      onClose: () => Navigator.pop(sheetCtx),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: TabBar(
                        dividerColor: Colors.transparent,
                        indicatorSize: TabBarIndicatorSize.tab,
                        indicator: BoxDecoration(
                            color: scheme.primary.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(14)),
                        labelColor: scheme.primary,
                        unselectedLabelColor: scheme.onSurfaceVariant,
                        labelStyle: const TextStyle(
                            fontSize: 14, fontWeight: FontWeight.w600),
                        tabs: const [
                          Tab(text: '外观'),
                          Tab(text: '排版'),
                          Tab(text: '操作')
                        ],
                      ),
                    ),
                    Expanded(
                      child: TabBarView(
                          physics: AppMotion.isDisabled(context)
                              ? const NeverScrollableScrollPhysics()
                              : null,
                          children: [
// ---- 外观 ----
                            ListView(
                              padding: EdgeInsets.fromLTRB(16, 12, 16,
                                  32 + MediaQuery.paddingOf(sheetCtx).bottom),
                              children: [
                                ReaderSettingsSection(title: '主题', children: [
                                  const Padding(
                                    padding: EdgeInsets.fromLTRB(16, 12, 16, 6),
                                    child: Text('配色',
                                        style: TextStyle(
                                            fontSize: 15,
                                            fontWeight: FontWeight.w600)),
                                  ),
                                  ReaderThemePicker(
                                    presets: _presets,
                                    selected: _bgFollowSystem ? null : _bg,
                                    onSelected: (index) {
                                      setState(() {
                                        _bgChosen = true;
                                        _bgFollowSystem = index == null;
                                        if (index != null) _bg = index;
                                      });
                                      setSheet(() {});
                                      if (index != null) {
                                        ReaderPrefs.setBgPreset(index);
                                      }
                                      ReaderPrefs.setBgFollowSystem(
                                          index == null);
                                    },
                                  ),
                                  const SizedBox(height: 8),
                                  _textColorTile(scheme, sheetCtx, setSheet),
                                ]),
                                ReaderSettingsSection(title: '显示', children: [
                                  _switchTile(
                                      scheme,
                                      Icons.brightness_6_outlined,
                                      '保持屏幕常亮',
                                      _keepOn, (v) {
                                    setState(() => _keepOn = v);
                                    setSheet(() {});
                                    ReaderPrefs.setKeepScreenOn(v);
                                    _syncWakelock(v);
                                  }),
                                  _switchTile(scheme, Icons.hide_image_outlined,
                                      '隐藏系统状态栏', _hideBar, (v) {
                                    setState(() => _hideBar = v);
                                    setSheet(() {});
                                    ReaderPrefs.setHideStatusBar(v);
                                    _applyImmersive();
                                  }),
                                  _switchTile(scheme, Icons.info_outline,
                                      '正文指示器', _indicators, (v) {
                                    setState(() => _indicators = v);
                                    setSheet(() {});
                                    ReaderPrefs.setShowIndicators(v);
                                  }),
                                  IndicatorPositionSettings(
                                    value: _indicatorPosition,
                                    onChanged: (value) {
                                      setState(
                                          () => _indicatorPosition = value);
                                      setSheet(() {});
                                      unawaited(
                                          ReaderPrefs.saveIndicatorPosition(
                                              value));
                                    },
                                    onEnterEditMode: () {
                                      Navigator.pop(context);
                                      setState(() {
                                        _chrome = false;
                                        _savedIndicatorPosition =
                                            _indicatorPosition;
                                        _isEditingIndicators = true;
                                      });
                                      _applyImmersive();
                                    },
                                  ),
                                ]),
                                ReaderSettingsSection(title: '文字转换', children: [
                                  _switchTile(scheme, Icons.translate_rounded,
                                      '繁体显示', _traditional, (v) async {
                                    setState(() {
                                      _traditional = v;
                                      if (v) _simplified = false;
                                    });
                                    setSheet(() {});
                                    ReaderPrefs.setTraditional(v);
                                    if (v) ReaderPrefs.setSimplified(false);
                                    await _reparseCurrentDetail();
                                  }, subtitle: '简体转为繁体'),
                                  _switchTile(scheme, Icons.translate_rounded,
                                      '简体显示', _simplified, (v) async {
                                    setState(() {
                                      _simplified = v;
                                      if (v) _traditional = false;
                                    });
                                    setSheet(() {});
                                    ReaderPrefs.setSimplified(v);
                                    if (v) ReaderPrefs.setTraditional(false);
                                    await _reparseCurrentDetail();
                                  }, subtitle: '繁体转为简体'),
                                ]),
                              ],
                            ),
                            // ---- 排版 ----
                            ReaderTypographySheet(
                              paged: _paged,
                              initialTypography: _typography,
                              fontSize: _fontSize,
                              onFontSizePreview: (_) {},
                              onFontSizeChanged: (v) {
                                setSheet(() {});
                                _applyTypography(_typography,
                                    persist: true, fontSize: v);
                              },
                              textColor: _textColor,
                              backgroundColor: _bgColor,
                              linkColor: _linkColor,
                              isDark: isDark,
                              fontFamily: ReaderFontService
                                  .instance.activeFontFamily.value,
                              fontLabel:
                                  ReaderFontService.instance.activeFontLabel,
                              onManageFonts: () async {
                                await showReaderFontSheet(context);
                                if (sheetCtx.mounted) setSheet(() {});
                              },
                              onPickTextColor: () async {
                                final result = await showReaderTextColorDialog(
                                  context: context,
                                  initialColor: _textColor,
                                  defaultColor: _presets[_bgEff].$2,
                                  backgroundColor: _bgColor,
                                  isCustom: _customTextColorValue != null,
                                );
                                if (result == null) return;
                                if (result.resetToDefault) {
                                  if (mounted) {
                                    setState(() => _customTextColorValue = null);
                                  }
                                  if (sheetCtx.mounted) setSheet(() {});
                                  await ReaderPrefs.setTextColor(null);
                                } else if (result.color != null) {
                                  final argb = result.color!.toARGB32();
                                  if (mounted) {
                                    setState(() => _customTextColorValue = argb);
                                  }
                                  if (sheetCtx.mounted) setSheet(() {});
                                  await ReaderPrefs.setTextColor(argb);
                                }
                              },
                              onPreviewChange: (t) {},
                              onCommit: (t) {
                                setSheet(() {});
                                _applyTypography(t);
                              },
                            ),
                            // ---- 操作 ----
                            ListView(
                              padding: EdgeInsets.fromLTRB(16, 12, 16,
                                  32 + MediaQuery.paddingOf(sheetCtx).bottom),
                              children: [
                                ReaderSettingsSection(title: '翻页', children: [
                                  _switchTile(scheme, Icons.touch_app_outlined,
                                      '点击翻页', _tapTurn, (v) {
                                    setSheet(() {});
                                    setState(() => _tapTurn = v);
                                    ReaderPrefs.setTapTurnPage(v);
                                  }, subtitle: '点击左右两侧翻页'),
                                  if (ReaderVolumeKeys.supported)
                                    _switchTile(
                                        scheme,
                                        Icons.volume_up_outlined,
                                        '音量键翻页',
                                        _volumeTurn, (v) {
                                      setState(() => _volumeTurn = v);
                                      setSheet(() {});
                                      ReaderPrefs.setVolumeTurnPage(v);
                                      _syncVolumeKeys();
                                    }),
                                  _switchTile(
                                      scheme,
                                      Icons.auto_stories_rounded,
                                      '翻页模式',
                                      _paged, (v) {
                                    _changeReadingMode(v, setSheet);
                                  }, subtitle: '关闭后使用连续滚动'),
                                ]),
                                ReaderSettingsSection(title: '快捷操作', children: [
                                  if (_isTtsPlatformSupported)
                                    _aaTile(
                                        scheme,
                                        Icons.headphones_rounded,
                                        '听书与 TTS 设置', () {
                                      Navigator.pop(sheetCtx);
                                      unawaited(_showTtsSheet());
                                    }),
                                  if (_locked && !_unlocked)
                                    _aaTile(
                                        scheme,
                                        Icons.lock_open_rounded,
                                        _coinPrice > 0
                                            ? '解锁本章($_coinPrice 轻币)'
                                            : '解锁本章', () {
                                      Navigator.pop(sheetCtx);
                                      _unlock();
                                    }),
                                  _aaTile(
                                      scheme, Icons.arrow_upward_rounded, '回顶部',
                                      () {
                                    Navigator.pop(sheetCtx);
                                    if (_isListeningActive) {
                                      _pauseTtsAutoFollow();
                                    }
                                    if (_paged && _pageController.hasClients) {
                                      _pageController.jumpToPage(0);
                                    } else if (_sc.hasClients) {
                                      _sc.jumpTo(0);
                                    }
                                  }),
                                ]),
                              ],
                            ),
                          ]),
                    ),
                  ])),
            ),
          ),
        );
      },
    );
  }

  Widget _switchTile(ColorScheme scheme, IconData icon, String title,
      bool value, Function(bool) onChanged,
      {String? subtitle}) {
    return SwitchListTile(
      secondary: AppSettingIcon(icon),
      title: Text(title),
      subtitle: subtitle == null
          ? null
          : Text(subtitle,
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant)),
      value: value,
      onChanged: (v) => onChanged(v),
    );
  }

  Widget _textColorTile(
      ColorScheme scheme, BuildContext sheetCtx, StateSetter setSheet) {
    final isCustom = _customTextColorValue != null;
    final hex = formatHexColor(_textColor);
    return ListTile(
      leading: const AppSettingIcon(Icons.format_color_text_rounded),
      title: const Text('文字颜色'),
      subtitle: Text(
        isCustom ? '$hex · 自定义' : '$hex · 跟随配色预设',
        style: TextStyle(
          fontSize: 12,
          color: scheme.onSurfaceVariant,
        ),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (isCustom)
            TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
              onPressed: () async {
                if (mounted) {
                  setState(() => _customTextColorValue = null);
                }
                if (sheetCtx.mounted) setSheet(() {});
                await ReaderPrefs.setTextColor(null);
              },
              child: const Text('恢复默认', style: TextStyle(fontSize: 12)),
            ),
          Container(
              width: 22,
              height: 22,
              decoration: BoxDecoration(
                  color: _textColor,
                  shape: BoxShape.circle,
                  border: Border.all(color: scheme.outlineVariant))),
          const SizedBox(width: 4),
          const Icon(Icons.chevron_right_rounded, size: 20),
        ],
      ),
      onTap: () async {
        final result = await showReaderTextColorDialog(
          context: context,
          initialColor: _textColor,
          defaultColor: _presets[_bgEff].$2,
          backgroundColor: _bgColor,
          isCustom: isCustom,
        );
        if (result == null) return;
        if (result.resetToDefault) {
          if (mounted) {
            setState(() => _customTextColorValue = null);
          }
          if (sheetCtx.mounted) setSheet(() {});
          await ReaderPrefs.setTextColor(null);
        } else if (result.color != null) {
          final argb = result.color!.toARGB32();
          if (mounted) {
            setState(() => _customTextColorValue = argb);
          }
          if (sheetCtx.mounted) setSheet(() {});
          await ReaderPrefs.setTextColor(argb);
        }
      },
    );
  }

  Widget _aaTile(
      ColorScheme scheme, IconData icon, String label, VoidCallback onTap) {
    return ListTile(
      leading: AppSettingIcon(icon),
      title: Text(label),
      onTap: onTap,
    );
  }

  /// 底栏左右角的 上一章/下一章 按钮
  Widget _cornerChapterBtn(
      IconData icon, String label, bool enabled, VoidCallback onTap) {
    final color = enabled ? _textColor : _textColor.withValues(alpha: 0.35);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: TextButton.icon(
        onPressed: enabled ? onTap : null,
        icon: Icon(icon, size: 18, color: color),
        label: Text(label, style: TextStyle(fontSize: 13, color: color)),
      ),
    );
  }

  /// Apple Books 风格的本章进度控制：细圆角轨道、小滑块、松手跳转。
  Widget _readerProgressBar() {
    final enabled = !_loading && _loadError == null;
    final muted = _textColor.withValues(alpha: 0.5);
    return ValueListenableBuilder<double>(
      valueListenable: _progressN,
      builder: (_, rawValue, __) {
        final value = rawValue.clamp(0.0, 1.0).toDouble();
        final percent = (value * 100).round();
        return Padding(
          padding: const EdgeInsets.fromLTRB(18, 8, 18, 0),
          child: Row(
            children: [
              Text('本章',
                  style: TextStyle(
                      color: muted, fontSize: 11, fontWeight: FontWeight.w500)),
              const SizedBox(width: 10),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3.5,
                    trackShape: const RoundedRectSliderTrackShape(),
                    activeTrackColor:
                        _textColor.withValues(alpha: _isDarkBg ? 0.82 : 0.7),
                    inactiveTrackColor:
                        _textColor.withValues(alpha: _isDarkBg ? 0.18 : 0.13),
                    disabledActiveTrackColor:
                        _textColor.withValues(alpha: 0.28),
                    disabledInactiveTrackColor:
                        _textColor.withValues(alpha: 0.09),
                    thumbColor: _textColor.withValues(alpha: 0.96),
                    disabledThumbColor: _textColor.withValues(alpha: 0.4),
                    overlayColor: _textColor.withValues(alpha: 0.1),
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 5.5,
                      disabledThumbRadius: 5.5,
                      elevation: 0,
                      pressedElevation: 1,
                    ),
                    overlayShape:
                        const RoundSliderOverlayShape(overlayRadius: 15),
                    showValueIndicator: ShowValueIndicator.never,
                  ),
                  child: Semantics(
                    label: '本章阅读进度',
                    value: '$percent%',
                    child: Slider(
                      value: value,
                      onChangeStart: enabled
                          ? (v) => _progressSliderHaptics.sync(
                                v,
                                min: 0,
                                max: 1,
                                continuousNotches: 25,
                              )
                          : null,
                      onChanged: enabled
                          ? (v) {
                              _progressSliderHaptics.onChanged(
                                v,
                                min: 0,
                                max: 1,
                                continuousNotches: 25,
                              );
                              _progressN.value = v;
                            }
                          : null,
                      onChangeEnd:
                          enabled ? (v) => unawaited(_seekToProgress(v)) : null,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 38,
                child: Text(
                  '$percent%',
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    color: muted,
                    fontSize: 11,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _readerIllustrationPlaceholder({
    required String imageUrl,
    required double height,
    double? width,
  }) {
    final theme = Theme.of(context);
    final borderColor = _isDarkBg
        ? Colors.white.withValues(alpha: 0.12)
        : Colors.black.withValues(alpha: 0.08);
    final bgColor = _isDarkBg
        ? Colors.white.withValues(alpha: 0.05)
        : Colors.black.withValues(alpha: 0.03);
    final textColor = _textColor.withValues(alpha: 0.85);

    return SizedBox(
      width: width,
      height: height,
      child: Center(
        child: Material(
          color: bgColor,
          borderRadius: BorderRadius.circular(14),
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: () {
              setState(() {
                _manuallyLoadedImages.add(imageUrl);
              });
            },
            child: Container(
              constraints: const BoxConstraints(maxWidth: 320, minWidth: 200),
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: borderColor, width: 1),
              ),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 48,
                      height: 48,
                      decoration: BoxDecoration(
                        color:
                            theme.colorScheme.primary.withValues(alpha: 0.12),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        Icons.image_outlined,
                        size: 26,
                        color: theme.colorScheme.primary,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      '已开启流量节省模式',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: textColor,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 5),
                      decoration: BoxDecoration(
                        color:
                            theme.colorScheme.primary.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.touch_app_outlined,
                            size: 14,
                            color: theme.colorScheme.primary,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            '点击加载插画',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: theme.colorScheme.primary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _attachImageAspectListener(String imageUrl, _BodyBlock block) {
    if (block.aspect != null) return;
    final cached = YomiruIllustrationCache.getAspect(imageUrl);
    if (cached != null) {
      block.aspect = cached;
      return;
    }
    if (!_aspectListeningUrls.add(imageUrl)) return;
    final provider = YomiruIllustrationCache.provider(
      imageUrl,
      maxWidth: imageCacheDimension(context, _scrollContentWidth()),
    );
    final stream = provider.resolve(ImageConfiguration.empty);
    late ImageStreamListener listener;
    late (ImageStream, ImageStreamListener) entry;
    void cleanup() {
      stream.removeListener(listener);
      _aspectListeningUrls.remove(imageUrl);
      _imageAspectListeners.remove(entry);
    }

    listener = ImageStreamListener((info, synchronousCall) {
      final w = info.image.width;
      final h = info.image.height;
      cleanup();
      if (w > 0 && h > 0) {
        final aspect = w / h;
        YomiruIllustrationCache.setAspect(imageUrl, aspect);
        if (block.aspect == null && mounted) {
          void applyAspect() {
            if (!mounted || block.aspect != null) return;
            final anchor =
                !_paged && _sc.hasClients ? _captureScrollAnchor() : null;
            setState(() {
              block.aspect = aspect;
              _scrollLayouts.clear();
              _scrollLayoutIndexKey = '';
            });
            if (anchor != null) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted && !_paged && _sc.hasClients) {
                  unawaited(_restoreScrollAnchor(anchor,
                      animate: false, retainAnchor: true));
                }
              });
            }
          }

          if (synchronousCall) {
            WidgetsBinding.instance.addPostFrameCallback((_) => applyAspect());
          } else {
            applyAspect();
          }
        }
      }
    }, onError: (_, __) {
      cleanup();
    });
    entry = (stream, listener);
    _imageAspectListeners.add(entry);
    stream.addListener(listener);
  }

  Widget _scrollBlockWidget(int index, {required bool lockedBody}) {
    final block = _blocks[index];
    if (block.image != null) {
      final imageUrl = block.image!;
      final isDataSaver = LKStore.dataSaverMode.value &&
          !_manuallyLoadedImages.contains(imageUrl) &&
          !_diskCachedImages.contains(imageUrl);
      if (!isDataSaver) {
        _attachImageAspectListener(imageUrl, block);
      }
      final imageHeight = _scrollImageHeight(block, _scrollContentWidth());
      return SizedBox(
        height: imageHeight + 20,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: isDataSaver
              ? _readerIllustrationPlaceholder(
                  imageUrl: imageUrl,
                  height: imageHeight,
                  width: double.infinity,
                )
              : GestureDetector(
                  onTap: () => _showImageViewer(imageUrl),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: SizedBox(
                      width: double.infinity,
                      height: imageHeight,
                      child: CachedNetworkImage(
                        fadeOutDuration: AppMotion.duration(context, 220),
                        cacheManager: YomiruIllustrationCache.manager,
                        cacheKey: YomiruIllustrationCache.keyFor(imageUrl),
                        fadeInDuration: AppMotion.duration(context, 150),
                        imageUrl: imageUrl,
                        width: double.infinity,
                        height: imageHeight,
                        memCacheWidth:
                            imageCacheDimension(context, _scrollContentWidth()),
                        fit: BoxFit.contain,
                        alignment: Alignment.center,
                        placeholder: (_, __) => ContentStateView(
                            message: '正在加载图片…',
                            loading: true,
                            color: _textColor),
                        errorWidget: (_, __, ___) => ContentStateView(
                            message: '图片加载失败，点按进入查看器重试',
                            icon: Icons.broken_image_outlined,
                            color: _textColor),
                      ),
                    ),
                  ),
                ),
        ),
      );
    }

    if (block.isDivider) {
      return Padding(
        padding: EdgeInsets.only(bottom: _typography.paragraphSpacing),
        child: SizedBox(
          height: 24,
          child: Center(
            child: Divider(
              height: 1,
              thickness: 1,
              color: _textColor.withValues(alpha: 0.25),
            ),
          ),
        ),
      );
    }

    final textAlign =
        _effectiveTextAlign(block.textAlign, isHeading: block.isHeading);
    final structured = block.structured;
    final isLocked = _isLockedText(block, lockedBody);
    Widget content = _TrackedTextSpanWidget(
      buildSpan: (recognizers) => _scrollTextSpan(
        block,
        lockedBody: lockedBody,
        recognizers: recognizers,
      ),
      buildWidget: (textSpan) => structured != null && !isLocked
          ? _structuredTextWidget(
              structured,
              textSpan,
              textKey: _scrollTextKeys[index],
              textAlign: textAlign,
            )
          : Text.rich(
              key: _scrollTextKeys[index],
              textSpan,
              textScaler: _readerTextScaler,
              locale: _readerLocale,
              textAlign: textAlign,
            ),
    );
    if (_isTtsBlockHighlighted(index)) {
      content = DecoratedBox(
        decoration: BoxDecoration(
          color: _linkColor.withValues(alpha: .12),
          borderRadius: BorderRadius.circular(8),
        ),
        child: content,
      );
    }

    if (block.structured?.isBlockquote == true) {
      final outerIndent = math.max(0.0, block.indent - 14.0);
      content = Container(
        margin: outerIndent > 0 ? EdgeInsets.only(left: outerIndent) : null,
        decoration: BoxDecoration(
          border: Border(
            left: BorderSide(
              color: _linkColor.withValues(alpha: 0.6),
              width: 3,
            ),
          ),
        ),
        padding: const EdgeInsets.only(left: 11),
        child: content,
      );
    } else if (block.indent > 0) {
      content = Padding(
        padding: EdgeInsets.only(left: block.indent),
        child: content,
      );
    }

    return Padding(
      padding: EdgeInsets.only(bottom: _typography.paragraphSpacing),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onDoubleTap: _isListeningActive
            ? () {
                _suppressNextTextTap = true;
                unawaited(_toggleTtsAtBlock(index));
              }
            : null,
        child: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: _textPointerDown,
          onPointerMove: _textPointerMove,
          onPointerUp: _textPointerUp,
          onPointerCancel: _textPointerCancel,
          child: SelectionArea(
            child: content,
          ),
        ),
      ),
    );
  }

  /// 滚动模式正文(整章连续滚动)
  Widget _scrollBody(double viewportWidth, double viewTop, double viewBottom,
      bool locked, bool lockedBody) {
    // 所有滚动读写共用同一份精确布局索引。正文仍按需构建，文字高度
    // 只在字体/宽度/内容变化时测量一次。
    _scrollLayoutWidth = viewportWidth;
    _scrollLayoutLockedBody = lockedBody;
    _ensureScrollLayoutIndex(viewportWidth, lockedBody);
    final layout = _scrollLayoutIndex!;
    final horizontal = EdgeInsets.only(
      left: _bodyPadding.left,
      right: _bodyPadding.right,
    );
    final bodyPadding = EdgeInsets.fromLTRB(
      _bodyPadding.left,
      _bodyPadding.top,
      _bodyPadding.right,
      0,
    );
    final endPadding = EdgeInsets.fromLTRB(
      _bodyPadding.left,
      0,
      _bodyPadding.right,
      _bodyPadding.bottom,
    );
    return NotificationListener<ScrollNotification>(
      onNotification: (n) {
        final isUserDrag = (n is ScrollStartNotification &&
                n.dragDetails != null) ||
            (n is ScrollUpdateNotification && n.dragDetails != null) ||
            (n is UserScrollNotification &&
                n.direction != ScrollDirection.idle);
        if (isUserDrag) {
          _markUserInteractingStart();
        } else if (n is ScrollEndNotification ||
            (n is UserScrollNotification &&
                n.direction == ScrollDirection.idle)) {
          _scheduleUserInteractingEnd();
        }
        if (isUserDrag && _restoringScrollAnchor) {
          ++_positionRestoreSerial;
          _restoringScrollAnchor = false;
        }
        if (n is ScrollUpdateNotification &&
            _chrome &&
            !_restoringScrollAnchor) {
          setState(() => _chrome = false);
          _applyImmersive();
        }
        if (_isListeningActive) {
          if (isUserDrag) {
            _pauseTtsAutoFollow(scheduleAutoResume: false);
          } else if (n is ScrollUpdateNotification &&
              !_restoringScrollAnchor &&
              n.scrollDelta != null &&
              n.scrollDelta!.abs() > 0.5) {
            _pauseTtsAutoFollow(scheduleAutoResume: true);
          } else if ((n is ScrollEndNotification ||
                  (n is UserScrollNotification &&
                      n.direction == ScrollDirection.idle)) &&
              !_restoringScrollAnchor &&
              _ttsFollowPaused) {
            _scheduleTtsFollowAutoResume();
          }
        }
        return false;
      },
      // 视口整体避开系统栏:未隐藏时文本/章末按钮都不会进入状态栏与手势条区域
      child: Padding(
        padding: EdgeInsets.only(top: viewTop, bottom: viewBottom),
        child: CustomScrollView(
          controller: _sc,
          slivers: [
            SliverPadding(
              padding: bodyPadding,
              sliver: SliverVariedExtentList(
                delegate: SliverChildBuilderDelegate(
                  (_, index) =>
                      _scrollBlockWidget(index, lockedBody: lockedBody),
                  childCount: _blocks.length,
                  addAutomaticKeepAlives: false,
                  addSemanticIndexes: false,
                ),
                itemExtentBuilder: (index, _) => layout.itemExtents[index],
              ),
            ),
            if (locked)
              SliverPadding(
                padding: horizontal,
                sliver: SliverToBoxAdapter(child: _unlockCard()),
              ),
            SliverPadding(
              padding: endPadding,
              sliver: SliverToBoxAdapter(
                child: _loading ? const SizedBox.shrink() : _chapterEndNav(),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _loadErrorView() {
    final loggedIn = LKClient.shared.session.isLoggedIn;
    return ContentStateView(
      message: _loadError ?? '正文暂时无法加载',
      color: _textColor,
      icon: _accessRestricted
          ? Icons.lock_outline_rounded
          : Icons.error_outline_rounded,
      onRetry: _loading ? null : _load,
      extraAction: !loggedIn && _accessRestricted
          ? FilledButton.icon(
              onPressed: () async {
                final revBefore = LKClient.sessionRev.value;
                await Navigator.push(context,
                    MaterialPageRoute(builder: (_) => const LoginPage()));
                if (mounted &&
                    LKClient.shared.session.isLoggedIn &&
                    LKClient.sessionRev.value == revBefore) {
                  _load();
                }
              },
              icon: const Icon(Icons.login_rounded, size: 18),
              label: const Text('去登录'),
            )
          : null,
    );
  }

  /// 翻页模式正文(整页左右翻,末页/首页超滑切章)
  Widget _pagedBody(double vw, double vh, double viewTop, double viewBottom,
      bool lockedBody) {
    final contentH =
        (vh - viewTop - viewBottom - _bodyPadding.top - _bodyPadding.bottom)
            .clamp(120.0, 4000.0);
    final contentW =
        (vw - _bodyPadding.left - _bodyPadding.right).clamp(120.0, 4000.0);
    final instant = AppMotion.isDisabled(context);
    return InstantPageSwipe(
      enabled: instant,
      onTurn: (forward) {
        if (forward ? _pageIndex >= _pages.length - 1 : _pageIndex <= 0) {
          final id = forward ? _nextId : _prevId;
          if (id != null && !_chapterSwitching) {
            _open(id, (forward ? _nextTitle : _prevTitle) ?? '',
                volumeId: forward ? _nextVolumeId : _prevVolumeId);
          }
        } else {
          forward ? _turnNext() : _turnPrev();
        }
      },
      child: Padding(
        padding: EdgeInsets.only(top: viewTop, bottom: viewBottom),
        child: Stack(
          children: [
            NotificationListener<OverscrollNotification>(
              onNotification: (n) {
                if (n.metrics.axis == Axis.horizontal) {
                  if (n.overscroll > 0 &&
                      _pageIndex >= _pages.length - 1 &&
                      _nextId != null &&
                      !_chapterSwitching) {
                    final nextAccum = (_pagedOverscrollDir == 1
                            ? _pagedOverscrollAccum
                            : 0.0) +
                        n.overscroll;
                    if (nextAccum >= 72.0) {
                      _pagedOverscrollAccum = 0;
                      _pagedOverscrollDir = 0;
                      _open(_nextId!, _nextTitle ?? '',
                          volumeId: _nextVolumeId);
                    } else if (nextAccum != _pagedOverscrollAccum ||
                        _pagedOverscrollDir != 1) {
                      setState(() {
                        _pagedOverscrollDir = 1;
                        _pagedOverscrollAccum = nextAccum;
                      });
                    }
                  } else if (n.overscroll < 0 &&
                      _pageIndex <= 0 &&
                      _prevId != null &&
                      !_chapterSwitching) {
                    final nextAccum = (_pagedOverscrollDir == -1
                            ? _pagedOverscrollAccum
                            : 0.0) +
                        (-n.overscroll);
                    if (nextAccum >= 72.0) {
                      _pagedOverscrollAccum = 0;
                      _pagedOverscrollDir = 0;
                      _open(_prevId!, _prevTitle ?? '',
                          volumeId: _prevVolumeId);
                    } else if (nextAccum != _pagedOverscrollAccum ||
                        _pagedOverscrollDir != -1) {
                      setState(() {
                        _pagedOverscrollDir = -1;
                        _pagedOverscrollAccum = nextAccum;
                      });
                    }
                  }
                }
                return false;
              },
              child: NotificationListener<ScrollNotification>(
                onNotification: (n) {
                  final isPagedDrag = (n is ScrollStartNotification &&
                          n.dragDetails != null) ||
                      (n is ScrollUpdateNotification && n.dragDetails != null) ||
                      (n is UserScrollNotification &&
                          n.direction != ScrollDirection.idle);
                  if (isPagedDrag) {
                    _markUserInteractingStart();
                  } else if (n is ScrollEndNotification ||
                      (n is UserScrollNotification &&
                          n.direction == ScrollDirection.idle)) {
                    _scheduleUserInteractingEnd();
                  }
                  if (n is ScrollEndNotification &&
                      (_pagedOverscrollAccum != 0 ||
                          _pagedOverscrollDir != 0)) {
                    setState(() {
                      _pagedOverscrollAccum = 0;
                      _pagedOverscrollDir = 0;
                    });
                  }
                  if (_isListeningActive &&
                      !_restoringPagedProgress &&
                      !_programmaticPageJump) {
                    final isUserDrag = (n is ScrollStartNotification &&
                            n.dragDetails != null) ||
                        (n is ScrollUpdateNotification &&
                            n.dragDetails != null) ||
                        (n is UserScrollNotification &&
                            n.direction != ScrollDirection.idle);
                    if (isUserDrag) {
                      _pauseTtsAutoFollow(scheduleAutoResume: false);
                    } else if (n is ScrollUpdateNotification &&
                        n.scrollDelta != null &&
                        n.scrollDelta!.abs() > 0.5) {
                      _pauseTtsAutoFollow(scheduleAutoResume: true);
                    } else if ((n is ScrollEndNotification ||
                            (n is UserScrollNotification &&
                                n.direction == ScrollDirection.idle)) &&
                        _ttsFollowPaused) {
                      _scheduleTtsFollowAutoResume();
                    }
                  }
                  return false;
                },
                child: PageView.builder(
              controller: _pageController,
              itemCount: _pages.length,
              physics: instant
                  ? const NeverScrollableScrollPhysics()
                  : const ClampingScrollPhysics(),
            onPageChanged: (i) {
              if (!_restoringPagedProgress &&
                  _pendingPagedAnchor == null &&
                  _chrome) {
                setState(() => _chrome = false);
                _applyImmersive();
              }
              if (_restoringPagedProgress) return;
              // 切入翻页模式时 PageView 可能异步回调一次目标页。该回调
              // 只代表恢复完成，不应把“页内原始锚点”降级成页首锚点。
              final pendingAnchor = _pendingPagedAnchor;
              if (pendingAnchor != null && i == _pageIndex) {
                _pendingPagedAnchor = null;
                final transitionId = _pendingPositionTransitionId;
                _pendingPositionTransitionId = null;
                if (transitionId != null) {
                  _completePositionTransition(transitionId, pendingAnchor);
                }
                return;
              }
              _pendingPagedAnchor = null;
              _pendingPositionTransitionId = null;
              final anchor = _anchorForPage(i);
              final progress = anchor == null
                  ? (_pages.length <= 1
                      ? 1.0
                      : (i / (_pages.length - 1)).clamp(0.0, 1.0))
                  : _progressForAnchor(anchor);
              setState(() {
                _pageIndex = i;
              });
              if (anchor != null) {
                _publishPosition(anchor);
              } else {
                _progressN.value = progress;
                LKReadingSession.shared
                    .update(volumeId: _effectiveVolumeId, progress: progress);
              }
            },
            itemBuilder: (_, i) {
              final page = _pages[i];
              if (page.unlockCard) {
                return Padding(
                  padding: _bodyPadding,
                  child: Align(
                      alignment: Alignment.topCenter, child: _unlockCard()),
                );
              }
              if (page.chapterEnd) {
                return Padding(
                  padding: _bodyPadding,
                  child: SizedBox(
                      height: contentH, child: Center(child: _chapterEndNav())),
                );
              }
              if (page.isDoubleColumn) {
                return Padding(
                  padding: _bodyPadding,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            for (final it in page.items)
                              _buildPagedItem(
                                  it, lockedBody, contentH, contentW),
                          ],
                        ),
                      ),
                      const SizedBox(width: 32.0),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (page.rightItems != null)
                              for (final it in page.rightItems!)
                                _buildPagedItem(
                                    it, lockedBody, contentH, contentW),
                          ],
                        ),
                      ),
                    ],
                  ),
                );
              }
              return Padding(
                padding: _bodyPadding,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final it in page.items)
                      _buildPagedItem(it, lockedBody, contentH, contentW),
                  ],
                ),
              );
            },
            ),
          ),
        ),
            if (_pagedOverscrollDir != 0 && _pagedOverscrollAccum >= 16)
              IgnorePointer(
                child: Align(
                  alignment: Alignment.bottomCenter,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 18),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: Theme.of(context)
                            .colorScheme
                            .inverseSurface
                            .withValues(alpha: 0.85),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 14, vertical: 6),
                        child: Text(
                          _pagedOverscrollDir > 0
                              ? (_pagedOverscrollAccum >= 72
                                  ? '松手或继续滑动进入下一章'
                                  : '继续滑动切换下一章')
                              : (_pagedOverscrollAccum >= 72
                                  ? '松手或继续滑动进入上一章'
                                  : '继续滑动切换上一章'),
                          style: TextStyle(
                            fontSize: 12,
                            color: Theme.of(context)
                                .colorScheme
                                .onInverseSurface,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildPagedItem(
      _PageItem it, bool lockedBody, double contentH, double pageContentW) {
    if (it.image != null) {
      // 展示层铺满页面的 contain,但只有插画实际区域可点
      // (无宽高信息时取中央 72% 作为命中区),空白处点击
      // 走翻页/工具栏逻辑
      return Builder(builder: (_) {
        final contentW = pageContentW;
        final availH = contentH - 12;
        final imageUrl = it.image!;
        final isDataSaver = LKStore.dataSaverMode.value &&
            !_manuallyLoadedImages.contains(imageUrl) &&
            !_diskCachedImages.contains(imageUrl);
        final block = (it.blockIndex >= 0 && it.blockIndex < _blocks.length)
            ? _blocks[it.blockIndex]
            : null;
        if (!isDataSaver && block != null) {
          _attachImageAspectListener(imageUrl, block);
        }

        if (isDataSaver) {
          return _readerIllustrationPlaceholder(
            imageUrl: imageUrl,
            height: availH,
            width: contentW,
          );
        }

        double hitW, hitH;
        final aspect = it.aspect ?? block?.aspect;
        if (aspect != null && aspect > 0) {
          hitH = availH;
          hitW = hitH * aspect;
          if (hitW > contentW) {
            hitW = contentW;
            hitH = hitW / aspect;
          }
        } else {
          hitW = contentW * 0.72;
          hitH = availH * 0.72;
        }
        return Stack(
          alignment: Alignment.center,
          children: [
            Container(
              width: contentW,
              height: availH,
              clipBehavior: Clip.antiAlias,
              decoration: BoxDecoration(borderRadius: BorderRadius.circular(8)),
              child: CachedNetworkImage(
                fadeOutDuration: AppMotion.duration(context, 220),
                cacheManager: YomiruIllustrationCache.manager,
                cacheKey: YomiruIllustrationCache.keyFor(imageUrl),
                fadeInDuration: AppMotion.duration(context, 150),
                imageUrl: imageUrl,
                width: contentW,
                height: availH,
                memCacheWidth: imageCacheDimension(context, contentW),
                fit: BoxFit.contain,
                placeholder: (_, __) => ContentStateView(
                    message: '正在加载图片…', loading: true, color: _textColor),
                errorWidget: (_, __, ___) => ContentStateView(
                    message: '图片加载失败，点按进入查看器重试',
                    icon: Icons.broken_image_outlined,
                    color: _textColor),
              ),
            ),
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => _showImageViewer(imageUrl),
              child: SizedBox(width: hitW, height: hitH),
            ),
          ],
        );
      });
    } else if (it.isDivider) {
      return Padding(
        padding: EdgeInsets.only(bottom: _typography.paragraphSpacing),
        child: SizedBox(
          height: 24,
          child: Center(
            child: Divider(
              height: 1,
              thickness: 1,
              color: _textColor.withValues(alpha: 0.25),
            ),
          ),
        ),
      );
    } else {
      return Padding(
        padding: EdgeInsets.only(bottom: _typography.paragraphSpacing),
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onDoubleTap: _isListeningActive
              ? () {
                  _suppressNextTextTap = true;
                  unawaited(_toggleTtsAtBlock(it.blockIndex));
                }
              : null,
          child: Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: _textPointerDown,
            onPointerMove: _textPointerMove,
            onPointerUp: _textPointerUp,
            onPointerCancel: _textPointerCancel,
            child: SelectionArea(
              child: Builder(builder: (_) {
                final isLocked =
                    lockedBody && it.links.isEmpty && it.text == '(本章暂无内容)';
                final textAlign = _effectiveTextAlign(it.structured?.align,
                    isHeading: it.structured?.isHeading ?? false);
                Widget textWidget = _TrackedTextSpanWidget(
                  buildSpan: (recognizers) {
                    if (isLocked) {
                      return TextSpan(
                        text: '本章需要轻币解锁',
                        style: _bodyTextStyle,
                      );
                    } else if (it.structured != null) {
                      return it.structured!.buildTextSpan(
                        baseStyle: _bodyTextStyle,
                        linkColor: _linkColor,
                        backgroundColor: _bgColor,
                        onLinkTap: (url) {
                          _suppressNextTextTap = true;
                          _openLink(url);
                        },
                        onFootnoteTap: _showFootnote,
                        recognizers: recognizers,
                        forMeasurement: false,
                      );
                    } else {
                      return withReaderIndent(
                        TextSpan(
                          style: _bodyTextStyle,
                          children: _spans(it.text, it.links,
                              recognizers: recognizers),
                        ),
                        _bodyTextStyle,
                      );
                    }
                  },
                  buildWidget: (span) => it.structured != null && !isLocked
                      ? _structuredTextWidget(
                          it.structured!,
                          span,
                          textAlign: textAlign,
                        )
                      : Text.rich(
                          span,
                          textScaler: _readerTextScaler,
                          locale: _readerLocale,
                          textAlign: textAlign,
                        ),
                );
                if (_isTtsBlockHighlighted(it.blockIndex)) {
                  textWidget = DecoratedBox(
                    decoration: BoxDecoration(
                      color: _linkColor.withValues(alpha: .12),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: textWidget,
                  );
                }

                if (it.structured?.isBlockquote == true) {
                  final outerIndent =
                      math.max(0.0, it.structured!.indent - 14.0);
                  textWidget = Container(
                    margin: outerIndent > 0
                        ? EdgeInsets.only(left: outerIndent)
                        : null,
                    decoration: BoxDecoration(
                      border: Border(
                        left: BorderSide(
                          color: _linkColor.withValues(alpha: 0.6),
                          width: 3,
                        ),
                      ),
                    ),
                    padding: const EdgeInsets.only(left: 11),
                    child: textWidget,
                  );
                } else if ((it.structured?.indent ?? 0) > 0) {
                  textWidget = Padding(
                    padding: EdgeInsets.only(left: it.structured!.indent),
                    child: textWidget,
                  );
                }

                return textWidget;
              }),
            ),
          ),
        ),
      );
    }
  }

  // ==================== 章末导航 / 目录 / 本卷评论 ====================

  /// 付费章节:试读内容下方的解锁卡片(轻币价格 + 余额,免弹窗直接解锁)
  Widget _unlockCard() {
    final accent = _linkColor;
    return Padding(
      padding: const EdgeInsets.only(top: 14, bottom: 6),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
        decoration: BoxDecoration(
          color: _isDarkBg
              ? Colors.white.withValues(alpha: 0.05)
              : _textColor.withValues(alpha: 0.045),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: accent.withValues(alpha: 0.55)),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(Icons.lock_rounded, size: 18, color: accent),
            const SizedBox(width: 8),
            Text('本章需要轻币解锁',
                style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: _textColor)),
          ]),
          const SizedBox(height: 12),
          Row(children: [
            Icon(Icons.monetization_on_outlined, size: 18, color: accent),
            const SizedBox(width: 6),
            Text('$_coinPrice 轻币',
                style: TextStyle(
                    fontSize: 14, fontWeight: FontWeight.bold, color: accent)),
            if (_coins >= 0) ...[
              const SizedBox(width: 12),
              Text('余额 $_coins',
                  style: TextStyle(
                      fontSize: 12.5,
                      color: _textColor.withValues(alpha: 0.55))),
            ],
          ]),
          const SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 12)),
              onPressed: _unlocking ? null : _unlock,
              icon: _unlocking
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: MotionProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.lock_open_rounded, size: 18),
              label: Text(_unlocking ? '解锁中…' : '解锁本章($_coinPrice 轻币)'),
            ),
          ),
        ]),
      ),
    );
  }

  /// 章末的 上一章/下一章(首章只显下一章,末章只显上一章)
  Widget _chapterEndNav() {
    final style = OutlinedButton.styleFrom(
      foregroundColor: _textColor,
      side: BorderSide(color: _textColor.withValues(alpha: 0.35), width: 1),
      padding: const EdgeInsets.symmetric(vertical: 14),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    );
    Widget btn(IconData icon, String label, String? title, VoidCallback onTap) {
      return Expanded(
        child: OutlinedButton.icon(
          style: style,
          onPressed: onTap,
          icon: Icon(icon, size: 18),
          label: Text(
            title == null || title.isEmpty ? label : '$label\n$title',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 13),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(top: 20, bottom: 24),
      child: Row(children: [
        if (_prevId != null)
          btn(Icons.chevron_left_rounded, '上一章', _prevTitle,
              () => _open(_prevId!, _prevTitle ?? '', volumeId: _prevVolumeId)),
        if (_prevId != null && _nextId != null) const SizedBox(width: 12),
        if (_nextId != null)
          btn(Icons.chevron_right_rounded, '下一章', _nextTitle,
              () => _open(_nextId!, _nextTitle ?? '', volumeId: _nextVolumeId)),
      ]),
    );
  }

  void _openVolumeComments() {
    Navigator.push(
      context,
      MaterialPageRoute(
          builder: (_) => CommentsPage(
                bookId: widget.bookId,
                bookTitle: widget.bookTitle,
                volumeId: _effectiveVolumeId,
              )),
    );
  }

  void _showCatalog() {
    showModalBottomSheet<void>(
      sheetAnimationStyle: AppMotion.style(context),
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28))),
      clipBehavior: Clip.antiAlias,
      builder: (_) => SizedBox(
        height: MediaQuery.of(context).size.height * 0.7,
        child: ReaderCatalogSheet(
          bookId: widget.bookId,
          volumeId: _effectiveVolumeId,
          currentChapterId: widget.chapterId,
          currentChapterNo: _detail?.chapterNo ?? 0,
          onPick: (chapterId, title, volumeId) {
            Navigator.pop(context);
            _open(chapterId, title, volumeId: volumeId);
          },
        ),
      ),
    );
  }

  // ==================== 界面 ====================

  bool _isDoubleColumn([double? viewportWidth]) {
    if (!_paged) return false;
    final w = viewportWidth ??
        (_scrollLayoutWidth > 0
            ? _scrollLayoutWidth
            : (MediaQuery.maybeSizeOf(context)?.width ?? 390.0));
    return switch (_typography.columnMode) {
      ReaderColumnMode.single => false,
      ReaderColumnMode.doubleColumn => true,
      ReaderColumnMode.auto => w >= 640.0,
    };
  }

  TextAlign _effectiveTextAlign(TextAlign? blockAlign,
      {bool isHeading = false}) {
    if (blockAlign != null && blockAlign != TextAlign.start) {
      return blockAlign;
    }
    if (isHeading) {
      return blockAlign ?? TextAlign.start;
    }
    if (_typography.justify) {
      return TextAlign.justify;
    }
    return blockAlign ?? TextAlign.start;
  }

  EdgeInsets get _bodyPadding {
    final size = MediaQuery.maybeSizeOf(context);
    final sw =
        _scrollLayoutWidth > 0 ? _scrollLayoutWidth : (size?.width ?? 390.0);
    final sh = size?.height ?? 844.0;
    return _typography.computePadding(
      screenWidth: sw,
      screenHeight: sh,
      isDoubleColumn: _isDoubleColumn(sw),
    );
  }

  /// 正文链接区间 → InlineSpan(链接用主题色+下划线,点击系统浏览器打开)
  List<InlineSpan> _spansFor(_BodyBlock b,
          {List<GestureRecognizer>? recognizers}) =>
      _spans(b.text, b.links, recognizers: recognizers);

  List<InlineSpan> _spans(String text, List<(int, int, String)> links,
      {List<GestureRecognizer>? recognizers}) {
    final tokens = <(int, int, String?, String?)>[];
    for (final (start, end, url) in links) {
      tokens.add((start, end, url, null));
    }
    for (final match in _readerFootnoteReferencePattern.allMatches(text)) {
      final reference = match.group(1)?.trim();
      final isDefinitionLine = match.start == 0 &&
          reference != null &&
          _footnoteDefinition(reference) == text.substring(match.end).trim();
      if (reference != null &&
          reference.isNotEmpty &&
          !isDefinitionLine &&
          _footnoteDefinition(reference) != null) {
        tokens.add((match.start, match.end, null, reference));
      }
    }
    if (tokens.isEmpty) return [TextSpan(text: text)];
    tokens.sort((a, b) {
      final startOrder = a.$1.compareTo(b.$1);
      if (startOrder != 0) return startOrder;
      // If malformed source overlaps a URL and a note marker, preserve the URL.
      return (a.$3 == null ? 1 : 0).compareTo(b.$3 == null ? 1 : 0);
    });

    final out = <InlineSpan>[];
    final linkStyle = TextStyle(
        color: _linkColor,
        decoration: TextDecoration.underline,
        decorationColor: _linkColor);
    var pos = 0;
    for (final (start, end, url, reference) in tokens) {
      if (start < pos || end <= start || end > text.length) continue;
      if (start > pos) out.add(TextSpan(text: text.substring(pos, start)));
      if (reference != null) {
        final tap = TapGestureRecognizer()
          ..onTap = () => _showFootnote(reference);
        recognizers?.add(tap);
        out.add(TextSpan(
          text: text.substring(start, end),
          style: linkStyle.copyWith(fontSize: _fontSize * 0.75),
          recognizer: tap,
        ));
      } else if (url != null) {
        final tap = TapGestureRecognizer()
          ..onTap = () {
            _suppressNextTextTap = true;
            _openLink(url);
          };
        recognizers?.add(tap);
        out.add(TextSpan(
          text: text.substring(start, end),
          style: linkStyle,
          recognizer: tap,
        ));
      }
      pos = end;
    }
    if (pos < text.length) out.add(TextSpan(text: text.substring(pos)));
    return out;
  }

  // ==================== 翻页模式 ====================

  TextStyle get _bodyTextStyle => resolveStructuredTextStyle(
      context,
      TextStyle(
          fontFamily: ReaderFontService.instance.activeFontFamily.value,
          fontSize: _fontSize,
          height: _typography.lineHeight,
          fontWeight: _typography.weight.fontWeight,
          color: _textColor,
          letterSpacing: _typography.letterSpacing,
          wordSpacing:
              _typography.wordSpacing > 0 ? _typography.wordSpacing : null),
      // This State's context is above Scaffold's DefaultTextStyle. Resolve
      // from the same Material body style, never from the error-text fallback.
      inheritedStyle: Theme.of(context).textTheme.bodyMedium);

  TextScaler get _readerTextScaler => MediaQuery.textScalerOf(context);

  Locale? get _readerLocale => Localizations.maybeLocaleOf(context);

  /// 把整章正文切分成翻页页面
  void _buildPages(double viewW, double viewH) {
    final isDouble = _isDoubleColumn(viewW);
    final pad = _bodyPadding;
    final totalContentW = (viewW - pad.left - pad.right).clamp(80.0, 3000.0);
    final contentH = (viewH - pad.top - pad.bottom).clamp(120.0, 4000.0);
    const columnGap = 32.0;
    final columnW = isDouble
        ? ((totalContentW - columnGap) / 2.0).clamp(60.0, 2000.0)
        : totalContentW;

    final key = _pagedKey;
    if (key == null) return;
    final pages = _pageLayouts.resolve(key, () {
      final pages = <_Page>[];
      final gap = _typography.paragraphSpacing;

      if (!isDouble) {
        var cur = <_PageItem>[];
        var used = 0.0;
        void flush() {
          if (cur.isNotEmpty) {
            pages.add(_Page(cur));
            cur = [];
            used = 0;
          }
        }

        for (var blockIndex = 0; blockIndex < _blocks.length; blockIndex++) {
          final b = _blocks[blockIndex];
          if (b.image != null) {
            flush();
            pages.add(_Page([
              _PageItem.image(b.image!,
                  aspect: b.aspect, blockIndex: blockIndex)
            ]));
            continue;
          }
          if (b.isDivider) {
            const dividerHeight = 24.0;
            if (used > 0 && used + dividerHeight + gap > contentH) flush();
            cur.add(_PageItem.divider(blockIndex: blockIndex));
            used += dividerHeight + gap;
            continue;
          }
          if (b.text.trim().isEmpty) continue; // 空文本块不占页

          final lines = _textLineRanges(b, columnW);
          var lineIndex = 0;
          while (lineIndex < lines.length) {
            final first = lines[lineIndex];
            if (used > 0 && used + first.height + gap > contentH) flush();

            final chunkStart = first.start;
            var chunkEnd = chunkStart;
            var chunkHeight = 0.0;
            while (lineIndex < lines.length) {
              final line = lines[lineIndex];
              final nextHeight = chunkHeight + line.height + gap;
              if (chunkHeight > 0 && used + nextHeight > contentH) break;
              if (chunkHeight == 0 &&
                  used > 0 &&
                  used + line.height + gap > contentH) {
                flush();
                break;
              }
              chunkHeight += line.height;
              chunkEnd = line.end;
              lineIndex++;
            }
            if (chunkHeight <= 0 || chunkEnd <= chunkStart) continue;

            cur.add(_PageItem.text(
              b.text.substring(chunkStart, chunkEnd),
              _remapLinks(b.links, chunkStart, chunkEnd),
              blockIndex: blockIndex,
              startOffset: chunkStart,
              endOffset: chunkEnd,
              structured: b.structured?.slice(chunkStart, chunkEnd),
            ));
            used += chunkHeight + gap;
          }
        }
        flush();
      } else {
        // 双栏模式：左栏排满排右栏，两栏排满进下一页；插画整页独占跨栏
        var curLeft = <_PageItem>[];
        var curRight = <_PageItem>[];
        var curCol = 0; // 0 = left, 1 = right
        var used = 0.0;

        void flushPage() {
          if (curLeft.isNotEmpty || curRight.isNotEmpty) {
            pages.add(_Page(curLeft, rightItems: curRight));
            curLeft = [];
            curRight = [];
            curCol = 0;
            used = 0;
          }
        }

        void nextColumn() {
          if (curCol == 0) {
            curCol = 1;
            used = 0;
          } else {
            flushPage();
          }
        }

        for (var blockIndex = 0; blockIndex < _blocks.length; blockIndex++) {
          final b = _blocks[blockIndex];
          if (b.image != null) {
            flushPage();
            // 插画整页独占跨栏展示
            pages.add(_Page([
              _PageItem.image(b.image!,
                  aspect: b.aspect, blockIndex: blockIndex)
            ]));
            continue;
          }
          if (b.isDivider) {
            const dividerHeight = 24.0;
            if (used > 0 && used + dividerHeight + gap > contentH) {
              nextColumn();
            }
            final targetList = curCol == 0 ? curLeft : curRight;
            targetList.add(_PageItem.divider(blockIndex: blockIndex));
            used += dividerHeight + gap;
            continue;
          }
          if (b.text.trim().isEmpty) continue;

          final lines = _textLineRanges(b, columnW);
          var lineIndex = 0;
          while (lineIndex < lines.length) {
            final first = lines[lineIndex];
            if (used > 0 && used + first.height + gap > contentH) {
              nextColumn();
            }

            final chunkStart = first.start;
            var chunkEnd = chunkStart;
            var chunkHeight = 0.0;
            while (lineIndex < lines.length) {
              final line = lines[lineIndex];
              final nextHeight = chunkHeight + line.height + gap;
              if (chunkHeight > 0 && used + nextHeight > contentH) break;
              if (chunkHeight == 0 &&
                  used > 0 &&
                  used + line.height + gap > contentH) {
                nextColumn();
                break;
              }
              chunkHeight += line.height;
              chunkEnd = line.end;
              lineIndex++;
            }
            if (chunkHeight <= 0 || chunkEnd <= chunkStart) continue;

            final targetList = curCol == 0 ? curLeft : curRight;
            targetList.add(_PageItem.text(
              b.text.substring(chunkStart, chunkEnd),
              _remapLinks(b.links, chunkStart, chunkEnd),
              blockIndex: blockIndex,
              startOffset: chunkStart,
              endOffset: chunkEnd,
              structured: b.structured?.slice(chunkStart, chunkEnd),
            ));
            used += chunkHeight + gap;
          }
        }
        flushPage();
      }

      if (_locked && !_unlocked) pages.add(_Page(const [], unlockCard: true));
      pages.add(_Page(const [], chapterEnd: true));
      return pages;
    });
    _pages = pages;
    _builtPagedKey = _pagedKey;
    // 只使用正文锚点定位，不再把旧页码/百分比当作第二个位置来源。
    final currentAnchor = _positionController.value;
    final restoreAnchor = _normalizeAnchor(
        _pendingPagedAnchor ?? currentAnchor ?? _anchorForProgress(_progress));
    final restoreProgress = _progressForAnchor(restoreAnchor);
    final transitionId = _pendingPositionTransitionId;
    final layoutKey = _pagedKey;
    final total = pages.length - 1;
    final target = _pageForAnchor(restoreAnchor, pages) ??
        (total <= 0 ? 0 : (restoreProgress * total).round().clamp(0, total));
    _pageIndex = target;
    _publishPosition(restoreAnchor,
        transitionId: transitionId,
        persist: false,
        syncUi: transitionId == null);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !_paged ||
          _pagedKey != layoutKey ||
          (transitionId != null &&
              _positionController.transitionId != transitionId)) {
        return;
      }
      if (_pageController.hasClients) {
        _pageController.jumpToPage(target);
      }
      if (_restoringPagedProgress) {
        // PageView 首次挂载会先发出第 0 页回调；等目标页落位后再恢复
        // 正常的翻页进度更新，避免模式切换覆盖保存的百分比。
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted ||
              !_paged ||
              _pagedKey != layoutKey ||
              (transitionId != null &&
                  _positionController.transitionId != transitionId)) {
            return;
          }
          if (transitionId != null) {
            _completePositionTransition(transitionId, restoreAnchor);
            if (_pendingPositionTransitionId == transitionId) {
              _pendingPositionTransitionId = null;
            }
          }
          _pendingPagedAnchor = null;
          _restoringPagedProgress = false;
        });
      }
    });
  }

  /// 测量正文的实际行边界。分页与 Text.rich 使用相同的缩放和 locale,
  /// 避免 iOS 上测量高度与最终渲染高度不一致。
  List<({int start, int end, double height})> _textLineRanges(
      _BodyBlock b, double w) {
    final effectiveW =
        (b.indent > 0) ? (w - b.indent).clamp(80.0, 2000.0).toDouble() : w;
    final TextSpan span;
    if (b.structured != null) {
      span = b.structured!.buildTextSpan(
        baseStyle: _bodyTextStyle,
        linkColor: _linkColor,
        backgroundColor: _bgColor,
        forMeasurement: true,
      );
    } else {
      span = withReaderIndent(
          TextSpan(text: b.text, style: _bodyTextStyle), _bodyTextStyle);
    }

    final tp = TextPainter(
      text: span,
      textDirection: TextDirection.ltr,
      textScaler: _readerTextScaler,
      locale: _readerLocale,
      textAlign: _effectiveTextAlign(b.textAlign, isHeading: b.isHeading),
    );
    setReaderIndentDimensions(tp);
    tp.layout(maxWidth: effectiveW);
    final lms = tp.computeLineMetrics();
    if (lms.isEmpty) {
      final height = tp.height;
      tp.dispose();
      return [(start: 0, end: b.text.length, height: height)];
    }
    int lineEnd(int idx) {
      final pos = tp.getPositionForOffset(Offset(0, lms[idx].baseline));
      return tp.getLineBoundary(pos).end;
    }

    final out = <({int start, int end, double height})>[];
    var start = 0;
    for (var lineIndex = 0; lineIndex < lms.length; lineIndex++) {
      final end = lineEnd(lineIndex).clamp(start, b.text.length);
      if (end > start) {
        out.add((start: start, end: end, height: lms[lineIndex].height));
        start = end;
      }
    }
    if (start < b.text.length) {
      final tail = b.text.substring(start);
      out.add((
        start: start,
        end: b.text.length,
        height: _measureText(
          tail,
          effectiveW,
          structured: b.structured?.slice(start, b.text.length),
        ),
      ));
    }
    tp.dispose();
    return out;
  }

  /// 链接区间裁剪重映射到子串坐标
  List<(int, int, String)> _remapLinks(
      List<(int, int, String)> links, int start, int end) {
    final out = <(int, int, String)>[];
    for (final (s, e, url) in links) {
      if (e <= start || s >= end) continue;
      final ns = (s - start).clamp(0, end - start);
      final ne = (e - start).clamp(ns, end - start);
      if (ne > ns) out.add((ns, ne, url));
    }
    return out;
  }

  double _measureText(String text, double w, {StructuredBlock? structured}) {
    final TextSpan span;
    if (structured != null) {
      span = structured.buildTextSpan(
        baseStyle: _bodyTextStyle,
        linkColor: _linkColor,
        backgroundColor: _bgColor,
        forMeasurement: true,
      );
    } else {
      span = withReaderIndent(
          TextSpan(text: text, style: _bodyTextStyle), _bodyTextStyle);
    }
    final tp = TextPainter(
      text: span,
      textDirection: TextDirection.ltr,
      textScaler: _readerTextScaler,
      locale: _readerLocale,
      textAlign: _effectiveTextAlign(structured?.align,
          isHeading: structured?.isHeading ?? false),
    );
    setReaderIndentDimensions(tp);
    tp.layout(maxWidth: w);
    final height = tp.height;
    tp.dispose();
    return height;
  }

  /// 分享本章:系统分享菜单,内容为小说链接
  Future<void> _share() async {
    final url =
        'https://www.lightnovel.fun/reader/${widget.bookId}/${widget.chapterId}';
    try {
      // iPad 的 UIActivityViewController 使用 popover,必须传入分享按钮
      // 自身在 controller.view 坐标系中的有效矩形,不能使用页面根 context。
      final renderObject = _shareButtonKey.currentContext?.findRenderObject();
      if (renderObject is! RenderBox || !renderObject.hasSize) {
        if (mounted) showLkError(context, '分享按钮暂不可用,请稍后重试');
        return;
      }
      final sharePositionOrigin =
          renderObject.localToGlobal(Offset.zero) & renderObject.size;
      if (sharePositionOrigin.isEmpty) {
        if (mounted) showLkError(context, '分享按钮暂不可用,请稍后重试');
        return;
      }
      await Share.share(
        url,
        subject: _title,
        sharePositionOrigin: sharePositionOrigin,
      );
    } catch (e) {
      if (mounted) showLkError(context, '分享失败: $e');
    }
  }

  Future<void> _turnPrev() async {
    if (!_pageController.hasClients) return;
    final current = _pendingPageTarget ?? _pageIndex;
    final target = (current - 1).clamp(0, _pages.length - 1);
    if (target == current) {
      if (_chrome && mounted) {
        setState(() => _chrome = false);
        _applyImmersive();
      }
      return;
    }
    if (_isListeningActive) {
      _pauseTtsAutoFollow(scheduleAutoResume: true);
    }
    _pendingPageTarget = target;
    try {
      await AppMotion.pageTo(context, _pageController, target);
    } finally {
      if (_pendingPageTarget == target) _pendingPageTarget = null;
    }
  }

  Future<void> _turnNext() async {
    if (!_pageController.hasClients) return;
    final current = _pendingPageTarget ?? _pageIndex;
    final target = (current + 1).clamp(0, _pages.length - 1);
    if (target == current) {
      if (_chrome && mounted) {
        setState(() => _chrome = false);
        _applyImmersive();
      }
      return;
    }
    if (_isListeningActive) {
      _pauseTtsAutoFollow(scheduleAutoResume: true);
    }
    _pendingPageTarget = target;
    try {
      await AppMotion.pageTo(context, _pageController, target);
    } finally {
      if (_pendingPageTarget == target) _pendingPageTarget = null;
    }
  }

  Widget _ttsResumeFollowPill(
    BuildContext context, {
    required bool visible,
    required double bottomOffset,
  }) {
    final cs = Theme.of(context).colorScheme;
    return AnimatedPositioned(
      duration: AppMotion.duration(context, 200),
      curve: Curves.easeOutCubic,
      left: 0,
      right: 0,
      bottom: visible ? bottomOffset : bottomOffset - 16,
      child: IgnorePointer(
        ignoring: !visible,
        child: Center(
          child: AnimatedSwitcher(
            duration: AppMotion.duration(context, 180),
            child: visible
                ? Material(
                    key: const ValueKey('reader-tts-resume-follow'),
                    color: cs.primaryContainer,
                    elevation: 3,
                    shadowColor: cs.shadow.withValues(alpha: 0.25),
                    shape: StadiumBorder(
                      side: BorderSide(
                        color: cs.outlineVariant.withValues(alpha: 0.5),
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: () => _resumeTtsAutoFollow(),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 10,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.my_location_rounded,
                              size: 18,
                              color: cs.onPrimaryContainer,
                            ),
                            const SizedBox(width: 8),
                            Text(
                              '回到朗读位置',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: cs.onPrimaryContainer,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        ),
      ),
    );
  }

  void _textPointerDown(PointerDownEvent event) {
    _textPointerStart = event.position;
    _textPointerDownAt = DateTime.now();
    _textPointerMoved = false;
    _textPointerHandled = false;
  }

  void _textPointerMove(PointerMoveEvent event) {
    final down = _textPointerStart;
    if (down != null && (event.position - down).distance > 12) {
      _textPointerMoved = true;
    }
  }

  void _textPointerCancel(PointerCancelEvent event) {
    _textPointerStart = null;
    _textPointerDownAt = null;
    _textPointerMoved = false;
    _textPointerHandled = false;
  }

  void _textPointerUp(PointerUpEvent event) {
    final startedAt = _textPointerDownAt;
    final moved = _textPointerMoved;
    _textPointerStart = null;
    _textPointerDownAt = null;
    _textPointerMoved = false;
    if (startedAt == null || moved) return;
    // 长按交给 SelectionArea，避免破坏正文复制。
    if (DateTime.now().difference(startedAt) >
        const Duration(milliseconds: 350)) {
      return;
    }

    _textPointerHandled = true;
    final tapSerial = ++_textTapSerial;
    final position = event.position;
    // 等手势竞技场和链接识别器处理完本次事件，再执行阅读器手势。
    scheduleMicrotask(() {
      if (!mounted || tapSerial != _textTapSerial) return;
      _textPointerHandled = false;
      if (_suppressNextTextTap) {
        _suppressNextTextTap = false;
        return;
      }
      _handleBodyTap(position);
    });
  }

  void _handleBodyTap(Offset position) {
    if (!mounted || !_readerInputActive || _isEditingIndicators) return;
    final width = MediaQuery.of(context).size.width;
    if (_paged) {
      if (position.dx < width / 3) {
        _turnPrev();
        return;
      }
      if (position.dx > width * 2 / 3) {
        _turnNext();
        return;
      }
    } else if (_tapTurn) {
      if (position.dx < width / 3) {
        _pageUp();
        return;
      }
      if (position.dx > width * 2 / 3) {
        _pageDown();
        return;
      }
    }
    if (mounted) {
      setState(() => _chrome = !_chrome);
      _applyImmersive();
    }
  }

  @override
  Widget build(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncVolumeKeys();
    });
    final locked = _locked && !_unlocked;
    final lockedBody = locked && _blocks.length == 1;
    final barColor = _bgColor.withValues(alpha: 0.96);
    final padTop = MediaQuery.of(context).padding.top;
    // 未隐藏系统栏时避开状态栏；隐藏状态栏时仅在刘海/灵动岛等高挖孔屏保留额外安全余量。
    final viewTopPadding = _hideBar
        ? math.max(0.0, MediaQuery.viewPaddingOf(context).top - 16.0)
        : padTop;
    // ReaderSystemUi 始终保留底部导航栏，因此底部始终避开系统导航安全区。
    final viewBottomPadding = MediaQuery.of(context).padding.bottom;
    // System back requires confirmation; the explicit toolbar exit is direct.
    // Both paths stop timing immediately and report in the background.
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        unawaited(_requestExit(result));
      },
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle(
          statusBarColor: Colors.transparent,
          statusBarIconBrightness:
              _isDarkBg ? Brightness.light : Brightness.dark,
          statusBarBrightness: _isDarkBg ? Brightness.dark : Brightness.light,
          systemNavigationBarColor: Colors.transparent,
          systemNavigationBarIconBrightness:
              _isDarkBg ? Brightness.light : Brightness.dark,
          systemNavigationBarContrastEnforced: false,
        ),
        child: Scaffold(
          backgroundColor: _bgColor,
          body: Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: (_) => _markUserInteractingStart(),
            onPointerUp: (_) => _scheduleUserInteractingEnd(),
            onPointerCancel: (_) => _scheduleUserInteractingEnd(),
            child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (d) {
              if (_textPointerHandled) {
                return;
              }
              _handleBodyTap(d.globalPosition);
            },
            child: Stack(
              children: [
                Positioned.fill(
                  child: RepaintBoundary(
                    child: _loading
                        ? ContentStateView(
                            message: '正在加载正文…',
                            loading: true,
                            color: _textColor)
                        : _loadError != null
                            ? _loadErrorView()
                            : LayoutBuilder(builder: (ctx, cons) {
                                final vw = cons.maxWidth;
                                final vh = cons.maxHeight;
                                _scrollLayoutWidth = vw;
                                if (_immersiveWidth != null &&
                                    _immersiveWidth != vw) {
                                  _immersiveHeight = null;
                                  _immersiveWidth = null;
                                }
                                if (!_chrome && _hideBar) {
                                  _immersiveHeight = vh;
                                  _immersiveWidth = vw;
                                }
                                final effectiveVh = (_hideBar &&
                                        _chrome &&
                                        _immersiveHeight != null &&
                                        _immersiveWidth == vw)
                                    ? _immersiveHeight!
                                    : vh;
                                // 翻页模式:内容/排版/尺寸变化时重建分页
                                if (_paged) {
                                  final textScale =
                                      _readerTextScaler.scale(_fontSize);
                                  final locale =
                                      _readerLocale?.toString() ?? '';
                                  final pad = _bodyPadding;
                                  final isDouble = _isDoubleColumn(vw);
                                  final key = ReaderPaginationKey(
                                    content: _blocks,
                                    layout:
                                        '$_fontSize|${_typography.lineHeight}|'
                                        '${_typography.paragraphSpacing}|'
                                        '${_typography.letterSpacing}|'
                                        '${_typography.wordSpacing}|'
                                        '${_typography.firstLineIndentChars}|'
                                        '${_typography.justify}|'
                                        '${pad.left}|${pad.top}|${pad.right}|${pad.bottom}|'
                                        '$isDouble|$vw|$effectiveVh|'
                                        '$viewTopPadding|$viewBottomPadding|'
                                        '$textScale|$locale|$_locked|$_unlocked|$_bodyLayoutStyleKey',
                                  );
                                  if (key != _pagedKey) {
                                    _pagedKey = key;
                                    WidgetsBinding.instance
                                        .addPostFrameCallback((_) {
                                      if (mounted &&
                                          _paged &&
                                          _pagedKey == key) {
                                        _buildPages(
                                            vw,
                                            effectiveVh -
                                                viewTopPadding -
                                                viewBottomPadding);
                                        setState(() {});
                                      }
                                    });
                                  }
                                  if (_builtPagedKey != key) {
                                    return ContentStateView(
                                        message: '正在重新排版…',
                                        loading: true,
                                        color: _textColor);
                                  }
                                  if (_restoringPagedProgress &&
                                      _pendingPositionTransitionId != null) {
                                    final staleTransition =
                                        _pendingPositionTransitionId!;
                                    final fallbackAnchor = _normalizeAnchor(
                                        _pendingPagedAnchor ??
                                            _positionController.value ??
                                            _anchorForProgress(_progress));
                                    WidgetsBinding.instance
                                        .addPostFrameCallback((_) {
                                      if (!mounted ||
                                          !_paged ||
                                          _pendingPositionTransitionId !=
                                              staleTransition) {
                                        return;
                                      }
                                      _pendingPositionTransitionId = null;
                                      _pendingPagedAnchor = null;
                                      _restoringPagedProgress = false;
                                      _completePositionTransition(
                                          staleTransition, fallbackAnchor);
                                    });
                                  }
                                  return _pagedBody(vw, effectiveVh,
                                      viewTopPadding, viewBottomPadding, lockedBody);
                                }
                                return _scrollBody(vw, viewTopPadding,
                                    viewBottomPadding, locked, lockedBody);
                              }),
                  ),
                ),
                if (_cachedRefreshFailed && _chrome)
                  Positioned(
                      top: viewTopPadding + 64,
                      left: 16,
                      right: 16,
                      child: Material(
                          color: _bgColor,
                          elevation: 2,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                            side: BorderSide(
                              color: _textColor.withValues(alpha: 0.14),
                            ),
                          ),
                          child: ListTile(
                              dense: true,
                              title: Text('正在阅读本地缓存，联网刷新失败',
                                  style: TextStyle(
                                      color: _textColor, fontSize: 12)),
                              trailing: TextButton(
                                  onPressed: () {
                                    setState(
                                        () => _cachedRefreshFailed = false);
                                    unawaited(_refreshFromNetwork(0,
                                        cacheOwnerUid: _readerCacheOwnerUid,
                                        cacheGeneration:
                                            ReaderContentCache.generation));
                                  },
                                  child: const Text('重试'))))),
                if (_indicators &&
                    !_chrome &&
                    !_loading &&
                    !_isEditingIndicators)
                  Positioned.fill(
                    child: DefaultTextStyle(
                      style: TextStyle(
                          fontSize: 11,
                          color: _textColor.withValues(alpha: 0.45)),
                      child: ReaderIndicators(
                        position: _indicatorPosition,
                        title: _title,
                        progress: RepaintBoundary(
                            child: _paged
                                ? Text('第 ${_pageIndex + 1}/${_pages.length} 页')
                                : ValueListenableBuilder<double>(
                                    valueListenable: _progressN,
                                    builder: (_, v, __) => Text(
                                        '${(v * 100).toStringAsFixed(1)}%'))),
                        deviceStatus: _hideBar && _loadError == null
                            ? RepaintBoundary(
                                child: ReaderDeviceStatus(
                                    color: _textColor.withValues(alpha: 0.45)))
                            : null,
                      ),
                    ),
                  ),
                if (_isEditingIndicators)
                  Positioned.fill(
                    child: IndicatorEditOverlay(
                      position: _indicatorPosition,
                      title: _title,
                      progress: RepaintBoundary(
                        child: _paged
                            ? Text('第 ${_pageIndex + 1}/${_pages.length} 页',
                                style: TextStyle(
                                    fontSize: _indicatorPosition.bottomFontSize,
                                    fontWeight: FontWeight.bold,
                                    color:
                                        Theme.of(context).colorScheme.primary))
                            : ValueListenableBuilder<double>(
                                valueListenable: _progressN,
                                builder: (_, v, __) => Text(
                                    '${(v * 100).toStringAsFixed(1)}%',
                                    style: TextStyle(
                                        fontSize:
                                            _indicatorPosition.bottomFontSize,
                                        fontWeight: FontWeight.bold,
                                        color: Theme.of(context)
                                            .colorScheme
                                            .primary))),
                      ),
                      deviceStatus: _hideBar && _loadError == null
                          ? RepaintBoundary(
                              child: ReaderDeviceStatus(
                                  fontSize: _indicatorPosition.bottomFontSize,
                                  color: Theme.of(context).colorScheme.primary))
                          : null,
                      onChanged: (pos) =>
                          setState(() => _indicatorPosition = pos),
                      onSave: () {
                        setState(() => _isEditingIndicators = false);
                        _applyImmersive();
                        unawaited(ReaderPrefs.saveIndicatorPosition(
                            _indicatorPosition));
                        showFloatingPrompt(context, '指示器位置已保存');
                      },
                      onCancel: () {
                        setState(() {
                          _isEditingIndicators = false;
                          _indicatorPosition = _savedIndicatorPosition;
                        });
                        _applyImmersive();
                      },
                      onReset: () {
                        setState(() =>
                            _indicatorPosition = const IndicatorPosition());
                      },
                    ),
                  ),
                // 滚动暂停 TTS 跟随时的恢复聚焦悬浮按钮
                _ttsResumeFollowPill(
                  context,
                  visible: _ttsFollowPaused &&
                      _isListeningActive &&
                      !_loading &&
                      _loadError == null &&
                      !_isEditingIndicators,
                  bottomOffset:
                      (_chrome ? 132.0 : 24.0) + viewBottomPadding,
                ),
                // 顶栏
                AnimatedPositioned(
                  duration: AppMotion.duration(context, 200),
                  curve: Curves.easeOut,
                  top: _chrome ? 0 : -(padTop + 100),
                  left: 0,
                  right: 0,
                  child: IgnorePointer(
                    ignoring: !_chrome,
                    child: ExcludeSemantics(
                      excluding: !_chrome,
                      child: RepaintBoundary(
                        child: Container(
                          color: barColor,
                          child: SafeArea(
                            bottom: false,
                            child: Row(
                              children: [
                                IconButton(
                                  tooltip: '返回',
                                  icon: Icon(Icons.chevron_left_rounded,
                                      color: _textColor),
                                  onPressed: () => unawaited(_exitReader(null)),
                                ),
                                Expanded(
                                  child: Text(
                                    _title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                        fontSize: 15,
                                        fontWeight: FontWeight.w600,
                                        color: _textColor),
                                  ),
                                ),
                                if (_isTtsPlatformSupported)
                                  IconButton(
                                    tooltip: '系统朗读',
                                    icon: Icon(
                                      Icons.record_voice_over_rounded,
                                      size: 22,
                                      color: _isListeningActive
                                          ? _linkColor
                                          : _textColor,
                                    ),
                                    onPressed: _showTtsSheet,
                                  ),
                                IconButton(
                                  tooltip: '本章书签',
                                  icon: Icon(Icons.bookmark_outline_rounded,
                                      size: 22, color: _textColor),
                                  onPressed: _showBookmarks,
                                ),
                                IconButton(
                                  key: _shareButtonKey,
                                  tooltip: '分享',
                                  icon: Icon(Icons.ios_share_rounded,
                                      size: 22, color: _textColor),
                                  onPressed: _share,
                                ),
                                IconButton(
                                  tooltip: '本卷评论',
                                  icon: Icon(Icons.chat_bubble_outline_rounded,
                                      size: 22, color: _textColor),
                                  onPressed: _openVolumeComments,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                // 底栏:上一章 / 设置+目录 / 下一章
                AnimatedPositioned(
                  duration: AppMotion.duration(context, 200),
                  curve: Curves.easeOut,
                  bottom:
                      _chrome ? 0 : -(MediaQuery.paddingOf(context).bottom + 220),
                  left: 0,
                  right: 0,
                  child: IgnorePointer(
                    ignoring: !_chrome,
                    child: ExcludeSemantics(
                      excluding: !_chrome,
                      child: RepaintBoundary(
                        child: Container(
                          color: barColor,
                          child: SafeArea(
                            top: false,
                            bottom: false,
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _readerProgressBar(),
                                Padding(
                                  padding: EdgeInsets.fromLTRB(
                                    0,
                                    4,
                                    0,
                                    bottomBarSafePadding(context, base: 4),
                                  ),
                                  child: Row(
                                    children: [
                                      _cornerChapterBtn(
                                          Icons.chevron_left_rounded,
                                          '上一章',
                                          _prevId != null, () {
                                        if (_prevId != null) {
                                          _open(_prevId!, _prevTitle ?? '',
                                              volumeId: _prevVolumeId);
                                        }
                                      }),
                                      Expanded(
                                        child: Wrap(
                                          alignment: WrapAlignment.center,
                                          crossAxisAlignment:
                                              WrapCrossAlignment.center,
                                          children: [
                                            if (_locked && !_unlocked)
                                              Padding(
                                                padding: const EdgeInsets.only(
                                                    right: 4),
                                                child: Icon(
                                                    Icons.lock_outline_rounded,
                                                    size: 16,
                                                    color: _textColor),
                                              ),
                                            IconButton(
                                              tooltip: '阅读设置',
                                              icon: Icon(Icons.settings_rounded,
                                                  size: 22, color: _textColor),
                                              onPressed: _showSettings,
                                            ),
                                            TextButton.icon(
                                              onPressed: _showCatalog,
                                              icon: Icon(Icons.menu_book_rounded,
                                                  size: 18, color: _textColor),
                                              label: Text('目录',
                                                  style: TextStyle(
                                                      fontSize: 13,
                                                      color: _textColor)),
                                            ),
                                          ],
                                        ),
                                      ),
                                      _cornerChapterBtn(
                                          Icons.chevron_right_rounded,
                                          '下一章',
                                          _nextId != null, () {
                                        if (_nextId != null) {
                                          _open(_nextId!, _nextTitle ?? '',
                                              volumeId: _nextVolumeId);
                                        }
                                      }),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
    );
  }
}

/// 跟踪并回收每次重排创建的 [TapGestureRecognizer]，避免切换章节或滚动重建时泄漏。
class _TrackedTextSpanWidget extends StatefulWidget {
  const _TrackedTextSpanWidget({
    required this.buildSpan,
    required this.buildWidget,
  });

  final TextSpan Function(List<GestureRecognizer> recognizers) buildSpan;
  final Widget Function(TextSpan span) buildWidget;

  @override
  State<_TrackedTextSpanWidget> createState() => _TrackedTextSpanWidgetState();
}

class _TrackedTextSpanWidgetState extends State<_TrackedTextSpanWidget> {
  final List<GestureRecognizer> _recognizers = [];

  void _disposeRecognizers() {
    for (final recognizer in _recognizers) {
      recognizer.dispose();
    }
    _recognizers.clear();
  }

  @override
  void dispose() {
    _disposeRecognizers();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _disposeRecognizers();
    final span = widget.buildSpan(_recognizers);
    return widget.buildWidget(span);
  }
}

class _UnavailableReaderCustomPreviewPlayer implements CustomTtsPreviewPlayer {
  @override
  Future<void> dispose() async {}

  @override
  Future<void> play(Uint8List mp3Bytes) async {
    throw const CustomTtsError(
      CustomTtsErrorCode.invalidConfiguration,
      '音频服务尚未初始化，配置保存后可在阅读器中试听',
    );
  }

  @override
  Future<void> stop() async {}
}

({String snippet, int contextOffset}) _safeUtf16BookmarkSlice(
  String text,
  int rawOffset,
) {
  bool isHigh(int u) => u >= 0xd800 && u <= 0xdbff;
  bool isLow(int u) => u >= 0xdc00 && u <= 0xdfff;

  final offset = rawOffset.clamp(0, text.length);
  var start = (offset - 24).clamp(0, text.length);
  var end = (offset + 24).clamp(start, text.length);
  if (start > 0 &&
      start < text.length &&
      isLow(text.codeUnitAt(start)) &&
      isHigh(text.codeUnitAt(start - 1))) {
    start--;
  }
  if (end > 0 &&
      end < text.length &&
      isLow(text.codeUnitAt(end)) &&
      isHigh(text.codeUnitAt(end - 1))) {
    end++;
  }
  var safeOffset = offset.clamp(start, end);
  if (safeOffset > start &&
      safeOffset < end &&
      isLow(text.codeUnitAt(safeOffset)) &&
      isHigh(text.codeUnitAt(safeOffset - 1))) {
    safeOffset--;
  }
  return (
    snippet: text.substring(start, end),
    contextOffset: safeOffset - start,
  );
}

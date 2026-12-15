import 'dart:async';

import '../services/app_motion.dart';

import 'package:flutter/material.dart';

import '../api/epub_catalog.dart';
import '../api/home_channels.dart';
import '../api/lk_api.dart';
import '../api/lk_client.dart';
import '../api/models.dart';
import '../api/store.dart';
import '../widgets/common.dart';
import '../widgets/content_state_view.dart';
import '../widgets/filtered_list_continuation.dart';
import '../widgets/m3_controls.dart';
import 'book_detail_page.dart';
import 'home_book_actions.dart';

/// 搜索页:关键词 + 分类(轻小说/原创/同人/EPUB)+ 标签(含"最近更新"更新时间筛选)+ 排序(相关/最新)
class SearchPage extends StatefulWidget {
  /// 从详情页标签跳转时传入的初始标签
  final String? initialTag;

  /// 从作品详情作者名等入口跳转时传入的初始关键词
  final String? initialQuery;

  const SearchPage({super.key, this.initialTag, this.initialQuery});

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  static LKClient? _taxonomyClient;
  static int _taxonomyCacheEpoch = -1;
  static List<Map<String, String>> _cachedTags = const [];
  static List<Map<String, String>> _cachedChannels = const [];

  final _controller = TextEditingController();
  final _focus = FocusNode();
  bool _hasFocus = false;
  double _lastViewInset = 0;
  final List<dynamic> _items = [];

  /// 热门标签(tag_items):{title, jumpType, jumpValue}
  List<Map<String, String>> _tags = [];
  List<Map<String, String>> _channels = [];
  String? _tag; // 选中的标签 jumpValue
  String? _channel; // 选中的分类 code
  String _sort = 'relevance';
  String? _error;
  bool _loading = false;
  bool _refreshing = false;
  int _page = 0;
  bool _hasMore = false;
  int _requestSerial = 0;
  List<String> _history = const [];
  ({
    String query,
    String sort,
    String primaryTag,
    String preset,
    String channelCode,
    String workType
  })? _submitted;

  void _clearResults() {
    _requestSerial++;
    setState(() {
      _submitted = null;
      _items.clear();
      _page = 0;
      _hasMore = false;
      _loading = false;
      _refreshing = false;
      _error = null;
    });
  }

  void _onQueryChanged(String value) {
    // A cleared query immediately invalidates the previous search, even if
    // its response is still in flight. Active filters start a new search.
    if (value.trim().isEmpty) _search(0, false);
  }

  bool get _hasValidTaxonomyCache =>
      identical(_taxonomyClient, LKApi.client) &&
      _taxonomyCacheEpoch == LKStore.contentCacheEpoch &&
      (_cachedTags.isNotEmpty || _cachedChannels.isNotEmpty);

  @override
  void initState() {
    super.initState();
    _focus.addListener(_onFocusChanged);
    LKClient.sessionRev.addListener(_onSessionChanged);
    LKStore.hideBraveBooks.addListener(_onHideBraveRev);
    LKStore.braveBookRevision.addListener(_onHideBraveRev);
    LKStore.gridColumnCount.addListener(_onHideBraveRev);
    unawaited(_loadSearchHistory());
    final trimmedInitialQuery = widget.initialQuery?.trim();
    if (trimmedInitialQuery != null && trimmedInitialQuery.isNotEmpty) {
      _controller.text = trimmedInitialQuery;
    }
    _tag = widget.initialTag;
    if (_hasValidTaxonomyCache) {
      _tags = _cachedTags;
      _channels = _cachedChannels;
    }
    final taxonomyFuture = _loadTaxonomy();
    if (widget.initialTag != null ||
        (trimmedInitialQuery != null && trimmedInitialQuery.isNotEmpty)) {
      _loading = true;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        await taxonomyFuture;
        if (mounted) unawaited(_search(0, false));
      });
    }
  }

  void _onSessionChanged() {
    if (!mounted) return;
    EpubCatalog.reset();
    _loadSearchHistory();
  }

  void _onFocusChanged() {
    if (mounted && _hasFocus != _focus.hasFocus) {
      setState(() => _hasFocus = _focus.hasFocus);
    }
  }

  void _dismissKeyboard() {
    if (_focus.hasFocus) {
      _focus.unfocus();
    }
  }

  @override
  void dispose() {
    _focus
      ..removeListener(_onFocusChanged)
      ..dispose();
    LKClient.sessionRev.removeListener(_onSessionChanged);
    LKStore.hideBraveBooks.removeListener(_onHideBraveRev);
    LKStore.braveBookRevision.removeListener(_onHideBraveRev);
    LKStore.gridColumnCount.removeListener(_onHideBraveRev);
    _controller.dispose();
    super.dispose();
  }

  Future<void> _loadSearchHistory() async {
    final items = await LKStore.readSearchHistory();
    if (mounted) setState(() => _history = items);
  }

  void _resetFilters() {
    _dismissKeyboard();
    setState(() {
      _sort = 'relevance';
      _tag = null;
      _channel = null;
    });
    if (_controller.text.trim().isNotEmpty) {
      unawaited(_search(0, false));
    } else {
      _clearResults();
    }
  }

  void _onHideBraveRev() {
    if (mounted) setState(() {});
  }

  Future<void> _loadTaxonomy() async {
    final client = LKApi.client;
    final epoch = LKStore.contentCacheEpoch;
    try {
      final t = await LKApi.searchTaxonomy();
      // 第一个 tab 的第一个 section = 热门标签(含"最近更新")
      final tags = <Map<String, String>>[];
      final tabs = (t['tabs'] as List?) ?? const [];
      for (final tab in tabs) {
        final groups = (tab['groups'] as List?) ?? const [];
        for (final g in groups) {
          final sections = (g['sections'] as List?) ?? const [];
          for (final s in sections) {
            final items = (s['tag_items'] as List?) ?? const [];
            for (final it in items) {
              final title = (it['title'] as String?) ?? '';
              final jt = (it['jump_type'] as String?) ?? 'tag';
              final jv = (it['jump_value'] as String?) ?? '';
              if (title.isNotEmpty && !tags.any((e) => e['title'] == title)) {
                tags.add({'title': title, 'jumpType': jt, 'jumpValue': jv});
              }
            }
            if (tags.isNotEmpty) break;
          }
          if (tags.isNotEmpty) break;
        }
        if (tags.isNotEmpty) break;
      }
      final channels = <Map<String, String>>[];
      for (final c in (t['channels'] as List?) ?? const []) {
        channels.add({
          'code': (c['code'] as String?) ?? '',
          'label': (c['label'] as String?) ?? '',
        });
      }
      if (!identical(client, LKApi.client) ||
          epoch != LKStore.contentCacheEpoch) {
        return;
      }
      _taxonomyClient = client;
      _taxonomyCacheEpoch = epoch;
      _cachedTags = tags;
      _cachedChannels = channels;
      if (!mounted) return;
      setState(() {
        _tags = tags;
        _channels = channels;
      });
    } catch (_) {
      // 分类加载失败不影响搜索
    }
  }

  Future<void> _search(int page, bool append,
      {bool preserveItems = false}) async {
    if (!mounted) return;
    if (append && (_loading || _refreshing || !_hasMore)) return;
    var query = _controller.text.trim();
    if (!append && query.isEmpty && _tag == null && _channel == null) {
      _clearResults();
      return;
    }
    if (append && _submitted == null) return;
    var preset = '';
    var primaryTag = '';
    var channelCode = '';
    var workType = '';
    if (_tag != null) {
      final chip = _tags.firstWhere((e) => e['jumpValue'] == _tag,
          orElse: () => {'title': '', 'jumpType': 'tag', 'jumpValue': _tag!});
      if (chip['jumpType'] == 'keyword') {
        // "最近更新"等关键词预设:替换查询词
        query = _tag!;
        preset = _tag!;
      } else {
        primaryTag = _tag!;
      }
    }
    if (_channel != null) {
      channelCode = _channel!;
      workType = _channel!;
      primaryTag = '';
      preset = '';
    }
    final criteria = append
        ? _submitted!
        : (
            query: query,
            sort: _sort,
            primaryTag: primaryTag,
            preset: preset,
            channelCode: channelCode,
            workType: workType
          );
    final request = ++_requestSerial;
    final keepingItems = !append && preserveItems && _items.isNotEmpty;
    if (!append && criteria.query.isNotEmpty && criteria.preset.isEmpty) {
      unawaited(LKStore.addSearchHistory(criteria.query).then((updated) {
        if (mounted) setState(() => _history = updated);
      }));
    }
    setState(() {
      if (!append) {
        _submitted = criteria;
        if (!keepingItems) {
          _items.clear();
          _page = 0;
          _hasMore = false;
        }
      }
      _error = null;
      _loading = !keepingItems;
      _refreshing = keepingItems;
    });
    if (criteria.channelCode == 'epub') {
      await _searchEpub(page, append, criteria, request,
          preservingItems: keepingItems);
      return;
    }
    try {
      final items = await LKApi.search(
        criteria.query,
        page,
        sort: criteria.sort,
        primaryTag: criteria.primaryTag,
        preset: criteria.preset,
        channelCode: criteria.channelCode,
        workType: criteria.workType,
      );
      if (!mounted || request != _requestSerial) return;
      final seen = append
          ? _items.map((e) => (e as LKBook).bookId).toSet()
          : <int>{};
      final deduped = items.where((b) => seen.add(b.bookId)).toList();
      setState(() {
        if (append) {
          _items.addAll(deduped);
        } else {
          _items
            ..clear()
            ..addAll(deduped);
        }
        _page = page;
        _hasMore = items.length >= 20 && (!append || deduped.isNotEmpty);
        _error = null;
      });
    } catch (e) {
      if (mounted && request == _requestSerial) {
        if (keepingItems) {
          showLkError(context, e);
        } else {
          setState(() => _error = e.toString());
        }
      }
    } finally {
      if (mounted && request == _requestSerial) {
        setState(() {
          _loading = false;
          _refreshing = false;
        });
      }
    }
  }

  Future<void> _searchEpub(
    int page,
    bool append,
    ({
      String query,
      String sort,
      String primaryTag,
      String preset,
      String channelCode,
      String workType
    }) criteria,
    int request, {
    bool preservingItems = false,
  }) async {
    try {
      final query = criteria.query.trim();
      final List<dynamic> items;
      final bool hasMore;
      if (query.isEmpty) {
        // 信息流从第 1 页开始；第 0 页会和第 1 页重复。
        items = await LKApi.channelFeed(
          homeChannelByCode('epub').path,
          page + 1,
        );
        hasMore = items.length >= 20;
      } else {
        await EpubCatalog.collect(
          (page + 1) * 20,
          (book) => epubBookMatches(book, query),
        );
        final matched = _rankEpub(EpubCatalog.books, query, criteria.sort);
        final start = page * 20;
        items = start >= matched.length
            ? const <LKBook>[]
            : matched.sublist(start, (start + 20).clamp(0, matched.length));
        hasMore = start + items.length < matched.length || !EpubCatalog.done;
      }
      if (!mounted || request != _requestSerial) return;
      final seen = append
          ? _items.map((e) => (e as LKBook).bookId).toSet()
          : <int>{};
      final deduped =
          items.where((b) => seen.add((b as LKBook).bookId)).toList();
      setState(() {
        if (append) {
          _items.addAll(deduped);
        } else {
          _items
            ..clear()
            ..addAll(deduped);
        }
        _page = page;
        _hasMore = hasMore && (!append || deduped.isNotEmpty);
        _error = null;
      });
    } catch (e) {
      if (mounted && request == _requestSerial) {
        if (preservingItems && _items.isNotEmpty) {
          showLkError(context, e);
        } else {
          setState(() => _error = e.toString());
        }
      }
    } finally {
      if (mounted && request == _requestSerial) {
        setState(() {
          _loading = false;
          _refreshing = false;
        });
      }
    }
  }

  List<LKBook> _rankEpub(List<LKBook> books, String query, String sort) {
    final matched = books.where((book) => epubBookMatches(book, query)).toList();
    if (sort == 'new') {
      matched.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    } else {
      final needle = query.toLowerCase();
      matched.sort((a, b) {
        final aTitle = a.title.toLowerCase().contains(needle) ? 0 : 1;
        final bTitle = b.title.toLowerCase().contains(needle) ? 0 : 1;
        return aTitle.compareTo(bTitle);
      });
    }
    return matched;
  }

  Future<void> _refresh() async {
    await Future.wait([
      _search(0, false, preserveItems: _items.isNotEmpty),
      _loadTaxonomy(),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final inset = MediaQuery.viewInsetsOf(context).bottom;
    if (_lastViewInset > 0 && inset == 0 && _focus.hasFocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            _focus.hasFocus &&
            MediaQuery.viewInsetsOf(context).bottom == 0) {
          _focus.unfocus();
        }
      });
    }
    _lastViewInset = inset;
    final inputActive = _hasFocus || inset > 0;
    return PopScope(
      canPop: !inputActive,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _dismissKeyboard();
      },
      child: Scaffold(
        body: MotionRefreshIndicator(
          onRefresh: _refresh,
          child: Stack(
            children: [
              CustomScrollView(
                keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                physics: const AlwaysScrollableScrollPhysics(),
            slivers: [
              SliverAppBar(
                floating: true,
                pinned: false,
                snap: false,
                titleSpacing: 0,
                title: Container(
                  constraints: const BoxConstraints(minHeight: 38),
                  margin: const EdgeInsets.only(right: 8),
                  child: Builder(builder: (context) {
                    final scheme = Theme.of(context).colorScheme;
                    final searchBorder = OutlineInputBorder(
                      borderRadius: BorderRadius.circular(20),
                      borderSide: BorderSide.none,
                    );
                    return ValueListenableBuilder<TextEditingValue>(
                      valueListenable: _controller,
                      builder: (context, value, _) {
                        return TextField(
                          controller: _controller,
                          focusNode: _focus,
                          autofocus: widget.initialTag == null &&
                              (widget.initialQuery?.trim().isEmpty ?? true),
                          textInputAction: TextInputAction.search,
                          onChanged: _onQueryChanged,
                          onSubmitted: (_) {
                            _dismissKeyboard();
                            _search(0, false);
                          },
                          style: const TextStyle(fontSize: 14),
                          decoration: InputDecoration(
                            hintText: '搜索书名 / 作者 / 标签',
                            isDense: true,
                            fillColor: scheme.surfaceContainerHigh,
                            prefixIcon:
                                const Icon(Icons.search_rounded, size: 19),
                            suffixIcon: value.text.isEmpty
                                ? null
                                : IconButton(
                                    tooltip: '清空搜索',
                                    icon: const Icon(Icons.close_rounded,
                                        size: 18),
                                    onPressed: () {
                                      _controller.clear();
                                      _onQueryChanged('');
                                      _focus.requestFocus();
                                    },
                                  ),
                            border: searchBorder,
                            enabledBorder: searchBorder,
                            focusedBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(20),
                              borderSide:
                                  BorderSide(color: scheme.primary, width: 1.5),
                            ),
                          ),
                        );
                      },
                    );
                  }),
                ),
                actions: [
                  TextButton(
                    onPressed: () {
                      _dismissKeyboard();
                      _search(0, false);
                    },
                    child: const Text('搜索'),
                  ),
                ],
              ),
              SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // 排序
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                      child: Row(
                        children: [
                          Expanded(
                            child: Wrap(
                              spacing: 8,
                              runSpacing: 6,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                _segBtn('相关', 'relevance'),
                                _segBtn('最新', 'new'),
                              ],
                            ),
                          ),
                          if (_sort != 'relevance' ||
                              _tag != null ||
                              _channel != null)
                            TextButton.icon(
                              onPressed: _resetFilters,
                              icon: const Icon(Icons.filter_alt_off_outlined,
                                  size: 16),
                              label: const Text('重置筛选'),
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                              ),
                            ),
                        ],
                      ),
                    ),
                    // 分类
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 6),
                      child: Row(
                        children: [
                          _chip('全部', _channel == null, () {
                            _dismissKeyboard();
                            setState(() => _channel = null);
                            _search(0, false);
                          }),
                          for (final c in _channels)
                            _chip(c['label']!, _channel == c['code'], () {
                              _dismissKeyboard();
                              setState(() {
                                _channel = c['code'];
                                _tag = null;
                              });
                              _search(0, false);
                            }),
                        ],
                      ),
                    ),
                    // 标签(含最近更新)
                    if (_tags.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            _chip('全部标签', _tag == null, () {
                              _dismissKeyboard();
                              setState(() => _tag = null);
                              _search(0, false);
                            }, trailingPadding: false),
                            for (final t in _tags)
                              _chip(
                                t['title']!,
                                _tag == t['jumpValue'],
                                () {
                                  _dismissKeyboard();
                                  setState(() {
                                    _tag = t['jumpValue'];
                                    _channel = null;
                                  });
                                  _search(0, false);
                                },
                                trailingPadding: false,
                              ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
              ..._resultSlivers(context),
            ],
          ),
              if (_refreshing)
                const Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: MotionLinearProgressIndicator(minHeight: 2),
                ),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _resultSlivers(BuildContext context) {
    if (_error != null && _items.isEmpty) {
      return [_messageSliver(_error!, onRetry: () => _search(0, false))];
    }
    if (_items.isEmpty && _loading) {
      return const [
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(child: LkLoadingIndicator()),
        ),
      ];
    }
    if (_items.isEmpty) {
      if (_submitted == null && _tag == null && _channel == null) {
        return [
          SliverFillRemaining(
            hasScrollBody: false,
            child: Center(
              child: SingleChildScrollView(
                padding:
                    const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const ContentStateView(
                      message: '输入关键词,或选择标签 / 分类 / 更新时间',
                      icon: Icons.search_rounded,
                    ),
                    if (_history.isNotEmpty) ...[
                      const SizedBox(height: 16),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '最近搜索',
                            style: Theme.of(context).textTheme.labelMedium,
                          ),
                          const SizedBox(width: 8),
                          TextButton(
                            onPressed: () {
                              unawaited(LKStore.clearSearchHistory());
                              setState(() => _history = const []);
                            },
                            child: const Text('清空'),
                          ),
                        ],
                      ),
                      Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          for (final item in _history)
                            ActionChip(
                              label: Text(
                                item,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              onPressed: () {
                                _controller.text = item;
                                _dismissKeyboard();
                                unawaited(_search(0, false));
                              },
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ];
      }
      return [_messageSliver('没有找到相关作品')];
    }
    final hideBrave = LKStore.hideBraveBooks.value;
    final visibleItems =
        hideBrave ? _items.where((b) => !b.isBrave).toList() : _items;
    if (visibleItems.isEmpty) {
      return [
        SliverToBoxAdapter(
            child: FilteredListContinuation(
          message: '当前搜索结果已根据“隐藏勇者书籍”设置过滤',
          hasMore: _hasMore,
          loading: _loading || _refreshing,
          error: _error,
          pageKey: _page + 1,
          onLoadMore: () => _search(_page + 1, true),
        )),
      ];
    }
    return [
      SliverPadding(
        padding: EdgeInsets.fromLTRB(
            12, 4, 12, 12 + MediaQuery.of(context).padding.bottom),
        sliver: SliverGrid(
          gridDelegate: bookGridDelegate(context),
          delegate: SliverChildBuilderDelegate(
            (_, i) {
              if (i >= visibleItems.length) {
                return ListContinuation(
                    pageKey: _page + 1,
                    loading: _loading || _refreshing,
                    error: _error,
                    onLoadMore: () => _search(_page + 1, true));
              }
              final b = visibleItems[i];
              return BookGridCard(
                key: ValueKey(b.bookId),
                book: b,
                onLongPress: () => showHomeBookActions(context, b),
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                      builder: (_) => BookDetailPage(bookId: b.bookId)),
                ),
              );
            },
            childCount: visibleItems.length + (_hasMore ? 1 : 0),
          ),
        ),
      ),
    ];
  }

  Widget _messageSliver(String message, {VoidCallback? onRetry}) =>
      SliverFillRemaining(
        hasScrollBody: false,
        child: ContentStateView(
          message: message,
          icon: onRetry != null
              ? Icons.error_outline_rounded
              : Icons.search_rounded,
          onRetry: onRetry,
        ),
      );

  Widget _segBtn(String label, String value) {
    final sel = _sort == value;
    return M3ChoiceChip(
      label: label,
      selected: sel,
      onSelected: (_) {
        _dismissKeyboard();
        setState(() => _sort = value);
        _search(0, false);
      },
    );
  }

  Widget _chip(String label, bool selected, VoidCallback onTap,
      {bool trailingPadding = true}) {
    return Padding(
      padding: EdgeInsets.only(right: trailingPadding ? 8 : 0),
      child: M3ChoiceChip(
        label: label,
        selected: selected,
        onSelected: (_) => onTap(),
      ),
    );
  }
}

import 'dart:async';

import '../services/app_motion.dart';
import '../widgets/account_scope.dart';
import '../widgets/scrollable_status.dart';
import 'package:flutter/material.dart';

import '../api/lk_api.dart';
import '../api/lk_client.dart';
import '../api/medal_catalog.dart';
import '../api/models.dart';
import '../api/store.dart';
import '../services/avatar_cache.dart';
import '../widgets/common.dart';
import '../widgets/content_state_view.dart';
import 'medal_shop_page.dart';

class MedalCenterPage extends StatelessWidget {
  const MedalCenterPage({super.key});

  @override
  Widget build(BuildContext context) => AccountScope(
        title: '勋章中心',
        builder: (_) => const _MedalCenterPageBody(),
      );
}

class _MedalCenterPageBody extends StatefulWidget {
  const _MedalCenterPageBody();

  @override
  State<_MedalCenterPageBody> createState() => _MedalCenterPageState();
}

class _MedalCenterPageState extends State<_MedalCenterPageBody> {
  static final Map<int, _MedalCenterMemoryEntry> _memoryCache = {};

  final _session = SessionStamp();
  int _loadSerial = 0;
  List<LKMedal> _medals = const [];
  bool _loading = true;
  bool _refreshing = false;
  String? _error;
  final Set<int> _busy = <int>{};

  @override
  void initState() {
    super.initState();
    final cached = _readMemorySnapshot();
    if (cached != null) {
      _medals = cached;
      _loading = false;
    }
    _load();
  }

  List<LKMedal>? _readMemorySnapshot() {
    final session = LKClient.shared.session;
    final entry = _memoryCache[_session.uid];
    if (entry == null || !entry.matchesCurrent(session)) return null;
    return entry.medals;
  }

  void _writeMemorySnapshot(List<LKMedal> medals) {
    final session = LKClient.shared.session;
    if (!session.isLoggedIn || _session.uid <= 0) return;
    _memoryCache[_session.uid] = _MedalCenterMemoryEntry(
      client: LKApi.client,
      sessionRev: LKClient.sessionRev.value,
      securityKey: session.securityKey,
      cacheEpoch: LKStore.contentCacheEpoch,
      medals: List<LKMedal>.unmodifiable(medals),
    );
  }

  String _imageUrl(String value) => normalizeMedalImageUrl(value);

  Future<void> _openMedalShop() async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const MedalShopPage()),
    );
    if (mounted && _session.isCurrent) {
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    final session = LKClient.shared.session;
    final serial = ++_loadSerial;
    final uid = _session.uid;
    bool current() => mounted && _session.isCurrent && serial == _loadSerial;
    if (!session.isLoggedIn) {
      if (mounted && _session.isCurrent) {
        setState(() {
          _medals = const [];
          _loading = false;
          _refreshing = false;
          _error = '登录后才能查看勋章中心';
        });
      }
      return;
    }
    if (mounted && _session.isCurrent) {
      setState(() {
        _error = null;
        if (_medals.isEmpty) {
          _loading = true;
        } else {
          _refreshing = true;
        }
      });
    }
    var networkSettled = false;
    final networkFuture = LKApi.myMedals();
    if (_medals.isEmpty) {
      unawaited(LKStore.cachedMedals(uid).then((cached) {
        if (!mounted ||
            !current() ||
            networkSettled ||
            cached == null ||
            _medals.isNotEmpty) {
          return;
        }
        setState(() {
          _medals = cached;
          _loading = false;
          _refreshing = true;
          _error = null;
        });
        if (cached.isNotEmpty) {
          YomiruMedalCache.precache(
              context, cached.map((medal) => _imageUrl(medal.image)));
        }
      }));
    }
    try {
      final medals = await networkFuture;
      networkSettled = true;
      if (!mounted || !current()) return;
      _writeMemorySnapshot(medals);
      setState(() {
        _medals = medals;
        _loading = false;
        _refreshing = false;
        _error = null;
      });
      unawaited(LKStore.cacheMedals(uid, medals, isCurrent: current));
      YomiruMedalCache.precache(
          context, medals.map((medal) => _imageUrl(medal.image)));
    } catch (e) {
      networkSettled = true;
      if (mounted && current()) {
        final hasExisting = _medals.isNotEmpty;
        setState(() {
          _loading = false;
          _refreshing = false;
          _error = hasExisting ? null : e.toString();
        });
        if (hasExisting) {
          showLkError(context, e);
        }
      }
    }
  }

  Future<void> _toggle(LKMedal medal) async {
    if (!_session.isCurrent ||
        medal.medalId <= 0 ||
        _busy.contains(medal.medalId)) {
      return;
    }
    setState(() => _busy.add(medal.medalId));
    try {
      final nextEquipped = !medal.equipped;
      await LKApi.toggleMedal(medal.medalId, nextEquipped);
      if (mounted && _session.isCurrent) {
        final updated = [
          for (final item in _medals)
            if (item.medalId == medal.medalId)
              LKMedal(
                medalId: item.medalId,
                name: item.name,
                image: item.image,
                equipped: nextEquipped,
                isTask: item.isTask,
              )
            else
              item,
        ];
        _writeMemorySnapshot(updated);
        setState(() => _medals = updated);
        LKClient.profileRefreshRev.value++;
        showLkSnackBar(context, nextEquipped ? '已佩戴' : '已取下',
            tone: LkNoticeTone.success);
        await _load();
      }
    } catch (e) {
      if (mounted && _session.isCurrent) showLkError(context, e);
    } finally {
      if (mounted && _session.isCurrent) {
        setState(() => _busy.remove(medal.medalId));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('勋章中心'),
        actions: [
          IconButton(
            tooltip: '勋章商城',
            icon: const Icon(Icons.storefront_outlined),
            onPressed: _openMedalShop,
          ),
        ],
      ),
      body: _loading && _medals.isEmpty
          ? const ScrollableStatus(child: LkLoadingIndicator())
          : _error != null && _medals.isEmpty
              ? ScrollableStatus(
                  child: ContentStateView(message: _error!, onRetry: _load),
                )
              : Stack(
                  children: [
                    MotionRefreshIndicator(
                      onRefresh: _load,
                      child: _medals.isEmpty
                          ? ScrollableStatus(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Text('暂无已拥有勋章'),
                                  const SizedBox(height: 12),
                                  FilledButton.tonalIcon(
                                    onPressed: _openMedalShop,
                                    icon: const Icon(Icons.storefront_outlined),
                                    label: const Text('前往勋章商城'),
                                  ),
                                ],
                              ),
                            )
                          : GridView.builder(
                              physics: const AlwaysScrollableScrollPhysics(),
                              padding: EdgeInsets.fromLTRB(12, 12, 12,
                                  24 + MediaQuery.paddingOf(context).bottom),
                              gridDelegate:
                                  SliverGridDelegateWithMaxCrossAxisExtent(
                                maxCrossAxisExtent: 220,
                                mainAxisExtent: 200 +
                                    (MediaQuery.textScalerOf(context).scale(14) -
                                                14)
                                            .clamp(0, 40) *
                                        3,
                                crossAxisSpacing: 10,
                                mainAxisSpacing: 10,
                              ),
                              itemCount: _medals.length,
                              itemBuilder: (_, index) =>
                                  _medalCard(_medals[index]),
                            ),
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
    );
  }

  Future<void> _previewMedal(LKMedal medal, String imageUrl) async {
    if (imageUrl.isEmpty) return;
    await showDialog<void>(
      context: context,
      animationStyle: AppMotion.style(context),
      builder: (dialogContext) {
        final scheme = Theme.of(dialogContext).colorScheme;
        return Dialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(24),
          ),
          insetPadding:
              const EdgeInsets.symmetric(horizontal: 28, vertical: 24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 320),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 22),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Align(
                    alignment: Alignment.centerRight,
                    child: IconButton(
                      tooltip: '关闭',
                      icon: const Icon(Icons.close_rounded),
                      onPressed: () => Navigator.pop(dialogContext),
                    ),
                  ),
                  Container(
                    width: 200,
                    height: 200,
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest
                          .withValues(alpha: 0.55),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: InteractiveViewer(
                      minScale: 1.0,
                      maxScale: 3.0,
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Image(
                          image: YomiruMedalCache.originalProvider(imageUrl),
                          fit: BoxFit.contain,
                          errorBuilder: (_, __, ___) => Icon(
                            Icons.military_tech_outlined,
                            size: 72,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    medal.name.isEmpty ? '未命名勋章' : medal.name,
                    textAlign: TextAlign.center,
                    style: Theme.of(dialogContext)
                        .textTheme
                        .titleMedium
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    medal.equipped ? '当前已佩戴' : '已拥有',
                    textAlign: TextAlign.center,
                    style: Theme.of(dialogContext)
                        .textTheme
                        .bodySmall
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _medalCard(LKMedal medal) {
    final image = _imageUrl(medal.image);
    final busy = _busy.contains(medal.medalId);
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 12, 10, 8),
        child: Column(
          children: [
            Expanded(
              child: ValueListenableBuilder<bool>(
                valueListenable: LKStore.dataSaverMode,
                builder: (context, dataSaver, _) {
                  if (image.isEmpty || dataSaver) {
                    return Icon(Icons.military_tech_outlined,
                        size: 58,
                        color: Theme.of(context).colorScheme.onSurfaceVariant);
                  }
                  return Tooltip(
                    message: '查看大图',
                    child: Semantics(
                      button: true,
                      label: '预览勋章图标',
                      child: GestureDetector(
                        onTap: () => unawaited(_previewMedal(medal, image)),
                        child: Image(
                          image: YomiruMedalCache.provider(image),
                          fit: BoxFit.contain,
                          errorBuilder: (_, __, ___) => Icon(
                              Icons.military_tech_outlined,
                              size: 58,
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
            Text(
              medal.name.isEmpty ? '未命名勋章' : medal.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 4),
            SizedBox(
              width: double.infinity,
              height: 40,
              child: medal.equipped
                  ? FilledButton.tonal(
                      onPressed: medal.medalId <= 0 || busy
                          ? null
                          : () => _toggle(medal),
                      child: Text(busy ? '处理中' : '已佩戴 · 取下'),
                    )
                  : OutlinedButton(
                      onPressed: medal.medalId <= 0 || busy
                          ? null
                          : () => _toggle(medal),
                      child: Text(busy ? '处理中' : '佩戴'),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MedalCenterMemoryEntry {
  const _MedalCenterMemoryEntry({
    required this.client,
    required this.sessionRev,
    required this.securityKey,
    required this.cacheEpoch,
    required this.medals,
  });

  final Object client;
  final int sessionRev;
  final String securityKey;
  final int cacheEpoch;
  final List<LKMedal> medals;

  bool matchesCurrent(LKSession session) =>
      session.isLoggedIn &&
      identical(client, LKApi.client) &&
      sessionRev == LKClient.sessionRev.value &&
      securityKey == session.securityKey &&
      cacheEpoch == LKStore.contentCacheEpoch;
}

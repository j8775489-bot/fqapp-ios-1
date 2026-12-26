import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import '../models/rank.dart';
import '../services/api_client.dart';
import '../services/rank_cache.dart';
import '../services/user_facing_error.dart';
import '../widgets/home/home_back_button.dart';
import '../widgets/home/home_chip.dart';
import '../widgets/home/home_design.dart';
import '../widgets/home/home_media_card.dart' show StoryCover;
import '../widgets/home/home_shelf.dart' show homeGutter;
import '../widgets/home/home_stream_footer.dart';
import '../widgets/rank/rank_state_view.dart';
import '../widgets/rank/rank_tabs.dart';
import 'detail_page.dart';

/// Loads the rank catalogue.
typedef RankCatalogLoader = Future<RankCatalog> Function();

/// Loads one page of a rank.
typedef RankPageLoader =
    Future<RankBoard> Function({
      required String rankId,
      required int algo,
      required int categoryId,
      required int offset,
      required int startAt,
    });

/// Rank board: pick a rank and a category, then browse the ranked works.
///
/// Note: where the catalogue and the rank id come from — see
/// .agents/notes/implemented/feature/2026-09-11-discovery-pages.md
class RankPage extends StatefulWidget {
  final RankCatalogLoader? catalogLoader;
  final RankPageLoader? pageLoader;
  final RankCache? rankCache;

  /// The homepage shortcut always requests the server's 推荐榜, regardless
  /// of which board is first or how the backend numbers it today.
  final bool recommendedOnly;

  const RankPage({
    super.key,
    this.catalogLoader,
    this.pageLoader,
    this.rankCache,
    this.recommendedOnly = false,
  });

  @override
  State<RankPage> createState() => _RankPageState();
}

class _RankPageState extends State<RankPage> {
  RankCatalog _catalog = RankCatalog.empty;
  RankBoard _page = RankBoard.empty;
  bool _loading = true;
  bool _loadingMore = false;

  /// 空榜与失败分开：空榜是「这个榜确实没有内容」，用空态；只有真正
  /// 的请求失败才走错误态和重试。
  bool _empty = false;
  String? _error;
  String? _loadMoreError;
  int _rankIndex = 0;
  int _categoryIndex = 0;
  int _generation = 0;
  int _nextOffset = 0;
  bool _refreshing = false;
  String? _notice;

  RankCatalog? _recommendations(RankCatalog source) {
    final tab = source.tabs.where((t) => t.name.trim() == '推荐榜').firstOrNull;
    if (source.rankId.trim().isEmpty || source.rankId == '0' ||
        tab == null || tab.algo <= 0) {
      return null;
    }
    final categories = [
      const RankCategory(name: '全部', id: 0),
      ...source.categories.where((c) => c.id > 0),
    ];
    return RankCatalog(
      rankId: source.rankId,
      tabs: [tab],
      categories: categories,
    );
  }

  int _indexFor(RankCatalog catalog, int id) {
    final index = catalog.categories.indexWhere((c) => c.id == id);
    return index < 0 ? 0 : index;
  }

  RankCache get _cache => widget.rankCache ?? RankCache.instance;

  RankTab? get _rank =>
      _rankIndex < _catalog.tabs.length ? _catalog.tabs[_rankIndex] : null;

  RankCategory? get _category => _categoryIndex < _catalog.categories.length
      ? _catalog.categories[_categoryIndex]
      : null;

  @override
  void initState() {
    super.initState();
    unawaited(_bootstrap());
  }

  Future<void> _bootstrap() async {
    final generation = ++_generation;
    setState(() {
      _loading = true;
      _error = null;
    });
    var catalog = RankCatalog.empty;
    try {
      catalog = await (widget.catalogLoader ?? _defaultCatalog)();
    } catch (_) {
      // The loader normally swallows failures; a stale cache still applies.
    }
    if (!mounted || generation != _generation) return;
    if (catalog.isEmpty) {
      // A failed refresh falls back to the stored catalogue instead of an
      // error page; the board below keeps its own cached content too.
      final snapshot = _cache.loadCatalog();
      if (snapshot == null) {
        setState(() {
          _loading = false;
          _error = '排行榜暂时不可用';
        });
        return;
      }
      catalog = snapshot.catalog;
    } else {
      unawaited(_cache.saveCatalog(catalog));
    }
    if (widget.recommendedOnly) {
      final chosen = _recommendations(catalog);
      if (chosen == null) {
        setState(() {
          _loading = false;
          _error = '书城暂未提供推荐榜';
          _catalog = RankCatalog.empty;
        });
        return;
      }
      _categoryIndex = _indexFor(chosen, _category?.id ?? 0);
      catalog = chosen;
    }
    setState(() => _catalog = catalog);
    await _loadFirst(generation);
  }

  Future<RankCatalog> _defaultCatalog() => ApiClient.instance.rankCatalog();

  Future<RankBoard> _fetch({required int offset, required int startAt}) {
    final rank = _rank;
    if (rank == null) return Future.value(RankBoard.empty);
    // The catalogue's sub-categories are novel genres (穿越 / 系统 …);
    // they mean nothing for drama boards, so drama requests always use
    // 全部 (0) instead of a stale novel category.
    final categoryId = rank.isDrama ? 0 : (_category?.id ?? 0);
    final loader = widget.pageLoader;
    if (loader != null) {
      return loader(
        rankId: _catalog.rankId,
        algo: rank.algo,
        categoryId: categoryId,
        offset: offset,
        startAt: startAt,
      );
    }
    return ApiClient.instance.rankBoard(
      rankId: _catalog.rankId,
      algo: rank.algo,
      categoryId: categoryId,
      offset: offset,
      startAt: startAt,
    );
  }

  Future<void> _loadFirst(int generation) async {
    final rank = _rank;
    _page = RankBoard.empty;
    _notice = null;
    _refreshing = false;
    _nextOffset = 0;
    // Stale-while-revalidate on the first page: a snapshot renders immediately
    // (fresh ones skip the network entirely), the refresh replaces it.
    final snapshot = rank == null
        ? null
        : _cache.loadBoard(
            rankId: _catalog.rankId,
            algo: rank.algo,
            categoryId: _category?.id ?? 0,
          );
    if (snapshot != null) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _page = snapshot.board;
        _nextOffset = _page.entries.length;
        _loading = false;
        _loadingMore = false;
        _loadMoreError = null;
        _empty = snapshot.board.isEmpty;
        _error = null;
      });
      if (!widget.recommendedOnly &&
          DateTime.now().difference(snapshot.savedAt) < RankCache.freshTtl) {
        return;
      }
    } else {
      setState(() {
        _loading = true;
        _loadingMore = false;
        _loadMoreError = null;
        _empty = false;
        _error = null;
      });
    }
    try {
      final page = await _fetch(offset: 0, startAt: 1);
      if (!mounted || generation != _generation) return;
      setState(() {
        _page = page;
        _nextOffset = page.entries.length;
        _loading = false;
        _empty = page.isEmpty;
        _error = null;
      });
      unawaited(
        _cache.saveBoard(
          rankId: _catalog.rankId,
          algo: rank?.algo ?? 0,
          categoryId: _category?.id ?? 0,
          board: page,
        ),
      );
    } catch (error) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _loading = false;
        // A cached list stays on screen; the error page only takes over
        // when there was nothing to show.
        if (_page.isEmpty) {
          _error = userFacingError(error);
        } else if (widget.recommendedOnly) {
          _notice = '刷新失败，当前显示上次的推荐榜';
        }
      });
    }
  }

  Future<void> _refreshRecommendations() async {
    if (_refreshing) return;
    final generation = ++_generation;
    final selectedId = _category?.id ?? 0;
    setState(() {
      _refreshing = true;
      _loadingMore = false;
      _loadMoreError = null;
      _notice = null;
    });
    try {
      final raw = await (widget.catalogLoader ?? _defaultCatalog)();
      if (!mounted || generation != _generation) return;
      final refreshed = _recommendations(raw);
      if (refreshed == null) throw const FormatException('No recommendation board');
      final renewedIndex = _indexFor(refreshed, selectedId);
      final id = refreshed.categories[renewedIndex].id;
      final algo = refreshed.tabs.single.algo;
      final RankPageLoader load = widget.pageLoader ?? ApiClient.instance.rankBoard;
      final page = await load(
        rankId: refreshed.rankId,
        algo: algo,
        categoryId: id,
        offset: 0,
        startAt: 1,
      );
      if (!mounted || generation != _generation) return;
      setState(() {
        _catalog = refreshed;
        _categoryIndex = renewedIndex;
        _page = page;
        _nextOffset = page.entries.length;
        _empty = page.isEmpty;
        _refreshing = false;
      });
      unawaited(_cache.saveCatalog(raw));
      unawaited(_cache.saveBoard(
        rankId: refreshed.rankId, algo: algo, categoryId: id, board: page,
      ));
    } catch (_) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _refreshing = false;
        _notice = '刷新失败，当前显示上次的推荐榜';
      });
    }
  }

  Future<void> _loadMore() async {
    if (_refreshing) return;
    if (_loadingMore || _loading || !_page.hasMore || _page.isEmpty) return;
    final generation = _generation;
    setState(() {
      _loadingMore = true;
      _loadMoreError = null;
    });
    try {
      final next = await _fetch(
        offset: _nextOffset,
        startAt: _nextOffset + 1,
      );
      if (!mounted || generation != _generation) return;
      final seen = _page.entries.map((e) => e.id).toSet();
      final fresh = next.entries.where((e) =>
          !widget.recommendedOnly || e.id.isEmpty || seen.add(e.id)).toList();
      setState(() {
        _nextOffset += next.entries.length;
        _page = RankBoard(
          entries: [..._page.entries, ...fresh],
          hasMore: next.hasMore && fresh.isNotEmpty,
        );
        _loadingMore = false;
      });
    } catch (error) {
      if (mounted && generation == _generation) {
        setState(() {
          _loadingMore = false;
          _loadMoreError = userFacingError(error);
        });
      }
    }
  }

  void _selectRank(int index) {
    if (index == _rankIndex) return;
    setState(() => _rankIndex = index);
    unawaited(_loadFirst(++_generation));
  }

  void _selectCategory(int index) {
    if (index == _categoryIndex) return;
    setState(() => _categoryIndex = index);
    unawaited(_loadFirst(++_generation));
  }

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    return Scaffold(
      backgroundColor: palette.canvas,
      appBar: AppBar(
        backgroundColor: palette.canvas,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        leading: const HomeBackButton(),
        title: Text(
          widget.recommendedOnly ? '推荐榜' : '排行榜',
          style: TextStyle(
            color: palette.ink,
            fontSize: 16,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 840),
          child: Column(
            children: [
              if (widget.recommendedOnly && _catalog.tabs.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
                  child: Text(
                    _notice ?? '来自番茄书城 · 按榜单原顺序展示',
                    style: TextStyle(color: palette.muted, fontSize: 12),
                  ),
                ),
              if (!widget.recommendedOnly && _catalog.tabs.isNotEmpty)
                RankBoardTabs(
                  tabs: _catalog.tabs,
                  selectedIndex: _rankIndex,
                  onSelect: _selectRank,
                ),
              if (_catalog.categories.isNotEmpty && !(_rank?.isDrama ?? false))
                _categoryChips(palette),
              Expanded(child: _body()),
            ],
          ),
        ),
      ),
    );
  }

  Widget _categoryChips(HomePalette palette) => SizedBox(
    height: HomeChip.minTapTarget,
    child: ListView.separated(
      key: const Key('rank_categories'),
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: homeGutter),
      itemCount: _catalog.categories.length,
      separatorBuilder: (context, _) => const SizedBox(width: 8),
      itemBuilder: (context, index) {
        final category = _catalog.categories[index];
        return Center(
          child: HomeChip(
            key: ValueKey('rank_category_${category.id}'),
            label: category.name,
            selected: index == _categoryIndex,
            semanticLabel: '筛选${category.name}',
            onTap: () => _selectCategory(index),
          ),
        );
      },
    ),
  );

  Widget _body() {
    if (_loading) {
      return const Center(
        child: CircularProgressIndicator(color: HomePalette.accent),
      );
    }
    if (_error != null) {
      return RankStateView(
        key: const Key('rank_retry'),
        icon: LucideIcons.cloud_off,
        title: _error!,
        actionLabel: '重试',
        // Re-runs the whole bootstrap: when the catalogue itself failed
        // there is no rank to reload, so a page-only retry would no-op.
        onAction: () => unawaited(_bootstrap()),
      );
    }
    if (_empty) {
      return RankStateView(
        key: const Key('rank_empty'),
        icon: LucideIcons.trophy,
        title: '该榜单暂无内容',
        message: widget.recommendedOnly ? '换个分类或稍后再试' : '换个榜单或分类看看',
        actionLabel: '刷新',
        onAction: () => unawaited(widget.recommendedOnly
            ? _bootstrap()
            : _loadFirst(++_generation)),
      );
    }
    final hasFooter = _loadingMore || _loadMoreError != null || !_page.hasMore;
    final list = NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        final metrics = notification.metrics;
        if (metrics.axis == Axis.vertical &&
            (!widget.recommendedOnly || metrics.pixels > 0) &&
            metrics.pixels >= metrics.maxScrollExtent - 400) {
          unawaited(_loadMore());
        }
        return false;
      },
      child: ListView.builder(
        key: const Key('rank_list'),
        physics: widget.recommendedOnly
            ? const AlwaysScrollableScrollPhysics()
            : null,
        padding: EdgeInsets.fromLTRB(
          homeGutter,
          4,
          homeGutter,
          // 没有流尾时由列表自己吃掉底部安全区；有流尾时交给流尾。
          hasFooter ? 0 : 24 + MediaQuery.paddingOf(context).bottom,
        ),
        itemCount: _page.entries.length + (hasFooter ? 1 : 0),
        itemBuilder: (context, index) {
          if (index >= _page.entries.length) {
            return _footer();
          }
          return _RankRow(
            entry: _page.entries[index],
            onTap: () => _openEntry(_page.entries[index]),
          );
        },
      ),
    );
    if (!widget.recommendedOnly) return list;
    return RefreshIndicator(
      color: HomePalette.of(context).accentText,
      onRefresh: _refreshRecommendations,
      child: list,
    );
  }

  /// 三态流尾：追加失败可重试 / 加载中 / 已到底。
  Widget _footer() {
    if (_loadMoreError != null) {
      return HomeStreamFooter.retry(
        key: const Key('rank_load_more_retry'),
        onRetry: () => unawaited(_loadMore()),
        includeBottomSafeArea: true,
      );
    }
    if (_loadingMore) {
      return const HomeStreamFooter.loading(includeBottomSafeArea: true);
    }
    return HomeStreamFooter.done(includeBottomSafeArea: true);
  }

  void _openEntry(RankEntry entry) {
    if (entry.id.isEmpty) return;
    openBookDetail(context, entry.toMediaItem());
  }
}

/// One ranked work: place, cover, title and metadata.
class _RankRow extends StatelessWidget {
  final RankEntry entry;
  final VoidCallback onTap;

  const _RankRow({required this.entry, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    // The top three get the accent colour, as rank boards conventionally do.
    final top = entry.position <= 3;
    return HomePressable(
      key: ValueKey('rank_entry_${entry.id}'),
      semanticLabel: '第${entry.position}名 ${entry.title}',
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 30,
              child: Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  '${entry.position}',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: top ? palette.accentText : palette.muted,
                    fontSize: top ? 17 : 15,
                    fontWeight: FontWeight.w700,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ),
            const SizedBox(width: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: SizedBox(
                width: 56,
                height: 78,
                child: StoryCover(
                  item: entry.toMediaItem(),
                  cacheWidth: (56 * MediaQuery.devicePixelRatioOf(context))
                      .ceil(),
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    entry.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: palette.ink,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      height: 1.35,
                    ),
                  ),
                  if (entry.metaLabel.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      entry.metaLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: palette.muted, fontSize: 11.5),
                    ),
                  ],
                  if (entry.tags.isNotEmpty) ...[
                    const SizedBox(height: 5),
                    Text(
                      entry.tags.join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: palette.accentText, fontSize: 12),
                    ),
                  ],
                  if (entry.abstract.isNotEmpty) ...[
                    const SizedBox(height: 7),
                    Text(
                      entry.abstract,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: palette.muted,
                        fontSize: 12,
                        height: 1.6,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

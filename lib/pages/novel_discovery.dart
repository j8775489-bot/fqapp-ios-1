import 'package:flutter/material.dart';

import '../models/book_detail.dart';
import '../models/media_item.dart';
import '../services/novel_feed.dart';
import '../widgets/home/home_design.dart';
import '../widgets/home/home_media_card.dart';
import 'rank_page.dart';

class NovelShortcuts extends StatelessWidget {
  const NovelShortcuts({super.key, required this.onOpen, this.createFeed});
  final ValueChanged<MediaItem> onOpen;
  final NovelFeed Function(NovelLane)? createFeed;

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    Widget shortcut(String label, IconData icon, WidgetBuilder page) {
      return Expanded(
        child: InkWell(
          key: ValueKey('novel_shortcut_$label'),
          borderRadius: BorderRadius.circular(14),
          onTap: () => Navigator.push<void>(
            context, MaterialPageRoute<void>(builder: page),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 11, horizontal: 2),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 22, color: palette.accentText),
                const SizedBox(height: 4),
                Text(label, textAlign: TextAlign.center, style: TextStyle(
                  fontSize: 14, fontWeight: FontWeight.w600, color: palette.ink,
                )),
              ],
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 12),
      child: Material(
        color: palette.surface,
        borderRadius: BorderRadius.circular(14),
        child: Row(
          children: [
            shortcut('推荐榜', Icons.leaderboard_rounded,
                (_) => const RankPage(recommendedOnly: true)),
            for (final lane in NovelLane.values)
              shortcut(
                lane.title,
                lane == NovelLane.fresh
                    ? Icons.auto_stories_outlined
                    : Icons.update_rounded,
                (_) => _NovelPage(
                  lane: lane, onOpen: onOpen, createFeed: createFeed,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _NovelPage extends StatefulWidget {
  const _NovelPage({required this.lane, required this.onOpen, this.createFeed});
  final NovelLane lane;
  final ValueChanged<MediaItem> onOpen;
  final NovelFeed Function(NovelLane)? createFeed;

  @override
  State<_NovelPage> createState() => _NovelPageState();
}

class _NovelPageState extends State<_NovelPage> {
  NovelFeed? _feed;
  bool _loading = false;
  bool _error = false;
  bool _retryRefresh = false;

  @override
  void initState() {
    super.initState();
    _load(refresh: true);
  }

  @override
  void dispose() {
    _feed?.close();
    super.dispose();
  }

  Future<void> _load({required bool refresh}) async {
    if (_loading) return;
    final old = _feed;
    final feed = refresh || old == null
        ? widget.createFeed?.call(widget.lane) ?? NovelFeed(widget.lane)
        : old;
    setState(() {
      _loading = true;
      _error = false;
      _feed = feed;
    });
    try {
      await feed.next();
      if (old != feed) old?.close();
    } catch (_) {
      if (old != feed) {
        feed.close();
        _feed = old;
      }
      _error = true;
      _retryRefresh = refresh;
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  String _stamp(DateTime d) {
    String two(int n) => n.toString().padLeft(2, '0');
    final year = d.year == DateTime.now().year ? '' : '${d.year}-';
    return '$year${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final p = HomePalette.of(context);
    final rows = _feed?.rows ?? const <NovelRow>[];
    return Scaffold(
      backgroundColor: p.canvas,
      appBar: AppBar(
        backgroundColor: p.canvas, foregroundColor: p.ink,
        title: Text(widget.lane.title),
      ),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: RefreshIndicator(
              onRefresh: () => _load(refresh: true),
              color: p.accentText,
              child: ListView.builder(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                itemCount: rows.length + 2,
                itemBuilder: (context, index) {
                  if (index == 0) {
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 14),
                      child: Text(widget.lane.note,
                          style: TextStyle(color: p.muted, fontSize: 13)),
                    );
                  }
                  if (index > rows.length) return _footer(p, rows.isEmpty);
                  final row = rows[index - 1];
                  final book = row.item;
                  final details = [
                    if (book.author.isNotEmpty) book.author,
                    if (book.wordNumber > 0) formatWordCount(book.wordNumber),
                  ].join(' · ');
                  return Padding(
                    key: ValueKey(book.id),
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Material(
                      color: p.surface, borderRadius: BorderRadius.circular(12),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: () => widget.onOpen(book),
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Row(children: [
                            ClipRRect(
                              borderRadius: BorderRadius.circular(6),
                              child: SizedBox(width: 65, height: 90,
                                  child: StoryCover(item: book, cacheWidth: 200)),
                            ),
                            const SizedBox(width: 14),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(book.title, maxLines: 2, overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold, color: p.ink)),
                                  if (details.isNotEmpty) Text(details, maxLines: 1,
                                      overflow: TextOverflow.ellipsis, style: TextStyle(color: p.muted)),
                                  if (row.updated != null) ...[
                                    const SizedBox(height: 6),
                                    Text('${_stamp(row.updated!)} 更新',
                                        style: TextStyle(color: p.accentText, fontSize: 13)),
                                    if (row.chapter.isNotEmpty) Text(row.chapter,
                                        maxLines: 2, overflow: TextOverflow.ellipsis,
                                        style: TextStyle(color: p.body, fontSize: 13)),
                                  ] else if (book.intro.isNotEmpty)
                                    Text(book.intro, maxLines: 2, overflow: TextOverflow.ellipsis,
                                        style: TextStyle(color: p.body, fontSize: 13)),
                                ],
                              ),
                            ),
                          ]),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _footer(HomePalette p, bool empty) {
    if (_loading) {
      return Padding(padding: const EdgeInsets.all(24),
          child: Center(child: CircularProgressIndicator(color: p.accentText)));
    }
    final more = _feed?.hasMore ?? false;
    return Column(children: [
      if (_error || empty)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 24),
          child: Text(
            _error ? '暂时无法获取${widget.lane.title}，请重试'
                : widget.lane == NovelLane.updates
                    ? '这批连载暂无可确认的章节更新时间'
                    : '本次没有获取到新书',
            textAlign: TextAlign.center, style: TextStyle(color: p.muted),
          ),
        ),
      if (_error || more || empty)
        TextButton(
          onPressed: () => _load(refresh: _error ? _retryRefresh : !more),
          style: TextButton.styleFrom(foregroundColor: p.accentText),
          child: Text(_error ? '重新加载' : more ? '加载更多' : '刷新'),
        ),
    ]);
  }
}

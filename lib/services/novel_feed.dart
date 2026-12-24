import '../models/book_detail.dart';
import '../models/media_item.dart';
import 'api_client.dart';

enum NovelLane {
  fresh('新书推荐', '来自书城新书频道，按频道原顺序展示'),
  updates('最近更新', '书城连载中，按已加载作品的最新章节时间排序');

  final String title;
  final String note;
  const NovelLane(this.title, this.note);
}

typedef NovelMap = Map<String, dynamic>;
typedef NovelLoader = Future<NovelMap> Function(
  int type, int index, int offset, String? session,
);

class NovelRow {
  const NovelRow(this.item, {this.updated, this.chapter = ''});
  final MediaItem item;
  final DateTime? updated;
  final String chapter;
}

// Only explicit last-chapter dates are eligible. A book's metadata update,
// creation time or an opaque ID does not date either a chapter or a release.
DateTime? chapterDate(NovelMap data) {
  for (final key in const [
    'last_chapter_first_pass_time', 'last_chapter_publish_time',
    'last_chapter_update_time', 'last_chapter_time',
    'lastChapterFirstPassTime', 'lastChapterUpdateTime',
  ]) {
    final raw = data[key]?.toString().trim() ?? '';
    final n = int.tryParse(raw);
    final date = n == null
        ? DateTime.tryParse(raw)
        : n >= 946684800 && n < 4102444800000
            ? DateTime.fromMillisecondsSinceEpoch(n < 10000000000 ? n * 1000 : n)
            : null;
    if (date != null && date.year >= 2000 && !date.isAfter(DateTime.now())) {
      return date.toLocal();
    }
  }
  return null;
}

int? _number(Object? v) => int.tryParse('$v');

List<dynamic> _tabs(NovelMap raw) {
  final data = raw['data'];
  final tabs = data is Map ? data['tab_item'] : null;
  if (tabs is! List) throw const FormatException('Missing bookstore tabs');
  return tabs;
}

Iterable<NovelMap> _books(dynamic value, [int depth = 0]) sync* {
  if (depth > 16) return;
  if (value is List) {
    for (final child in value) {
      yield* _books(child, depth + 1);
    }
  } else if (value is Map) {
    final nested = value['book_data'];
    if (nested is Map) {
      final merged = Map<String, dynamic>.from(value)..remove('book_data');
      merged.addAll(Map<String, dynamic>.from(nested));
      yield merged;
    } else if (nested is List) {
      yield* _books(nested, depth + 1);
    } else if (value['book_id'] != null) {
      yield Map<String, dynamic>.from(value);
    }
    for (final key in const ['cell_data', 'items', 'recommend_list', 'cell_view']) {
      if (value[key] != null) yield* _books(value[key], depth + 1);
    }
  }
}

class NovelFeed {
  NovelFeed(this.lane, {NovelLoader? load, Future<NovelMap> Function(String)? detail})
      : _load = load ?? _request,
        _detail = detail ?? ((id) => ApiClient.instance.detail(id));

  final NovelLane lane;
  final NovelLoader _load;
  final Future<NovelMap> Function(String) _detail;
  final rows = <NovelRow>[];
  final _pending = <String, NovelMap>{};
  final _seen = <String>{};
  int? _type;
  int _index = 0;
  int? _offset = 0;
  String? _session;
  bool _closed = false;

  bool get hasMore => _pending.isNotEmpty || _offset != null;
  void close() => _closed = true;

  static Future<NovelMap> _request(int type, int index, int offset, String? session) =>
      ApiClient.instance.homepageRecommend(
        tabType: type, tabIndex: index, lastTabIndex: offset == 0 ? 0 : index,
        offset: offset, sessionId: session,
      );

  Future<void> _fetch() async {
    final offset = _offset!;
    var raw = await _load(_type ?? 2, _index, offset, _session);
    if (_closed) return;
    if (_type == null) {
      final tabs = _tabs(raw);
      final choices = lane == NovelLane.fresh ? [31, 3] : [25, 2];
      for (final type in choices) {
        final i = tabs.indexWhere((t) => t is Map && _number(t['tab_type']) == type);
        if (i >= 0) {
          _type = type;
          _index = i;
          break;
        }
      }
      if (_type == null) throw const FormatException('Channel unavailable');
      if (_type != 2 || _index != 0) {
        raw = await _load(_type!, _index, 0, null);
      }
    }
    if (_closed) return;
    final tabs = _tabs(raw);
    final tab = tabs.whereType<Map>().where(
      (t) => _number(t['tab_type']) == _type && t['cell_data'] is List,
    ).firstOrNull;
    if (tab == null) throw const FormatException('No matching feed');
    final previous = _seen.length;
    for (final book in _books(tab['cell_data'])) {
      final id = book['book_id']?.toString().trim() ?? '';
      if (id.isEmpty || id == '0' || _seen.contains(id)) continue;
      final item = MediaItem.fromRaw(book);
      if (item.kind != 'book' || item.title.isEmpty || item.title == '未知') continue;
      _seen.add(id);
      if (lane == NovelLane.fresh) {
        rows.add(NovelRow(item));
      } else {
        _pending[id] = book;
      }
    }
    final next = _number(tab['next_offset']);
    _offset = next != null && next > offset ? next : null;
    final session = tab['session_id'];
    if (session is String && session.isNotEmpty) _session = session;
    if (previous == _seen.length && offset > 0) {
      _offset = null;
    }
  }

  Future<NovelRow?> _updated(String id) async {
    final book = _pending[id]!;
    var status = _number(book['creation_status']);
    if (status == 0 || status == 4) return null;
    var date = chapterDate(book);
    var chapter = book['last_chapter_title']?.toString() ?? '';
    if (date == null || status != 1) {
      final payload = await _detail(id).timeout(const Duration(seconds: 5));
      final data = resolveDetailData(payload);
      if (data == null || (data['book_id'] != null && '${data['book_id']}' != id)) {
        return null;
      }
      status = _number(data['creation_status']) ?? status;
      final detailDate = chapterDate(data);
      if (detailDate != null) {
        date = detailDate;
        chapter = data['last_chapter_title']?.toString() ?? '';
      }
    }
    if (status != 1 || date == null) return null;
    return NovelRow(MediaItem.fromRaw(book), updated: date, chapter: chapter);
  }

  // A user action checks at most twelve candidates, three at a time.
  Future<void> next() async {
    if (_closed || !hasMore) return;
    if (_pending.isEmpty) await _fetch();
    if (_closed || lane == NovelLane.fresh) return;
    final ids = _pending.keys.take(12).toList();
    final failed = <String>{};
    for (var i = 0; i < ids.length && !_closed; i += 3) {
      await Future.wait(ids.skip(i).take(3).map((id) async {
        try {
          final row = await _updated(id);
          if (row != null && !_closed) rows.add(row);
        } on Exception {
          failed.add(id);
        }
      }));
    }
    if (_closed) return;
    if (ids.isNotEmpty && failed.length == ids.length) {
      throw const FormatException('Unable to check chapter times');
    }
    for (final id in ids) {
      _pending.remove(id);
    }
    rows.sort((a, b) {
      final byTime = b.updated!.compareTo(a.updated!);
      return byTime != 0 ? byTime : a.item.id.compareTo(b.item.id);
    });
  }
}

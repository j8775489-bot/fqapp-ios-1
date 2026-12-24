import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/novel_feed.dart';
import 'package:fqapp/pages/novel_discovery.dart';

NovelMap book(String id, [int status = 1, int? time]) => {
  'book_id': id, 'book_name': '作品$id', 'creation_status': status,
  if (time != null) 'last_chapter_first_pass_time': time,
};

NovelMap page(int type, List<dynamic> books, {int? next}) => {
  'data': {
    'tab_item': [
      for (final t in [2, 25, 8, 31])
        {
          'tab_type': t,
          if (t == type) ...{
            'cell_data': [{'book_data': books}],
            'next_offset': next,
            'session_id': 'token',
          },
        },
    ],
  },
};

void main() {
  test('新书只认新书频道，动态取下标，分页去重且不按章节时间重排', () async {
    final feed = NovelFeed(NovelLane.fresh, load: (t, i, o, s) async {
      if (t == 2) return page(2, [book('99')]);
      expect((t, i), (31, 3));
      if (o == 0) {
        return page(31, [book('1', 1, 1700000000), book('2', 1, 1750000000)], next: 4);
      }
      expect((o, s), (4, 'token'));
      return page(31, [book('2'), book('3')]);
    });
    await feed.next();
    expect(feed.hasMore, isTrue);
    await feed.next();
    expect(feed.rows.map((r) => r.item.id), ['1', '2', '3']);
    expect(feed.rows.every((r) => r.updated == null), isTrue);
    expect(feed.hasMore, isFalse);
  });

  test('普通推荐响应不能冒充新书', () async {
    final feed = NovelFeed(NovelLane.fresh, load: (t, i, o, s) async => page(2, [book('9')]));
    await expectLater(feed.next(), throwsFormatException);
    expect(feed.rows, isEmpty);
  });

  test('只排连载，兼容秒和毫秒，拒绝作品元数据和首发时间', () async {
    final feed = NovelFeed(NovelLane.updates,
      load: (t, i, o, s) async => page(t, [
        book('1', 1, 1710000000), book('2', 0, 1730000000),
        book('3', 4, 1730000000), book('4'), book('5'),
        book('6', 1, 1720000000000),
      ]),
      detail: (id) async => {'data': {'data': {
        'book_id': id, 'creation_status': 1,
        'update_time': 1740000000, 'first_publish_time': 1740000000,
        if (id == '4') 'last_chapter_publish_time': '1730000000',
      }}},
    );
    await feed.next();
    expect(feed.rows.map((r) => r.item.id), ['4', '6', '1']);
    expect(feed.rows.first.updated!.millisecondsSinceEpoch, 1730000000000);
  });

  test('单本失败不影响其他连载，忽略详情返回的其他书', () async {
    final feed = NovelFeed(NovelLane.updates,
      load: (t, i, o, s) async => page(t, [book('1'), book('2'), book('3', 1, 1700000000)]),
      detail: (id) async {
        if (id == '1') throw const FormatException();
        return book('7', 1, 1750000000);
      },
    );
    await feed.next();
    expect(feed.rows.single.item.id, '3');
  });

  testWidgets('首页两入口可打开、下拉刷新、点击书卡，且没有热榜', (tester) async {
    var hits = 0;
    String? opened;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: NovelShortcuts(
      onOpen: (item) => opened = item.id,
      createFeed: (lane) => NovelFeed(lane, load: (t, i, o, s) async {
        if (t == 2) hits++;
        return page(t, [book('77', 1, 1700000000)]);
      }),
    ))));
    expect(find.text('新书热榜'), findsNothing);
    expect(find.text('最新上架'), findsNothing);
    for (final lane in NovelLane.values) {
      await tester.tap(find.text(lane.title));
      await tester.pumpAndSettle();
      expect(find.text('作品77'), findsOneWidget);
      await tester.tap(find.text('作品77'));
      expect(opened, '77');
      await tester.drag(find.byType(ListView), const Offset(0, 450));
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
    }
    expect(hits, 4);
  });
}

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/models/rank.dart';
import 'package:fqapp/pages/novel_discovery.dart';
import 'package:fqapp/pages/rank_page.dart';

RankCatalog catalog(int algo) => RankCatalog(
  rankId: 'catalog-$algo',
  tabs: [
    const RankTab(name: '完本榜', algo: 100),
    RankTab(name: '推荐榜', algo: algo),
    const RankTab(name: '新书榜', algo: 108),
  ],
  categories: const [
    RankCategory(name: '玄幻', id: 17),
    RankCategory(name: '全部', id: 0),
  ],
);

const serverBoard = RankBoard(entries: [
  RankEntry(position: 1, id: 'b', title: '小众先排', readCount: '3', tags: ['多人二刷']),
  RankEntry(position: 2, id: 'a', title: '热书后排', readCount: '999999'),
]);

void main() {
  testWidgets('首页同时保留三个入口，窄屏可读', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 620));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: NovelShortcuts(onOpen: (_) {})),
    ));
    for (final label in ['推荐榜', '新书推荐', '最近更新']) {
      expect(find.text(label), findsOneWidget);
    }
    expect(find.text('新书热榜'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('匹配推荐榜而非首项，保留原序并透传实时算法、目录和分类', (tester) async {
    var algorithm = 317;
    final requests = <(String, int, int, int)>[];
    await tester.pumpWidget(MaterialApp(
      home: RankPage(
        recommendedOnly: true,
        catalogLoader: () async => catalog(algorithm),
        pageLoader: ({
          required rankId, required algo, required categoryId,
          required offset, required startAt,
        }) async {
          requests.add((rankId, algo, categoryId, offset));
          return serverBoard;
        },
      ),
    ));
    await tester.pumpAndSettle();
    expect(requests.single, ('catalog-317', 317, 0, 0));
    expect(find.text('完本榜'), findsNothing);
    expect(find.text('多人二刷'), findsOneWidget);
    expect(tester.getTopLeft(find.text('小众先排')).dy,
        lessThan(tester.getTopLeft(find.text('热书后排')).dy));
    await tester.tap(find.byKey(const ValueKey('rank_category_17')));
    await tester.pumpAndSettle();
    expect(requests.last, ('catalog-317', 317, 17, 0));
    algorithm = 419;
    await tester.drag(find.byKey(const Key('rank_list')), const Offset(0, 480));
    await tester.pumpAndSettle();
    expect(requests.last, ('catalog-419', 419, 17, 0));
  });

  testWidgets('目录缺少推荐榜时不显示其他榜单', (tester) async {
    var calls = 0;
    await tester.pumpWidget(MaterialApp(
      home: RankPage(
        recommendedOnly: true,
        catalogLoader: () async => const RankCatalog(
          rankId: 'one', tabs: [RankTab(name: '完本榜', algo: 101)],
        ),
        pageLoader: ({
          required rankId, required algo, required categoryId,
          required offset, required startAt,
        }) async {
          calls++;
          return serverBoard;
        },
      ),
    ));
    await tester.pumpAndSettle();
    expect(calls, 0);
    expect(find.text('书城暂未提供推荐榜'), findsOneWidget);
  });

  testWidgets('换分类失败不能把上一个分类的排名显示在新分类下', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: RankPage(
        recommendedOnly: true,
        catalogLoader: () async => catalog(101),
        pageLoader: ({
          required rankId, required algo, required categoryId,
          required offset, required startAt,
        }) async {
          if (categoryId != 0) throw const FormatException();
          return serverBoard;
        },
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('rank_category_17')));
    await tester.pumpAndSettle();
    expect(find.text('小众先排'), findsNothing);
    expect(find.byKey(const Key('rank_retry')), findsOneWidget);
  });

  testWidgets('刷新失败保留原列表并提示，随后可恢复', (tester) async {
    var fail = false;
    await tester.pumpWidget(MaterialApp(
      home: RankPage(
        recommendedOnly: true,
        catalogLoader: () async => fail ? RankCatalog.empty : catalog(101),
        pageLoader: ({
          required rankId, required algo, required categoryId,
          required offset, required startAt,
        }) async => serverBoard,
      ),
    ));
    await tester.pumpAndSettle();
    for (final value in [true, false]) {
      fail = value;
      await tester.drag(find.byKey(const Key('rank_list')), const Offset(0, 480));
      await tester.pumpAndSettle();
      expect(find.text('刷新失败，当前显示上次的推荐榜'),
          value ? findsOneWidget : findsNothing);
      expect(find.text('小众先排'), findsOneWidget);
    }
  });
}

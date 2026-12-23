import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/chapter_ideas.dart';
import 'package:fqapp/services/api_client.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test(
    'series detail strict failures preserve legacy best-effort callers',
    () async {
      for (final response in [
        http.Response('offline', 503),
        http.Response('{"code":0,"data":{}}', 200),
        http.Response('{"code":500,"message":"unavailable"}', 200),
      ]) {
        final transport = MockClient((_) async => response);
        addTearDown(transport.close);
        final api = ApiClient(
          client: transport,
          baseUrl: 'http://localhost:9000',
        );
        expect((await api.seriesDetail('s1')).isEmpty, isTrue);
        await expectLater(
          api.seriesDetail('s1', strict: true),
          throwsA(isA<ApiException>()),
        );
      }
    },
  );

  const special = 'id &mode=changed#+/中文%';

  group('reader paragraph recovery', () {
    const paragraph = ParagraphIdeas(
      paraIndex: 10004,
      count: 12,
      commentIds: ['a', 'a', 'b'],
    );
    final requests = <Uri>[];
    setUp(requests.clear);

    ApiClient clientFor(List<Map<String, dynamic>> responses) {
      final transport = MockClient((request) async {
        requests.add(request.url);
        final body = responses.removeAt(0);
        return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
      });
      addTearDown(transport.close);
      return ApiClient(client: transport, baseUrl: 'http://localhost:9000');
    }

    Map<String, dynamic> comments(List<String> ids, {int next = 0}) => {
      'code': 0,
      'data': {
        'common_list_info': {'has_more': next > 0, 'cursor': '$next'},
        'data_list': [
          for (final id in ids)
            {
              'comment': {
                'comment_id': id,
                'common': {
                  'content': {'text': '正文$id'},
                },
              },
            },
        ],
      },
    };

    const directory = {
      'code': 200,
      'data': {
        'item_data_list': [
          {'item_id': 'chapter', 'title': '第一章', 'version': 'fresh'},
        ],
      },
    };

    test('uses the idea version and decodes a nested paragraph page', () async {
      final api = clientFor([
        {'code': 200, 'data': comments(['a'])},
      ]);
      final load = api.paragraphLoader(
        'book',
        'chapter',
        chapterVersion: 'old',
        ideaVersion: ' current ',
      );
      expect((await load(paragraph, null)).comments.single.text, '正文a');
      expect(requests.single.queryParameters['item_version'], 'current');
      expect(requests.single.queryParameters['para_index'], '10004');
    });

    for (final invalid in [true, false]) {
      test('refreshes once and keeps the recovered version ($invalid)', () async {
        final api = clientFor([
          if (invalid) {'code': 103001} else comments([]),
          directory,
          comments(['a'], next: 20),
          comments(['b']),
        ]);
        final load = api.paragraphLoader(
          'book',
          'chapter',
          chapterVersion: 'stale',
          ideaVersion: '',
        );
        final page = await load(paragraph, null);
        expect(page.comments.single.id, 'a');
        final next = await load(paragraph, '${page.nextOffset}');
        expect(next.comments.single.id, 'b');
        expect(requests, hasLength(4));
        expect(requests[1].path, endsWith('/directory'));
        expect(requests[2].queryParameters['item_version'], 'fresh');
        expect(requests[3].queryParameters['item_version'], 'fresh');
        expect(requests[3].queryParameters['cursor'], '20');
      });
    }

    test('only shows requested IDs from a mixed insert response', () async {
      final api = clientFor([
        comments([]),
        directory,
        comments(['other', 'b', 'b', 'a'], next: 20),
      ]);
      final load = api.paragraphLoader(
        'book',
        'chapter',
        chapterVersion: 'fresh',
        ideaVersion: '',
      );
      final page = await load(paragraph, null);
      expect(page.comments.map((c) => c.id), ['b', 'a']);
      expect(page.hasMore, isFalse);
      expect(page.totalCount, 12);
      expect(requests, hasLength(3));
      final query = requests.last.queryParameters;
      expect(query['insert_comment_ids'], 'a,b');
      expect(query['item_version'], 'fresh');
      expect(query['para_index'], '10004');
      expect(query['group_id'], 'chapter');
      expect(query['server_channel'], '38');
    });

    test('a failed paragraph fallback exposes its numeric service error', () async {
      for (final body in [
        {'code': 110001},
        {'code': 200, 'data': {'code': '110001'}},
        {'code': 1301008},
      ]) {
        final api = clientFor([body]);
        final load = api.paragraphLoader(
          'book',
          'chapter',
          chapterVersion: 'fresh',
          ideaVersion: '',
        );
        await expectLater(
          load(paragraph, null),
          throwsA(
            isA<ApiException>().having(
              (e) => e.upstreamCode,
              'code',
              body['code'] == 1301008 ? 1301008 : 110001,
            ),
          ),
        );
      }
      expect(requests, hasLength(3));
    });

    test('an empty page can advance once without scrolling', () async {
      final api = clientFor([comments([], next: 20), comments(['a'])]);
      final load = api.paragraphLoader(
        'book',
        'chapter',
        chapterVersion: 'fresh',
        ideaVersion: '',
      );
      expect((await load(paragraph, null)).comments.single.id, 'a');
      expect(requests, hasLength(2));
      expect(requests.last.queryParameters['cursor'], '20');
    });

    test('does not restart pagination or swallow a rejected cursor', () async {
      final api = clientFor([comments(['a'], next: 20), {'code': 103001}]);
      final load = api.paragraphLoader(
        'book',
        'chapter',
        chapterVersion: 'fresh',
        ideaVersion: '',
      );
      await load(paragraph, null);
      await expectLater(load(paragraph, '20'), throwsA(isA<ApiException>()));
      expect(requests, hasLength(2));
    });
  });

  group('paragraph comments from saved catalogues', () {
    for (final savedVersion in ['', 'saved-version']) {
      test(
        'resolves only missing versions before loading comments ($savedVersion)',
        () async {
          final requests = <Uri>[];
          final transport = MockClient((request) async {
            requests.add(request.url);
            final payload = request.url.path.endsWith('/directory')
                ? {
                    'code': 200,
                    'data': {
                      'item_data_list': [
                        {
                          'item_id': 'other',
                          'title': '第一章',
                          'version': 'other-version',
                        },
                        {
                          'item_id': 'chapter',
                          'title': '第二章',
                          'version': 'fresh-version',
                        },
                      ],
                    },
                  }
                : {
                    'code': 0,
                    'data': {
                      'common_list_info': {'total': 522},
                      'data_list': [
                        {
                          'comment': {
                            'comment_id': 'c1',
                            'common': {
                              'content': {'text': '实际段评'},
                            },
                          },
                        },
                      ],
                    },
                  };
            return http.Response.bytes(utf8.encode(jsonEncode(payload)), 200);
          });
          addTearDown(transport.close);
          final api = ApiClient(
            client: transport,
            baseUrl: 'http://localhost:9000',
          );
          final page = await api.paragraphComments(
            'book',
            'chapter',
            itemVersion: savedVersion,
            paraIndex: 4,
          );
          expect(requests.length, savedVersion.isEmpty ? 2 : 1);
          expect(
            requests.last.queryParameters['item_version'],
            savedVersion.isEmpty ? 'fresh-version' : savedVersion,
          );
          expect(requests.last.queryParameters['group_id'], 'chapter');
          expect(requests.last.queryParameters['para_index'], '4');
          // 38 is the paragraph-comment channel that matches the idea count
          // on every tested book; 43/39 are empty or partial.
          expect(requests.last.queryParameters['server_channel'], '38');
          // The first page sends no cursor: the request must stay byte for
          // byte identical with the verified recipe.
          expect(requests.last.queryParameters.containsKey('cursor'), isFalse);
          expect(page.totalCount, 522);
          expect(page.comments.single.text, '实际段评');
        },
      );
    }

    test(
      'a missing chapter version is retryable failure, not an empty list',
      () async {
        final requests = <Uri>[];
        final transport = MockClient((request) async {
          requests.add(request.url);
          return http.Response('{"code":200,"data":{}}', 200);
        });
        addTearDown(transport.close);
        final api = ApiClient(
          client: transport,
          baseUrl: 'http://localhost:9000',
        );
        await expectLater(
          api.paragraphComments(
            'book',
            'missing',
            itemVersion: '',
            paraIndex: 0,
          ),
          throwsA(isA<ApiException>()),
        );
        expect(requests.single.path, contains('/directory'));
      },
    );

    test('the cursor token is forwarded so the panel can page', () async {
      final requests = <Uri>[];
      final transport = MockClient((request) async {
        requests.add(request.url);
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'code': 0,
              'data': {
                'common_list_info': {
                  'total': 522,
                  'has_more': false,
                  'cursor': '40',
                },
                'data_list': [
                  {
                    'comment': {
                      'comment_id': 'c2',
                      'common': {
                        'content': {'text': '第二页的段评'},
                      },
                    },
                  },
                ],
              },
            }),
          ),
          200,
        );
      });
      addTearDown(transport.close);
      final api = ApiClient(
        client: transport,
        baseUrl: 'http://localhost:9000',
      );
      final page = await api.paragraphComments(
        'book',
        'chapter',
        itemVersion: 'v',
        paraIndex: 0,
        cursor: '20',
      );
      expect(requests.single.queryParameters['cursor'], '20');
      expect(page.comments.single.text, '第二页的段评');
      expect(page.hasMore, isFalse);
      expect(page.nextOffset, 40);
    });
  });

  for (final wrapped in [false, true]) {
    test(
      'typed search isolates its source before splitting manju ($wrapped)',
      () async {
        late Uri sent;
        final payload = {
          'code': 0,
          'search_tabs': [
            {
              'title': '综合',
              'tab_type': 1,
              'has_more': true,
              'next_offset': 99,
              'data': [
                {'video_id': 'other', 'title': '其他栏目的漫剧', 'kind': 'manju'},
              ],
            },
            {
              'title': '短剧',
              'tab_type': '11',
              'has_more': true,
              'next_offset': '27',
              'data': [
                {'video_id': 'live', 'title': '本栏短剧'},
                {'video_id': 'animated', 'title': '本栏漫剧', 'kind': 'manju'},
              ],
            },
          ],
        };
        final transport = MockClient((request) async {
          sent = request.url;
          return http.Response.bytes(
            utf8.encode(
              jsonEncode(wrapped ? {'code': 200, 'data': payload} : payload),
            ),
            200,
          );
        });
        addTearDown(transport.close);
        final api = ApiClient(
          client: transport,
          baseUrl: 'http://localhost:9000',
        );

        final tabs = await api.searchTabs('作品', tabType: 11, offset: 14);
        expect(sent.path, '/api/v1/search');
        expect(sent.queryParameters, {
          'query': '作品',
          'tab_type': '11',
          'offset': '14',
          'count': '10',
        });
        expect(tabs.map((tab) => tab.title), ['短剧', '漫剧']);
        expect(tabs[0].items.single.id, 'live');
        expect(tabs[1].items.single.id, 'animated');
        expect(
          tabs.every((tab) => tab.hasMore == true && tab.nextOffset == 27),
          isTrue,
        );
      },
    );
  }

  test('query values survive all API request builders unchanged', () async {
    late Uri sent;
    final transport = MockClient((request) async {
      sent = request.url;
      return http.Response('{"code":200,"data":{}}', 200);
    });
    addTearDown(transport.close);
    final api = ApiClient(client: transport, baseUrl: 'http://localhost:9000');

    await api.search(special, page: 2);
    expect(sent.queryParameters, {
      'query': special,
      'offset': '10',
      'count': '10',
    });
    await api.searchTabs(special, page: 3);
    expect(sent.queryParameters['query'], special);
    await api.searchTabs(special, page: 3, tabType: 8);
    expect(sent.path, '/api/v1/search');
    expect(sent.queryParameters, {
      'query': special,
      'tab_type': '8',
      'offset': '20',
      'count': '10',
    });
    expect(sent.fragment, isEmpty);

    await api.searchTabs(special, page: 3, tabType: 11, offset: 17);
    expect(sent.path, '/api/v1/search');
    expect(sent.queryParameters, {
      'query': special,
      'tab_type': '11',
      'offset': '17',
      'count': '10',
    });

    // Detail and directory are addressed through the v1 routes that replaced
    // the removed Web bridge; the id travels in the path, so the query carries
    // nothing and the encoded id must survive intact.
    await api.detail(special);
    expect(sent.path, contains('/api/v1/books/'));
    expect(sent.pathSegments.last, 'detail');
    expect(sent.pathSegments[3], special);
    expect(sent.queryParameters, isEmpty);
    expect(sent.fragment, isEmpty);

    for (final action in [api.directory, api.directoryChapters]) {
      await action(special, tab: special);
      expect(sent.pathSegments[3], special);
      expect(sent.pathSegments.last, 'directory');
      expect(sent.fragment, isEmpty);
    }

    // Novel content goes to the chapter route.
    await api.content(special, tab: '小说', toneId: special, mode: special);
    expect(sent.pathSegments[3], special);
    expect(sent.queryParameters['tone_id'], special);
    await api.contentText(special, tab: '小说');
    expect(sent.pathSegments[3], special);
    expect(sent.fragment, isEmpty);

    // Each tab is a distinct route, not a query parameter.
    await api.content(special, tab: '漫画');
    expect(sent.path, contains('/api/v1/manga/'));
    await api.content(special, tab: '短剧', mode: special);
    expect(sent.path, contains('/api/v1/videos/'));
    expect(sent.queryParameters['mode'], special);
    await api.homepageRecommend(tabType: 8, offset: 2, sessionId: special);
    expect(sent.queryParameters, {
      'tab_type': '8',
      'offset': '2',
      'session_id': special,
    });
    await api.homepagePage(tabType: 8, offset: 2, sessionId: special);
    expect(sent.queryParameters['session_id'], special);
    expect(sent.fragment, isEmpty);
  });

  test('resource URLs resolve network paths and backend paths correctly', () {
    final transport = MockClient((_) async => http.Response('', 200));
    addTearDown(transport.close);
    final api = ApiClient(client: transport, baseUrl: 'http://localhost:9000');

    expect(api.absoluteUrl('  '), isEmpty);
    expect(
      api.absoluteUrl('/src/video.mp4'),
      'http://localhost:9000/src/video.mp4',
    );
    expect(
      api.absoluteUrl('src/video.mp4'),
      'http://localhost:9000/src/video.mp4',
    );
    expect(
      api.absoluteUrl('//cdn.example/video.mp4'),
      'http://cdn.example/video.mp4',
    );
    const signed = 'https://cdn.example/video.mp4?sign=a%2Fb+xyz';
    expect(api.absoluteUrl(' $signed '), signed);
  });

  test(
    'both supported envelopes preserve UTF-8 data through parsing',
    () async {
      for (final code in [0, 200]) {
        final transport = MockClient(
          (_) async => http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'code': code,
                'data': {
                  'search_tabs': [
                    {
                      'title': '小说',
                      'data': [
                        {'book_id': '1', 'book_name': '中文书名'},
                      ],
                    },
                  ],
                },
              }),
            ),
            200,
          ),
        );
        addTearDown(transport.close);
        final tabs = await ApiClient(client: transport).searchTabs('中文');
        expect(tabs.single.items.single.title, '中文书名');
      }
    },
  );

  test('unsuccessful envelopes surface as API errors', () async {
    for (final body in [
      {'code': 500, 'message': '失败'},
      {'success': false, 'error': '失败'},
    ]) {
      final transport = MockClient(
        (_) async => http.Response.bytes(utf8.encode(jsonEncode(body)), 200),
      );
      addTearDown(transport.close);
      await expectLater(
        ApiClient(client: transport).detail('1'),
        throwsA(isA<ApiException>().having((e) => e.message, 'message', '失败')),
      );
    }
  });

  for (final stallsBody in [false, true]) {
    test(
      'timeout aborts stalled ${stallsBody ? 'body' : 'headers'} only',
      () async {
        final transport = _AbortAwareClient(stallsBody: stallsBody);
        addTearDown(transport.close);
        final api = ApiClient(
          client: transport,
          timeout: const Duration(milliseconds: 20),
        );

        await expectLater(
          api.detail('stalled'),
          throwsA(isA<TimeoutException>()),
        );
        await transport.aborted.future.timeout(const Duration(seconds: 1));
        expect(await api.search('healthy'), {'code': 200});
      },
    );
  }
}

class _AbortAwareClient extends http.BaseClient {
  _AbortAwareClient({required this.stallsBody});

  final bool stallsBody;
  final aborted = Completer<void>();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (!request.url.path.endsWith('/detail')) {
      return Future.value(
        http.StreamedResponse(Stream.value(utf8.encode('{"code":200}')), 200),
      );
    }
    final pending = Completer<http.StreamedResponse>();
    final body = StreamController<List<int>>();
    if (stallsBody) pending.complete(http.StreamedResponse(body.stream, 200));
    (request as http.AbortableRequest).abortTrigger!.then((_) {
      aborted.complete();
      final error = http.RequestAbortedException(request.url);
      if (stallsBody) {
        body.addError(error);
        body.close().ignore();
      } else {
        pending.completeError(error);
        body.close().ignore();
      }
    });
    return pending.future;
  }
}

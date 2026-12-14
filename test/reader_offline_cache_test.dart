import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yomiru/api/lk_api.dart';
import 'package:yomiru/api/lk_client.dart';
import 'package:yomiru/api/models.dart';
import 'package:yomiru/api/reader_cache.dart';
import 'package:yomiru/api/store.dart';
import 'package:yomiru/pages/book_detail_page.dart';
import 'package:yomiru/reader/reading_position.dart';
import 'reader_controls_test.dart' show withReader;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() async {
    LKApi.client = LKClient.shared;
    LKStore.dataSaverMode.value = false;
    ReaderContentCache.maxEntriesForTesting = null;
    ReaderContentCache.maxBytesForTesting = null;
  });

  group('ReaderContentCache dual LRU, recovery & delete', () {
    late Directory tempRoot;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('yomiru-offline-cache-');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (_) async => tempRoot.path,
      );
      await ReaderContentCache.clear();
    });

    tearDown(() async {
      await ReaderContentCache.clear();
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    test('dual LRU evicts oldest entries by maxEntries and maxBytes',
        () async {
      ReaderContentCache.maxEntriesForTesting = 2;
      ReaderContentCache.maxBytesForTesting = 1024 * 1024;
      for (var id = 1; id <= 3; id++) {
        await ReaderContentCache.write(
          100,
          LKChapterDetail(chapterId: id, volumeId: 1, bodyText: '正文$id'),
          ownerUid: 0,
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(await ReaderContentCache.count(), 2);
      expect(await ReaderContentCache.read(100, 1, ownerUid: 0), isNull);
      expect(await ReaderContentCache.read(100, 3, ownerUid: 0), isNotNull);

      await ReaderContentCache.clear();
      ReaderContentCache.maxEntriesForTesting = 500;
      ReaderContentCache.maxBytesForTesting = 900;
      final bigBody = 'A' * 350;
      await ReaderContentCache.write(
        100,
        LKChapterDetail(chapterId: 11, volumeId: 1, bodyText: bigBody),
        ownerUid: 0,
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await ReaderContentCache.write(
        100,
        LKChapterDetail(chapterId: 12, volumeId: 1, bodyText: bigBody),
        ownerUid: 0,
      );
      expect(await ReaderContentCache.count(), 1);
      expect(await ReaderContentCache.read(100, 11, ownerUid: 0), isNull);
      expect(await ReaderContentCache.read(100, 12, ownerUid: 0), isNotNull);
    });

    test('read deletes corrupt JSON and delete() removes memory and disk entry',
        () async {
      await ReaderContentCache.write(
        200,
        LKChapterDetail(chapterId: 1, volumeId: 1, bodyText: '正常章节'),
        ownerUid: 7,
      );
      expect(await ReaderContentCache.read(200, 1, ownerUid: 7), isNotNull);
      await ReaderContentCache.delete(200, 1, ownerUid: 7);
      expect(await ReaderContentCache.read(200, 1, ownerUid: 7), isNull);
      expect(await ReaderContentCache.count(), 0);

      final corruptFile =
          File('${tempRoot.path}/reader_content_cache/chapter_7_99.json');
      await corruptFile.parent.create(recursive: true);
      await corruptFile.writeAsString('{corrupt json');
      expect(await ReaderContentCache.read(200, 99, ownerUid: 7), isNull);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(await corruptFile.exists(), isFalse);
    });
  });

  group('LKClient offline cache & resilient errors', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('readCached serves offline snapshot and safe 503 retry succeeds once',
        () async {
      var calls = 0;
      final client = LKClient.forTesting(
        httpClient: MockClient((_) async {
          calls++;
          if (calls == 1) return http.Response('unavailable', 503);
          return http.Response(
            jsonEncode({
              'code': 0,
              'data': {'title': '恢复成功'}
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      final res =
          await client.post('/test', {}, cacheKey: 'offline_test_key');
      expect(res['title'], '恢复成功');
      expect(calls, 2);
      await client.flushResponseCache();

      final cached = await client.readCached('offline_test_key');
      expect(cached?['title'], '恢复成功');
      final stale = await client.readCached('offline_test_key',
          maxAge: Duration.zero);
      expect(stale, isNull);
    });

    test('HTTP status errors produce friendly Chinese messages', () async {
      final client = LKClient.forTesting(
        httpClient: MockClient((_) async => http.Response('not found', 404)),
      );
      await expectLater(
        client.post('/missing', {}),
        throwsA(isA<LKException>()
            .having((e) => e.message, 'message', contains('内容不存在'))),
      );
    });
  });

  group('ReaderPage offline cache & SWR behaviors', () {
    testWidgets('permission revocation deletes cached chapter immediately',
        (tester) async {
      await withReader(tester, paged: false, platform: TargetPlatform.android,
          prepareLocal: (_) async {
        await ReaderContentCache.write(
          1338,
          LKChapterDetail(
            chapterId: 317815,
            volumeId: 1,
            bodyText: '曾经缓存的解锁正文',
            bodyHtml: '<p>曾经缓存的解锁正文</p>',
            locked: true,
            unlocked: true,
          ),
          ownerUid: 0,
        );
        LKApi.client = LKClient.forTesting(
          httpClient: MockClient((request) async {
            if (request.url.path.endsWith('/get-chapter-detail')) {
              return http.Response(
                jsonEncode({
                  'code': 0,
                  'data': {
                    'chapter_id': 317815,
                    'volume_id': 1,
                    'locked': 1,
                    'unlocked': 0,
                    'coin_price': 10,
                    'body_snapshot': {'body_text': '(本章暂无内容)'}
                  }
                }),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            }
            return http.Response('{"code":0,"data":{}}', 200);
          }),
        );
      }, run: (calls, key) async {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
        final cachedAfter = await tester.runAsync(
            () => ReaderContentCache.read(1338, 317815, ownerUid: 0));
        expect(cachedAfter, isNull);
        expect(find.textContaining('曾经缓存的解锁正文', findRichText: true),
            findsNothing);
        expect(tester.takeException(), isNull);
      });
    });

    testWidgets(
        'semantic-same CDN query refresh & neighborhood anchor remap preserve paragraph',
        (tester) async {
      final gate = Completer<void>();
      final originalParagraphs = List.generate(
        40,
        (i) => '<p>锚点校验段落-$i：保持段落偏移稳定。</p>',
      ).join();
      final shiftedParagraphs =
          '<p>新增前置通知一段</p><p>新增前置通知二段</p>$originalParagraphs';

      await withReader(tester, paged: false, platform: TargetPlatform.android,
          prepareLocal: (_) async {
        await ReaderContentCache.write(
          1338,
          LKChapterDetail(
            chapterId: 317815,
            volumeId: 1,
            bodyHtml: originalParagraphs,
          ),
          ownerUid: 0,
        );
        LKApi.client = LKClient.forTesting(
          httpClient: MockClient((request) async {
            if (request.url.path.endsWith('/get-chapter-detail')) {
              await gate.future;
              return http.Response(
                jsonEncode({
                  'code': 0,
                  'data': {
                    'chapter_id': 317815,
                    'volume_id': 1,
                    'body_snapshot': {'body_html': shiftedParagraphs}
                  }
                }),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            }
            return http.Response('{"code":0,"data":{}}', 200);
          }),
        );
      }, run: (calls, key) async {
        for (var i = 0; i < 4; i++) {
          await key('next');
          await tester.pump();
        }
        await tester.pump(const Duration(milliseconds: 600));
        final before = await ReaderPrefs.readPosition(317815);
        expect(before!.blockIndex, greaterThan(0));
        gate.complete();
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)));
          await tester.pump(const Duration(milliseconds: 80));
        }
        final after = await ReaderPrefs.readPosition(317815);
        // 插入 2 个前置段落后，锚点应重定位到 +2 后的对应段落，而不是留在原下标
        expect(after!.blockIndex, before.blockIndex + 2);
        expect(tester.takeException(), isNull);
      });
    });

    testWidgets(
        'serial prefetch fetches up to 5 forward chapters when dataSaver is off',
        (tester) async {
      final fetchedIds = <int>[];
      MockClient buildMock() => MockClient((request) async {
            if (request.url.path.endsWith('/get-chapter-detail')) {
              final body = jsonDecode(request.body) as Map<String, dynamic>;
              final cid = body['chapter_id'] as int;
              fetchedIds.add(cid);
              final nextId = cid < 317822 ? cid + 1 : null;
              return http.Response(
                jsonEncode({
                  'code': 0,
                  'data': {
                    'chapter_id': cid,
                    'volume_id': 1,
                    'title': '第$cid章',
                    if (nextId != null)
                      'navigation': {
                        'next_chapter': {
                          'chapter_id': nextId,
                          'volume_id': 1,
                          'title': '第$nextId章',
                        }
                      },
                    'body_snapshot': {'body_text': '内容$cid'}
                  }
                }),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            }
            return http.Response('{"code":0,"data":{}}', 200);
          });

      await withReader(tester, paged: false, platform: TargetPlatform.android,
          prepareLocal: (_) async {
        LKStore.dataSaverMode.value = false;
        LKApi.client = LKClient.forTesting(httpClient: buildMock());
      }, run: (calls, key) async {
        for (var i = 0; i < 30 && fetchedIds.length < 6; i++) {
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 30)));
          await tester.pump();
        }
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)));
        await tester.pump();
        expect(
            fetchedIds,
            containsAll(
                <int>[317815, 317816, 317817, 317818, 317819, 317820]));
        expect(fetchedIds.contains(317821), isFalse);
      });
    });

    testWidgets('serial prefetch caps at 1 forward chapter when dataSaver is on',
        (tester) async {
      final fetchedIds = <int>[];
      MockClient buildMock() => MockClient((request) async {
            if (request.url.path.endsWith('/get-chapter-detail')) {
              final body = jsonDecode(request.body) as Map<String, dynamic>;
              final cid = body['chapter_id'] as int;
              fetchedIds.add(cid);
              final nextId = cid < 317822 ? cid + 1 : null;
              return http.Response(
                jsonEncode({
                  'code': 0,
                  'data': {
                    'chapter_id': cid,
                    'volume_id': 1,
                    'title': '第$cid章',
                    if (nextId != null)
                      'navigation': {
                        'next_chapter': {
                          'chapter_id': nextId,
                          'volume_id': 1,
                          'title': '第$nextId章',
                        }
                      },
                    'body_snapshot': {'body_text': '内容$cid'}
                  }
                }),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            }
            return http.Response('{"code":0,"data":{}}', 200);
          });

      await withReader(tester, paged: false, platform: TargetPlatform.android,
          prepareLocal: (_) async {
        LKStore.dataSaverMode.value = true;
        LKApi.client = LKClient.forTesting(httpClient: buildMock());
      }, run: (calls, key) async {
        for (var i = 0; i < 15; i++) {
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 30)));
          await tester.pump();
        }
        expect(fetchedIds, containsAll(<int>[317815, 317816]));
        expect(fetchedIds.contains(317817), isFalse);
      });
    });

    testWidgets('BookDetailPage seeds cached bootstrap when offline',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      LKClient.shared.session.clear();
      LKStore.dataSaverMode.value = true;
      final warmClient = LKClient.forTesting(
        httpClient: MockClient((request) async {
          if (request.url.path.endsWith('/reader-bootstrap-v1')) {
            return http.Response(
              jsonEncode({
                'code': 0,
                'data': {
                  'book': {
                    'book_id': 88,
                    'title': '离线缓存书名',
                    'summary': '离线简介展示'
                  }
                }
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          if (request.url.path.endsWith('/get-book-volumes')) {
            return http.Response(
              jsonEncode({
                'code': 0,
                'data': {
                  'list': [
                    {'volume_id': 1, 'title': '第一卷', 'chapter_count': 1}
                  ]
                }
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response(jsonEncode({'code': 0, 'data': {}}), 200,
              headers: {'content-type': 'application/json; charset=utf-8'});
        }),
      );
      LKApi.client = warmClient;
      await LKApi.readerBootstrap(88);
      await LKApi.volumes(88, 1);
      await warmClient.flushResponseCache();

      LKApi.client = LKClient.forTesting(
        httpClient:
            MockClient((_) async => throw const SocketException('offline')),
      );
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(const MaterialApp(home: BookDetailPage(bookId: 88)));
      await tester.pump();
      await tester.pump();

      expect(find.text('离线缓存书名'), findsWidgets);
      expect(find.text('第一卷'), findsWidgets);
      expect(tester.takeException(), isNull);
    });
  });

  group('ReaderPrefs & PendingHistorySyncStore atomicity', () {
    test('ReaderPrefs.saveReadingProgress persists frac, anchor and single LRU entry',
        () async {
      SharedPreferences.setMockInitialValues({});
      await ReaderPrefs.saveReadingProgress(
        901,
        0.42,
        const ReadingPosition.text(blockIndex: 5, offset: 12),
      );
      expect(await ReaderPrefs.readPosFrac(901), closeTo(0.42, 0.001));
      final anchor = await ReaderPrefs.readPosition(901);
      expect(anchor?.blockIndex, 5);
      expect(anchor?.textOffset, 12);
    });

    test('PendingHistorySyncStore.flush keeps newer concurrent enqueues',
        () async {
      SharedPreferences.setMockInitialValues({});
      await PendingHistorySyncStore.enqueue(
        uid: 7,
        bookId: 100,
        volumeId: 1,
        chapterId: 10,
        progress: 25,
      );
      await PendingHistorySyncStore.enqueue(
        uid: 7,
        bookId: 200,
        volumeId: 2,
        chapterId: 20,
        progress: 50,
      );

      final submitStarted = Completer<void>();
      final finishFirstSubmit = Completer<void>();
      final submitted = <String>[];
      final flushFuture = PendingHistorySyncStore.flush(7,
          (bookId, volumeId, chapterId, progress) async {
        submitted.add('$bookId:$chapterId:$progress');
        if (bookId == 100) {
          submitStarted.complete();
          await finishFirstSubmit.future;
        }
      });

      await submitStarted.future;
      // Ensure updated_at strictly advances past the first snapshot.
      await Future<void>.delayed(const Duration(milliseconds: 2));
      await PendingHistorySyncStore.enqueue(
        uid: 7,
        bookId: 100,
        volumeId: 1,
        chapterId: 11,
        progress: 80,
      );
      await PendingHistorySyncStore.enqueue(
        uid: 7,
        bookId: 300,
        volumeId: 3,
        chapterId: 30,
        progress: 10,
      );
      finishFirstSubmit.complete();
      await flushFuture;

      expect(submitted, ['100:10:25', '200:20:50']);

      submitted.clear();
      await PendingHistorySyncStore.flush(7,
          (bookId, volumeId, chapterId, progress) async {
        submitted.add('$bookId:$chapterId:$progress');
      });
      expect(submitted, containsAll(['100:11:80', '300:30:10']));
      expect(submitted.any((e) => e.startsWith('200:')), isFalse);
    });
  });
}

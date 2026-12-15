import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yomiru/api/lk_api.dart';
import 'package:yomiru/api/lk_client.dart';
import 'package:yomiru/api/lk_rank.dart';
import 'package:yomiru/api/models.dart';
import 'package:yomiru/api/store.dart';
import 'package:yomiru/pages/home_page.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LKClient.shared.session.clear();
  });
  tearDown(() {
    LKClient.shared.session.clear();
    LKApi.client = LKClient.shared;
  });

  test('experience parses nested profile and preserves user group', () {
    final profile = LKMyProfile.fromJson({
      'profile': {
        'uid': 42,
        'group_name': '测试组',
        'exp': 0,
        'next_exp': ' 123 '
      },
      'stats': {'fans_count': 4},
    });
    expect(profile.exp, 0);
    expect(profile.nextExp, 123);
    expect(profile.levelName, '测试组');
    expect(profile.followersCount, 4);
    final outer = LKMyProfile.fromJson({
      'profile': {'uid': 42},
      'exp': 5,
      'next_exp': 9,
    });
    expect(outer.exp, 5);
    expect(outer.nextExp, 9);
  });

  test('missing and invalid experience remains unknown', () {
    for (final value in [
      null,
      '',
      'bad',
      true,
      -1,
      1.5,
      double.infinity,
      {},
      []
    ]) {
      final profile = LKMyProfile.fromJson({'exp': value, 'next_exp': value});
      expect(profile.exp, isNull, reason: '$value');
      expect(profile.nextExp, isNull, reason: '$value');
    }
    final oldCache = LKMyProfile.fromJson({'uid': 42, 'level_name': '测试组'});
    expect(oldCache.exp, isNull);
    expect(oldCache.nextExp, isNull);
    expect(oldCache.levelName, '测试组');
  });

  test('API unwraps response data and cache round trips experience', () async {
    LKApi.client = LKClient.forTesting(httpClient: MockClient((request) async {
      final data = request.url.path.contains('my-home-v1')
          ? {
              'profile': {
                'uid': 42,
                'user_group_name': '测试组',
                'exp': 7,
                'next_exp': 12
              }
            }
          : <String, dynamic>{};
      return http.Response(jsonEncode({'code': 0, 'data': data}), 200,
          headers: {'content-type': 'application/json; charset=utf-8'});
    }));
    final profile = await LKApi.myProfile();
    expect(profile.exp, 7);
    expect(profile.nextExp, 12);
    expect(profile.levelName, '测试组');
    await LKStore.cacheMyProfile(42, profile);
    final cached = await LKStore.cachedMyProfile(42);
    expect(cached?.exp, 7);
    expect(cached?.nextExp, 12);
    expect(cached?.levelName, '测试组');
  });

  test('LK rank table calculates current tier, remaining exp, and ratio', () {
    final zero = lkRankProgressForExp(0);
    expect(zero.current.name, '平民');
    expect(zero.next?.name, '骑士');
    expect(zero.ratioText, '0/251');
    expect(zero.remainingToNext, 251);
    expect(zero.totalProgress, 0.0);

    final knight = lkRankProgressForExp(251);
    expect(knight.current.name, '骑士');
    expect(knight.totalProgress, closeTo(1 / 8, 0.0001));

    final count = lkRankProgressForExp(4501);
    expect(count.current.name, '伯爵');
    expect(count.totalProgress, closeTo(4 / 8, 0.0001));

    final marquis = lkRankProgressForExp(8275);
    expect(marquis.current.name, '侯爵');
    expect(marquis.next?.name, '公爵');
    expect(marquis.remainingToNext, 4226);
    expect(marquis.nextHintText, '距公爵还差 4,226 经验');
    expect(marquis.summaryLineText, '经验 8275/12501 · 距公爵还差 4,226 经验');
    expect(
        marquis.totalProgress, closeTo((5 + (8275 - 8001) / 4500) / 8, 0.0001));

    final emperor = lkRankProgressForExp(50001);
    expect(emperor.current.name, '皇帝');
    expect(emperor.next, isNull);
    expect(emperor.isMaxRank, isTrue);
    expect(emperor.totalProgress, 1.0);
  });

  testWidgets('my profile shows exp ratio without upgrade hint and opens rank table',
      (tester) async {
    LKClient.shared.session
      ..securityKey = 'test-session'
      ..uid = 42;
    var data = <String, dynamic>{
      'uid': 42,
      'group_name': '测试组',
      'exp': 0,
      'next_exp': 12,
      'passer': 1,
    };
    LKApi.client = LKClient.forTesting(httpClient: MockClient((request) async {
      return http.Response(
          jsonEncode({
            'code': 0,
            'data': request.url.path.contains('my-home-v1')
                ? {'profile': data}
                : {},
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'});
    }));
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: MyTab())));
    await tester.pumpAndSettle();
    expect(find.text('测试组'), findsOneWidget);
    expect(find.text('经验 0/251'), findsOneWidget);
    expect(find.textContaining('还差'), findsNothing);
    expect(find.textContaining('升级经验参考'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);

    // 勇者 chip should match other profile chips (using scheme.primary, not tertiary).
    final braveIconFinder = find.byIcon(Icons.shield_outlined);
    expect(braveIconFinder, findsOneWidget);
    final braveIcon = tester.widget<Icon>(braveIconFinder);
    final scheme = Theme.of(tester.element(braveIconFinder)).colorScheme;
    expect(braveIcon.color, equals(scheme.primary));

    await tester.tap(find.text('经验 0/251'));
    await tester.pumpAndSettle();
    expect(find.text('身份组升级经验'), findsOneWidget);
    expect(find.text('平民'), findsOneWidget);
    expect(find.text('0 经验起'), findsOneWidget);
    expect(find.text('骑士'), findsOneWidget);
    expect(find.text('251 经验起'), findsOneWidget);
    expect(find.text('皇帝'), findsOneWidget);
    expect(find.text('50,001 经验起'), findsOneWidget);

    Navigator.of(tester.element(find.text('身份组升级经验'))).pop();
    await tester.pumpAndSettle();

    data = {'uid': 42, 'exp': 'invalid'};
    LKClient.sessionRev.value++;
    await tester.pumpAndSettle();
    expect(find.textContaining('经验 '), findsNothing);
    expect(find.textContaining('升级经验参考'), findsNothing);
  });

  testWidgets(
      'my profile displays all owned non-task medals with equipped first',
      (tester) async {
    LKClient.shared.session
      ..securityKey = 'test-session'
      ..uid = 42;
    LKApi.client = LKClient.forTesting(httpClient: MockClient((request) async {
      final path = request.url.path;
      final Map<String, dynamic> data;
      if (path.contains('my-home-v1')) {
        data = {
          'profile': {'uid': 42, 'nickname': '测试用户'}
        };
      } else if (path.contains('my-medals-v1')) {
        data = {
          'list': [
            {'medal_id': 1, 'name': '任务ID勋章', 'image': '', 'equipped': true},
            {'medal_id': 2, 'name': '未佩戴一', 'image': '', 'equipped': false},
            {'medal_id': 3, 'name': '已佩戴一', 'image': '', 'equipped': true},
            {'medal_id': 4, 'name': '任务名称勋章', 'image': '', 'equipped': true},
            {'medal_id': 5, 'name': '未佩戴二', 'image': '', 'equipped': false},
            {'medal_id': 6, 'name': '已佩戴二', 'image': '', 'equipped': true},
            {'medal_id': 7, 'name': '未佩戴三', 'image': '', 'equipped': false},
            {'medal_id': 8, 'name': '已佩戴三', 'image': '', 'equipped': true},
          ],
        };
      } else if (path.contains('my-medal-center-v1')) {
        data = {
          'task_medals': [
            {'medal_id': 1, 'name': '中心任务甲'},
            {'task_id': 99, 'name': '任务名称勋章'},
          ],
        };
      } else {
        data = <String, dynamic>{};
      }
      return http.Response(jsonEncode({'code': 0, 'data': data}), 200,
          headers: {'content-type': 'application/json; charset=utf-8'});
    }));

    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: MyTab())));
    await tester.pumpAndSettle();

    expect(find.byTooltip('任务ID勋章'), findsNothing);
    expect(find.byTooltip('任务名称勋章'), findsNothing);

    final expectedOrder = [
      '已佩戴一',
      '已佩戴二',
      '已佩戴三',
      '未佩戴一',
      '未佩戴二',
      '未佩戴三',
    ];
    for (final name in expectedOrder) {
      expect(find.byTooltip(name), findsOneWidget);
    }

    final stripFinder = find.byKey(const ValueKey('my-tab-medal-strip'));
    expect(stripFinder, findsOneWidget);
    final strip = tester.widget<SingleChildScrollView>(stripFinder);
    expect(strip.scrollDirection, Axis.horizontal);

    final row = tester.widget<Row>(find.descendant(
      of: stripFinder,
      matching: find.byType(Row),
    ));
    final actualNames = row.children
        .whereType<Builder>()
        .map((builder) {
          final tooltip = find.descendant(
            of: find.byWidget(builder),
            matching: find.byType(Tooltip),
          );
          return tester.widget<Tooltip>(tooltip).message;
        })
        .toList();
    expect(actualNames, expectedOrder);

    final firstTop = tester.getTopLeft(find.byTooltip(expectedOrder.first)).dy;
    for (final name in expectedOrder.skip(1)) {
      expect(tester.getTopLeft(find.byTooltip(name)).dy, closeTo(firstTop, 0.01));
    }

    final equippedRect = tester.getRect(find.byTooltip('已佩戴一'));
    final unequippedRect = tester.getRect(find.byTooltip('未佩戴一'));
    expect(equippedRect.height, unequippedRect.height);
    expect(equippedRect.center.dy, closeTo(unequippedRect.center.dy, 0.01));

    await tester.tap(find.byTooltip('未佩戴三'));
    await tester.pump();
    expect(find.text('未佩戴三'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('my profile medal strip scrolls horizontally without wrapping',
      (tester) async {
    tester.view.physicalSize = const Size(320, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    LKClient.shared.session
      ..securityKey = 'test-session'
      ..uid = 42;
    LKApi.client = LKClient.forTesting(httpClient: MockClient((request) async {
      final path = request.url.path;
      final Map<String, dynamic> data;
      if (path.contains('my-home-v1')) {
        data = {
          'profile': {'uid': 42, 'nickname': '测试用户'}
        };
      } else if (path.contains('my-medals-v1')) {
        data = {
          'list': [
            for (var i = 1; i <= 10; i++)
              {
                'medal_id': i,
                'name': '勋章 $i',
                'image': '',
                'equipped': i <= 3,
              },
          ],
        };
      } else {
        data = <String, dynamic>{};
      }
      return http.Response(jsonEncode({'code': 0, 'data': data}), 200,
          headers: {'content-type': 'application/json; charset=utf-8'});
    }));

    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: MyTab())));
    await tester.pumpAndSettle();

    final stripFinder = find.byKey(const ValueKey('my-tab-medal-strip'));
    expect(stripFinder, findsOneWidget);
    final firstMedal = find.byTooltip('勋章 1');
    final lastMedal = find.byTooltip('勋章 10');
    final firstTop = tester.getTopLeft(firstMedal).dy;
    for (var i = 2; i <= 10; i++) {
      expect(tester.getTopLeft(find.byTooltip('勋章 $i')).dy,
          closeTo(firstTop, 0.01));
    }

    expect(tester.getRect(lastMedal).right,
        greaterThan(tester.getRect(stripFinder).right));

    await tester.drag(stripFinder, const Offset(-300, 0));
    await tester.pumpAndSettle();

    expect(tester.getRect(lastMedal).right,
        lessThanOrEqualTo(tester.getRect(stripFinder).right));
    await tester.tap(lastMedal);
    await tester.pump();
    expect(find.text('勋章 10'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 3));
  });
}

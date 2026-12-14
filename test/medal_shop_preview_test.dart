import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yomiru/api/lk_api.dart';
import 'package:yomiru/api/lk_client.dart';
import 'package:yomiru/api/store.dart';
import 'package:yomiru/pages/medal_shop_page.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    LKApi.client = LKClient.shared;
    LKClient.shared.session.clear();
    LKStore.dataSaverMode.value = false;
  });

  testWidgets('tapping medal icon opens enlarged preview dialog and closes cleanly',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    LKStore.dataSaverMode.value = false;
    LKClient.shared.session
      ..uid = 7
      ..securityKey = 'sec-7';

    LKApi.client = LKClient.forTesting(
      httpClient: MockClient((request) async {
        if (request.url.path.endsWith('/api/bff/my-medal-center-v1')) {
          return http.Response(
            jsonEncode({
              'code': 0,
              'data': {
                'task_medals': [
                  {
                    'task_id': 11,
                    'name': '星辰任务勋章',
                    'description': '完成阅读打卡解锁',
                    'image': '/medals/star.png',
                  },
                ],
                'exchange_medals': const [],
              },
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response('{"code":0,"data":{}}', 200);
      }),
    );

    await tester.pumpWidget(const MaterialApp(home: MedalShopPage()));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.text('星辰任务勋章'), findsOneWidget);
    final previewTrigger = find.byTooltip('查看大图');
    expect(previewTrigger, findsOneWidget);

    await tester.tap(previewTrigger);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.byType(Dialog), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(Dialog),
        matching: find.byType(InteractiveViewer),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byType(Dialog),
        matching: find.text('星辰任务勋章'),
      ),
      findsOneWidget,
    );

    await tester.tap(find.byTooltip('关闭'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.byType(Dialog), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

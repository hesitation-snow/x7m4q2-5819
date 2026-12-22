import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yomiru/api/lk_client.dart';
import 'package:yomiru/api/models.dart';
import 'package:yomiru/services/crash_log_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    CrashLogService.instance.clear();
  });

  test('LKClient detects Cloudflare challenge while preserving plain HTTP 403',
      () async {
    final cfClient = LKClient.forTesting(
      httpClient: MockClient((_) async => http.Response(
            '<html><title>Just a moment...</title></html>',
            403,
            headers: const {
              'cf-mitigated': 'challenge',
              'server': 'cloudflare',
              'content-type': 'text/html; charset=utf-8',
              'cf-ray': 'abc123-NRT',
            },
          )),
    );

    await expectLater(
      cfClient.post('/api/bff/home-feed-v1', const {}),
      throwsA(
        isA<LKException>()
            .having((e) => e.message, 'message', contains('Cloudflare')),
      ),
    );

    final report = CrashLogService.instance.buildReport();
    expect(report, contains('Recent API events'));
    expect(report, contains('/api/bff/home-feed-v1'));
    expect(report, contains('cloudflare_challenge'));
    // Raw cf-ray must not be recorded in default crash logs.
    expect(report, isNot(contains('abc123-NRT')));

    final plain403Client = LKClient.forTesting(
      httpClient: MockClient((_) async => http.Response('Forbidden', 403)),
    );
    await expectLater(
      plain403Client.post('/api/bff/test-403', const {}),
      throwsA(
        isA<LKException>()
            .having((e) => e.message, 'message', isNot(contains('Cloudflare'))),
      ),
    );
  });

  test('LKClient tolerates numeric string code "0" and clears breadcrumbs on sessionRev',
      () async {
    final client = LKClient.forTesting(
      httpClient: MockClient((_) async => http.Response(
            jsonEncode(<String, Object?>{
              'code': '0',
              'data': <String, Object?>{'ok': true},
            }),
            200,
            headers: const {'content-type': 'application/json'},
          )),
    );
    final data = await client.post('/api/bff/string-code', const {});
    expect(data['ok'], isTrue);

    CrashLogService.instance.recordNetworkBreadcrumb(
      path: '/api/bff/user-1?token=secret123',
      statusCode: 502,
      reason: 'http_error',
    );
    expect(CrashLogService.instance.networkEvents, hasLength(1));
    expect(CrashLogService.instance.networkEvents.single,
        isNot(contains('secret123')));

    LKClient.sessionRev.value++;
    expect(CrashLogService.instance.networkEvents, isEmpty);
  });

  test('parseJsonFlag and safeJsonList degrade gracefully on drifted payloads',
      () {
    expect(parseJsonFlag(' TRUE '), isTrue);
    expect(parseJsonFlag('yes'), isTrue);
    expect(parseJsonFlag('0'), isFalse);
    expect(parseJsonFlag(null), isFalse);

    final parsed = safeJsonList<int>(
      <Object?>[
        <String, Object?>{'id': 1},
        'not-a-map',
        null,
        <String, Object?>{'id': 'bad'},
        <String, Object?>{'id': 2},
      ],
      (item) {
        final raw = item['id'];
        if (raw is int) return raw;
        throw const FormatException('bad item');
      },
    );
    expect(parsed, [1, 2]);
    expect(safeJsonList<int>('not-a-list', (_) => 1), isEmpty);
  });
}

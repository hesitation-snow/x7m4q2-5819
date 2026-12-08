import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yomiru/main.dart';
import 'package:yomiru/services/app_theme.dart';
import 'package:yomiru/services/crash_log_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    CrashLogService.instance.clear();
  });

  test('CrashLogService redacts credentials and caps ring buffer', () {
    for (var i = 0; i < CrashLogService.maxEntries + 5; i++) {
      CrashLogService.instance.recordPlatformError(
        'failed #$i security_key=secret-abc123 cookie=sid_999 Bearer tok_xyz',
        StackTrace.fromString('frame0'),
      );
    }
    final entries = CrashLogService.instance.entries;
    expect(entries.length, CrashLogService.maxEntries);
    final report = CrashLogService.instance.buildReport(appVersion: '1.6.0');
    expect(report, isNot(contains('secret-abc123')));
    expect(report, isNot(contains('sid_999')));
    expect(report, isNot(contains('tok_xyz')));
    expect(report, contains('[REDACTED]'));
    expect(report, contains('failed #${CrashLogService.maxEntries + 4}'));
  });

  test('AppTheme enables standard long-press tooltips', () {
    final theme = AppTheme.build(Brightness.light);
    expect(theme.tooltipTheme.triggerMode, isNot(TooltipTriggerMode.manual));
  });

  testWidgets('LKApp configures zh_CN localization delegates', (tester) async {
    await tester.pumpWidget(const LKApp());
    await tester.pump();
    final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
    expect(app.locale, const Locale('zh', 'CN'));
    expect(app.supportedLocales, contains(const Locale('zh', 'CN')));
    expect(app.localizationsDelegates, isNotNull);
  });
}

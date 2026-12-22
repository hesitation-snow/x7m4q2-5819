import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yomiru/api/lk_client.dart';
import 'package:yomiru/api/store.dart';
import 'package:yomiru/reader/reader_bookmarks.dart';
import 'package:yomiru/reader/reading_position.dart';
import 'package:yomiru/services/reader_font_service.dart';
import 'package:yomiru/services/reader_tts_preferences.dart';
import 'package:yomiru/services/settings_backup_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  late Directory tempSupport;
  var secureStorageCalls = 0;

  setUp(() async {
    secureStorageCalls = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureChannel, (call) async {
      secureStorageCalls++;
      return null;
    });
    SharedPreferences.setMockInitialValues(<String, Object>{});
    LKClient.shared.session.clear();
    tempSupport = await Directory.systemTemp.createTemp('yomiru_backup_font_');
    final fontService = ReaderFontService.instance;
    fontService.resetForTesting();
    fontService.supportDirectoryOverride = () async => tempSupport;
    fontService.registerFontOverride = (_, __) async {};
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureChannel, null);
    LKClient.shared.session.clear();
    ReaderFontService.instance.resetForTesting();
    if (await tempSupport.exists()) {
      await tempSupport.delete(recursive: true);
    }
  });

  test('export excludes credentials/secrets and restore round-trips all allowed prefs',
      () async {
    LKClient.shared.session
      ..uid = 42
      ..securityKey = 'super-secret-session-key'
      ..nickname = 'Tester';

    final accountKey = ReaderTtsPreferences.accountKeyForUid(42);
    final prefs = await SharedPreferences.getInstance();
    // Sensitive keys that must NEVER appear in exported JSON.
    await prefs.setString('security_key', 'plain-legacy-secret');
    await prefs.setInt('uid', 42);
    await prefs.setString('nickname', 'Tester');

    // Allowed app, glass, reader, bookmark, TTS & custom TTS metadata keys.
    await prefs.setString('theme_mode', 'dark');
    await prefs.setBool('pure_black_dark', true);
    await prefs.setInt('theme_seed_color', 0xFF336699);
    await prefs.setInt('grid_column_count', 3);
    await prefs.setDouble('glass_blur', 8.5);
    await prefs.setBool('glass_keep_visible_on_scroll', true);
    await prefs.setDouble('r_font', 20.0);
    await prefs.setDouble('r_lh', 1.9);
    await prefs.setInt('r_text_color', 0xFF222222);
    await prefs.setBool('r_paged', true);

    await ReaderBookmarkStore.add(
      uid: 42,
      bookmark: ReaderBookmark(
        id: 'bm-1',
        bookId: 1001,
        chapterId: 2002,
        chapterTitle: '第一章',
        position: const ReadingPosition.text(blockIndex: 3, offset: 5),
        context: '这是一段用于测试备份的书签上下文',
        contextOffset: 2,
        createdAt: DateTime.utc(2026, 12, 22, 8, 0),
      ),
    );

    await ReaderTtsPreferences.save(
      const ReaderTtsPreferences(
        sourceMode: 'online',
        rate: 1.35,
        continuousChapter: true,
      ),
      accountKey: accountKey,
    );

    await prefs.setString(
      ReaderTtsPreferences.customMetadataKey(accountKey),
      jsonEncode(<String, Object?>{
        'schemaVersion': 1,
        'provider': 'azure',
        'endpointUrl': 'https://eastasia.tts.speech.microsoft.com/cognitiveservices/v1',
        'voiceName': 'zh-CN-XiaoxiaoNeural',
        'displayName': '晓晓',
        'locale': 'zh-CN',
        'authMode': 'azureSubscriptionKey',
        'outputFormat': 'audio-24khz-48kbitrate-mono-mp3',
        // Defense-in-depth: even if a rogue secret key existed, export must strip it.
        'api_key': 'should-never-leak',
        'token': 'should-never-leak-2',
      }),
    );

    // Import a custom font so font preference is included in backup.
    final fontFile = File(p.join(tempSupport.path, 'source_demo.ttf'));
    await fontFile.writeAsBytes(<int>[0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
    await ReaderFontService.instance.importFontFile(fontFile.path);

    final exported =
        await SettingsBackupService.exportBackupJson(appVersion: '1.6.0+14');

    // Never leaks credentials or secrets, never touches FlutterSecureStorage.
    expect(exported, isNot(contains('super-secret-session-key')));
    expect(exported, isNot(contains('plain-legacy-secret')));
    expect(exported, isNot(contains('should-never-leak')));
    expect(secureStorageCalls, 0);

    final preview = SettingsBackupService.inspectBackupJson(exported);
    expect(preview.version, SettingsBackupService.currentVersion);
    expect(preview.appVersion, '1.6.0+14');
    expect(preview.settingsCount, greaterThanOrEqualTo(4));
    expect(preview.readerCount, greaterThanOrEqualTo(4));
    expect(preview.bookmarkCount, 1);
    expect(preview.hasGlass, isTrue);
    expect(preview.hasTts, isTrue);
    expect(preview.hasCustomTtsMetadata, isTrue);
    expect(preview.customFontName, 'source demo');

    // Simulate a fresh device signed in as a different user (uid 99) with no imported fonts.
    SharedPreferences.setMockInitialValues(<String, Object>{});
    LKClient.shared.session
      ..uid = 99
      ..securityKey = 'new-device-session';
    ReaderFontService.instance.resetForTesting();
    final emptyFontDir =
        await Directory.systemTemp.createTemp('yomiru_backup_empty_font_');
    addTearDown(() async {
      if (await emptyFontDir.exists()) {
        await emptyFontDir.delete(recursive: true);
      }
    });
    ReaderFontService.instance.supportDirectoryOverride = () async => emptyFontDir;
    ReaderFontService.instance.registerFontOverride = (_, __) async {};

    final result = await SettingsBackupService.restoreBackupJson(exported);
    expect(result.restoredSettings, greaterThanOrEqualTo(4));
    expect(result.restoredReaderPrefs, greaterThanOrEqualTo(4));
    expect(result.restoredGlass, isTrue);
    expect(result.restoredBookmarks, 1);
    expect(result.restoredTts, isTrue);
    expect(result.restoredCustomTtsMetadata, isTrue);
    expect(result.missingCustomFontName, 'source demo');

    // Verify restored live values & session preservation.
    expect(LKClient.shared.session.uid, 99);
    expect(LKStore.themeMode.value, ThemeMode.dark);
    expect(LKStore.pureBlackDark.value, isTrue);
    expect(LKStore.themeSeedColor.value, 0xFF336699);
    expect(LKStore.gridColumnCount.value, 3);
    expect(LKStore.glassConfiguration.value.blur, closeTo(8.5, 0.01));
    expect(secureStorageCalls, 0);

    final restoredReader = await ReaderPrefs.loadAll();
    expect(restoredReader.fontSize, 20.0);
    expect(restoredReader.typography.lineHeight, 1.9);
    expect(restoredReader.textColor, 0xFF222222);
    expect(restoredReader.pagedMode, isTrue);

    final restoredBookmarks = await ReaderBookmarkStore.list(
      uid: 99,
      bookId: 1001,
      chapterId: 2002,
    );
    expect(restoredBookmarks, hasLength(1));
    expect(restoredBookmarks.single.id, 'bm-1');

    final restoredTts = await ReaderTtsPreferences.loadOrNull(
      ReaderTtsPreferences.accountKeyForUid(99),
    );
    expect(restoredTts?.rate, closeTo(1.35, 0.01));
    expect(restoredTts?.continuousChapter, isTrue);
  });

  test('inspectBackupJson rejects invalid JSON, wrong schema, and unsupported version',
      () {
    expect(
      () => SettingsBackupService.inspectBackupJson('not json'),
      throwsFormatException,
    );
    expect(
      () => SettingsBackupService.inspectBackupJson(
        jsonEncode({'schema': 'other.app', 'version': 1}),
      ),
      throwsFormatException,
    );
    expect(
      () => SettingsBackupService.inspectBackupJson(
        jsonEncode({
          'schema': SettingsBackupService.schemaId,
          'version': 99,
        }),
      ),
      throwsFormatException,
    );
  });
}

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yomiru/api/lk_client.dart';
import 'package:yomiru/api/models.dart';
import 'package:yomiru/api/store.dart';
import 'package:yomiru/reader/reader_language_segments.dart'
    show ReaderLanguageSegments, ReaderSpeechLanguage;
import 'package:yomiru/reader/reader_speech_session.dart'
    show SpeechAudioCache, SpeechSynthesisConfig;
import 'package:yomiru/reader/reader_tts_core.dart';
import 'package:yomiru/reader/reader_typography.dart';
import 'package:yomiru/services/crash_log_service.dart';
import 'package:yomiru/services/epub/epub_builder.dart';
import 'package:yomiru/services/epub/epub_models.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Phase B & C Regression Tests', () {
    test('ReaderTypography implements structural equality and hashCode', () {
      const a = ReaderTypography();
      final b = ReaderTypography.standard();
      final c = b.copyWith(lineHeight: 2.0);
      final d = c.copyWith(lineHeight: 1.70);

      expect(a, equals(b));
      expect(a.hashCode, equals(b.hashCode));
      expect(a, isNot(equals(c)));
      expect(a, equals(d));
      expect(a.hashCode, equals(d.hashCode));
    });

    test('GlassConfiguration implements structural equality and hashCode', () {
      final a = GlassConfiguration();
      final b = GlassConfiguration();
      final c = b.copyWith(blur: 10);
      final d = c.copyWith(blur: 3);

      expect(a, equals(b));
      expect(a.hashCode, equals(b.hashCode));
      expect(a, isNot(equals(c)));
      expect(a, equals(d));
      expect(a.hashCode, equals(d.hashCode));
    });

    test(
        'ReaderLanguageSegments classifies pure English as other while keeping ja/ko/zh',
        () {
      const classifier =
          ReaderLanguageSegments(defaultLanguage: ReaderSpeechLanguage.chinese);
      final segments = <TtsSegment>[
        const TtsSegment(
          blockIndex: 0,
          startOffset: 0,
          endOffset: 11,
          text: 'Hello world',
        ),
        const TtsSegment(
          blockIndex: 1,
          startOffset: 0,
          endOffset: 5,
          text: 'こんにちは',
        ),
        const TtsSegment(
          blockIndex: 2,
          startOffset: 0,
          endOffset: 5,
          text: '안녕하세요',
        ),
        const TtsSegment(
          blockIndex: 3,
          startOffset: 0,
          endOffset: 4,
          text: '中文正文',
        ),
        const TtsSegment(
          blockIndex: 4,
          startOffset: 0,
          endOffset: 8,
          text: '主角说了OK',
        ),
      ];

      final out = classifier.classify(segments);
      expect(out[0].language, ReaderSpeechLanguage.other);
      expect(out[1].language, ReaderSpeechLanguage.japanese);
      expect(out[2].language, ReaderSpeechLanguage.korean);
      expect(out[3].language, ReaderSpeechLanguage.chinese);
      expect(out[4].language, ReaderSpeechLanguage.chinese);
    });

    test('compareVersions respects SemVer prerelease ordering', () {
      expect(compareVersions('1.6.0-beta.1', '1.6.0'), -1);
      expect(compareVersions('1.6.0', '1.6.0-beta.1'), 1);
      expect(compareVersions('1.6.0-alpha.1', '1.6.0-beta.1'), -1);
      expect(compareVersions('1.6.0-rc.2', '1.6.0-rc.10'), -1);
      expect(compareVersions('v1.6.0+2014', '1.6.0'), 0);
      expect(compareVersions('v1.6.1-alpha.1', '1.6.0'), 1);
    });

    test('CrashLogService sanitizes secrets and clears on sessionRev change',
        () {
      final sanitized = CrashLogService.sanitize(
        'Cookie: sid=abc123; security_key=secret99\n'
        'Authorization: Bearer tok.en_123\n'
        'Contact: reader@example.com for /users/987654?uid=12345',
      );
      expect(sanitized, isNot(contains('abc123')));
      expect(sanitized, isNot(contains('secret99')));
      expect(sanitized, isNot(contains('tok.en_123')));
      expect(sanitized, isNot(contains('reader@example.com')));
      expect(sanitized, isNot(contains('987654')));
      expect(sanitized, isNot(contains('12345')));
      expect(sanitized, contains('[REDACTED]'));
      expect(sanitized, contains('[EMAIL_REDACTED]'));

      final service = CrashLogService.instance;
      service.clear();
      service.recordFlutterError(
        FlutterErrorDetails(
          exception: Exception('token=very_secret_val for test@domain.org'),
          stack: StackTrace.current,
        ),
      );
      expect(service.entries, isNotEmpty);
      expect(service.entries.last, isNot(contains('very_secret_val')));

      LKClient.sessionRev.value++;
      expect(service.entries, isEmpty);
    });

    test('SpeechAudioCache.put rejects 0-byte and empty RIFF/WAVE files',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('yomiru_cache_reg_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final cache = SpeechAudioCache(temporaryDirectory: () async => tempDir);
      const config = SpeechSynthesisConfig(
        source: 'system',
        voice: 'default',
        language: 'zh-CN',
        rate: 1.0,
      );

      await expectLater(
        cache.put('u1', 'empty', config, (path) async {
          final f = File(path);
          await f.writeAsBytes(const <int>[]);
          return f;
        }),
        throwsStateError,
      );

      final emptyWav = Uint8List(44)
        ..setAll(0, ascii.encode('RIFF'))
        ..setAll(8, ascii.encode('WAVE'));
      await expectLater(
        cache.put('u1', 'empty_wav', config, (path) async {
          final f = File(path);
          await f.writeAsBytes(emptyWav);
          return f;
        }),
        throwsStateError,
      );

      final validWav = Uint8List(64)
        ..setAll(0, ascii.encode('RIFF'))
        ..setAll(8, ascii.encode('WAVE'));
      final cached = await cache.put('u1', 'valid_wav', config, (path) async {
        final f = File(path);
        await f.writeAsBytes(validWav);
        return f;
      });
      expect(await cached.exists(), isTrue);
      expect(await cached.length(), 64);
    });

    test(
        'EpubBuilder preserves percent-encoded image names and skips missing map targets',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('yomiru_epub_reg_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final taskDir = Directory('${tempDir.path}/task');
      final chaptersDir = Directory('${taskDir.path}/chapters');
      final imagesDir = Directory('${taskDir.path}/images');
      await chaptersDir.create(recursive: true);
      await imagesDir.create(recursive: true);

      const percentName = 'pic%20name.jpg';
      final jpgBytes = <int>[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10];
      await File('${imagesDir.path}/$percentName').writeAsBytes(jpgBytes);

      await File('${taskDir.path}/image_map.json').writeAsString(jsonEncode({
        'https://img.example.com/exists.jpg': percentName,
        'https://img.example.com/missing.jpg': 'does_not_exist.jpg',
      }));

      await File('${chaptersDir.path}/1.json').writeAsString(jsonEncode({
        'body_text': '有图正文',
        'body_html':
            '<p>有图：<img src="https://img.example.com/exists.jpg" /></p>'
                '<p>直接文件名：<img src="pic%20name.jpg" /></p>'
                '<p>缺失目标：<img src="https://img.example.com/missing.jpg" /></p>',
      }));

      final outPath = '${tempDir.path}/out.epub';
      const ctx = EpubBuildContext(
        taskDir: '',
        outputPath: '',
        bookId: 1,
        bookTitle: '回归测试',
        authorName: '测试',
        summary: '',
        includeIllustrations: true,
        exportIncomplete: false,
        chapters: [
          EpubChapterItem(
            chapterId: 1,
            chapterNo: 1,
            title: '第一章',
            volumeId: 10,
            volumeTitle: '第一卷',
          ),
        ],
        completedChapterIds: [1],
      );

      final size = await EpubBuilder.packageInIsolate(
        EpubBuildContext(
          taskDir: taskDir.path,
          outputPath: outPath,
          bookId: ctx.bookId,
          bookTitle: ctx.bookTitle,
          authorName: ctx.authorName,
          summary: ctx.summary,
          includeIllustrations: ctx.includeIllustrations,
          exportIncomplete: ctx.exportIncomplete,
          chapters: ctx.chapters,
          completedChapterIds: ctx.completedChapterIds,
        ),
      );
      expect(size, greaterThan(100));

      final epubBytes = await File(outPath).readAsBytes();
      final chapterXhtml =
          _extractFileFromZip(epubBytes, 'EPUB/text/ch_0001.xhtml');
      expect(chapterXhtml, contains('../images/pic%20name.jpg'));
      expect(chapterXhtml, isNot(contains('does_not_exist.jpg')));
    });
  });
}

String _extractFileFromZip(Uint8List bytes, String targetName) {
  var offset = 0;
  final byteData = ByteData.sublistView(bytes);
  while (offset < bytes.length - 30) {
    final sig = byteData.getUint32(offset, Endian.little);
    if (sig == 0x04034b50) {
      final method = byteData.getUint16(offset + 8, Endian.little);
      final compSize = byteData.getUint32(offset + 18, Endian.little);
      final nameLen = byteData.getUint16(offset + 26, Endian.little);
      final extraLen = byteData.getUint16(offset + 28, Endian.little);
      final name =
          utf8.decode(bytes.sublist(offset + 30, offset + 30 + nameLen));
      final payloadOffset = offset + 30 + nameLen + extraLen;
      if (name == targetName) {
        final payload = bytes.sublist(payloadOffset, payloadOffset + compSize);
        if (method == 0) {
          return utf8.decode(payload);
        } else if (method == 8) {
          return utf8.decode(ZLibDecoder(raw: true).convert(payload));
        }
      }
      offset = (payloadOffset + compSize).toInt();
    } else {
      offset++;
    }
  }
  throw StateError('File $targetName not found in zip');
}

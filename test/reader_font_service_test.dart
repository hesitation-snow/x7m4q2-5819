import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yomiru/reader/reader_typography.dart';
import 'package:yomiru/services/native_document_bridge.dart';
import 'package:yomiru/services/reader_font_service.dart';
import 'package:yomiru/widgets/reader_font_sheet.dart';
import 'package:yomiru/widgets/reader_typography_sheet.dart';

Uint8List _fakeTtfBytes() => Uint8List.fromList(<int>[
      0x00, 0x01, 0x00, 0x00, // TrueType SFNT header
      0x00, 0x0A, 0x00, 0x80,
      0x00, 0x03, 0x00, 0x20,
      0x68, 0x65, 0x61, 0x64,
    ]);

Uint8List _fakeOtfBytes() => Uint8List.fromList(<int>[
      0x4F, 0x54, 0x54, 0x4F, // 'OTTO' OpenType CFF header
      0x00, 0x0A, 0x00, 0x80,
      0x00, 0x03, 0x00, 0x20,
      0x43, 0x46, 0x46, 0x20,
    ]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempSupport;
  late Directory tempInput;
  late List<String> registeredFamilies;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tempSupport = await Directory.systemTemp.createTemp('yomiru_font_support_');
    tempInput = await Directory.systemTemp.createTemp('yomiru_font_input_');
    registeredFamilies = <String>[];
    final service = ReaderFontService.instance;
    service.resetForTesting();
    service.supportDirectoryOverride = () async => tempSupport;
    service.registerFontOverride = (family, _) async {
      registeredFamilies.add(family);
    };
  });

  tearDown(() async {
    ReaderFontService.instance.resetForTesting();
    NativeDocumentBridge.pickFileOverride = null;
    if (await tempSupport.exists()) {
      await tempSupport.delete(recursive: true);
    }
    if (await tempInput.exists()) {
      await tempInput.delete(recursive: true);
    }
  });

  test('detectFontFormat recognizes TTF, Apple TTF, and OTF and rejects garbage',
      () {
    expect(ReaderFontService.detectFontFormat(_fakeTtfBytes()), 'ttf');
    expect(ReaderFontService.detectFontFormat(_fakeOtfBytes()), 'otf');
    expect(
      ReaderFontService.detectFontFormat(
        Uint8List.fromList(<int>[
          0x74, 0x72, 0x75, 0x65, 0, 0, 0, 0, 0, 0, 0, 0,
        ]),
      ),
      'ttf',
    );
    expect(
      ReaderFontService.detectFontFormat(Uint8List.fromList('<html>nope</html>'.codeUnits)),
      isNull,
    );
    expect(ReaderFontService.detectFontFormat(Uint8List(4)), isNull);
  });

  test('import, reload, switch, and delete lifecycle works cleanly', () async {
    final service = ReaderFontService.instance;
    final ttfFile = File(p.join(tempInput.path, 'LXGW_WenKai.ttf'));
    await ttfFile.writeAsBytes(_fakeTtfBytes());
    final otfFile = File(p.join(tempInput.path, 'SourceHanSerif.otf'));
    await otfFile.writeAsBytes(_fakeOtfBytes());

    final font1 = await service.importFontFile(ttfFile.path);
    expect(font1.name, 'LXGW WenKai');
    expect(font1.format, 'ttf');
    expect(service.activeFontFamily.value, font1.familyName);
    expect(service.activeFontLabel, 'LXGW WenKai');
    expect(registeredFamilies, [font1.familyName]);

    final font2 = await service.importFontFile(otfFile.path);
    expect(font2.name, 'SourceHanSerif');
    expect(font2.format, 'otf');
    expect(service.activeFontFamily.value, font2.familyName);
    expect(service.installedFonts.value, hasLength(2));

    // Reload simulates app cold restart: selection & font registration survive.
    registeredFamilies.clear();
    service.resetForTesting();
    service.supportDirectoryOverride = () async => tempSupport;
    service.registerFontOverride = (family, _) async {
      registeredFamilies.add(family);
    };
    await service.reload();
    expect(service.installedFonts.value, hasLength(2));
    expect(service.selectedFontId, font2.id);
    expect(service.activeFontFamily.value, font2.familyName);
    expect(registeredFamilies, [font2.familyName]);

    // Switch back to system default, then delete active font.
    await service.selectFont(font1.id);
    expect(service.activeFontFamily.value, font1.familyName);
    await service.deleteFont(font1.id);
    expect(service.activeFontFamily.value, isNull);
    expect(service.activeFontLabel, ReaderFontService.defaultFontLabel);
    expect(service.installedFonts.value, hasLength(1));
  });

  test('importFontFile rejects missing, empty, and non-font files', () async {
    final service = ReaderFontService.instance;
    await expectLater(
      service.importFontFile(p.join(tempInput.path, 'missing.ttf')),
      throwsFormatException,
    );

    final emptyFile = File(p.join(tempInput.path, 'empty.ttf'));
    await emptyFile.writeAsBytes(const <int>[]);
    await expectLater(
      service.importFontFile(emptyFile.path),
      throwsFormatException,
    );

    final badFile = File(p.join(tempInput.path, 'fake.ttf'));
    await badFile.writeAsString('not a real font file at all');
    await expectLater(
      service.importFontFile(badFile.path),
      throwsFormatException,
    );
  });

  testWidgets('ReaderTypographySheet shows font label and applies fontFamily to preview',
      (tester) async {
    var tapped = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ReaderTypographySheet(
            initialTypography: const ReaderTypography(),
            fontSize: 17,
            textColor: Colors.black,
            backgroundColor: Colors.white,
            linkColor: Colors.blue,
            isDark: false,
            fontFamily: 'yomiru_custom_font_demo',
            fontLabel: '霞鹜文楷',
            onManageFonts: () => tapped = true,
            onPreviewChange: (_) {},
            onCommit: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('阅读字体'), findsOneWidget);
    expect(find.text('霞鹜文楷'), findsOneWidget);

    final previewText = tester
        .widgetList<Text>(find.byType(Text))
        .where((t) => t.style?.fontFamily == 'yomiru_custom_font_demo');
    expect(previewText, isNotEmpty);

    await tester.tap(find.byKey(const ValueKey('reader-typography-font-row')));
    await tester.pump();
    expect(tapped, isTrue);
  });

  testWidgets('showReaderFontSheet imports via bridge and activates new font',
      (tester) async {
    final ttfFile = File(p.join(tempInput.path, 'MyNovelFont.ttf'));
    ttfFile.writeAsBytesSync(_fakeTtfBytes());
    final ttfSize = ttfFile.lengthSync();
    NativeDocumentBridge.pickFileOverride = ({
      required allowedExtensions,
      required mimeTypes,
      required maxBytes,
    }) async {
      return PickedDocumentFile(
        path: ttfFile.path,
        name: 'MyNovelFont.ttf',
        sizeBytes: ttfSize,
      );
    };

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () => showReaderFontSheet(context),
              child: const Text('打开字体'),
            ),
          ),
        ),
      ),
    );
    await tester.runAsync(() => ReaderFontService.instance.ensureLoaded());
    await tester.tap(find.text('打开字体'));
    await tester.pumpAndSettle();

    expect(find.text('系统默认'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('reader-font-import-button')));
    for (var i = 0;
        i < 25 && ReaderFontService.instance.activeFontLabel != 'MyNovelFont';
        i++) {
      await tester.pump(const Duration(milliseconds: 20));
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)));
    }
    await tester.pumpAndSettle();

    expect(ReaderFontService.instance.activeFontLabel, 'MyNovelFont');
    expect(find.text('MyNovelFont'), findsOneWidget);
  });
}

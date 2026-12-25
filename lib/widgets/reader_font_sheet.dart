import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/app_motion.dart';
import '../services/native_document_bridge.dart';
import '../services/reader_font_service.dart';
import '../widgets/common.dart';
import '../widgets/m3_menu_sheet.dart';

/// 打开本地自定义阅读字体管理面板（支持导入 TTF / OTF、实时预览与删除）。
Future<void> showReaderFontSheet(BuildContext context) async {
  await ReaderFontService.instance.ensureLoaded();
  unawaited(ReaderFontService.instance.ensureAllFontsRegisteredForPreview());
  if (!context.mounted) return;
  await showModalBottomSheet<void>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    showDragHandle: false,
    backgroundColor: Colors.transparent,
    sheetAnimationStyle: AppMotion.style(context),
    builder: (_) => const _ReaderFontSheet(),
  );
}

class _ReaderFontSheet extends StatefulWidget {
  const _ReaderFontSheet();

  @override
  State<_ReaderFontSheet> createState() => _ReaderFontSheetState();
}

class _ReaderFontSheetState extends State<_ReaderFontSheet> {
  bool _importing = false;

  Future<void> _importFont() async {
    if (_importing) return;
    setState(() => _importing = true);
    String? tempPath;
    try {
      final picked = await NativeDocumentBridge.pickFile(
        allowedExtensions: const <String>['ttf', 'otf'],
        maxBytes: ReaderFontService.maxFontBytes,
      );
      if (picked == null) return;
      tempPath = picked.path;
      final existingIds = ReaderFontService.instance.installedFonts.value
          .map((f) => f.id)
          .toSet();
      final font = await ReaderFontService.instance.importFontFile(
        picked.path,
        displayName: picked.name,
      );
      if (!mounted) return;
      HapticFeedback.selectionClick();
      final reused = existingIds.contains(font.id);
      showLkSnackBar(
        context,
        reused ? '该字体已存在，已直接切换：${font.name}' : '已导入并切换字体：${font.name}',
        tone: LkNoticeTone.success,
      );
    } on PlatformException catch (error) {
      if (!mounted) return;
      final message = switch (error.code) {
        'FILE_TOO_LARGE' => '字体文件过大（上限 40 MB）',
        'PICK_IN_PROGRESS' => '请先完成当前文件选择',
        _ => '选择字体文件失败，请重试',
      };
      showLkError(context, message);
    } on UnsupportedError catch (error) {
      if (!mounted) return;
      showLkError(context, error.message ?? '当前平台暂不支持导入本地字体');
    } on FormatException catch (error) {
      if (!mounted) return;
      showLkError(context, error.message);
    } catch (_) {
      if (!mounted) return;
      showLkError(context, '导入字体失败，请检查文件是否完整');
    } finally {
      if (tempPath != null && tempPath.contains('picked_files')) {
        final staged = File(tempPath);
        unawaited(staged.delete().catchError((_) => staged));
      }
      if (mounted) setState(() => _importing = false);
    }
  }

  Future<void> _selectFont(String? id) async {
    try {
      await ReaderFontService.instance.selectFont(id);
      HapticFeedback.selectionClick();
    } on FormatException catch (error) {
      if (mounted) showLkError(context, error.message);
    } catch (_) {
      if (mounted) showLkError(context, '切换字体失败，请稍后重试');
    }
  }

  Future<void> _renameFont(ReaderCustomFont font) async {
    final controller = TextEditingController(text: font.name);
    String? submitted;
    try {
      submitted = await showDialog<String>(
        context: context,
        animationStyle: AppMotion.style(context),
        builder: (dialogCtx) => AlertDialog(
          title: const Text('重命名字体'),
          content: TextField(
            key: const ValueKey('reader-font-rename-input'),
            controller: controller,
            autofocus: true,
            maxLength: 48,
            decoration: const InputDecoration(
              labelText: '展示名称',
              hintText: '例如：霞鹜文楷、思源宋体',
            ),
            textInputAction: TextInputAction.done,
            onSubmitted: (value) => Navigator.pop(dialogCtx, value),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogCtx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogCtx, controller.text),
              child: const Text('保存'),
            ),
          ],
        ),
      );
    } finally {
      controller.dispose();
    }
    if (submitted == null || !mounted) return;
    try {
      final updated =
          await ReaderFontService.instance.renameFont(font.id, submitted);
      if (!mounted) return;
      if (updated.name != font.name) {
        showLkSnackBar(
          context,
          '已重命名为：${updated.name}',
          tone: LkNoticeTone.success,
        );
      }
    } on FormatException catch (error) {
      if (mounted) showLkError(context, error.message);
    } catch (_) {
      if (mounted) showLkError(context, '重命名失败，请稍后重试');
    }
  }

  Future<void> _confirmDelete(ReaderCustomFont font) async {
    final confirmed = await showDialog<bool>(
      context: context,
      animationStyle: AppMotion.style(context),
      builder: (dialogCtx) => AlertDialog(
        title: const Text('删除字体？'),
        content: Text('将从本机删除「${font.name}」。若当前正在使用，将自动切回系统默认字体。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogCtx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await ReaderFontService.instance.deleteFont(font.id);
    if (!mounted) return;
    showLkSnackBar(
      context,
      '已删除字体：${font.name}',
      tone: LkNoticeTone.info,
    );
  }

  @override
  Widget build(BuildContext context) {
    final service = ReaderFontService.instance;
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: Listenable.merge([
        service.activeFontFamily,
        service.installedFonts,
        service.loadedFontsRevision,
      ]),
      builder: (context, _) {
        final fonts = service.installedFonts.value;
        final selectedId = service.selectedFontId;
        return M3MenuSheet(
          title: '阅读字体',
          icon: Icons.font_download_outlined,
          description: '支持导入本机 TTF / OTF 字体文件，仅保存在本机且不受清除缓存影响。',
          children: [
            _FontOptionTile(
              title: ReaderFontService.defaultFontLabel,
              subtitle: '跟随设备系统默认正文渲染',
              sampleText: '微风拂过午后的书页，字句清晰舒展。',
              fontFamily: null,
              selected: selectedId == null,
              onTap: () => _selectFont(null),
            ),
            for (final font in fonts) ...[
              const SizedBox(height: 8),
              _FontOptionTile(
                title: font.name,
                subtitle:
                    '${font.format.toUpperCase()} · ${ReaderFontService.formatBytes(font.sizeBytes)}',
                sampleText: '微风拂过午后的书页，字句清晰舒展。',
                fontFamily: font.familyName,
                selected: selectedId == font.id,
                onTap: () => _selectFont(font.id),
                onRename: () => _renameFont(font),
                onDelete: () => _confirmDelete(font),
              ),
            ],
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              child: FilledButton.tonalIcon(
                key: const ValueKey('reader-font-import-button'),
                onPressed: _importing ? null : _importFont,
                icon: _importing
                    ? SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: scheme.onSecondaryContainer,
                        ),
                      )
                    : const Icon(Icons.add_rounded),
                label: Text(_importing ? '正在导入字体…' : '导入本地字体（TTF / OTF）'),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _FontOptionTile extends StatelessWidget {
  const _FontOptionTile({
    required this.title,
    required this.subtitle,
    required this.sampleText,
    required this.fontFamily,
    required this.selected,
    required this.onTap,
    this.onRename,
    this.onDelete,
  });

  final String title;
  final String subtitle;
  final String sampleText;
  final String? fontFamily;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback? onRename;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: selected
          ? scheme.primaryContainer.withValues(alpha: 0.65)
          : scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: selected
              ? scheme.primary.withValues(alpha: 0.6)
              : scheme.outlineVariant.withValues(alpha: 0.25),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
          child: Row(
            children: [
              Icon(
                selected
                    ? Icons.check_circle_rounded
                    : Icons.radio_button_unchecked_rounded,
                size: 20,
                color: selected ? scheme.primary : scheme.outline,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight:
                            selected ? FontWeight.w700 : FontWeight.w600,
                        color: selected
                            ? scheme.onPrimaryContainer
                            : scheme.onSurface,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      sampleText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: fontFamily,
                        fontSize: 13.5,
                        color: selected
                            ? scheme.onPrimaryContainer.withValues(alpha: 0.88)
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.85),
                      ),
                    ),
                  ],
                ),
              ),
              if (onRename != null)
                IconButton(
                  tooltip: '重命名字体',
                  visualDensity: VisualDensity.compact,
                  icon: Icon(
                    Icons.edit_outlined,
                    size: 19,
                    color: scheme.onSurfaceVariant,
                  ),
                  onPressed: onRename,
                ),
              if (onDelete != null)
                IconButton(
                  tooltip: '删除字体',
                  visualDensity: VisualDensity.compact,
                  icon: Icon(
                    Icons.delete_outline_rounded,
                    size: 20,
                    color: scheme.onSurfaceVariant,
                  ),
                  onPressed: onDelete,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

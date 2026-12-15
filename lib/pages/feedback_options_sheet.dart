import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../services/app_motion.dart';
import '../services/app_update_service.dart';
import '../services/crash_log_service.dart';
import '../widgets/common.dart';
import '../widgets/m3_controls.dart';
import '../widgets/m3_menu_sheet.dart';

const githubIssuesUrl = 'https://github.com/hesitation-snow/Yomiru/issues';
const telegramFeedbackUrl = 'https://t.me/FurippuFurappazu';

Future<void> showFeedbackOptions(BuildContext context) async {
  final destination = await showModalBottomSheet<String>(
    context: context,
    useSafeArea: true,
    sheetAnimationStyle: AppMotion.style(context),
    backgroundColor: Colors.transparent,
    isScrollControlled: true,
    showDragHandle: false,
    builder: (sheetContext) => M3MenuSheet(
      title: '反馈问题',
      icon: Icons.feedback_outlined,
      description: '连接问题请先用浏览器确认轻之国度官网是否能正常访问。',
      children: [
        M3OptionTile(
          icon: Icons.bug_report_outlined,
          title: '在 GitHub 提交 Issue',
          trailing: const Icon(Icons.open_in_new_rounded, size: 18),
          onTap: () => Navigator.pop(sheetContext, githubIssuesUrl),
        ),
        M3OptionTile(
          icon: Icons.send_outlined,
          title: '加入 Telegram 群组',
          trailing: const Icon(Icons.open_in_new_rounded, size: 18),
          onTap: () => Navigator.pop(sheetContext, telegramFeedbackUrl),
        ),
        M3OptionTile(
          icon: Icons.description_outlined,
          title: '复制诊断日志（已脱敏）',
          onTap: () async {
            String? appVersion;
            try {
              final info = await PackageInfo.fromPlatform();
              if (info.version.isNotEmpty) {
                appVersion = info.buildNumber.isNotEmpty
                    ? '${info.version}+${info.buildNumber}'
                    : info.version;
              }
            } catch (_) {}
            final report =
                CrashLogService.instance.buildReport(appVersion: appVersion);
            await Clipboard.setData(ClipboardData(text: report));
            if (sheetContext.mounted) {
              Navigator.pop(sheetContext);
            }
            if (context.mounted) {
              showLkSnackBar(
                context,
                '已复制最近诊断日志到剪贴板',
                tone: LkNoticeTone.success,
              );
            }
          },
        ),
      ],
    ),
  );
  if (destination != null && context.mounted) {
    await YomiruUpdateService.openExternal(context, destination);
  }
}

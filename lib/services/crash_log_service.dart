import 'package:flutter/foundation.dart';

import '../api/lk_client.dart';

class CrashLogService {
  CrashLogService._() {
    LKClient.sessionRev.addListener(clear);
  }

  static final CrashLogService instance = CrashLogService._();
  static const int maxEntries = 30;
  static const int maxNetworkEvents = 20;

  final List<String> _entries = <String>[];
  final List<String> _networkEvents = <String>[];

  static final List<({RegExp pattern, String Function(Match) replace})>
      _sensitiveRules = <({RegExp pattern, String Function(Match) replace})>[
    (
      pattern: RegExp(
        r'(["\x27]?(?:set-cookie|cookie)["\x27]?\s*[:=]\s*["\x27])([^"\x27\r\n]+)',
        caseSensitive: false,
      ),
      replace: (m) => '${m.group(1)}[REDACTED]',
    ),
    (
      pattern: RegExp(
        r'((?:set-cookie|cookie)\s*[:=]\s*)([^\r\n]+)',
        caseSensitive: false,
      ),
      replace: (m) => '${m.group(1)}[REDACTED]',
    ),
    (
      pattern: RegExp(r'Bearer\s+[A-Za-z0-9\-._~+/]+=*', caseSensitive: false),
      replace: (_) => 'Bearer [REDACTED]',
    ),
    (
      pattern: RegExp(
        r'(["\x27]?(?:security_key|securityKey|authorization|api_key|apiKey|access_token|token|password|secret)["\x27]?\s*[:=]\s*["\x27]?)([^"\x27,\s}\]]+)',
        caseSensitive: false,
      ),
      replace: (m) => '${m.group(1)}[REDACTED]',
    ),
    (
      pattern: RegExp(
        r'(["\x27]?(?:uid|ownerUid|owner_uid)["\x27]?\s*[:=]\s*["\x27]?)\d+',
        caseSensitive: false,
      ),
      replace: (m) => '${m.group(1)}[REDACTED]',
    ),
    (
      pattern: RegExp(r'(/users?/|/uid/|user_)(\d+)', caseSensitive: false),
      replace: (m) => '${m.group(1)}[REDACTED]',
    ),
    (
      pattern: RegExp(r'[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}'),
      replace: (_) => '[EMAIL_REDACTED]',
    ),
  ];

  List<String> get entries => List<String>.unmodifiable(_entries);
  List<String> get networkEvents => List<String>.unmodifiable(_networkEvents);

  static String sanitize(String input) {
    var result = input;
    for (final rule in _sensitiveRules) {
      result = result.replaceAllMapped(rule.pattern, rule.replace);
    }
    return result;
  }

  void recordFlutterError(FlutterErrorDetails details) {
    final stack = details.stack?.toString() ?? '';
    _append('FlutterError', details.exceptionAsString(), stack);
  }

  void recordPlatformError(Object error, StackTrace stack) {
    _append('PlatformError', error.toString(), stack.toString());
  }

  /// 记录脱敏后的接口异常轨迹（仅保留路径、状态码、原因与非敏感内容类型，不落盘请求体或凭据）。
  void recordNetworkBreadcrumb({
    required String path,
    int? statusCode,
    required String reason,
    String? contentType,
  }) {
    final timestamp = DateTime.now().toIso8601String();
    final safePath = path.split('?').first.trim();
    final statusPart = statusCode != null ? ' HTTP $statusCode' : '';
    final mimePart = (contentType != null && contentType.trim().isNotEmpty)
        ? ' (${contentType.split(';').first.trim()})'
        : '';
    final line = sanitize('[$timestamp] $safePath$statusPart -> $reason$mimePart');
    _networkEvents.add(line);
    while (_networkEvents.length > maxNetworkEvents) {
      _networkEvents.removeAt(0);
    }
  }

  void _append(String kind, String message, String stack) {
    final timestamp = DateTime.now().toIso8601String();
    final stackLines =
        stack.split('\n').where((line) => line.trim().isNotEmpty).take(12);
    final raw = StringBuffer()
      ..writeln('[$timestamp] $kind: ${message.trim()}');
    for (final line in stackLines) {
      raw.writeln('  $line');
    }
    _entries.add(sanitize(raw.toString().trimRight()));
    while (_entries.length > maxEntries) {
      _entries.removeAt(0);
    }
  }

  String buildReport({String? appVersion}) {
    final buf = StringBuffer()
      ..writeln('=== Yomiru Diagnostic Report ===')
      ..writeln('Time: ${DateTime.now().toIso8601String()}')
      ..writeln('Platform: ${defaultTargetPlatform.name}')
      ..writeln('Mode: ${kReleaseMode ? "release" : (kProfileMode ? "profile" : "debug")}');
    if (appVersion != null && appVersion.isNotEmpty) {
      buf.writeln('Version: $appVersion');
    }
    buf.writeln('Errors recorded: ${_entries.length}');
    if (_entries.isEmpty) {
      buf.writeln('(No uncaught errors recorded in this session)');
    } else {
      for (var i = _entries.length - 1; i >= 0; i--) {
        buf.writeln('---');
        buf.writeln(_entries[i]);
      }
    }
    if (_networkEvents.isNotEmpty) {
      buf.writeln('===');
      buf.writeln('Recent API events (${_networkEvents.length}):');
      for (var i = _networkEvents.length - 1; i >= 0; i--) {
        buf.writeln('  ${_networkEvents[i]}');
      }
    }
    return buf.toString();
  }

  void clear() {
    _entries.clear();
    _networkEvents.clear();
  }
}

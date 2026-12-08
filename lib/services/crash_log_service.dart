import 'package:flutter/foundation.dart';

class CrashLogService {
  CrashLogService._();

  static final CrashLogService instance = CrashLogService._();
  static const int maxEntries = 30;

  final List<String> _entries = <String>[];

  static final List<RegExp> _sensitivePatterns = <RegExp>[
    RegExp(
      r'(["\x27]?(?:security_key|securityKey|cookie|authorization|api_key|apiKey|access_token|token|password|secret)["\x27]?\s*[:=]\s*["\x27]?)([^"\x27,\s}\]]+)',
      caseSensitive: false,
    ),
    RegExp(r'Bearer\s+[A-Za-z0-9\-._~+/]+=*', caseSensitive: false),
  ];

  List<String> get entries => List<String>.unmodifiable(_entries);

  static String sanitize(String input) {
    var result = input;
    for (var i = 0; i < _sensitivePatterns.length; i++) {
      final pattern = _sensitivePatterns[i];
      if (i == 0) {
        result = result.replaceAllMapped(
          pattern,
          (match) => '${match.group(1)}[REDACTED]',
        );
      } else {
        result = result.replaceAll(pattern, 'Bearer [REDACTED]');
      }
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
    return buf.toString();
  }

  void clear() => _entries.clear();
}

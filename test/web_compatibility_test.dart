import 'dart:io';

import 'package:background_downloader/src/web_downloader.dart' as web;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

/// Result of walking Dart directives from a library entry point under Web
/// conditional-import rules (`dart.library.io == false`).
final class _WebGraphResult {
  final Set<String> files;
  final Set<String> sdkImports;

  const _WebGraphResult({required this.files, required this.sdkImports});
}

/// Extracts directive target URIs (`import`, `export`, and `part`, excluding
/// `part of`) from the directive header of [source].
///
/// For conditional `import`/`export` directives (`import 'a.dart' if (...) 'b.dart';`),
/// only the primary/default URI (`'a.dart'`) is returned, matching Web
/// compilation where `dart.library.io` is unavailable.
List<String> _extractWebDirectiveUris(String source) {
  final uris = <String>[];
  final length = source.length;
  var index = 0;

  void skipWhitespaceAndComments() {
    while (index < length) {
      final ch = source.codeUnitAt(index);
      if (ch == 0x20 || ch == 0x09 || ch == 0x0A || ch == 0x0D) {
        index++;
        continue;
      }
      if (ch == 0x2F && index + 1 < length) {
        final next = source.codeUnitAt(index + 1);
        if (next == 0x2F) {
          index += 2;
          while (index < length && source.codeUnitAt(index) != 0x0A) {
            index++;
          }
          continue;
        }
        if (next == 0x2A) {
          index += 2;
          var depth = 1;
          while (index < length && depth > 0) {
            final cur = source.codeUnitAt(index);
            if (cur == 0x2F &&
                index + 1 < length &&
                source.codeUnitAt(index + 1) == 0x2A) {
              depth++;
              index += 2;
            } else if (cur == 0x2A &&
                index + 1 < length &&
                source.codeUnitAt(index + 1) == 0x2F) {
              depth--;
              index += 2;
            } else {
              index++;
            }
          }
          continue;
        }
      }
      break;
    }
  }

  String readWord() {
    final start = index;
    while (index < length) {
      final ch = source.codeUnitAt(index);
      final isIdent =
          (ch >= 0x61 && ch <= 0x7A) ||
          (ch >= 0x41 && ch <= 0x5A) ||
          (ch >= 0x30 && ch <= 0x39) ||
          ch == 0x5F;
      if (!isIdent) break;
      index++;
    }
    return source.substring(start, index);
  }

  String readDirectiveBody() {
    final buffer = StringBuffer();
    while (index < length) {
      final ch = source.codeUnitAt(index);
      if (ch == 0x3B) {
        index++;
        break;
      }
      if (ch == 0x27 || ch == 0x22) {
        final quote = ch;
        buffer.writeCharCode(ch);
        index++;
        while (index < length) {
          final c = source.codeUnitAt(index);
          buffer.writeCharCode(c);
          index++;
          if (c == 0x5C && index < length) {
            buffer.writeCharCode(source.codeUnitAt(index));
            index++;
          } else if (c == quote) {
            break;
          }
        }
        continue;
      }
      if (ch == 0x2F && index + 1 < length) {
        final next = source.codeUnitAt(index + 1);
        if (next == 0x2F) {
          index += 2;
          while (index < length && source.codeUnitAt(index) != 0x0A) {
            index++;
          }
          continue;
        }
        if (next == 0x2A) {
          index += 2;
          var depth = 1;
          while (index < length && depth > 0) {
            final cur = source.codeUnitAt(index);
            if (cur == 0x2F &&
                index + 1 < length &&
                source.codeUnitAt(index + 1) == 0x2A) {
              depth++;
              index += 2;
            } else if (cur == 0x2A &&
                index + 1 < length &&
                source.codeUnitAt(index + 1) == 0x2F) {
              depth--;
              index += 2;
            } else {
              index++;
            }
          }
          continue;
        }
      }
      buffer.writeCharCode(ch);
      index++;
    }
    return buffer.toString();
  }

  while (index < length) {
    skipWhitespaceAndComments();
    if (index >= length) break;
    final keyword = readWord();
    if (keyword != 'library' &&
        keyword != 'import' &&
        keyword != 'export' &&
        keyword != 'part') {
      break;
    }
    final body = readDirectiveBody().trimLeft();
    if (keyword == 'library') continue;
    if (keyword == 'part' && RegExp(r'^of\b').hasMatch(body)) continue;
    final match = RegExp(r'''^['"]([^'"]+)['"]''').firstMatch(body);
    if (match != null) {
      uris.add(match.group(1)!);
    }
  }
  return uris;
}

_WebGraphResult _walkWebReachableGraph(String entryRelativePath) {
  final visited = <String>{};
  final sdkImports = <String>{};
  final queue = <String>[entryRelativePath];
  final rootPath = Directory.current.path;

  while (queue.isNotEmpty) {
    final current = queue.removeLast();
    if (!visited.add(current)) continue;

    final file = File(p.joinAll([rootPath, ...current.split('/')]));
    expect(
      file.existsSync(),
      isTrue,
      reason: 'Expected library file $current to exist',
    );
    final source = file.readAsStringSync();
    final currentUri = Uri.parse(current);

    for (final uri in _extractWebDirectiveUris(source)) {
      if (uri.startsWith('dart:')) {
        sdkImports.add(uri);
        continue;
      }
      if (uri.startsWith('package:')) {
        const prefix = 'package:background_downloader/';
        if (uri.startsWith(prefix)) {
          queue.add('lib/${uri.substring(prefix.length)}');
        }
        continue;
      }
      final resolved = currentUri.resolve(uri).path;
      queue.add(resolved);
    }
  }

  return _WebGraphResult(files: visited, sdkImports: sdkImports);
}

void main() {
  group('Web import graph compatibility', () {
    test('no public library entry point reaches dart:ffi, desktop, or logical_task_coordinator on web', () {
      final publicEntries =
          Directory('lib')
              .listSync()
              .whereType<File>()
              .where((file) => file.path.endsWith('.dart'))
              .map((file) => 'lib/${p.basename(file.path)}')
              .toList()
            ..sort();

      expect(
        publicEntries,
        containsAll([
          'lib/background_downloader.dart',
          'lib/callback_task.dart',
          'lib/dash.dart',
          'lib/gcs.dart',
          'lib/hls.dart',
          'lib/s3.dart',
          'lib/tus.dart',
        ]),
      );

      for (final entry in publicEntries) {
        final result = _walkWebReachableGraph(entry);
        expect(
          result.sdkImports,
          isNot(contains('dart:ffi')),
          reason: '$entry must not reach dart:ffi on web',
        );
        expect(
          result.sdkImports,
          isNot(contains('dart:mirrors')),
          reason: '$entry must not reach dart:mirrors on web',
        );
        expect(
          result.files.where((f) => f.startsWith('lib/src/desktop/')),
          isEmpty,
          reason: '$entry must not reach lib/src/desktop/ on web',
        );
        expect(
          result.files,
          isNot(contains('lib/src/logical_task/logical_task_coordinator.dart')),
          reason:
              '$entry must not reach logical_task_coordinator.dart (64-bit literals) on web',
        );
      }
    });

    test('conditional imports resolve to web_downloader.dart instead of desktop_downloader.dart', () {
      for (final entry in [
        'lib/background_downloader.dart',
        'lib/src/options/auth.dart',
      ]) {
        final result = _walkWebReachableGraph(entry);
        expect(
          result.files,
          contains('lib/src/web_downloader.dart'),
          reason: '$entry should resolve to web_downloader.dart on web',
        );
        expect(
          result.files,
          isNot(contains('lib/src/desktop/desktop_downloader.dart')),
          reason: '$entry must not resolve to desktop_downloader.dart on web',
        );
        expect(
          result.sdkImports,
          isNot(contains('dart:ffi')),
          reason: '$entry must not reach dart:ffi on web',
        );
      }
    });
  });

  group('Web DesktopDownloader stub surface', () {
    test('provides concrete BaseDownloader stub and HTTP helpers', () {
      TestWidgetsFlutterBinding.ensureInitialized();
      final downloader = web.DesktopDownloader();
      expect(downloader, isA<web.DesktopDownloader>());
      expect(
        web.DesktopDownloader.httpClientForUrl('https://example.com'),
        isA<http.Client>(),
      );
      expect(web.DesktopDownloader.requestTimeout, isNull);
      expect(web.defaultMaxRedirects, equals(10));
    });
  });
}

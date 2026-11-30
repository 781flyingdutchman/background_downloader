import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;

import 'models.dart';
import 'task.dart';

final _log = Logger('FileDownloader');

final _controlCharsRegExp = RegExp(r'[\x00-\x1F\x7F]');
final _illegalFilenameCharsRegExp = RegExp(r'[:<>"|?*]');
final _trailingDotsAndSpacesRegExp = RegExp(r'[. ]+$');
final _onlyUnderscoresOrDotsRegExp = RegExp(r'^[_.]+$');
final _windowsReservedNameRegExp = RegExp(
  r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\..*)?$',
  caseSensitive: false,
);

const _redirectSafeHeaders = {
  'accept',
  'accept-charset',
  'accept-encoding',
  'accept-language',
  'cache-control',
  'content-encoding',
  'content-language',
  'content-length',
  'content-type',
  'if-match',
  'if-modified-since',
  'if-none-match',
  'if-range',
  'if-unmodified-since',
  'pragma',
  'range',
  'user-agent',
};

/// Returns `true` if [uri] uses `http` or `https` and includes a non-empty host.
bool isValidHttpUri(Uri uri) {
  final scheme = uri.scheme.toLowerCase();
  return (scheme == 'http' || scheme == 'https') &&
      uri.hasAuthority &&
      uri.host.isNotEmpty;
}

/// Returns `true` if [url] can be parsed as an `http` or `https` URI with a
/// non-empty host.
bool isValidHttpUrl(String url) {
  final uri = Uri.tryParse(url);
  return uri != null && isValidHttpUri(uri);
}

int _effectivePort(Uri uri) => uri.hasPort
    ? uri.port
    : switch (uri.scheme.toLowerCase()) {
        'https' => 443,
        'http' => 80,
        _ => -1,
      };

/// Returns `true` if [a] and [b] share the same scheme, host, and effective
/// port (RFC 6454 origin comparison).
bool isSameOrigin(Uri a, Uri b) =>
    a.scheme.toLowerCase() == b.scheme.toLowerCase() &&
    a.host.toLowerCase() == b.host.toLowerCase() &&
    _effectivePort(a) == _effectivePort(b);

/// Returns `true` if [headerName] is a standard non-credential header safe to
/// forward across cross-origin HTTP redirects.
bool isRedirectSafeHeader(String headerName) =>
    _redirectSafeHeaders.contains(headerName.toLowerCase());

/// Filters [headers] for a cross-origin redirect, stripping `Authorization`,
/// `Cookie`, and any custom authentication headers (such as `X-API-Key`).
Map<String, String> filterCrossOriginRedirectHeaders(
  Map<String, String> headers,
) => {
  for (final entry in headers.entries)
    if (isRedirectSafeHeader(entry.key)) entry.key: entry.value,
};

/// Strips ASCII control characters (`0x00`–`0x1F`, `0x7F`), including CR (`\r`)
/// and LF (`\n`), to prevent HTTP / multipart header injection.
String sanitizeHeaderValue(String value) =>
    value.replaceAll(_controlCharsRegExp, '').trim();

/// Generates an unpredictable per-request multipart boundary using
/// [Random.secure].
String generateMultipartBoundary() {
  final rng = Random.secure();
  final hex = List.generate(
    24,
    (_) => rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  return '-----background_downloader-$hex';
}

/// Generates an unpredictable single-segment temporary filename using 128 bits
/// of entropy from [Random.secure].
String generateSecureTempFilename([
  String prefix = 'com.bbflight.background_downloader.',
]) {
  final rng = Random.secure();
  final hex = List.generate(
    16,
    (_) => rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  return '$prefix$hex';
}

final _userInfoRegExp = RegExp(r'^([a-zA-Z][a-zA-Z0-9+.-]*://)[^/@]+@');

/// Redacts userinfo credentials and query parameter values from [url] so URLs
/// can be logged or included in `toString()` / exceptions without leaking
/// tokens or presigned signatures.
String redactUrl(String url) {
  final hashIndex = url.indexOf('#');
  final withoutFragment = hashIndex == -1 ? url : url.substring(0, hashIndex);
  final fragmentSuffix = hashIndex == -1 ? '' : '#<redacted>';
  final qIndex = withoutFragment.indexOf('?');
  final basePart =
      (qIndex == -1 ? withoutFragment : withoutFragment.substring(0, qIndex))
          .replaceFirstMapped(_userInfoRegExp, (m) => '${m[1]}<redacted>@');
  if (qIndex == -1) {
    return '$basePart$fragmentSuffix';
  }
  final queryPart = withoutFragment.substring(qIndex + 1);
  if (queryPart.isEmpty) {
    return '$basePart?$fragmentSuffix';
  }
  final redactedQuery = queryPart
      .split('&')
      .map((pair) {
        final eq = pair.indexOf('=');
        return eq == -1 ? pair : '${pair.substring(0, eq)}=<redacted>';
      })
      .join('&');
  return '$basePart?$redactedQuery$fragmentSuffix';
}

/// Returns a copy of [map] with every value replaced by `'<redacted>'`.
Map<String, String> redactMapValues(Map<String, String> map) => {
  for (final key in map.keys) key: '<redacted>',
};

/// Sanitizes an untrusted [rawFilename] (e.g. from `Content-Disposition` or a
/// URL path) into a safe single-segment filename.
///
/// Normalizes `\` to `/`, extracts only the basename after the final `/`,
/// strips control characters and trailing dots/spaces, replaces reserved
/// filesystem/delimiter characters (`:`, `<`, `>`, `"`, `|`, `?`, `*`) with
/// `_`, and rejects empty strings, `.`, `..`, and Windows reserved device
/// names, returning [fallback] (or `''`) if nothing safe remains.
String sanitizeFilename(String rawFilename, {String? fallback}) {
  if (rawFilename == DownloadTask.suggestedFilename) {
    return fallback ?? '';
  }
  var s = rawFilename.replaceAll(r'\', '/');
  final lastSlash = s.lastIndexOf('/');
  if (lastSlash != -1) {
    s = s.substring(lastSlash + 1);
  }
  s = s.replaceAll(_controlCharsRegExp, '').trim();
  s = s.replaceAll(_illegalFilenameCharsRegExp, '_');
  s = s.replaceFirst(_trailingDotsAndSpacesRegExp, '');
  if (s.isEmpty ||
      s == '.' ||
      s == '..' ||
      _onlyUnderscoresOrDotsRegExp.hasMatch(s) ||
      _windowsReservedNameRegExp.hasMatch(s)) {
    return fallback ?? '';
  }
  return s;
}

/// Returns `true` if [filename] is a valid single-segment filename that cannot
/// traverse directories, inject `:::` delimiters, access Windows NTFS Alternate
/// Data Streams, or collide with Windows reserved device names.
bool isValidFilename(String filename) {
  if (filename.isEmpty || filename == '.' || filename == '..') {
    return false;
  }
  if (filename.contains('/') ||
      filename.contains(r'\') ||
      _controlCharsRegExp.hasMatch(filename) ||
      _illegalFilenameCharsRegExp.hasMatch(filename) ||
      _trailingDotsAndSpacesRegExp.hasMatch(filename) ||
      _windowsReservedNameRegExp.hasMatch(filename)) {
    return false;
  }
  return true;
}

/// Resolves symbolic links on the deepest existing ancestor of [rawPath] and
/// appends any remaining normalized segments so symlinked roots (e.g. `/var` ->
/// `/private/var` on macOS/iOS) compare consistently before file creation.
String resolveCanonicalPath(String rawPath) =>
    _resolveCanonicalPath(rawPath, depth: 0);

const _maxSymlinkDepth = 40;

String _resolveCanonicalPath(String rawPath, {required int depth}) {
  final normalized = path.normalize(path.absolute(rawPath));
  if (depth >= _maxSymlinkDepth) {
    return normalized;
  }
  final tailSegments = <String>[];
  var current = normalized;
  while (true) {
    final type = FileSystemEntity.typeSync(current, followLinks: true);
    if (type != FileSystemEntityType.notFound) {
      try {
        final resolved = type == FileSystemEntityType.directory
            ? Directory(current).resolveSymbolicLinksSync()
            : File(current).resolveSymbolicLinksSync();
        return tailSegments.isEmpty
            ? path.normalize(resolved)
            : path.normalize(
                path.joinAll([resolved, ...tailSegments.reversed]),
              );
      } on FileSystemException {
        return normalized;
      }
    }
    if (FileSystemEntity.typeSync(current, followLinks: false) ==
        FileSystemEntityType.link) {
      try {
        final target = Link(current).targetSync();
        final resolvedTarget = path.isAbsolute(target)
            ? target
            : path.join(path.dirname(current), target);
        final nextPath = tailSegments.isEmpty
            ? resolvedTarget
            : path.joinAll([resolvedTarget, ...tailSegments.reversed]);
        return _resolveCanonicalPath(nextPath, depth: depth + 1);
      } on FileSystemException {
        return normalized;
      }
    }
    final parent = path.dirname(current);
    if (parent == current) {
      return normalized;
    }
    tailSegments.add(path.basename(current));
    current = parent;
  }
}

/// Returns `true` if [targetPath] resolves strictly inside [baseDirectoryPath].
bool isPathWithinDirectory(String targetPath, String baseDirectoryPath) {
  final canonicalBase = resolveCanonicalPath(baseDirectoryPath);
  final canonicalTarget = resolveCanonicalPath(targetPath);
  return path.isWithin(canonicalBase, canonicalTarget);
}

/// Returns `true` if [targetDirectoryPath] resolves to [baseDirectoryPath] or a
/// subdirectory strictly inside it.
bool isDirectoryWithinOrEqual(
  String targetDirectoryPath,
  String baseDirectoryPath,
) {
  final canonicalBase = resolveCanonicalPath(baseDirectoryPath);
  final canonicalTarget = resolveCanonicalPath(targetDirectoryPath);
  return path.equals(canonicalBase, canonicalTarget) ||
      path.isWithin(canonicalBase, canonicalTarget);
}

/// Throws a [FileSystemException] if [filePath] resolves outside the configured
/// base or target directory of [task].
Future<void> verifyTaskDestinationPath(
  DownloadTask task,
  String filePath,
) async {
  switch (task) {
    case final UriDownloadTask uriTask:
      if (uriTask.directoryUri?.scheme == 'file') {
        final dirPath = uriTask.directoryUri!.toFilePath(
          windows: Platform.isWindows,
        );
        if (!isPathWithinDirectory(filePath, dirPath)) {
          throw FileSystemException(
            'Destination path escapes target directoryUri',
            filePath,
          );
        }
      }
    default:
      if (task.baseDirectory != BaseDirectory.root) {
        final baseDir = await Task.baseDirectoryPath(task.baseDirectory);
        if (!isPathWithinDirectory(filePath, baseDir)) {
          throw FileSystemException(
            'Destination path escapes base directory',
            filePath,
          );
        }
      }
  }
}

final _percentHexTripletRegExp = RegExp(r'%[0-9A-Fa-f]{2}');
const _utf8Lossy = Utf8Codec(allowMalformed: true);

bool _isSafeQueryByte(int b) =>
    (b >= 0x41 && b <= 0x5A) || // A-Z
    (b >= 0x61 && b <= 0x7A) || // a-z
    (b >= 0x30 && b <= 0x39) || // 0-9
    switch (b) {
      0x2D || // -
      0x2E || // .
      0x5F || // _
      0x7E || // ~
      0x21 || // !
      0x24 || // $
      0x27 || // '
      0x28 || // (
      0x29 || // )
      0x2A || // *
      0x2B || // +
      0x2C || // ,
      0x3B || // ;
      0x3A || // :
      0x40 || // @
      0x2F || // /
      0x3F => true, // ?
      _ => false,
    };

/// Idempotently percent-encodes a query key or value: preserves existing valid
/// `%XX` hex triplets (and `+`) for backward compatibility, while encoding raw
/// `&`, `=`, `#`, spaces (`%20`), control characters, stray `%`, and non-ASCII
/// UTF-8 bytes to prevent HTTP Parameter Pollution and URL corruption.
String _encodeQueryComponentIdempotent(String component) =>
    component.splitMapJoin(
      _percentHexTripletRegExp,
      onMatch: (m) => m[0]!,
      onNonMatch: (segment) {
        if (segment.isEmpty) {
          return '';
        }
        final sb = StringBuffer();
        for (final b in _utf8Lossy.encode(segment)) {
          if (_isSafeQueryByte(b)) {
            sb.writeCharCode(b);
          } else {
            sb.write('%');
            sb.write(b.toRadixString(16).toUpperCase().padLeft(2, '0'));
          }
        }
        return sb.toString();
      },
    );

/// Return url String composed of the [url] and the
/// [urlQueryParameters], if given, preserving existing `%XX` escapes while
/// percent-encoding raw structural/unsafe characters and keeping any
/// `#fragment` at the end.
String urlWithQueryParameters(
  String url,
  Map<String, String>? urlQueryParameters,
) {
  if (urlQueryParameters == null || urlQueryParameters.isEmpty) {
    return url;
  }
  final hashIndex = url.indexOf('#');
  final baseUrl = hashIndex == -1 ? url : url.substring(0, hashIndex);
  final fragment = hashIndex == -1 ? '' : url.substring(hashIndex);
  final encodedParams = urlQueryParameters.entries
      .map(
        (e) =>
            '${_encodeQueryComponentIdempotent(e.key)}=${_encodeQueryComponentIdempotent(e.value)}',
      )
      .join('&');
  final separator = baseUrl.contains('?')
      ? ((baseUrl.endsWith('?') || baseUrl.endsWith('&')) ? '' : '&')
      : '?';
  return '$baseUrl$separator$encodedParams$fragment';
}

/// Parses the range in a Range header, and returns a Pair representing
/// the range. The format needs to be "bytes=10-20"
///
/// A missing lower range is substituted with 0, and a missing upper
/// range with null.  If the string cannot be parsed, returns (0, null)
(int, int?) parseRange(String rangeStr) {
  final regex = RegExp(r'bytes=(\d*)-(\d*)');
  final match = regex.firstMatch(rangeStr);
  if (match == null) {
    return (0, null);
  }

  final start = int.tryParse(match.group(1) ?? '') ?? 0;
  final end = int.tryParse(match.group(2) ?? '');
  return (start, end);
}

/// Returns the content length extracted from the [responseHeaders], or from
/// the [task] headers
int getContentLength(Map<String, String> responseHeaders, Task task) {
  // if response provides contentLength, return it
  final contentLength = int.tryParse(
    responseHeaders['Content-Length'] ??
        responseHeaders['content-length'] ??
        '-1',
  );
  if (contentLength != null && contentLength != -1) {
    return contentLength;
  }
  // try extracting it from Range header
  final taskRangeHeader = task.headers['Range'] ?? task.headers['range'] ?? '';
  final taskRange = parseRange(taskRangeHeader);
  if (taskRange.$2 != null) {
    final rangeLength = taskRange.$2! - taskRange.$1 + 1;
    _log.finest(
      'TaskId ${task.taskId} contentLength set to $rangeLength based on Range header',
    );
    return rangeLength;
  }
  // try extracting it from a special "Known-Content-Length" header
  final knownLength =
      int.tryParse(
        task.headers['Known-Content-Length'] ??
            task.headers['known-content-length'] ??
            '-1',
      ) ??
      -1;
  if (knownLength != -1) {
    _log.finest(
      'TaskId ${task.taskId} contentLength set to $knownLength based on Known-Content-Length header',
    );
  } else {
    _log.finest('TaskId ${task.taskId} contentLength undetermined');
  }
  return knownLength;
}

/// Returns a copy of the [task] with the [Task.filename] property changed
/// to the filename suggested by the server, or derived from the url, or
/// unchanged.
///
/// If [unique] is true, the filename is guaranteed not to already exist. This
/// is accomplished by adding a suffix to the suggested filename with a number,
/// e.g. "data (2).txt"
///
/// The server-suggested filename is obtained from the  [responseHeaders] entry
/// "Content-Disposition" according to RFC6266, or the last path segment of the
/// URL, or leaves the filename unchanged
Future<DownloadTask> taskWithSuggestedFilename(
  DownloadTask task,
  Map<String, String> responseHeaders,
  bool unique,
) {
  /// Returns [DownloadTask] with a filename similar to the one
  /// supplied, but unused.
  ///
  /// If [unique], filename will sequence up in "filename (8).txt" format,
  /// otherwise returns the [task]
  Future<DownloadTask> uniqueFilename(DownloadTask task, bool unique) async {
    if (!unique) {
      return task;
    }
    final sequenceRegEx = RegExp(r'\((\d+)\)\.?[^.]*$');
    final extensionRegEx = RegExp(r'\.[^.]*$');
    var newTask = task;
    var filePath = await newTask.filePath();
    var exists = await File(filePath).exists();
    while (exists) {
      final extension =
          extensionRegEx.firstMatch(newTask.filename)?.group(0) ?? '';
      final match = sequenceRegEx.firstMatch(newTask.filename);
      final newSequence = int.parse(match?.group(1) ?? "0") + 1;
      final newFilename = match == null
          ? '${path.basenameWithoutExtension(newTask.filename)} ($newSequence)$extension'
          : '${newTask.filename.substring(0, match.start - 1)} ($newSequence)$extension';
      newTask = newTask.copyWith(filename: newFilename);
      filePath = await newTask.filePath();
      exists = await File(filePath).exists();
    }
    return newTask;
  }

  // start of main function
  try {
    final disposition = responseHeaders.entries
        .firstWhere(
          (element) => element.key.toLowerCase() == 'content-disposition',
        )
        .value;
    // Try filename*=UTF-8'language'"encodedFilename"
    final encodedFilenameRegEx = RegExp(
      r'''filename\*=\s*([^']+)'([^']*)'(?:"([^"]+)"|([^;]+))''',
      caseSensitive: false,
    );
    var match = encodedFilenameRegEx.firstMatch(disposition);
    final rawEncodedValue = (match?.group(3) ?? match?.group(4))?.trim();
    if (match != null &&
        match.group(1)?.isNotEmpty == true &&
        rawEncodedValue?.isNotEmpty == true) {
      try {
        final decoded = match.group(1)?.toUpperCase() == 'UTF-8'
            ? Uri.decodeComponent(rawEncodedValue!)
            : rawEncodedValue!;
        final sanitized = sanitizeFilename(decoded);
        if (sanitized.isNotEmpty) {
          return uniqueFilename(task.copyWith(filename: sanitized), unique);
        }
      } on ArgumentError {
        _log.finest(
          'Could not interpret suggested filename (UTF-8 url encoded) $rawEncodedValue',
        );
      }
    }
    // Try filename="filename" or filename=filename
    final plainFilenameRegEx = RegExp(
      r'filename=\s*(?:"([^"]+)"|([^;]+))',
      caseSensitive: false,
    );
    match = plainFilenameRegEx.firstMatch(disposition);
    final rawPlainValue = (match?.group(1) ?? match?.group(2))?.trim();
    if (rawPlainValue != null && rawPlainValue.isNotEmpty) {
      final sanitized = sanitizeFilename(rawPlainValue);
      if (sanitized.isNotEmpty) {
        return uniqueFilename(task.copyWith(filename: sanitized), unique);
      }
    }
  } catch (_) {}
  _log.finest('Could not determine suggested filename from server');
  // Try filename derived from last path segment of the url
  try {
    final segments = Uri.parse(task.url).pathSegments;
    if (segments.isNotEmpty) {
      final sanitized = sanitizeFilename(segments.last);
      if (sanitized.isNotEmpty) {
        return uniqueFilename(task.copyWith(filename: sanitized), unique);
      }
    }
  } catch (_) {}
  _log.finest('Could not parse URL pathSegment for suggested filename');
  // If filename is still the '?' sentinel, fall back to a random safe filename
  if (task.filename == DownloadTask.suggestedFilename) {
    final fallbackFilename = Random.secure().nextInt(1 << 32).toString();
    return uniqueFilename(task.copyWith(filename: fallbackFilename), unique);
  }
  return uniqueFilename(task, unique);
}

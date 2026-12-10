import 'dart:convert';
import 'dart:io';

import '../logical_task/logical_task_context.dart';
import '../options/task_options.dart';

/// Shared pure-Dart helpers for opt-in resumable/chunked upload protocols
/// (`tus`, `s3`, `gcs`).
///
/// Only imported by the opt-in upload protocol libraries so apps that do not
/// import them pay zero code-size cost via Dart tree-shaking.

/// Extracts child-applicable options (`auth` and `onTaskStart`) from
/// [parentOptions] while stripping parent-only fields (`beforeTaskStart`,
/// `onTaskFinished`, `subTaskOptions`, `earliestStartTime`, `startAfterTaskIds`,
/// `startAfterRequires`).
TaskOptions? subTaskOptionsFor(TaskOptions? parentOptions) {
  if (parentOptions == null) {
    return null;
  }
  final json = parentOptions.toJson();
  final authJson = json['auth'];
  final onTaskStartHandle = json['onTaskStartRawHandle'];
  if (authJson == null && onTaskStartHandle == null) {
    return null;
  }
  return TaskOptions.fromJson({
    'auth': ?authJson,
    'onTaskStartRawHandle': ?onTaskStartHandle,
  });
}

/// Resolves the local file size in bytes for [context.task], returning `null`
/// if the file does not exist or is not a regular file.
Future<int?> resolveUploadFileSize(LogicalTaskContext context) async {
  final file = File(context.filePath(context.task));
  if (!await file.exists()) {
    return null;
  }
  final stat = await file.stat();
  if (stat.type != FileSystemEntityType.file) {
    return null;
  }
  return stat.size;
}

/// Resolves [location] against [baseUrl], supporting absolute and relative URLs.
String resolveRelativeUrl(String baseUrl, String location) =>
    Uri.parse(baseUrl).resolve(location.trim()).toString();

/// Parses the end byte index from an HTTP `Range` response header such as
/// `bytes=0-5242879`, returning `null` if [rangeHeader] is absent or malformed.
int? parseByteRangeEnd(String? rangeHeader) {
  if (rangeHeader == null || rangeHeader.isEmpty) {
    return null;
  }
  final match = RegExp(
    r'bytes=\d+-(\d+)',
    caseSensitive: false,
  ).firstMatch(rangeHeader);
  if (match == null) {
    return null;
  }
  return int.tryParse(match.group(1)!);
}

/// Encodes TUS `Upload-Metadata` key/value pairs per RFC/tus 1.0.0:
/// keys must not contain spaces or commas, and values are Base64-encoded.
String encodeTusMetadata(Map<String, String> metadata) {
  if (metadata.isEmpty) {
    return '';
  }
  final entries = <String>[];
  for (final entry in metadata.entries) {
    final key = entry.key;
    if (key.isEmpty || key.contains(' ') || key.contains(',')) {
      throw ArgumentError.value(
        key,
        'uploadMetadata',
        'TUS metadata keys must be non-empty and cannot contain spaces or commas',
      );
    }
    if (entry.value.isEmpty) {
      entries.add(key);
    } else {
      entries.add('$key ${base64Encode(utf8.encode(entry.value))}');
    }
  }
  return entries.join(',');
}

/// Computes exponential backoff delay for [retryAttempt] (1-based).
///
/// Defaults to `1s, 2s, 4s, ..., capped at 30s`, or scaled from
/// [baseDelayMillis] when provided (useful for fast deterministic tests).
Duration retryBackoffDelay(int retryAttempt, {int? baseDelayMillis}) {
  final shift = (retryAttempt - 1).clamp(0, 5);
  final factor = 1 << shift;
  if (baseDelayMillis != null && baseDelayMillis >= 0) {
    return Duration(milliseconds: baseDelayMillis * factor);
  }
  final seconds = factor > 30 ? 30 : factor;
  return Duration(seconds: seconds);
}

/// Returns a monotonically increasing per-task sub-task nonce stored in
/// [context.state].
int nextSubTaskNonce(LogicalTaskContext context) {
  final next = ((context.state['subTaskNonce'] as num?)?.toInt() ?? 0) + 1;
  context.state['subTaskNonce'] = next;
  return next;
}

/// Extracts `<UploadId>...</UploadId>` from an S3 InitiateMultipartUpload XML
/// response, returning `null` if not found or empty.
String? parseS3UploadIdFromXml(String xml) {
  final match = RegExp(
    r'<(?:\w+:)?UploadId>\s*([^<]+?)\s*</(?:\w+:)?UploadId>',
    caseSensitive: false,
  ).firstMatch(xml);
  final raw = match?.group(1)?.trim();
  if (raw == null || raw.isEmpty) {
    return null;
  }
  return raw
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'");
}

/// Builds an S3 `CompleteMultipartUpload` XML body sorted by ascending part
/// number.
String buildS3CompleteMultipartXml(Map<int, String> partEtags) {
  final sortedParts = partEtags.keys.toList()..sort();
  final buf = StringBuffer('<CompleteMultipartUpload>');
  for (final partNumber in sortedParts) {
    final etag = _escapeXmlText(partEtags[partNumber]!);
    buf.write(
      '<Part><PartNumber>$partNumber</PartNumber><ETag>$etag</ETag></Part>',
    );
  }
  buf.write('</CompleteMultipartUpload>');
  return buf.toString();
}

String _escapeXmlText(String value) => value
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;');

/// Performs a case-insensitive header lookup in [headers].
String? headerIgnoreCase(Map<String, String>? headers, String name) {
  if (headers == null || headers.isEmpty) {
    return null;
  }
  final direct = headers[name];
  if (direct != null) {
    return direct;
  }
  final target = name.toLowerCase();
  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() == target) {
      return entry.value;
    }
  }
  return null;
}

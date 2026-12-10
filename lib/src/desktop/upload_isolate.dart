import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:http/http.dart' as http;
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;

import '../exceptions.dart';
import '../models.dart';
import '../task.dart';
import '../utils.dart';
import 'desktop_downloader.dart';
import 'isolate.dart';

const lineFeed = '\r\n';

/// Do the binary or multi-part upload task
///
/// Sends updates via the [sendPort] and can be commanded to cancel via
/// the [messagesToIsolate] queue
Future<void> doUploadTask(
  UploadTask task,
  SendPort sendPort, {
  Duration requestTimeout = const Duration(seconds: 60),
}) async {
  if (isCanceled) {
    await processStatusUpdateInIsolate(task, TaskStatus.canceled, sendPort);
    return;
  }
  final (updatedTask, resultStatus) = task.post == 'binary'
      ? await binaryUpload(task, sendPort, requestTimeout: requestTimeout)
      : await multipartUpload(task, sendPort, requestTimeout: requestTimeout);
  await processStatusUpdateInIsolate(updatedTask, resultStatus, sendPort);
}

/// Do the binary upload and return the TaskStatus
///
/// Content-Disposition header will be:
/// - set to 'attachment = "filename"' if the task.headers field does not contain
///   an entry for 'Content-Disposition'
/// - not set at all (i.e. omitted) if the task.headers field contains an entry
///   for 'Content-Disposition' with the value '' (an empty string)
/// - set to the value of task.headers['Content-Disposition'] in all other cases
///
/// The mime-type will be set to [Task.mimeType]
///
/// Sends updates via the [sendPort] and can be commanded to cancel via
/// the [messagesToIsolate] queue
Future<(Task, TaskStatus)> binaryUpload(
  UploadTask task,
  SendPort sendPort, {
  Duration requestTimeout = const Duration(seconds: 60),
}) async {
  final filePath = await task.filePath();
  final inFile = File(filePath);
  if (!inFile.existsSync()) {
    final message = 'File to upload does not exist: $filePath';
    logError(task, message);
    taskException = TaskFileSystemException(message);
    return (task, TaskStatus.failed);
  }
  final fileSize = inFile.lengthSync();
  if (fileSize == 0) {
    final message = 'File $filePath has 0 length';
    logError(task, message);
    taskException = TaskFileSystemException(message);
    return (task, TaskStatus.failed);
  }
  var resultStatus = TaskStatus.failed;
  try {
    // Extract Range header information, if present, for partial upload
    int start = 0;
    int end = fileSize - 1; // Default to the whole file
    if (task.headers.containsKey('Range')) {
      final rangeHeader = task.headers['Range']!;
      final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(rangeHeader);
      if (match != null) {
        start = int.parse(match.group(1)!);
        if (match.group(2)!.isNotEmpty) {
          end = int.parse(match.group(2)!);
        }
        if (start < 0 || start > end || end >= fileSize) {
          final message =
              'Range header $rangeHeader out of bounds for fileSize $fileSize';
          logError(task, message);
          taskException = TaskException(message);
          return (task, TaskStatus.failed);
        }
      } else {
        final message = 'Invalid Range header $rangeHeader';
        logError(task, message);
        taskException = TaskException(message);
        return (task, TaskStatus.failed);
      }
    }
    if (task case UriUploadTask(:final fileUri)
        when fileUri != null && task.filename.isEmpty) {
      // for UriTasks without a filename, derive it from the Uri
      task = task.copyWith(filename: fileUri.pathSegments.last);
    }
    final contentLength = end - start + 1;
    final client = DesktopDownloader.httpClientForUrl(task.url);
    final request = http.StreamedRequest(
      task.httpRequestMethod,
      Uri.parse(task.url),
    );
    request.maxRedirects = defaultMaxRedirects;
    request.headers.addAll(task.headers);
    // Range on a binary UploadTask selects the local file slice and must not be forwarded to the server
    request.headers.remove('Range');
    request.headers.remove('range');
    request.contentLength = contentLength;
    final cleanMimeType = sanitizeHeaderValue(task.mimeType);
    request.headers['Content-Type'] = cleanMimeType.isEmpty
        ? 'application/octet-stream'
        : cleanMimeType;
    final taskContentDisposition =
        task.headers['Content-Disposition'] ??
        task.headers['content-disposition'];
    if (taskContentDisposition != '') {
      request.headers['Content-Disposition'] = taskContentDisposition != null
          ? sanitizeHeaderValue(taskContentDisposition)
          : 'attachment; filename="${Uri.encodeComponent(task.filename)}"';
    } else {
      request.headers.remove('Content-Disposition');
      request.headers.remove('content-disposition');
    }
    request.persistentConnection = false;
    // initiate the request and handle completion async
    final requestCompleter = Completer<void>();
    final earlyFailureCompleter = Completer<TaskStatus>();
    Object? responseError;
    String? responseReasonPhrase;
    var transferBytesResult = TaskStatus.failed;
    client
        .send(request)
        .then((response) async {
          responseBody = await responseContent(
            response,
            timeout: requestTimeout,
            maxBytes: okResponses.contains(response.statusCode)
                ? DesktopDownloader.maxResponseBodyBytes
                : DesktopDownloader.maxErrorBodyBytes,
          );
          responseHeaders = response.headers;
          responseStatusCode = response.statusCode;
          responseReasonPhrase = response.reasonPhrase;
          if (!okResponses.contains(response.statusCode) &&
              !earlyFailureCompleter.isCompleted) {
            earlyFailureCompleter.complete(
              response.statusCode == 404
                  ? TaskStatus.notFound
                  : TaskStatus.failed,
            );
          }
          if (!requestCompleter.isCompleted) {
            requestCompleter.complete();
          }
        })
        .catchError((Object e) {
          responseError = e;
          if (!earlyFailureCompleter.isCompleted) {
            earlyFailureCompleter.complete(TaskStatus.failed);
          }
          if (!requestCompleter.isCompleted) {
            requestCompleter.complete();
          }
        });
    // send the bytes to the request sink (aborting immediately if client.send fails or returns an error status)
    final inStream = inFile.openRead(start, end + 1);
    transferBytesResult = await Future.any([
      transferBytes(
        inStream,
        request.sink,
        fileSize,
        task,
        sendPort,
        requestTimeout,
      ),
      earlyFailureCompleter.future,
    ]);
    if (!requestCompleter.isCompleted) {
      unawaited(request.sink.close().catchError((_) {}));
    }
    if (isCanceled) {
      // cancellation overrides other results
      resultStatus = TaskStatus.canceled;
    } else {
      await _waitForRequestOrCancel(requestCompleter.future, requestTimeout);
      if (isCanceled) {
        resultStatus = TaskStatus.canceled;
      } else {
        resultStatus = _resolveUploadResult(
          transferBytesResult: transferBytesResult,
          responseError: responseError,
          statusCode: responseStatusCode,
          responseBodyText: responseBody,
          reasonPhrase: responseReasonPhrase,
        );
      }
    }
  } catch (e) {
    resultStatus = TaskStatus.failed;
    setTaskError(e);
  }
  if (isCanceled) {
    // cancellation overrides other results
    resultStatus = TaskStatus.canceled;
  }
  return (task, resultStatus);
}

/// Do the multipart upload and return the TaskStatus
///
/// Sends updates via the [sendPort] and can be commanded to cancel via
/// the [messagesToIsolate] queue
Future<(Task, TaskStatus)> multipartUpload(
  UploadTask task,
  SendPort sendPort, {
  Duration requestTimeout = const Duration(seconds: 60),
}) async {
  final boundary = generateMultipartBoundary();
  // field portion of the multipart, all in one string
  // multiple values should be encoded as '"value1", "value2", ...'
  final multiValueRegEx = RegExp(r'^(?:"[^"]+"\s*,\s*)+"[^"]+"$');
  var fieldsString = '';
  for (final entry in task.fields.entries) {
    if (multiValueRegEx.hasMatch(entry.value)) {
      // extract multiple values from entry.value
      for (final match in RegExp(r'"([^"]+)"').allMatches(entry.value)) {
        fieldsString += fieldEntry(
          entry.key,
          match.group(1) ?? 'error',
          boundary,
        );
      }
    } else {
      fieldsString += fieldEntry(
        entry.key,
        entry.value,
        boundary,
      ); // single value for key
    }
  }
  // File portion of the multi-part
  // Assumes list of files. If only one file, that becomes a list of length one.
  // For each file, determine contentDispositionString, contentTypeString
  // and file length, so that we can calculate total size of upload
  final separator = '$lineFeed--$boundary$lineFeed'; // between files
  final terminator = '$lineFeed--$boundary--$lineFeed'; // after last file
  final filesData = (task is MultiUploadTask)
      ? await task
            .extractFilesData() // MultiUpload case
      : [
          (task.fileField, await task.filePath(), task.mimeType),
        ]; // one file Upload case
  final contentDispositionStrings = <String>[];
  final contentTypeStrings = <String>[];
  final fileLengths = <int>[];
  for (final (fileField, path, mimeType) in filesData) {
    final file = File(path);
    if (!await file.exists()) {
      logError(task, 'File to upload does not exist: $path');
      taskException = TaskFileSystemException(
        'File to upload does not exist: $path',
      );
      return (task, TaskStatus.failed);
    }
    final rawMimeType = mimeType.isEmpty ? lookupMimeType(path) : mimeType;
    final sanitizedMimeType = sanitizeHeaderValue(rawMimeType ?? '');
    final resolvedMimeType = sanitizedMimeType.isEmpty
        ? 'application/octet-stream'
        : sanitizedMimeType;
    final derivedFilename = p.basename(file.path);
    if (filesData.length == 1) {
      // only for single file uploads do we set the task's filename property
      if (task case UriUploadTask(:final fileUri) when fileUri != null) {
        task = task.copyWith(filename: fileUri.pathSegments.last);
      } else {
        task = task.copyWith(filename: derivedFilename);
      }
    }
    contentDispositionStrings.add(
      'Content-Disposition: form-data; name="${browserEncode(fileField)}"; '
      'filename="${browserEncode(derivedFilename)}"$lineFeed',
    );
    contentTypeStrings.add('Content-Type: $resolvedMimeType$lineFeed$lineFeed');
    fileLengths.add(file.lengthSync());
  }
  final fileDataLength =
      contentDispositionStrings.fold<int>(
        0,
        (sum, string) => sum + lengthInBytes(string),
      ) +
      contentTypeStrings.fold<int>(
        0,
        (sum, string) => sum + lengthInBytes(string),
      ) +
      fileLengths.fold<int>(0, (sum, length) => sum + length) +
      lengthInBytes(separator) * contentDispositionStrings.length +
      2;
  final contentLength =
      lengthInBytes(fieldsString) +
      lengthInBytes('--$boundary$lineFeed') +
      fileDataLength;
  var resultStatus = TaskStatus.failed;
  try {
    // setup the connection
    final client = DesktopDownloader.httpClientForUrl(task.url);
    final request = http.StreamedRequest(
      task.httpRequestMethod,
      Uri.parse(task.url),
    );
    request.maxRedirects = defaultMaxRedirects;
    request.contentLength = contentLength;
    request.headers.addAll(task.headers);
    request.headers.addAll({
      'Content-Type': 'multipart/form-data; boundary=$boundary',
      'Accept-Charset': 'UTF-8',
      'Connection': 'Keep-Alive',
      'Cache-Control': 'no-cache',
    });
    request.persistentConnection = false;
    // initiate the request and handle completion async
    final requestCompleter = Completer<void>();
    final earlyFailureCompleter = Completer<TaskStatus>();
    Object? responseError;
    String? responseReasonPhrase;
    var transferBytesResult = TaskStatus.failed;
    client
        .send(request)
        .then((response) async {
          responseBody = await responseContent(
            response,
            timeout: requestTimeout,
            maxBytes: okResponses.contains(response.statusCode)
                ? DesktopDownloader.maxResponseBodyBytes
                : DesktopDownloader.maxErrorBodyBytes,
          );
          responseHeaders = response.headers;
          responseStatusCode = response.statusCode;
          responseReasonPhrase = response.reasonPhrase;
          if (!okResponses.contains(response.statusCode) &&
              !earlyFailureCompleter.isCompleted) {
            earlyFailureCompleter.complete(
              response.statusCode == 404
                  ? TaskStatus.notFound
                  : TaskStatus.failed,
            );
          }
          if (!requestCompleter.isCompleted) {
            requestCompleter.complete();
          }
        })
        .catchError((Object e) {
          responseError = e;
          if (!earlyFailureCompleter.isCompleted) {
            earlyFailureCompleter.complete(TaskStatus.failed);
          }
          if (!requestCompleter.isCompleted) {
            requestCompleter.complete();
          }
        });

    // write fields
    if (!requestCompleter.isCompleted) {
      request.sink.add(utf8.encode('$fieldsString--$boundary$lineFeed'));
    }
    // write each file
    for (final (index, fileData) in filesData.indexed) {
      if (requestCompleter.isCompleted) {
        break;
      }
      request.sink.add(utf8.encode(contentDispositionStrings[index]));
      request.sink.add(utf8.encode(contentTypeStrings[index]));
      // send the bytes to the request sink
      final inStream = File(fileData.$2).openRead();
      transferBytesResult = await Future.any([
        transferBytes(
          inStream,
          request.sink,
          contentLength,
          task,
          sendPort,
          requestTimeout,
        ),
        earlyFailureCompleter.future,
      ]);
      if (transferBytesResult != TaskStatus.complete ||
          isCanceled ||
          requestCompleter.isCompleted) {
        break;
      } else {
        request.sink.add(
          utf8.encode(index == filesData.length - 1 ? terminator : separator),
        );
      }
    }
    if (!requestCompleter.isCompleted) {
      unawaited(request.sink.close().catchError((_) {}));
    }
    if (isCanceled) {
      // cancellation overrides other results
      resultStatus = TaskStatus.canceled;
    } else {
      await _waitForRequestOrCancel(requestCompleter.future, requestTimeout);
      if (isCanceled) {
        resultStatus = TaskStatus.canceled;
      } else {
        resultStatus = _resolveUploadResult(
          transferBytesResult: transferBytesResult,
          responseError: responseError,
          statusCode: responseStatusCode,
          responseBodyText: responseBody,
          reasonPhrase: responseReasonPhrase,
        );
      }
    }
  } catch (e) {
    resultStatus = TaskStatus.failed;
    setTaskError(e);
  }
  if (isCanceled) {
    // cancellation overrides other results
    resultStatus = TaskStatus.canceled;
  }
  return (task, resultStatus);
}

/// Waits for [requestFuture] to complete up to [timeout], or returns early if
/// [cancelCompleter] fires. Always cancels the timer to avoid dangling timers
/// or unhandled [TimeoutException]s after cancellation.
Future<void> _waitForRequestOrCancel(
  Future<void> requestFuture,
  Duration timeout,
) async {
  final done = Completer<void>();
  final timer = Timer(timeout, () {
    if (!done.isCompleted) {
      done.completeError(TimeoutException('Request timed out', timeout));
    }
  });
  unawaited(
    requestFuture.then(
      (_) {
        if (!done.isCompleted) {
          done.complete();
        }
      },
      onError: (Object e, StackTrace st) {
        if (!done.isCompleted) {
          done.completeError(e, st);
        }
      },
    ),
  );
  unawaited(
    cancelCompleter.future.then((_) {
      if (!done.isCompleted) {
        done.complete();
      }
    }),
  );
  try {
    await done.future;
  } finally {
    timer.cancel();
  }
}

/// Resolves the final upload [TaskStatus] and populates [taskException] once
/// both the body transfer and HTTP response have completed.
TaskStatus _resolveUploadResult({
  required TaskStatus transferBytesResult,
  required Object? responseError,
  required int? statusCode,
  required String? responseBodyText,
  required String? reasonPhrase,
}) {
  if (responseError != null) {
    setTaskError(responseError);
    return TaskStatus.failed;
  }
  if (statusCode == 404) {
    return TaskStatus.notFound;
  }
  if (statusCode != null && !okResponses.contains(statusCode)) {
    taskException ??= TaskHttpException(
      responseBodyText?.isNotEmpty == true
          ? responseBodyText!
          : reasonPhrase ?? 'Invalid HTTP response',
      statusCode,
    );
    return TaskStatus.failed;
  }
  return transferBytesResult;
}

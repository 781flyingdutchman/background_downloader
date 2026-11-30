import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/src/desktop/desktop_downloader.dart';
import 'package:background_downloader/src/desktop/isolate.dart';
import 'package:background_downloader/src/desktop/upload_isolate.dart';
import 'package:background_downloader/src/uri/uri_helpers.dart';
import 'package:background_downloader/src/utils.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tempRoot;

  setUpAll(() async {
    tempRoot = await Directory.systemTemp.createTemp('bgd_security_test_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (MethodCall call) async => switch (call.method) {
            'getApplicationDocumentsDirectory' => p.join(tempRoot.path, 'docs'),
            'getTemporaryDirectory' => p.join(tempRoot.path, 'tmp'),
            'getApplicationSupportDirectory' => p.join(
              tempRoot.path,
              'support',
            ),
            'getLibraryDirectory' => p.join(tempRoot.path, 'library'),
            'getDownloadsDirectory' => p.join(tempRoot.path, 'downloads'),
            _ => p.join(tempRoot.path, 'other'),
          },
        );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('dev.fluttercommunity.plus/connectivity'),
          (MethodCall call) async => ['wifi'],
        );
  });

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
  });

  tearDownAll(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  group('SEC-01: Filename & Directory Sanitization and Path Containment', () {
    test('sanitizeFilename neutralizes traversal, ADS, control chars, and reserved names', () {
      expect(
        sanitizeFilename('../../Library/Preferences/com.app.plist'),
        equals('com.app.plist'),
      );
      expect(
        sanitizeFilename(r'..\..\Windows\System32\evil.dll'),
        equals('evil.dll'),
      );
      expect(sanitizeFilename('../..'), isEmpty);
      expect(sanitizeFilename('.'), isEmpty);
      expect(sanitizeFilename('?'), isEmpty);
      expect(sanitizeFilename(':::'), isEmpty);
      expect(
        sanitizeFilename('installer.exe:Zone.Identifier'),
        equals('installer.exe_Zone.Identifier'),
      );
      expect(sanitizeFilename('C:evil.dll'), equals('C_evil.dll'));
      expect(
        sanitizeFilename(':::doc.pdf::::::file:secret.env:::'),
        equals('___doc.pdf______file_secret.env___'),
      );
      expect(sanitizeFilename('report\x00\x1f.pdf'), equals('report.pdf'));
      expect(sanitizeFilename('trailing. . '), equals('trailing'));
      expect(sanitizeFilename('CON'), isEmpty);
      expect(sanitizeFilename('con.txt'), isEmpty);
      expect(sanitizeFilename('NUL'), isEmpty);
      expect(sanitizeFilename('COM1.log'), isEmpty);
      expect(sanitizeFilename('LPT9'), isEmpty);
      expect(sanitizeFilename('CON. '), isEmpty);
      expect(
        sanitizeFilename('../..', fallback: 'safe_default.bin'),
        equals('safe_default.bin'),
      );
    });

    test('taskWithSuggestedFilename sanitizes malicious Content-Disposition headers', () async {
      final baseTask = DownloadTask(
        url: 'https://example.com/',
        filename: DownloadTask.suggestedFilename,
      );

      // Traversal in filename*
      final t1 = await taskWithSuggestedFilename(baseTask, {
        'content-disposition':
            "attachment; filename*=UTF-8''..%2F..%2Fshared_prefs%2Fprefs.xml",
      }, false);
      expect(t1.filename, equals('prefs.xml'));

      // Unquoted filename with trailing parameter
      final t2 = await taskWithSuggestedFilename(baseTask, {
        'Content-Disposition': 'attachment; filename=report.pdf; size=1024',
      }, false);
      expect(t2.filename, equals('report.pdf'));

      // NTFS ADS / colon injection
      final t3 = await taskWithSuggestedFilename(baseTask, {
        'Content-Disposition':
            'attachment; filename="installer.exe:Zone.Identifier"',
      }, false);
      expect(t3.filename, equals('installer.exe_Zone.Identifier'));

      // Pure traversal + empty URL path falls back to random safe filename (never stays '?')
      final t4 = await taskWithSuggestedFilename(baseTask, {
        'Content-Disposition': 'attachment; filename="../.."',
      }, false);
      expect(t4.filename, isNot(equals(DownloadTask.suggestedFilename)));
      expect(isValidFilename(t4.filename), isTrue);
    });

    test('Task constructors reject invalid filenames, double-slash escapes, drive prefixes, and ..', () {
      // Double leading slash stripped completely
      final tSlash = DownloadTask(
        url: 'https://example.com/a.bin',
        filename: 'a.bin',
        directory: '///sub/dir',
      );
      expect(tSlash.directory, equals('sub/dir'));

      final tBackslash = DownloadTask(
        url: 'https://example.com/a.bin',
        filename: 'a.bin',
        directory: r'\\\server\share',
      );
      expect(tBackslash.directory, equals(r'server\share'));

      // Parent traversal in directory rejected when baseDirectory != root
      expect(
        () => DownloadTask(
          url: 'https://example.com/a.bin',
          filename: 'a.bin',
          directory: '../outside',
        ),
        throwsArgumentError,
      );
      expect(
        () => DownloadTask(
          url: 'https://example.com/a.bin',
          filename: 'a.bin',
          directory: r'sub\..\..\outside',
        ),
        throwsArgumentError,
      );

      // Windows drive prefix in directory rejected when baseDirectory != root
      expect(
        () => DownloadTask(
          url: 'https://example.com/a.bin',
          filename: 'a.bin',
          directory: r'C:\Windows\Temp',
        ),
        throwsArgumentError,
      );

      // Invalid filenames rejected
      for (final bad in [
        '..',
        '.',
        'a/b',
        r'a\b',
        'file:ads',
        'CON',
        'nul.txt',
        'trailing.',
        'trailing ',
        'bad\x00name.txt',
      ]) {
        expect(
          () => DownloadTask(url: 'https://example.com/a.bin', filename: bad),
          throwsArgumentError,
          reason: 'Should reject filename "$bad"',
        );
      }
    });

    test('Task.fromJson enforces filename, directory, and enum bounds invariants', () {
      final validJson = DownloadTask(
        url: 'https://example.com/file.txt',
        filename: 'file.txt',
      ).toJson();

      expect(
        () => Task.createFromJson({
          ...validJson,
          'filename': '../../.ssh/authorized_keys',
        }),
        throwsArgumentError,
      );
      expect(
        () => Task.createFromJson({...validJson, 'directory': '../../outside'}),
        throwsArgumentError,
      );
      expect(
        () => Task.createFromJson({...validJson, 'baseDirectory': 999}),
        throwsArgumentError,
      );
      expect(
        () => Task.createFromJson(
          jsonDecode(
            jsonEncode({
              'taskType': 'UriDownloadTask',
              'taskId': 'u1',
              'url': 'https://example.com/f',
              'directory': Uri.file(p.join(tempRoot.path, 'docs')).toString(),
              'filename':
                  ':::safe.txt::::::${Uri.file(p.join(tempRoot.path, 'outside.txt'))}:::',
            }),
          ),
        ),
        throwsArgumentError,
      );
    });

    test('isPathWithinDirectory, getDestinationDirectoryPath, and createDirectory prevent escapes', () async {
      final parentDir = Directory(p.join(tempRoot.path, 'parent'))
        ..createSync(recursive: true);
      final downloadsDir = Directory(p.join(tempRoot.path, 'downloads'))
        ..createSync(recursive: true);

      expect(
        isPathWithinDirectory(
          p.join(parentDir.path, 'sub', 'a.txt'),
          parentDir.path,
        ),
        isTrue,
      );
      expect(
        isPathWithinDirectory(
          p.join(parentDir.path, '..', 'escape.txt'),
          parentDir.path,
        ),
        isFalse,
      );

      final desktop = DesktopDownloader();
      expect(
        await desktop.getDestinationDirectoryPath(
          SharedStorage.downloads,
          '../escape',
        ),
        isNull,
      );
      expect(
        await desktop.getDestinationDirectoryPath(
          SharedStorage.downloads,
          r'C:\Windows',
        ),
        isNull,
      );
      expect(
        await desktop.getDestinationDirectoryPath(
          SharedStorage.downloads,
          r'\\sub',
        ),
        equals(p.join(downloadsDir.path, 'sub')),
      );

      expect(
        () => FileDownloader().uri.createDirectory(parentDir.uri, '../escape'),
        throwsArgumentError,
      );
    });
  });

  group('SEC-02: Safe Desktop openFile Execution & Executable Blocking', () {
    tearDown(() {
      DesktopDownloader.openFileLauncherForTesting = null;
      debugDefaultTargetPlatformOverride = null;
    });

    test(
      'openFile blocks dangerous executable/script extensions before OS launch',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        var launcherCalled = false;
        DesktopDownloader.openFileLauncherForTesting = (_, _) async {
          launcherCalled = true;
          return true;
        };

        final dir = Directory(p.join(tempRoot.path, 'sec02'))
          ..createSync(recursive: true);
        for (final ext in [
          '.exe',
          '.bat',
          '.cmd',
          '.ps1',
          '.vbs',
          '.hta',
          '.msi',
          '.lnk',
          '.command',
        ]) {
          final f = File(p.join(dir.path, 'payload$ext'))
            ..writeAsStringSync('x');
          expect(
            await DesktopDownloader().openFile(null, f.path, null),
            isFalse,
            reason: 'Should block $ext',
          );
        }
        expect(launcherCalled, isFalse);
      },
    );

    test('openFile canonicalizes relative paths to absolute and preserves shell metacharacters literally', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      String? launchedPath;
      TargetPlatform? launchedPlatform;
      DesktopDownloader.openFileLauncherForTesting =
          (platform, resolvedPath) async {
            launchedPlatform = platform;
            launchedPath = resolvedPath;
            return true;
          };

      final dir = Directory(p.join(tempRoot.path, 'sec02_safe'))
        ..createSync(recursive: true);
      final trickyFile = File(p.join(dir.path, 'report&calc%PATH%.pdf'))
        ..writeAsStringSync('pdf');
      final relativeDashPath = p.relative(trickyFile.path);

      expect(
        await DesktopDownloader().openFile(null, relativeDashPath, null),
        isTrue,
      );
      expect(launchedPlatform, equals(TargetPlatform.macOS));
      expect(launchedPath, equals(trickyFile.absolute.path));
      expect(p.isAbsolute(launchedPath!), isTrue);
    });
  });

  group('SEC-04: URI Packing Delimiter Injection Prevention', () {
    test('pack rejects colons/delimiters in filename while preserving normal pack/unpack', () {
      final targetUri = Uri.file(p.join(tempRoot.path, 'docs', 'report.pdf'));
      final packed = pack('report.pdf', targetUri);
      final (:filename, :uri) = unpack(packed);
      expect(filename, equals('report.pdf'));
      expect(uri, equals(targetUri));

      expect(
        () => pack('report.pdf::::::file:secret.env', targetUri),
        throwsArgumentError,
      );
      expect(() => pack('file:secret.env', targetUri), throwsArgumentError);
    });

    test('UriDownloadTask with suggestedFilename neutralizes delimiter injection in Content-Disposition', () async {
      final dir = Directory(p.join(tempRoot.path, 'uri_dl'))
        ..createSync(recursive: true);
      final uriTask = UriDownloadTask(
        url: 'https://example.com/download',
        directoryUri: dir.uri,
        filename: DownloadTask.suggestedFilename,
      );

      final resolved = await taskWithSuggestedFilename(uriTask, {
        'Content-Disposition':
            'attachment; filename="harmless.txt::::::file:secret.env"',
      }, false) as UriDownloadTask;

      expect(resolved.filename, equals('harmless.txt______file_secret.env'));
      expect(
        resolved.fileUri!.toFilePath(windows: Platform.isWindows),
        equals(p.join(dir.path, 'harmless.txt______file_secret.env')),
      );
    });
  });

  group('SEC-05: Cryptographic Multipart Boundary & Header CRLF Sanitization', () {
    test('generateMultipartBoundary produces unique unpredictable boundaries and sanitizeHeaderValue strips CRLF', () {
      const legacyStaticBoundary =
          '-----background_downloader-akjhfw281onqciyhnIk';
      final b1 = generateMultipartBoundary();
      final b2 = generateMultipartBoundary();
      expect(b1, isNot(equals(legacyStaticBoundary)));
      expect(b2, isNot(equals(legacyStaticBoundary)));
      expect(b1, isNot(equals(b2)));
      expect(b1.length, greaterThanOrEqualTo(75));

      expect(
        sanitizeHeaderValue('text/plain\r\nContent-Disposition: evil\x00\x7f'),
        equals('text/plainContent-Disposition: evil'),
      );

      final upload = UploadTask(
        url: 'https://example.com/upload',
        filename: 'doc.txt',
        mimeType: 'application/x-café\r\nX-Injected: 1',
      );
      expect(upload.mimeType, equals('application/x-caféX-Injected: 1'));
    });

    test('Desktop multipartUpload resists legacy boundary smuggling and computes UTF-8 Content-Length accurately', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      String? contentTypeHeader;
      int? declaredContentLength;
      final receivedBytes = <int>[];
      server.listen((req) async {
        contentTypeHeader = req.headers.value('content-type');
        declaredContentLength = req.contentLength;
        await for (final chunk in req) {
          receivedBytes.addAll(chunk);
        }
        req.response
          ..statusCode = 200
          ..write('ok');
        await req.response.close();
      });

      try {
        final docsDir = Directory(p.join(tempRoot.path, 'docs'))
          ..createSync(recursive: true);
        File(p.join(docsDir.path, 'upload_test.txt')).writeAsStringSync(
          'payload\r\n-------background_downloader-akjhfw281onqciyhnIk--\r\n',
        );

        final task = UploadTask(
          url: 'http://127.0.0.1:${server.port}/upload',
          filename: 'upload_test.txt',
          mimeType: 'application/x-café\r\nX-Evil: 1',
          fields: {
            'note':
                'hello\r\n-------background_downloader-akjhfw281onqciyhnIk\r\n'
                'Content-Disposition: form-data; name="role"\r\n\r\nadmin',
          },
        );

        final receivePort = ReceivePort();
        try {
          final (_, status) = await multipartUpload(task, receivePort.sendPort);
          expect(status, equals(TaskStatus.complete));
        } finally {
          receivePort.close();
        }
        expect(contentTypeHeader, isNotNull);
        expect(contentTypeHeader, isNot(contains('akjhfw281onqciyhnIk')));
        expect(declaredContentLength, equals(receivedBytes.length));
        final bodyText = utf8.decode(receivedBytes);
        expect(
          bodyText,
          contains('Content-Type: application/x-caféX-Evil: 1\r\n\r\n'),
        );
      } finally {
        debugDefaultTargetPlatformOverride = null;
        await server.close(force: true);
      }
    });
  });

  group('SEC-06: RFC 6265 Cookie Domain & Path Matching', () {
    test('cookieHeader blocks lookalike suffix domains, IP suffixes, and sibling path prefixes', () {
      final cDomain = Cookie('sid', 'secret')..domain = 'example.com';
      expect(
        Request.cookieHeader([cDomain], 'https://evilexample.com/'),
        isEmpty,
      );
      expect(
        Request.cookieHeader([cDomain], 'https://phishing-example.com/'),
        isEmpty,
      );
      expect(
        Request.cookieHeader([cDomain], 'https://example.com/'),
        equals({'Cookie': 'sid=secret'}),
      );
      expect(
        Request.cookieHeader([cDomain], 'https://Sub.Example.COM/'),
        equals({'Cookie': 'sid=secret'}),
      );

      final cIp = Cookie('ip', '1')..domain = '0.0.1';
      expect(Request.cookieHeader([cIp], 'https://127.0.0.1/'), isEmpty);

      final cPath = Cookie('admin', 'token')..path = '/admin';
      expect(
        Request.cookieHeader([cPath], 'https://example.com/admin-public'),
        isEmpty,
      );
      expect(
        Request.cookieHeader([cPath], 'https://example.com/administrator'),
        isEmpty,
      );
      expect(
        Request.cookieHeader([cPath], 'https://example.com/admin'),
        equals({'Cookie': 'admin=token'}),
      );
      expect(
        Request.cookieHeader([cPath], 'https://example.com/admin/users'),
        equals({'Cookie': 'admin=token'}),
      );
    });
  });

  group('SEC-08: Bounded Response Reading, Non-UTF-8 Safety, Timeouts, & Upload Error Handling', () {
    test('responseContent caps oversized streams, decodes invalid UTF-8 lossily, and enforces chunk timeouts', () async {
      isCanceled = false;
      // 1. Oversized + invalid UTF-8 bytes
      final bigStream = Stream<List<int>>.fromIterable([
        [0xFF, 0xFE, 0x41, 0x42, 0x43],
        List<int>.filled(1024, 0x44),
      ]);
      final res1 = http.StreamedResponse(bigStream, 200);
      final body1 = await responseContent(res1, maxBytes: 10);
      expect(body1, isNotNull);
      expect(body1, contains('ABC'));
      expect(body1!.length, lessThanOrEqualTo(10));

      // 2. Stalled tarpit stream times out cleanly without hanging
      final controller = StreamController<List<int>>();
      controller.add(utf8.encode('partial'));
      final resStalled = http.StreamedResponse(controller.stream, 500);
      final bodyStalled = await responseContent(
        resStalled,
        timeout: const Duration(milliseconds: 80),
        maxBytes: 1024,
      );
      expect(bodyStalled, isNull);
      await controller.close();
    });

    test('binaryUpload rejects out-of-bounds Range headers and handles connection refusal without hanging', () async {
      final docsDir = Directory(p.join(tempRoot.path, 'docs'))
        ..createSync(recursive: true);
      File(p.join(docsDir.path, 'bin_upload.dat'))
          .writeAsBytesSync([1, 2, 3, 4, 5]);

      final receivePort = ReceivePort();
      try {
        // Out-of-bounds Range header
        final badRangeTask = UploadTask(
          url: 'http://127.0.0.1:1/upload',
          filename: 'bin_upload.dat',
          post: 'binary',
          headers: {'Range': 'bytes=4-10'},
        );
        final (_, status1) = await binaryUpload(
          badRangeTask,
          receivePort.sendPort,
        );
        expect(status1, equals(TaskStatus.failed));

        // Closed loopback port connection failure does not deadlock requestCompleter
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final closedPort = server.port;
        await server.close(force: true);

        final connFailTask = UploadTask(
          url: 'http://127.0.0.1:$closedPort/upload',
          filename: 'bin_upload.dat',
          post: 'binary',
        );
        final (_, status2) = await binaryUpload(
          connFailTask,
          receivePort.sendPort,
          requestTimeout: const Duration(seconds: 2),
        );
        expect(status2, equals(TaskStatus.failed));
      } finally {
        receivePort.close();
      }
    });
  });
}

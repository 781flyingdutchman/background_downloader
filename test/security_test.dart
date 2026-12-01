import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/src/desktop/desktop_downloader.dart';
import 'package:background_downloader/src/desktop/isolate.dart';
import 'package:background_downloader/src/desktop/upload_isolate.dart';
import 'package:background_downloader/src/localstore/localstore.dart';
import 'package:background_downloader/src/uri/uri_helpers.dart';
import 'package:background_downloader/src/utils.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tempRoot;

  setUpAll(() async {
    tempRoot = await Directory.systemTemp.createTemp('bgd_security_test_');
    PathProviderPlatform.instance = _ChannelPathProvider();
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

    test('H5: resolveCanonicalPath resolves dangling symlinks and prevents traversal escapes', () async {
      final baseDir = Directory(p.join(tempRoot.path, 'h5_base'))
        ..createSync(recursive: true);
      final outsideTarget = p.join(
        tempRoot.path,
        'outside_nonexistent',
        'pwn.txt',
      );
      final danglingFileLink = Link(p.join(baseDir.path, 'dangling_file'));
      await danglingFileLink.create(outsideTarget);

      expect(
        isPathWithinDirectory(danglingFileLink.path, baseDir.path),
        isFalse,
      );
      expect(
        resolveCanonicalPath(danglingFileLink.path),
        equals(resolveCanonicalPath(outsideTarget)),
      );

      final danglingDirLink = Link(p.join(baseDir.path, 'dangling_dir'));
      await danglingDirLink.create(p.join('..', 'outside_missing_dir'));
      expect(
        isPathWithinDirectory(
          p.join(danglingDirLink.path, 'sub', 'payload.bin'),
          baseDir.path,
        ),
        isFalse,
      );

      // Cycle guard does not stack-overflow on symlink loops
      final loopA = Link(p.join(baseDir.path, 'loop_a'));
      final loopB = Link(p.join(baseDir.path, 'loop_b'));
      await loopA.create(loopB.path);
      await loopB.create(loopA.path);
      expect(() => resolveCanonicalPath(loopA.path), returnsNormally);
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

  group('SEC-09: Redirect Credential Stripping, Downgrade Blocking, URL Schemes, & mTLS Pinning', () {
    test('Cross-origin redirects strip Authorization, Cookie, and custom X-API-Key headers while preserving same-origin and Range', () async {
      final originServer = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final cdnServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final Map<String, String> sameOriginRedirectHeaders = {};
      final Map<String, String> crossOriginHeaders = {};

      originServer.listen((req) async {
        if (req.uri.path == '/same-hop') {
          req.response.redirect(
            Uri.parse('http://127.0.0.1:${originServer.port}/same-dest'),
          );
        } else if (req.uri.path == '/same-dest') {
          req.headers.forEach((name, values) {
            sameOriginRedirectHeaders[name.toLowerCase()] = values.join(',');
          });
          req.response
            ..statusCode = 200
            ..write('same-ok');
          await req.response.close();
        } else if (req.uri.path == '/cross-hop') {
          req.response.redirect(
            Uri.parse('http://127.0.0.1:${cdnServer.port}/cdn-file'),
          );
        }
      });

      cdnServer.listen((req) async {
        req.headers.forEach((name, values) {
          crossOriginHeaders[name.toLowerCase()] = values.join(',');
        });
        req.response
          ..statusCode = 206
          ..write('cdn-ok');
        await req.response.close();
      });

      try {
        final client = DesktopDownloader.httpClient;
        final sensitiveHeaders = {
          'Authorization': 'Bearer top-secret',
          'Authentication': 'Bearer typo-secret',
          'X-API-Key': 'custom-api-key',
          'Cookie': 'sid=abc',
          'Range': 'bytes=0-99',
        };

        // 1. Same-origin redirect keeps auth headers
        final resSame = await client.get(
          Uri.parse('http://127.0.0.1:${originServer.port}/same-hop'),
          headers: sensitiveHeaders,
        );
        expect(resSame.statusCode, equals(200));
        expect(
          sameOriginRedirectHeaders['authorization'],
          equals('Bearer top-secret'),
        );
        expect(
          sameOriginRedirectHeaders['x-api-key'],
          equals('custom-api-key'),
        );
        expect(sameOriginRedirectHeaders['cookie'], equals('sid=abc'));

        // 2. Cross-origin (different port) redirect strips all auth/cookie headers, keeps Range
        final resCross = await client.get(
          Uri.parse('http://127.0.0.1:${originServer.port}/cross-hop'),
          headers: sensitiveHeaders,
        );
        expect(resCross.statusCode, equals(206));
        expect(crossOriginHeaders.containsKey('authorization'), isFalse);
        expect(crossOriginHeaders.containsKey('authentication'), isFalse);
        expect(crossOriginHeaders.containsKey('x-api-key'), isFalse);
        expect(crossOriginHeaders.containsKey('cookie'), isFalse);
        expect(crossOriginHeaders['range'], equals('bytes=0-99'));
      } finally {
        await originServer.close(force: true);
        await cdnServer.close(force: true);
      }
    });

    test(
      'Refuses HTTPS -> HTTP downgrade redirects and non-HTTP(S) URL schemes',
      () async {
        // Mock inner client returning an https -> http redirect
        final downgradeMock = http.Client();
        addTearDown(downgradeMock.close);

        DesktopDownloader.httpClient = _MockRedirectSourceClient(
          (req) async => http.StreamedResponse(
            const Stream.empty(),
            302,
            headers: {'location': 'http://example.com/insecure'},
          ),
        );
        try {
          await expectLater(
            DesktopDownloader.httpClient.get(
              Uri.parse('https://example.com/secure'),
            ),
            throwsA(isA<http.ClientException>()),
          );
          await expectLater(
            DesktopDownloader.httpClient.get(Uri.parse('file:///etc/passwd')),
            throwsA(isA<http.ClientException>()),
          );
        } finally {
          DesktopDownloader.resetMtlsConfig(); // restores default client
        }

        // DesktopDownloader.enqueue rejects non-HTTP(S) schemes
        final badTask = DownloadTask(
          url: 'file:///etc/passwd',
          filename: 'passwd.txt',
        );
        expect(await DesktopDownloader().enqueue(badTask), isFalse);

        // Auth.refreshAccessToken rejects non-HTTP(S) refresh URLs
        final badAuth = Auth(
          accessToken: 'tok',
          refreshToken: 'ref',
          refreshUrl: 'file:///etc/passwd',
        );
        await expectLater(badAuth.refreshAccessToken(), throwsArgumentError);
      },
    );

    test('MTLSConfig supports strict pinning (withTrustedRoots: false) and ignores client key password on server CA cert', () {
      const caPem = '''-----BEGIN CERTIFICATE-----
MIIC/zCCAeegAwIBAgIUDIdgj9t+yWcM0e7PNwvQgNH2ZlUwDQYJKoZIhvcNAQEL
BQAwDzENMAsGA1UEAwwEdGVzdDAeFw0yNjA4MzAxMjU1NTBaFw0yNzA4MzAxMjU1
NTBaMA8xDTALBgNVBAMMBHRlc3QwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEK
AoIBAQC0vxJQCL6EIg2doEk8d37KnWBKiA6mPYulfgYlrinZ06rMywrED0vCBUYA
PGFkFS57/2YUX+KKXu02iQ8mslSkqIBH6eN0Mh3sFpLxxIf85tUbtD2lx6jUepi8
VF+6ScXntRry62TURtaoBHAFMFqQ4m41fjLHyy2/Tp/D5uM1ayd4lriyYacrsVMP
d2oErYhyQTSLZn3gYYM6+QKOwTqVeeFcxuuj9x1NBMwpsVrrBGtNCosaA+W/RMgU
HYXh2ryIddORzSwa46DBL8YIK7pP9Q+1YXYi0f5Hllu7m2THPgTnHWKLGvncKWc/
nzjhssWFRw4hc/9Rgd9BhPu8dqPVAgMBAAGjUzBRMB0GA1UdDgQWBBT4LZDJGIHX
cYxczolDjxlOmSt4pzAfBgNVHSMEGDAWgBT4LZDJGIHXcYxczolDjxlOmSt4pzAP
BgNVHRMBAf8EBTADAQH/MA0GCSqGSIb3DQEBCwUAA4IBAQCdjmpBmwh+hVnm61aG
8ssTiCuhBu8cDlOjSftP7X4zLGWdTYQIOW1sWof1tLR398nKq9KGVGiI6maF2JwH
N+hKB7SpOtZ5Jexc4e1BW8ShBnltrJi0tiPcY8WyTqodUulKZQd/pYiaxRPZmRoO
qMxG1OXU93GFWAnqrfJj5iq1wURYikhj4bAeIkWaaENedAp8UO2H18ZxhZsLAfbi
ADLNjWd9Ug9ohP1DBWtljwwiNkhMnqjVtT6OGeacWMGgAa9evGHFei2pppyg9Wdj
SFJA0W9rymfQCTZmKf4nnRios4BdsCFOrYZ3bjOHkVhrRNuTh56ATQ35zyFTslcj
7xB5
-----END CERTIFICATE-----''';
      final config = MTLSConfig(
        host: 'pinned.example.com',
        serverCertificateBytes: utf8.encode(caPem),
        password: 'unused-client-key-password',
        withTrustedRoots: false,
      );
      expect(config.hasCredentials, isTrue);
      expect(config.withTrustedRoots, isFalse);
      final ctx = SecurityContext(withTrustedRoots: config.withTrustedRoots);
      expect(() => config.applyToSecurityContext(ctx), returnsNormally);
    });
  });

  group(
    'SEC-10: Empty taskId Collection Wipe & LocalStore Traversal Prevention',
    () {
      test('Task constructor and Task.fromJson reject empty taskId', () {
        expect(
          () => DownloadTask(
            taskId: '',
            url: 'https://example.com/file.bin',
            filename: 'file.bin',
          ),
          throwsArgumentError,
        );
        expect(
          () => Task.createFromJson({
            'taskType': 'DownloadTask',
            'taskId': '',
            'url': 'https://example.com/file.bin',
            'filename': 'file.bin',
          }),
          throwsArgumentError,
        );
        expect(
          () => Task.createFromJson({
            'taskType': 'DownloadTask',
            'url': 'https://example.com/file.bin',
            'filename': 'file.bin',
          }),
          throwsArgumentError,
        );
      });

      test('encodeStorageId is backward-compatible, collision-free, and blocks traversal & Windows device names', () {
        expect(encodeStorageId('task_123-abc'), equals('task_123-abc'));
        expect(
          encodeStorageId('550e8400-e29b-41d4-a716-446655440000'),
          equals('550e8400-e29b-41d4-a716-446655440000'),
        );
        expect(encodeStorageId('.'), equals('%2E'));
        expect(encodeStorageId('..'), equals('%2E%2E'));
        expect(encodeStorageId('CON'), equals('%43ON'));
        expect(encodeStorageId('aux.json'), equals('%61ux.json'));
        expect(encodeStorageId('café/1'), equals('café%2F1'));

        // Bijective / no collisions across '/', '_', and '%2F'
        final idSlash = encodeStorageId('a/b');
        final idUnderscore = encodeStorageId('a_b');
        final idEscaped = encodeStorageId('a%2Fb');
        expect({idSlash, idUnderscore, idEscaped}.length, equals(3));

        expect(() => encodeStorageId(''), throwsArgumentError);
      });

      test('LocalStorePersistentStorage prevents empty-ID wipes, ID collisions, and collection traversal', () async {
        final supportDir = Directory(p.join(tempRoot.path, 'support'))
          ..createSync(recursive: true);
        expect(supportDir.existsSync(), isTrue);

        final storage = LocalStorePersistentStorage();
        await LocalStorePersistentStorage.testInitializeExecutor();

        final tSlash = DownloadTask(
          taskId: 'group/1',
          url: 'https://example.com/1',
          filename: 'one.bin',
        );
        final tUnderscore = DownloadTask(
          taskId: 'group_1',
          url: 'https://example.com/2',
          filename: 'two.bin',
        );
        await LocalStorePersistentStorage.testStoreTaskRecord(
          TaskRecord(tSlash, TaskStatus.enqueued, 0, 100),
        );
        await LocalStorePersistentStorage.testStoreTaskRecord(
          TaskRecord(tUnderscore, TaskStatus.running, 0.5, 100),
        );

        final rSlash = await LocalStorePersistentStorage.testRetrieveTaskRecord(
          'group/1',
        );
        final rUnderscore =
            await LocalStorePersistentStorage.testRetrieveTaskRecord('group_1');
        expect(rSlash?.task.filename, equals('one.bin'));
        expect(rUnderscore?.task.filename, equals('two.bin'));

        // Empty ID must throw on both public API and executor, and NEVER wipe stored records!
        expect(() => storage.removeTaskRecord(''), throwsArgumentError);
        expect(() => storage.removePausedTask(''), throwsArgumentError);
        expect(() => storage.removeResumeData(''), throwsArgumentError);
        expect(
          () => LocalStorePersistentStorage.testRemoveTaskRecord(''),
          throwsArgumentError,
        );
        expect(
          (await LocalStorePersistentStorage.testRetrieveAllTaskRecords())
              .length,
          equals(2),
        );

        // Collection traversal / arbitrary collection names rejected on both public API and executor
        await expectLater(storage.retrieveAll('../docs'), throwsArgumentError);
        await expectLater(
          storage.retrieveAll('arbitraryCollection'),
          throwsArgumentError,
        );
        await expectLater(
          LocalStorePersistentStorage.testRetrieveAll('../docs'),
          throwsArgumentError,
        );

        // DocumentRef directly rejects empty, '.', '..', and path separators
        final col = Localstore.instance.collection(
          LocalStorePersistentStorage.taskRecordsPath,
        );
        expect(() => col.doc(''), throwsArgumentError);
        expect(() => col.doc('.'), throwsArgumentError);
        expect(() => col.doc('..'), throwsArgumentError);
        expect(() => col.doc('a/b'), throwsArgumentError);
      });
    },
  );

  group('SEC-11: Credential Redaction, Query Encoding, Temp Entropy, & CWD Upload Protection', () {
    test('Request.toString, Task.toString, and enqueue failure exceptions redact tokens, headers, and fields', () async {
      final req = Request(
        url: 'https://user:superPass@example.com/api/data?token=secret123#frag',
        headers: {'Authorization': 'Bearer liveJwt', 'Cookie': 'sid=xyz'},
      );
      final reqStr = req.toString();
      expect(reqStr, isNot(contains('superPass')));
      expect(reqStr, isNot(contains('secret123')));
      expect(reqStr, isNot(contains('liveJwt')));
      expect(reqStr, isNot(contains('xyz')));
      expect(reqStr, contains('token=<redacted>'));
      expect(reqStr, contains('Authorization: <redacted>'));

      final upTask = UploadTask(
        taskId: 'sec11-up',
        url: 'https://example.com/upload?sig=privateSig',
        filename: 'doc.pdf',
        headers: {'X-API-Key': 'secretKey'},
        fields: {'client_secret': 'topSecretField'},
      );
      final taskStr = upTask.toString();
      expect(taskStr, isNot(contains('privateSig')));
      expect(taskStr, isNot(contains('secretKey')));
      expect(taskStr, isNot(contains('topSecretField')));
      expect(taskStr, contains('sig=<redacted>'));
      expect(taskStr, contains('X-API-Key: <redacted>'));
      expect(taskStr, contains('client_secret: <redacted>'));

      // Enqueue failure exception only exposes taskId, never credentials
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        final badSchemeTask = DownloadTask(
          taskId: 'sec11-fail-id',
          url: 'ftp://example.com/file.bin?token=doNotLeakMe',
          filename: 'file.bin',
          headers: {'Authorization': 'Bearer doNotLeakHeader'},
        );
        final result = await FileDownloader().download(badSchemeTask);
        expect(result.status, equals(TaskStatus.failed));
        expect(result.exception?.description, contains('sec11-fail-id'));
        expect(result.exception?.description, isNot(contains('doNotLeakMe')));
        expect(
          result.exception?.description,
          isNot(contains('doNotLeakHeader')),
        );
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    test('urlWithQueryParameters idempotently preserves %XX escapes while encoding raw structural/unsafe chars and preserving #fragment', () {
      final encoded = urlWithQueryParameters(
        'https://example.com/search#results',
        {
          'q': 'a&role=admin#x',
          'pre': 'with%20space',
          'pct': '100%raw',
          'crlf': 'a\r\nb',
        },
      );
      expect(
        encoded,
        equals(
          'https://example.com/search?q=a%26role%3Dadmin%23x&pre=with%20space&pct=100%25raw&crlf=a%0D%0Ab#results',
        ),
      );
      final parsed = Uri.parse(encoded);
      expect(parsed.fragment, equals('results'));
      expect(parsed.queryParameters['q'], equals('a&role=admin#x'));
      expect(parsed.queryParameters['pre'], equals('with space'));
      expect(parsed.queryParameters['pct'], equals('100%raw'));
      expect(parsed.queryParameters['crlf'], equals('a\r\nb'));
      expect(parsed.queryParameters.containsKey('role'), isFalse);

      // Unicode cases: pre-encoded UTF-8, pre-encoded non-UTF-8 (Shift-JIS),
      // raw Unicode, surrogate-pair emoji, and lone UTF-16 surrogate safety
      final unicodeUrl = urlWithQueryParameters('https://example.com/api', {
        'pre_utf8': '%E6%9D%B1%E4%BA%AC', // '東京' in UTF-8
        'pre_sjis': '%93%8C%8B%9E', // '東京' in Shift-JIS (preserved verbatim)
        'pre_es': 'Jos%C3%A9%20Garc%C3%ADa',
        'raw_jp': '東京',
        'raw_emoji': '🚀',
      });
      expect(
        unicodeUrl,
        equals(
          'https://example.com/api?'
          'pre_utf8=%E6%9D%B1%E4%BA%AC&'
          'pre_sjis=%93%8C%8B%9E&'
          'pre_es=Jos%C3%A9%20Garc%C3%ADa&'
          'raw_jp=%E6%9D%B1%E4%BA%AC&'
          'raw_emoji=%F0%9F%9A%80',
        ),
      );
      // Lone unpaired UTF-16 surrogate must not throw FormatException
      final malformedSurrogate = String.fromCharCode(0xD800);
      expect(
        () => urlWithQueryParameters('https://example.com/api', {
          'bad': malformedSurrogate,
        }),
        returnsNormally,
      );
    });

    test(
      'generateSecureTempFilename produces unique 128-bit unpredictable names',
      () {
        final t1 = generateSecureTempFilename();
        final t2 = generateSecureTempFilename();
        expect(t1, isNot(equals(t2)));
        expect(
          t1,
          matches(
            RegExp(r'^com\.bbflight\.background_downloader\.[0-9a-f]{32}$'),
          ),
        );
      },
    );

    test('MultiUploadTask.extractFilesData ignores relative files in CWD while honoring explicit absolute paths', () async {
      // 'pubspec.yaml' exists in the package root CWD during `flutter test`!
      expect(File('pubspec.yaml').existsSync(), isTrue);

      final absFile = File(p.join(tempRoot.path, 'explicit_abs.txt'))
        ..writeAsStringSync('explicit');

      final muTask = MultiUploadTask(
        url: 'https://example.com/multi',
        files: ['pubspec.yaml', absFile.path],
      );
      final filesData = await muTask.extractFilesData();
      expect(filesData.length, equals(2));

      // Relative 'pubspec.yaml' must resolve inside baseDirectory (tempRoot/docs), NOT CWD!
      expect(
        filesData[0].$2,
        equals(p.join(tempRoot.path, 'docs', 'pubspec.yaml')),
      );
      // Explicit absolute path is preserved
      expect(filesData[1].$2, equals(absFile.path));
    });
  });
}

final class _MockRedirectSourceClient(
  final Future<http.StreamedResponse> Function(http.BaseRequest) _handler,
) extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _handler(request);
}

/// Sends every request to the mocked path_provider channel, on every host OS.
///
/// The default method channel provider throws for getDownloadsDirectory when
/// the host is not macOS. The tests pretend to be macOS on every CI host.
class _ChannelPathProvider extends PathProviderPlatform {
  static const _channel = MethodChannel('plugins.flutter.io/path_provider');

  Future<String?> _path(String method) => _channel.invokeMethod<String>(method);

  @override
  Future<String?> getTemporaryPath() => _path('getTemporaryDirectory');

  @override
  Future<String?> getApplicationSupportPath() =>
      _path('getApplicationSupportDirectory');

  @override
  Future<String?> getLibraryPath() => _path('getLibraryDirectory');

  @override
  Future<String?> getApplicationDocumentsPath() =>
      _path('getApplicationDocumentsDirectory');

  @override
  Future<String?> getApplicationCachePath() =>
      _path('getApplicationCacheDirectory');

  @override
  Future<String?> getDownloadsPath() => _path('getDownloadsDirectory');
}

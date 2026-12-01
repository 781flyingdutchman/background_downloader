import 'dart:async';
import 'dart:io';

import 'package:background_downloader/src/localstore/localstore.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempRoot;

  setUpAll(() async {
    tempRoot = await Directory.systemTemp.createTemp('bgd_localstore_test_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (MethodCall call) async => switch (call.method) {
            'getApplicationSupportDirectory' => p.join(
              tempRoot.path,
              'support',
            ),
            'getApplicationDocumentsDirectory' => p.join(tempRoot.path, 'docs'),
            _ => p.join(tempRoot.path, 'other'),
          },
        );
  });

  tearDown(() {
    Localstore.instance.clearCache();
  });

  tearDownAll(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  test(
    'H7: reading non-existent document returns null and creates no 0-byte file',
    () async {
      final db = Localstore.instance;
      final missing = await db.collection('items').doc('nonexistent').get();
      expect(missing, isNull);

      final supportDir = await db.databaseDirectory;
      final expectedFile = File(
        p.join(supportDir.path, 'items', 'nonexistent'),
      );
      expect(expectedFile.existsSync(), isFalse);
    },
  );

  test('H7: DocumentRef.delete and CollectionRef.delete evict cached refs and data', () async {
    final db = Localstore.instance;
    final doc1 = db.collection('c1').doc('d1');
    await doc1.set({'v': 1});
    expect(await doc1.get(), equals({'v': 1}));

    // Identical reference from cache before delete
    expect(identical(doc1, db.collection('c1').doc('d1')), isTrue);

    await doc1.delete();
    // Evicted from cache and in-memory data cleared
    final doc1After = db.collection('c1').doc('d1');
    expect(identical(doc1, doc1After), isFalse);
    expect(await doc1After.get(), isNull);

    final col = db.collection('c2');
    final a = col.doc('a');
    final b = col.doc('b');
    await a.set({'k': 'a'});
    await b.set({'k': 'b'});
    expect(await col.get(), hasLength(2));

    await col.delete();
    expect(identical(a, db.collection('c2').doc('a')), isFalse);
    expect(identical(b, db.collection('c2').doc('b')), isFalse);
    expect(await db.collection('c2').doc('a').get(), isNull);
    expect(await db.collection('c2').get(), equals({}));
  });

  test('H7: collection stream receives writes with consistent key normalization and closes on clearCache', () async {
    final db = Localstore.instance;
    final events = <Map<String, dynamic>>[];
    final doneCompleter = Completer<void>();

    final sub = db
        .collection('streamed')
        .stream
        .listen(
          events.add,
          onDone: () {
            if (!doneCompleter.isCompleted) {
              doneCompleter.complete();
            }
          },
        );

    await db.collection('streamed').doc('item1').set({'hello': 'world'});
    await Future.delayed(const Duration(milliseconds: 50));
    expect(events, contains(equals({'hello': 'world'})));

    db.clearCache();
    await doneCompleter.future.timeout(const Duration(seconds: 2));
    await sub.cancel();
  });
}

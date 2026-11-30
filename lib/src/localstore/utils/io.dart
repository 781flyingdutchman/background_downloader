import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../localstore.dart';
import 'utils_impl.dart';

import 'package:logging/logging.dart';

final _log = Logger('Localstore');

final class Utils._() implements UtilsImpl {
  static final Utils _utils = Utils._();
  static final lastPathComponentRegEx = RegExp(r'[^/\\]+[/\\]?$');

  static Utils get instance => _utils;
  final _storageCache = <String, StreamController<Map<String, dynamic>>>{};
  final _fileCache = <String, File>{};
  final _locks = <String, Future<void>>{};

  /// Clears the cache
  @override
  void clearCache() {
    for (final controller in _storageCache.values) {
      if (!controller.isClosed) {
        unawaited(controller.close());
      }
    }
    _storageCache.clear();
    _fileCache.clear();
  }

  String _normalizeKey(String path) {
    var normalized = path.replaceAll(r'\', '/');
    while (normalized.startsWith('/')) {
      normalized = normalized.substring(1);
    }
    return normalized;
  }

  String _collectionKey(String docPath) =>
      _normalizeKey(docPath).replaceAll(lastPathComponentRegEx, '');

  Future<T> _synchronized<T>(String path, Future<T> Function() action) async {
    final lockKey = _normalizeKey(path);
    final previous = _locks[lockKey] ?? Future.value();
    final controller = Completer<T>();

    final newFuture = previous
        .then((_) async {
          try {
            final result = await action();
            controller.complete(result);
          } catch (e, st) {
            controller.completeError(e, st);
          }
        })
        .catchError((_) {});

    _locks[lockKey] = newFuture;

    // Cleanup
    newFuture.whenComplete(() {
      if (_locks[lockKey] == newFuture) {
        _locks.remove(lockKey);
      }
    });

    return controller.future;
  }

  String _resolvePath(String dbPath, String path) {
    var relativePath = path;
    while (relativePath.startsWith('/') || relativePath.startsWith(r'\')) {
      relativePath = relativePath.substring(1);
    }
    final normalizedDb = p.normalize(p.absolute(dbPath));
    final resolved = p.normalize(
      p.absolute(p.join(normalizedDb, relativePath)),
    );
    if (!p.isWithin(normalizedDb, resolved)) {
      throw ArgumentError.value(
        path,
        'path',
        'Localstore path escapes database directory',
      );
    }
    return resolved;
  }

  @override
  Future<Map<String, dynamic>?> get(
    String path, [
    bool? isCollection = false,
    List<List>? conditions,
  ]) async {
    // Fetch the documents for this collection
    if (isCollection != null && isCollection == true) {
      final dbDir = await Localstore.instance.databaseDirectory;
      final fullPath = _resolvePath(dbDir.path, path);
      final dir = Directory(fullPath);
      if (!await dir.exists()) {
        return {};
      }
      final entries = await dir.list(recursive: false).toList();
      return await _getAll(entries.whereType<File>().toList());
    } else {
      return _synchronized(path, () async {
        try {
          // Reads the document referenced by this [DocumentRef].
          final file = await _getFile(path);
          if (file == null) {
            return null;
          }
          final randomAccessFile = await file.open(mode: FileMode.read);
          try {
            final data = await _readFile(randomAccessFile);
            if (data is Map<String, dynamic>) {
              final storage = _storageCache[_collectionKey(path)];
              if (storage != null && !storage.isClosed) {
                storage.add(data);
              }
              return data;
            }
          } finally {
            await randomAccessFile.close();
          }
        } on PathNotFoundException {
          // return null if not found
        }
        return null;
      });
    }
  }

  @override
  Future<dynamic>? set(Map<String, dynamic> data, String path) =>
      _writeFile(data, path);

  @override
  Future delete(String path, {bool isCollection = false}) async {
    if (isCollection) {
      await _deleteDirectory(path);
    } else {
      await _synchronized(path, () => _deleteFile(path));
    }
  }

  @override
  Stream<Map<String, dynamic>> stream(String path, [List<List>? conditions]) {
    final key = _normalizeKey(path);
    // ignore: close_sinks
    var storage = _storageCache[key];
    if (storage == null || storage.isClosed) {
      storage = _newStream(key);
      _storageCache[key] = storage;
    } else {
      _initStream(storage, key);
    }
    return storage.stream;
  }

  Future<Map<String, dynamic>?> _getAll(List<FileSystemEntity> entries) async {
    _log.finest('Getting all entries from ${entries.length} files');
    final items = <String, dynamic>{};
    final dbDir = await Localstore.instance.databaseDirectory;
    for (final e in entries) {
      final relativePath = p.relative(e.path, from: dbDir.path);
      final path = Platform.isWindows
          ? relativePath.replaceAll(p.separator, '/')
          : relativePath;

      await _synchronized(path, () async {
        final file = await _getFile(path);
        if (file == null) return;
        try {
          final randomAccessFile = await file.open(mode: FileMode.read);
          try {
            final data = await _readFile(randomAccessFile);
            if (data is Map<String, dynamic>) {
              items[path] = data;
            }
          } finally {
            await randomAccessFile.close();
          }
        } on PathNotFoundException {
          // ignore if not found
        } catch (e) {
          _log.warning('Error reading file $path: $e');
        }
      });
    }

    if (items.isEmpty) return null;
    return items;
  }

  /// Streams all file in the path
  StreamController<Map<String, dynamic>> _newStream(String path) {
    final storage = StreamController<Map<String, dynamic>>.broadcast();
    _initStream(storage, path);

    return storage;
  }

  Future _initStream(
    StreamController<Map<String, dynamic>> storage,
    String path,
  ) async {
    final dbDir = await Localstore.instance.databaseDirectory;
    final fullPath = _resolvePath(dbDir.path, path);
    final dir = Directory(fullPath);
    try {
      if (!await dir.exists()) return;
      final entries = await dir.list(recursive: false).toList();
      for (final e in entries) {
        if (e is! File) continue;
        final relativePath = p.relative(e.path, from: dbDir.path);
        final filePath = Platform.isWindows
            ? relativePath.replaceAll(p.separator, '/')
            : relativePath;

        // We use synchronized reading
        await _synchronized(filePath, () async {
          final file = await _getFile(filePath);
          if (file == null) return;
          final randomAccessFile = await file.open(mode: FileMode.read);
          try {
            final data = await _readFile(randomAccessFile);
            if (data is Map<String, dynamic> && !storage.isClosed) {
              storage.add(data);
            }
          } finally {
            await randomAccessFile.close();
          }
        });
      }
    } catch (e) {
      // ignore
    }
  }

  Future<dynamic> _readFile(RandomAccessFile file) async {
    final length = await file.length();
    await file.setPosition(0);
    final buffer = Uint8List(length);
    await file.readInto(buffer);
    try {
      final contentText = utf8.decode(buffer);
      final data = json.decode(contentText) as Map<String, dynamic>;
      return data;
    } catch (e) {
      return e;
    }
  }

  Future<File?> _getFile(String path, {bool create = false}) async {
    final cacheKey = _normalizeKey(path);
    final dbDir = await Localstore.instance.databaseDirectory;
    final file = _fileCache[cacheKey] ?? File(_resolvePath(dbDir.path, path));

    if (!await file.exists()) {
      if (!create) {
        _fileCache.remove(cacheKey);
        return null;
      }
      try {
        await file.create(recursive: true);
      } on FileSystemException {
        // Handle race condition where directory was being deleted/modified concurrently
        await Future.delayed(const Duration(milliseconds: 50));
        if (!await file.exists()) {
          try {
            await file.create(recursive: true);
          } on FileSystemException catch (e) {
            _log.warning('Could not create file $path: $e');
            _fileCache.remove(cacheKey);
            return null;
          }
        }
      }
    }
    _fileCache[cacheKey] = file;

    return file;
  }

  Future _writeFile(Map<String, dynamic> data, String path) =>
      _synchronized(path, () async {
        final serialized = json.encode(data);
        final buffer = utf8.encode(serialized);
        try {
          final file = await _getFile(path, create: true);
          if (file == null) return;
          final randomAccessFile = await file.open(mode: FileMode.append);
          try {
            await randomAccessFile.lock();
            await randomAccessFile.setPosition(0);
            await randomAccessFile.writeFrom(buffer);
            await randomAccessFile.truncate(buffer.length);
            await randomAccessFile.unlock();
          } finally {
            await randomAccessFile.close();
          }
        } on FileSystemException catch (e) {
          _log.warning('FileSystemException writing file $path: $e');
          return;
        } catch (e) {
          _log.warning('Error writing file $path: $e');
          return;
        }
        final storage = _storageCache[_collectionKey(path)];
        if (storage != null && !storage.isClosed) {
          storage.add(data);
        }
      });

  Future _deleteFile(String path) async {
    final cacheKey = _normalizeKey(path);
    final dbDir = await Localstore.instance.databaseDirectory;
    final file = File(_resolvePath(dbDir.path, path));
    if (await file.exists()) {
      try {
        await file.delete();
      } catch (e) {
        _log.finest(e);
      }
    }
    _fileCache.remove(cacheKey);
  }

  Future _deleteDirectory(String path) async {
    final cachePrefix = _normalizeKey(path);
    final dbDir = await Localstore.instance.databaseDirectory;
    final dir = Directory(_resolvePath(dbDir.path, path));
    _fileCache.removeWhere((key, _) => key.startsWith(cachePrefix));
    if (await dir.exists()) {
      try {
        await dir.delete(recursive: true);
      } catch (e) {
        _log.finest(e);
      }
    }
    _fileCache.removeWhere((key, _) => key.startsWith(cachePrefix));
  }
}

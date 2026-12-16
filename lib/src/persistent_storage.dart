import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';

import 'base_downloader.dart';
import 'database.dart';
import 'exceptions.dart';
import 'localstore/localstore.dart';
import 'models.dart';
import 'task.dart';

/// Interface for the persistent storage used to back the downloader
///
/// Defines 'store', 'retrieve', 'retrieveAll' and 'remove' methods for:
/// - [TaskRecord]s, keyed by taskId
/// - paused [Task]s, keyed by taskId
/// - [ResumeData], keyed by taskId
///
/// Each of the objects has a toJson method and can be created using
/// fromJson (use .createFromJson for [Task] objects)
///
/// Also defined methods to allow migration from one database version to another
abstract interface class PersistentStorage {
  /// Store a [TaskRecord], keyed by taskId
  Future<void> storeTaskRecord(TaskRecord record);

  /// Retrieve [TaskRecord] with [taskId], or null if not found
  Future<TaskRecord?> retrieveTaskRecord(String taskId);

  /// Retrieve all [TaskRecord]
  Future<List<TaskRecord>> retrieveAllTaskRecords();

  /// Remove [TaskRecord] with [taskId] from storage. If null, remove all
  Future<void> removeTaskRecord(String? taskId);

  /// Store a paused [task], keyed by taskId
  Future<void> storePausedTask(Task task);

  /// Retrieve paused [Task] with [taskId], or null if not found
  Future<Task?> retrievePausedTask(String taskId);

  /// Retrieve all paused [Task]
  Future<List<Task>> retrieveAllPausedTasks();

  /// Remove paused [Task] with [taskId] from storage. If null, remove all
  Future<void> removePausedTask(String? taskId);

  /// Store [ResumeData], keyed by its taskId
  Future<void> storeResumeData(ResumeData resumeData);

  /// Retrieve [ResumeData] with [taskId], or null if not found
  Future<ResumeData?> retrieveResumeData(String taskId);

  /// Retrieve all [ResumeData]
  Future<List<ResumeData>> retrieveAllResumeData();

  /// Remove [ResumeData] with [taskId] from storage. If null, remove all
  Future<void> removeResumeData(String? taskId);

  /// Name and version number for this type of persistent storage
  ///
  /// Used for database migration: this is the version represented by the code
  (String, int) get currentDatabaseVersion;

  /// Name and version number for database as stored
  ///
  /// Used for database migration, may be 'older' than the code version
  Future<(String, int)> get storedDatabaseVersion;

  /// Initialize the database - only called when the [BaseDownloader]
  /// is created with this object, which happens when the [FileDownloader]
  /// singleton is instantiated, OR as part of a migration away from this
  /// database type.
  ///
  /// Migrates the data from stored name and version to the current
  /// name and version, if needed
  /// This call runs async with the rest of the initialization
  Future<void> initialize();
}

enum _StorageCommand {
  getStoredDatabaseVersion,
  initialize,
  storeTaskRecord,
  retrieveTaskRecord,
  retrieveAllTaskRecords,
  removeTaskRecord,
  storePausedTask,
  retrievePausedTask,
  retrieveAllPausedTasks,
  removePausedTask,
  storeResumeData,
  retrieveResumeData,
  retrieveAllResumeData,
  removeResumeData,
  retrieveAll,
  clearCache,
}

/// Default implementation of [PersistentStorage] using Localstore package
///
/// Runs the actual [Localstore] based storage on a background isolate to
/// prevent jank on the main thread
class LocalStorePersistentStorage implements PersistentStorage {
  static const taskRecordsPath =
      _LocalStorePersistentStorageExecutor.taskRecordsPath;
  static const resumeDataPath =
      _LocalStorePersistentStorageExecutor.resumeDataPath;
  static const pausedTasksPath =
      _LocalStorePersistentStorageExecutor.pausedTasksPath;

  final log = Logger('LocalStorePersistentStorage');
  SendPort? _sendPort;
  Isolate? _isolate;
  ReceivePort? _responsePort;
  final _responseCompleters = <int, Completer<dynamic>>{};
  int _nextRequestId = 0;

  /// Whether the background storage isolate has completed initialization
  bool get isInitialized => _sendPort != null;

  @override
  (String, int) get currentDatabaseVersion => ('Localstore', 1);

  @override
  Future<(String, int)> get storedDatabaseVersion async {
    final result = await _sendRequest<List<dynamic>>(
      _StorageCommand.getStoredDatabaseVersion,
      [],
    );
    return (result[0] as String, result[1] as int);
  }

  Future<void>? _initializationFuture;

  @override
  Future<void> initialize() {
    if (_sendPort != null) {
      return Future.value();
    }
    _initializationFuture ??= _doInitialize();
    return _initializationFuture!;
  }

  Future<void> _doInitialize() async {
    ReceivePort? startupReceivePort;
    try {
      startupReceivePort = ReceivePort();
      _isolate = await Isolate.spawn(
        _isolateEntry,
        startupReceivePort.sendPort,
      );
      final isolateSendPort = await startupReceivePort.first as SendPort;
      startupReceivePort.close();
      startupReceivePort = null;

      // Listen for responses before running isolate initialization/migration
      final responsePort = ReceivePort();
      _responsePort = responsePort;
      isolateSendPort.send(responsePort.sendPort);
      responsePort.listen(_handleResponse);

      // Initialize the executor in the isolate (including v0 -> v1 migration)
      // BEFORE publishing _sendPort so concurrent requests wait for migration.
      final rootIsolateToken = RootIsolateToken.instance;
      await _sendOnPort(isolateSendPort, _StorageCommand.initialize, [
        rootIsolateToken,
      ]);
      _sendPort = isolateSendPort;
    } catch (e) {
      startupReceivePort?.close();
      await close();
      rethrow;
    }
  }

  /// Shuts down the background storage isolate and closes open receive ports.
  Future<void> close() async {
    _sendPort = null;
    _initializationFuture = null;
    _responsePort?.close();
    _responsePort = null;
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    if (_responseCompleters.isNotEmpty) {
      final error = StateError('LocalStorePersistentStorage closed');
      for (final completer in _responseCompleters.values) {
        if (!completer.isCompleted) {
          completer.completeError(error);
        }
      }
      _responseCompleters.clear();
    }
  }

  void _handleResponse(dynamic message) {
    if (message is List && message.length >= 2) {
      final requestId = message[0] as int;
      final response = message[1];
      final error = message.length > 2 ? message[2] : null;

      final completer = _responseCompleters.remove(requestId);
      if (completer != null) {
        if (error != null) {
          completer.completeError(error);
        } else {
          completer.complete(response);
        }
      }
    }
  }

  Future<T> _sendOnPort<T>(
    SendPort port,
    _StorageCommand method,
    List<dynamic> args,
  ) {
    final completer = Completer<T>();
    final requestId = _nextRequestId++;
    _responseCompleters[requestId] = completer;
    port.send([requestId, method, args]);
    return completer.future;
  }

  Future<T> _sendRequest<T>(_StorageCommand method, List<dynamic> args) async {
    if (_sendPort == null) {
      await initialize();
    }
    return _sendOnPort<T>(_sendPort!, method, args);
  }

  @override
  Future<void> storeTaskRecord(TaskRecord record) =>
      _sendRequest(_StorageCommand.storeTaskRecord, [record.toJson()]);

  @override
  Future<TaskRecord?> retrieveTaskRecord(String taskId) async {
    encodeStorageId(taskId);
    final result = await _sendRequest<TaskRecord?>(
      _StorageCommand.retrieveTaskRecord,
      [taskId],
    );
    return result;
  }

  @override
  Future<List<TaskRecord>> retrieveAllTaskRecords() async {
    final result = await _sendRequest<List<dynamic>>(
      _StorageCommand.retrieveAllTaskRecords,
      [],
    );
    return result.cast<TaskRecord>();
  }

  @override
  Future<void> removeTaskRecord(String? taskId) {
    if (taskId != null) {
      encodeStorageId(taskId);
    }
    return _sendRequest(_StorageCommand.removeTaskRecord, [taskId]);
  }

  @override
  Future<void> storePausedTask(Task task) =>
      _sendRequest(_StorageCommand.storePausedTask, [task.toJson()]);

  @override
  Future<Task?> retrievePausedTask(String taskId) async {
    encodeStorageId(taskId);
    final result = await _sendRequest<Task?>(
      _StorageCommand.retrievePausedTask,
      [taskId],
    );
    return result;
  }

  @override
  Future<List<Task>> retrieveAllPausedTasks() async {
    final result = await _sendRequest<List<dynamic>>(
      _StorageCommand.retrieveAllPausedTasks,
      [],
    );
    return result.cast<Task>();
  }

  @override
  Future<void> removePausedTask(String? taskId) {
    if (taskId != null) {
      encodeStorageId(taskId);
    }
    return _sendRequest(_StorageCommand.removePausedTask, [taskId]);
  }

  @override
  Future<void> storeResumeData(ResumeData resumeData) =>
      _sendRequest(_StorageCommand.storeResumeData, [resumeData.toJson()]);

  @override
  Future<ResumeData?> retrieveResumeData(String taskId) async {
    encodeStorageId(taskId);
    final result = await _sendRequest<ResumeData?>(
      _StorageCommand.retrieveResumeData,
      [taskId],
    );
    return result;
  }

  @override
  Future<List<ResumeData>> retrieveAllResumeData() async {
    final result = await _sendRequest<List<dynamic>>(
      _StorageCommand.retrieveAllResumeData,
      [],
    );
    return result.cast<ResumeData>();
  }

  @override
  Future<void> removeResumeData(String? taskId) {
    if (taskId != null) {
      encodeStorageId(taskId);
    }
    return _sendRequest(_StorageCommand.removeResumeData, [taskId]);
  }

  Future<Map<String, dynamic>> retrieveAll(String collection) async {
    _validateCollectionName(collection);
    final result = await _sendRequest<Map<String, dynamic>>(
      _StorageCommand.retrieveAll,
      [collection],
    );
    return result;
  }

  Future<void> clearCache() => _sendRequest(_StorageCommand.clearCache, []);

  @visibleForTesting
  static void testClearCache() => Localstore.instance.clearCache();

  @visibleForTesting
  static Future<void> testInitializeExecutor() async {
    final executor = _LocalStorePersistentStorageExecutor();
    await executor.initialize();
  }

  @visibleForTesting
  static Future<(String, int)> testStoredDatabaseVersion() async {
    final executor = _LocalStorePersistentStorageExecutor();
    return executor.storedDatabaseVersion;
  }

  @visibleForTesting
  static Future<void> testStoreTaskRecord(TaskRecord record) =>
      _LocalStorePersistentStorageExecutor().storeTaskRecord(record.toJson());

  @visibleForTesting
  static Future<TaskRecord?> testRetrieveTaskRecord(String taskId) =>
      _LocalStorePersistentStorageExecutor().retrieveTaskRecord(taskId);

  @visibleForTesting
  static Future<List<TaskRecord>> testRetrieveAllTaskRecords() =>
      _LocalStorePersistentStorageExecutor().retrieveAllTaskRecords();

  @visibleForTesting
  static Future<void> testRemoveTaskRecord(String? taskId) =>
      _LocalStorePersistentStorageExecutor().removeTaskRecord(taskId);

  @visibleForTesting
  static Future<Map<String, dynamic>> testRetrieveAll(String collection) =>
      _LocalStorePersistentStorageExecutor().retrieveAll(collection);
}

// Entry point for the isolate
void _isolateEntry(SendPort mainSendPort) {
  final receivePort = ReceivePort();
  mainSendPort.send(receivePort.sendPort);

  SendPort? responseSendPort;
  _LocalStorePersistentStorageExecutor? executor;

  receivePort.listen((message) async {
    if (message is SendPort) {
      responseSendPort = message;
    } else if (message is List) {
      final requestId = message[0] as int;
      final method = message[1] as _StorageCommand;
      final args = message[2] as List<dynamic>;

      try {
        dynamic result;
        if (method == _StorageCommand.initialize) {
          final token = args[0] as RootIsolateToken?;
          if (token != null) {
            BackgroundIsolateBinaryMessenger.ensureInitialized(token);
          }
          executor = _LocalStorePersistentStorageExecutor();
          await executor!.initialize();
          executor!.log.fine(
            'Initialized isolate with dbDir ${await Localstore.instance.databaseDirectory}',
          );
          result = null;
        } else {
          // All other methods require executor to be initialized
          if (executor == null) {
            throw StateError('Executor not initialized');
          }
          result = await _dispatch(executor!, method, args);
        }
        responseSendPort?.send([requestId, result]);
      } catch (e) {
        responseSendPort?.send([requestId, null, e.toString()]);
      }
    }
  });
}

Future<dynamic> _dispatch(
  _LocalStorePersistentStorageExecutor executor,
  _StorageCommand method,
  List<dynamic> args,
) => switch (method) {
  _StorageCommand.getStoredDatabaseVersion =>
    executor.storedDatabaseVersion.then((r) => [r.$1, r.$2]), // tuple to list
  _StorageCommand.storeTaskRecord => executor.storeTaskRecord(
    args[0] as Map<String, dynamic>,
  ),
  _StorageCommand.retrieveTaskRecord => executor.retrieveTaskRecord(
    args[0] as String,
  ),
  _StorageCommand.retrieveAllTaskRecords => executor.retrieveAllTaskRecords(),
  _StorageCommand.removeTaskRecord => executor.removeTaskRecord(
    args[0] as String?,
  ),
  _StorageCommand.storePausedTask => executor.storePausedTask(
    args[0] as Map<String, dynamic>,
  ),
  _StorageCommand.retrievePausedTask => executor.retrievePausedTask(
    args[0] as String,
  ),
  _StorageCommand.retrieveAllPausedTasks => executor.retrieveAllPausedTasks(),
  _StorageCommand.removePausedTask => executor.removePausedTask(
    args[0] as String?,
  ),
  _StorageCommand.storeResumeData => executor.storeResumeData(
    args[0] as Map<String, dynamic>,
  ),
  _StorageCommand.retrieveResumeData => executor.retrieveResumeData(
    args[0] as String,
  ),
  _StorageCommand.retrieveAllResumeData => executor.retrieveAllResumeData(),
  _StorageCommand.removeResumeData => executor.removeResumeData(
    args[0] as String?,
  ),
  _StorageCommand.retrieveAll => executor.retrieveAll(args[0] as String),
  _StorageCommand.clearCache => executor.clearCache(),
  _StorageCommand.initialize => throw StateError(
    'Initialize should be handled in isolate entry',
  ),
};

final _windowsReservedStorageIdRegExp = RegExp(
  r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\..*)?$',
  caseSensitive: false,
);

/// Bijectively encodes [id] into a safe single-segment filename for Localstore
/// while keeping normal alphanumeric, UUID, hyphen, and underscore IDs
/// unchanged for backward compatibility.
@visibleForTesting
String encodeStorageId(String id) {
  if (id.isEmpty) {
    throw ArgumentError.value(id, 'id', 'Storage identifier cannot be empty');
  }
  final bytes = utf8.encode(id);
  final out = <int>[];
  final encodeLeading =
      bytes.first == 0x2E || bytes.first == 0x20; // '.' or ' '
  final encodeTrailing = bytes.last == 0x2E || bytes.last == 0x20;
  final encodeReservedPrefix = _windowsReservedStorageIdRegExp.hasMatch(id);

  for (var i = 0; i < bytes.length; i++) {
    final b = bytes[i];
    final mustEncode =
        (i == 0 && (encodeLeading || encodeReservedPrefix)) ||
        (i == bytes.length - 1 && encodeTrailing) ||
        b <= 0x1F ||
        b == 0x7F ||
        switch (b) {
          0x25 || // %
          0x2F || // /
          0x5C || // \
          0x3A || // :
          0x2A || // *
          0x3F || // ?
          0x22 || // "
          0x3C || // <
          0x3E || // >
          0x7C => true, // |
          _ => false,
        };
    if (mustEncode) {
      final hex = b.toRadixString(16).toUpperCase().padLeft(2, '0');
      out
        ..add(0x25)
        ..addAll(hex.codeUnits);
    } else {
      out.add(b);
    }
  }
  return utf8.decode(out);
}

void _validateCollectionName(String collection) {
  if (!_LocalStorePersistentStorageExecutor.allowedCollections.contains(
    collection,
  )) {
    throw ArgumentError.value(
      collection,
      'collection',
      'Unknown LocalStore collection',
    );
  }
}

/// The executor that runs in the isolate and does the actual work
class _LocalStorePersistentStorageExecutor {
  final log = Logger('LocalStorePersistentStorageExecutor');
  final _db = Localstore.instance;

  static const taskRecordsPath = 'backgroundDownloaderTaskRecords';
  static const resumeDataPath = 'backgroundDownloaderResumeData';
  static const pausedTasksPath = 'backgroundDownloaderPausedTasks';
  static const metaDataCollection = 'backgroundDownloaderDatabase';
  static const allowedCollections = {
    taskRecordsPath,
    resumeDataPath,
    pausedTasksPath,
    metaDataCollection,
  };

  Future<void> storeTaskRecord(Map<String, dynamic> recordJson) async {
    final taskId = recordJson['taskId'] as String;
    await store(recordJson, taskRecordsPath, _safeId(taskId));
  }

  Future<TaskRecord?> retrieveTaskRecord(String taskId) async {
    final json = await retrieve(taskRecordsPath, _safeId(taskId));
    return _decodeSingle(json, TaskRecord.fromJson, 'TaskRecord', taskId);
  }

  Future<List<TaskRecord>> retrieveAllTaskRecords() async {
    final jsonMaps = await retrieveAll(taskRecordsPath);
    return _decodeEntries(jsonMaps, TaskRecord.fromJson, 'TaskRecord');
  }

  Future<void> removeTaskRecord(String? taskId) =>
      remove(taskRecordsPath, _safeIdOrNull(taskId));

  Future<void> storePausedTask(Map<String, dynamic> taskJson) async {
    final taskId = taskJson['taskId'] as String;
    await store(taskJson, pausedTasksPath, _safeId(taskId));
  }

  Future<Task?> retrievePausedTask(String taskId) async {
    final json = await retrieve(pausedTasksPath, _safeId(taskId));
    return _decodeSingle(json, Task.createFromJson, 'paused Task', taskId);
  }

  Future<List<Task>> retrieveAllPausedTasks() async {
    final jsonMaps = await retrieveAll(pausedTasksPath);
    return _decodeEntries(jsonMaps, Task.createFromJson, 'paused Task');
  }

  Future<void> removePausedTask(String? taskId) =>
      remove(pausedTasksPath, _safeIdOrNull(taskId));

  Future<void> storeResumeData(Map<String, dynamic> dataJson) async {
    final taskMap = dataJson['task'] as Map<String, dynamic>;
    final taskId = taskMap['taskId'] as String;
    await store(dataJson, resumeDataPath, _safeId(taskId));
  }

  Future<ResumeData?> retrieveResumeData(String taskId) async {
    final json = await retrieve(resumeDataPath, _safeId(taskId));
    return _decodeSingle(json, ResumeData.fromJson, 'ResumeData', taskId);
  }

  Future<List<ResumeData>> retrieveAllResumeData() async {
    final jsonMaps = await retrieveAll(resumeDataPath);
    return _decodeEntries(jsonMaps, ResumeData.fromJson, 'ResumeData');
  }

  T? _decodeSingle<T>(
    Map<String, dynamic>? json,
    T Function(Map<String, dynamic>) decode,
    String label,
    String identifier,
  ) {
    if (json == null) return null;
    try {
      return decode(json);
    } catch (e) {
      log.warning('Ignoring corrupt LocalStore $label ($identifier): $e');
      return null;
    }
  }

  List<T> _decodeEntries<T>(
    Map<String, dynamic> jsonMaps,
    T Function(Map<String, dynamic>) decode,
    String label,
  ) {
    final results = <T>[];
    for (final entry in jsonMaps.entries) {
      try {
        switch (entry.value) {
          case final Map<String, dynamic> map:
            results.add(decode(map));
          case final Map rawMap:
            results.add(decode(Map<String, dynamic>.from(rawMap)));
          default:
            log.warning(
              'Ignoring non-map LocalStore $label (${entry.key}): ${entry.value.runtimeType}',
            );
        }
      } catch (e) {
        log.warning('Skipping corrupt LocalStore $label (${entry.key}): $e');
      }
    }
    return results;
  }

  Future<void> removeResumeData(String? taskId) =>
      remove(resumeDataPath, _safeIdOrNull(taskId));

  /// Stores [Map<String, dynamic>] formatted [document] in [collection] keyed under [identifier]
  Future<void> store(
    Map<String, dynamic> document,
    String collection,
    String identifier,
  ) async {
    _validateCollectionName(collection);
    await _db.collection(collection).doc(identifier).set(document);
  }

  /// Returns [document] stored in [collection] under key [identifier]
  /// as a [Map<String, dynamic>], or null if not found
  Future<Map<String, dynamic>?> retrieve(String collection, String identifier) {
    _validateCollectionName(collection);
    return _db.collection(collection).doc(identifier).get();
  }

  /// Returns all documents in collection as a [Map<String, dynamic>] keyed by the
  /// document identifier, with the value a [Map<String, dynamic>] representing the document
  Future<Map<String, dynamic>> retrieveAll(String collection) async {
    _validateCollectionName(collection);
    return await _db.collection(collection).get() ?? {};
  }

  /// Removes document with [identifier] from [collection]
  ///
  /// If [identifier] is null, removes all documents in the [collection]
  Future<void> remove(String collection, [String? identifier]) async {
    _validateCollectionName(collection);
    if (identifier == null) {
      await _db.collection(collection).delete();
    } else {
      await _db.collection(collection).doc(identifier).delete();
    }
  }

  /// Returns bijectively encoded id safe for storing in the localStore
  String _safeId(String id) => encodeStorageId(id);

  /// Returns bijectively encoded id safe for storing in the localStore, or null
  /// if [id] is null
  String? _safeIdOrNull(String? id) => id == null ? null : encodeStorageId(id);

  Future<(String, int)> get storedDatabaseVersion async {
    final metaData = await _db
        .collection(metaDataCollection)
        .doc('metaData')
        .get();
    return ('Localstore', (metaData?['version'] as num?)?.toInt() ?? 0);
  }

  (String, int) get currentDatabaseVersion => ('Localstore', 1);

  Future<void> initialize() async {
    final (currentName, currentVersion) = currentDatabaseVersion;
    final (storedName, storedVersion) = await storedDatabaseVersion;
    if (storedName != currentName) {
      log.warning('Cannot migrate from database name $storedName');
      return;
    }
    if (storedVersion == currentVersion) {
      return;
    }
    log.fine(
      'Migrating $currentName database from version $storedVersion to $currentVersion',
    );
    switch (storedVersion) {
      case 0:
        // move files from docDir to supportDir
        try {
          final docDir = await getApplicationDocumentsDirectory();
          final supportDir = await getApplicationSupportDirectory();
          await Future.wait(
            [resumeDataPath, pausedTasksPath, taskRecordsPath].map((
              path,
            ) async {
              try {
                final fromPath = join(docDir.path, path);
                if (await Directory(fromPath).exists()) {
                  log.finest('Moving $path to support directory');
                  final toPath = join(supportDir.path, path);
                  await Directory(toPath).create(recursive: true);
                  final entities = await Directory(fromPath).list().toList();
                  await Future.wait(
                    entities.whereType<File>().map(
                      (file) => file.copy(join(toPath, basename(file.path))),
                    ),
                  );
                  await Directory(fromPath).delete(recursive: true);
                }
              } catch (e) {
                log.fine('Error migrating database for path $path: $e');
              }
            }),
          );
        } catch (e) {
          log.fine('Skipping database migration from documents directory: $e');
        }

      default:
        log.warning('Illegal starting version: $storedVersion');
    }
    await _db.collection(metaDataCollection).doc('metaData').set({
      'version': currentVersion,
    });
  }

  Future<void> clearCache() async {
    Localstore.instance.clearCache();
  }
}

/// Returns the default [PersistentStorage] for the current platform:
/// [NativePersistentStorage] on Android and iOS (backed by native SQLite
/// `TaskStore.task_records`), and [LocalStorePersistentStorage] on Desktop/Web.
PersistentStorage defaultPersistentStorage() => switch (defaultTargetPlatform) {
  .android || .iOS when !kIsWeb => NativePersistentStorage(),
  _ => LocalStorePersistentStorage(),
};

/// Native SQLite-backed [PersistentStorage] for Android and iOS.
///
/// Stores and queries [TaskRecord] entries directly via the plugin's native
/// SQLite `TaskStore.task_records` table over [MethodChannel], avoiding a
/// duplicate Dart storage isolate and per-file JSON I/O on mobile while
/// keeping [Database] pure Dart.
class NativePersistentStorage() implements PersistentStorage {
  static const _methodChannel = MethodChannel(
    'com.bbflight.background_downloader',
  );
  static final _inMigrationZoneKey = Object();

  final log = Logger('NativePersistentStorage');
  bool _initialized = false;
  Future<void>? _initializationFuture;

  Future<void> _ensureInitialized() async {
    if (_initialized || Zone.current[_inMigrationZoneKey] == true) {
      return;
    }
    await initialize();
  }

  @override
  (String, int) get currentDatabaseVersion => ('NativeSqlite', 1);

  @override
  Future<(String, int)> get storedDatabaseVersion async {
    final result = await _methodChannel.invokeMethod<List<dynamic>>(
      'taskRecordVersion',
    );
    if (result != null &&
        result.length >= 2 &&
        result[0] is String &&
        result[1] is num) {
      return (result[0] as String, (result[1] as num).toInt());
    }
    return currentDatabaseVersion;
  }

  @override
  Future<void> initialize() {
    if (_initialized) {
      return Future.value();
    }
    return _initializationFuture ??= _doInitialize();
  }

  Future<void> _doInitialize() async {
    try {
      WidgetsFlutterBinding.ensureInitialized();
      List<dynamic>? versionInfo;
      try {
        versionInfo = await _methodChannel.invokeMethod<List<dynamic>>(
          'taskRecordVersion',
        );
      } on MissingPluginException {
        _initialized = true;
        return;
      }
      final alreadyMigrated =
          versionInfo == null ||
          versionInfo.length < 3 ||
          versionInfo[2] != false;
      if (!alreadyMigrated) {
        var migrationSucceeded = true;
        if (await _hasLegacyLocalStoreFiles()) {
          try {
            await runZoned(
              () => BasePersistentStorageMigrator().migrateFromLocalStore(this),
              zoneValues: {_inMigrationZoneKey: true},
            );
          } catch (e, st) {
            migrationSucceeded = false;
            log.warning(
              'Legacy LocalStore migration failed; keeping legacy files intact for retry: $e\n$st',
            );
          }
        }
        if (migrationSucceeded) {
          await _methodChannel.invokeMethod<bool>(
            'taskRecordSetMigrated',
            true,
          );
        }
      }
      _initialized = true;
    } finally {
      if (!_initialized) {
        _initializationFuture = null;
      }
    }
  }

  /// Checks whether any legacy LocalStore directories exist on disk without
  /// spawning the background LocalStore isolate.
  Future<bool> _hasLegacyLocalStoreFiles() async {
    final relativeDirs = [
      _LocalStorePersistentStorageExecutor.taskRecordsPath,
      _LocalStorePersistentStorageExecutor.metaDataCollection,
      _LocalStorePersistentStorageExecutor.resumeDataPath,
      _LocalStorePersistentStorageExecutor.pausedTasksPath,
    ];
    for (final getDir in [
      getApplicationSupportDirectory,
      getApplicationDocumentsDirectory,
    ]) {
      try {
        final baseDir = await getDir();
        for (final rel in relativeDirs) {
          final dir = Directory(join(baseDir.path, rel));
          if (await dir.exists() &&
              await dir.list().any(
                (entity) => !basename(entity.path).startsWith('.'),
              )) {
            return true;
          }
        }
      } catch (_) {
        // Ignore MissingPlatformDirectoryException / MissingPluginException / IO errors
      }
    }
    return false;
  }

  @visibleForTesting
  Future<void> resetMigrationFlagForTesting() async {
    _initialized = false;
    _initializationFuture = null;
    await _methodChannel.invokeMethod<bool>('taskRecordSetMigrated', false);
  }

  TaskRecord? _decodeRecordJson(String jsonString) {
    try {
      final decoded = jsonDecode(jsonString);
      if (decoded is Map<String, dynamic>) {
        return TaskRecord.fromJson(decoded);
      }
      if (decoded is Map) {
        return TaskRecord.fromJson(Map<String, dynamic>.from(decoded));
      }
    } catch (e) {
      log.warning('Could not decode native TaskRecord JSON: $e');
    }
    return null;
  }

  @override
  Future<void> storeTaskRecord(TaskRecord record) async {
    await _ensureInitialized();
    final ok = await _methodChannel.invokeMethod<bool>('taskRecordStore', [
      record.taskId,
      record.group,
      record.status.index,
      record.progress,
      record.expectedFileSize,
      record.task.creationTime.millisecondsSinceEpoch,
      jsonEncode(record.toJson()),
    ]);
    if (ok == false) {
      throw StateError('Native taskRecordStore failed for ${record.taskId}');
    }
  }

  @override
  Future<TaskRecord?> retrieveTaskRecord(String taskId) async {
    await _ensureInitialized();
    final jsonString = await _methodChannel.invokeMethod<String?>(
      'taskRecordGet',
      taskId,
    );
    if (jsonString == null || jsonString.isEmpty) {
      return null;
    }
    return _decodeRecordJson(jsonString);
  }

  @override
  Future<List<TaskRecord>> retrieveAllTaskRecords() => retrieveTaskRecords();

  /// Retrieves [TaskRecord]s filtered optionally by [group] and/or [status]
  /// directly via native SQLite query.
  Future<List<TaskRecord>> retrieveTaskRecords({
    String? group,
    TaskStatus? status,
  }) async {
    await _ensureInitialized();
    final rawList = await _methodChannel.invokeMethod<List<dynamic>?>(
      'taskRecordGetAll',
      [group, status?.index],
    );
    if (rawList == null || rawList.isEmpty) {
      return [];
    }
    return [
      for (final raw in rawList)
        if (raw is String) ?_decodeRecordJson(raw),
    ];
  }

  @override
  Future<void> removeTaskRecord(String? taskId) =>
      removeTaskRecords(taskId: taskId);

  /// Removes records matching [taskId], [taskIds], or [group] (all if omitted)
  /// directly in native SQLite.
  Future<void> removeTaskRecords({
    String? taskId,
    String? group,
    List<String>? taskIds,
  }) async {
    await _ensureInitialized();
    final ok = await _methodChannel.invokeMethod<bool>('taskRecordDelete', [
      taskId,
      group,
      taskIds,
    ]);
    if (ok == false) {
      throw StateError('Native taskRecordDelete failed');
    }
  }

  @override
  Future<void> storePausedTask(Task task) async {}

  @override
  Future<Task?> retrievePausedTask(String taskId) async {
    for (final task in await retrieveAllPausedTasks()) {
      if (task.taskId == taskId) {
        return task;
      }
    }
    return null;
  }

  @override
  Future<List<Task>> retrieveAllPausedTasks() async {
    final rawList = await _methodChannel.invokeMethod<List<dynamic>?>(
      'pausedTasks',
    );
    if (rawList == null || rawList.isEmpty) {
      return [];
    }
    final tasks = <Task>[];
    for (final raw in rawList) {
      if (raw is String) {
        try {
          tasks.add(Task.createFromJsonString(raw));
        } catch (e) {
          log.warning('Could not decode native paused task: $e');
        }
      }
    }
    return tasks;
  }

  @override
  Future<void> removePausedTask(String? taskId) async {}

  @override
  Future<void> storeResumeData(ResumeData resumeData) async {
    await _methodChannel.invokeMethod<bool>(
      'setResumeData',
      jsonEncode(resumeData.toJson()),
    );
  }

  @override
  Future<ResumeData?> retrieveResumeData(String taskId) async {
    final raw = await _methodChannel.invokeMethod<String?>(
      'getResumeData',
      taskId,
    );
    if (raw == null || raw.isEmpty) {
      return null;
    }
    return ResumeData.fromJsonString(raw);
  }

  @override
  Future<List<ResumeData>> retrieveAllResumeData() async => [];

  @override
  Future<void> removeResumeData(String? taskId) async {
    await _methodChannel.invokeMethod<void>('removeResumeData', taskId);
  }
}

/// Interface to migrate from one persistent storage to another
abstract interface class PersistentStorageMigrator {
  /// Migrate data from one of the [migrationOptions] to the [toStorage]
  ///
  /// If migration took place, returns the name of the migration option,
  /// otherwise returns null
  Future<String?> migrate(
    List<String> migrationOptions,
    PersistentStorage toStorage,
  );
}

/// Migrates from [LocalStorePersistentStorage] to another [PersistentStorage].
///
/// [BasePersistentStorageMigrator] only migrates from:
/// * local_store (the default implementation of the database in
///   background_downloader).
///
/// To add other migrations, extend this class and inject it in the
/// [PersistentStorage] class that you want to migrate to.
///
/// See package background_downloader_sql for an implementation
/// that migrates to a SQLite based [PersistentStorage], including
/// migration from Flutter Downloader
class BasePersistentStorageMigrator() implements PersistentStorageMigrator {
  final log = Logger('PersistentStorageMigrator');

  /// Migrate data from one of the [migrationOptions] to the [toStorage]
  ///
  /// If migration took place, returns the name of the migration option,
  /// otherwise returns null
  ///
  /// This is the public interface to use in other [PersistentStorage]
  /// solutions.
  @override
  Future<String?> migrate(
    List<String> migrationOptions,
    PersistentStorage toStorage,
  ) async {
    for (final persistentStorageName in migrationOptions) {
      try {
        if (await migrateFrom(persistentStorageName, toStorage)) {
          return persistentStorageName;
        }
      } on Exception catch (e, stacktrace) {
        log.warning(
          'Error attempting to migrate from $persistentStorageName: $e\n$stacktrace',
        );
      }
    }
    return null; // no migration
  }

  /// Attempt to migrate data from [persistentStorageName] to [toStorage]
  ///
  /// Returns true if the migration was successfully executed, false if it
  /// was not a viable migration
  ///
  /// If extending the class, add your mapping from a migration option String
  /// to a _migrateFrom... method that does your migration.
  Future<bool> migrateFrom(
    String persistentStorageName,
    PersistentStorage toStorage,
  ) => switch (persistentStorageName.toLowerCase().replaceAll('_', '')) {
    'localstore' => migrateFromLocalStore(toStorage),
    'nativesqlite' => migrateFromNativeSqlite(toStorage),
    _ => Future.value(false),
  };

  /// Migrate from a persistent storage to our database
  ///
  /// Returns true if this migration took place
  ///
  /// This is a generic migrator that copies from one storage to another, and
  /// is used by the _migrateFrom... methods
  Future<bool> migrateFromPersistentStorage(
    PersistentStorage fromStorage,
    PersistentStorage toStorage,
  ) async {
    await fromStorage.initialize();
    if (toStorage is NativePersistentStorage) {
      final taskRecords = await fromStorage.retrieveAllTaskRecords();
      if (taskRecords.isEmpty) {
        return false;
      }
      final upgradedRecords = taskRecords
          .map(
            (record) => switch (record.status) {
              .enqueued || .running || .waitingToRetry || .paused => TaskRecord(
                record.task,
                .failed,
                progressFailed,
                record.expectedFileSize,
                TaskException('Task failed due to storage upgrade'),
              ),
              _ => record,
            },
          )
          .toList(growable: false);
      await Future.wait(upgradedRecords.map(toStorage.storeTaskRecord));
      return true;
    }

    bool migratedSomething = false;
    final pausedTasks = await fromStorage.retrieveAllPausedTasks();
    if (pausedTasks.isNotEmpty) {
      await Future.wait(pausedTasks.map((e) => toStorage.storePausedTask(e)));
      migratedSomething = true;
    }
    final resumeData = await fromStorage.retrieveAllResumeData();
    if (resumeData.isNotEmpty) {
      await Future.wait(resumeData.map((e) => toStorage.storeResumeData(e)));
      migratedSomething = true;
    }
    final taskRecords = await fromStorage.retrieveAllTaskRecords();
    if (taskRecords.isNotEmpty) {
      await Future.wait(taskRecords.map((e) => toStorage.storeTaskRecord(e)));
      migratedSomething = true;
    }
    return migratedSomething;
  }

  /// Attempt to migrate from [LocalStorePersistentStorage]
  ///
  /// Return true if successful. Successful migration removes the original
  /// data
  ///
  /// If extending this class, add a method like this that does the
  /// migration by:
  /// 1. Setting up the [PersistentStorage] object you want to migrate from
  /// 2. Call [migrateFromPersistentStorage] to do the transfer from that
  ///    object to the new object, passed as [toStorage]
  /// 3. Remove all traces of the [PersistentStorage] object you want to migrate
  ///    from
  Future<bool> migrateFromLocalStore(PersistentStorage toStorage) async {
    final useInProcess =
        RootIsolateToken.instance == null ||
        (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST'));
    final localStore = useInProcess
        ? _InProcessLocalStorePersistentStorage()
        : LocalStorePersistentStorage();
    try {
      final migrated = await migrateFromPersistentStorage(
        localStore,
        toStorage,
      );
      if (migrated || toStorage is NativePersistentStorage) {
        // Delete all legacy LocalStore paths only after migration succeeded cleanly
        for (final getDir in [
          getApplicationSupportDirectory,
          getApplicationDocumentsDirectory,
        ]) {
          try {
            final baseDir = await getDir();
            await Future.wait(
              [
                _LocalStorePersistentStorageExecutor.resumeDataPath,
                _LocalStorePersistentStorageExecutor.pausedTasksPath,
                _LocalStorePersistentStorageExecutor.taskRecordsPath,
                _LocalStorePersistentStorageExecutor.metaDataCollection,
              ].map((collectionPath) async {
                try {
                  final path = join(baseDir.path, collectionPath);
                  if (await Directory(path).exists()) {
                    log.finest('Removing directory $path for LocalStore');
                    await Directory(path).delete(recursive: true);
                  }
                } catch (e) {
                  log.fine(
                    'Error deleting collection path $collectionPath: $e',
                  );
                }
              }),
            );
          } catch (e) {
            log.fine('Skipping LocalStore directory cleanup: $e');
          }
        }
        if (migrated) {
          return true; // we migrated a database
        }
      }
      if (!kIsWeb &&
          (defaultTargetPlatform == .android ||
              defaultTargetPlatform == .iOS) &&
          toStorage is! NativePersistentStorage) {
        return await migrateFromNativeSqlite(toStorage);
      }
      return false; // we did not migrate a database
    } finally {
      if (localStore case final LocalStorePersistentStorage isolateStore) {
        await isolateStore.close();
      }
    }
  }

  /// Migrate task records from [NativePersistentStorage] into [toStorage],
  /// removing the records from [NativePersistentStorage] afterwards.
  Future<bool> migrateFromNativeSqlite(PersistentStorage toStorage) async {
    final nativeStorage = NativePersistentStorage();
    await nativeStorage.initialize();
    final taskRecords = await nativeStorage.retrieveAllTaskRecords();
    if (taskRecords.isEmpty) {
      return false;
    }
    await Future.wait(taskRecords.map(toStorage.storeTaskRecord));
    await nativeStorage.removeTaskRecord(null);
    return true;
  }
}

/// In-process wrapper around [_LocalStorePersistentStorageExecutor] used only
/// when `RootIsolateToken.instance == null` (headless unit tests), where a
/// spawned worker isolate cannot reach root-isolate `MethodChannel` mocks.
final class _InProcessLocalStorePersistentStorage()
    implements PersistentStorage {
  final _executor = _LocalStorePersistentStorageExecutor();

  @override
  (String, int) get currentDatabaseVersion => ('Localstore', 1);

  @override
  Future<(String, int)> get storedDatabaseVersion =>
      _executor.storedDatabaseVersion;

  @override
  Future<void> initialize() => _executor.initialize();

  @override
  Future<void> storeTaskRecord(TaskRecord record) =>
      _executor.storeTaskRecord(record.toJson());

  @override
  Future<TaskRecord?> retrieveTaskRecord(String taskId) =>
      _executor.retrieveTaskRecord(taskId);

  @override
  Future<List<TaskRecord>> retrieveAllTaskRecords() =>
      _executor.retrieveAllTaskRecords();

  @override
  Future<void> removeTaskRecord(String? taskId) =>
      _executor.removeTaskRecord(taskId);

  @override
  Future<void> storePausedTask(Task task) =>
      _executor.storePausedTask(task.toJson());

  @override
  Future<Task?> retrievePausedTask(String taskId) =>
      _executor.retrievePausedTask(taskId);

  @override
  Future<List<Task>> retrieveAllPausedTasks() =>
      _executor.retrieveAllPausedTasks();

  @override
  Future<void> removePausedTask(String? taskId) =>
      _executor.removePausedTask(taskId);

  @override
  Future<void> storeResumeData(ResumeData resumeData) =>
      _executor.storeResumeData(resumeData.toJson());

  @override
  Future<ResumeData?> retrieveResumeData(String taskId) =>
      _executor.retrieveResumeData(taskId);

  @override
  Future<List<ResumeData>> retrieveAllResumeData() =>
      _executor.retrieveAllResumeData();

  @override
  Future<void> removeResumeData(String? taskId) =>
      _executor.removeResumeData(taskId);
}

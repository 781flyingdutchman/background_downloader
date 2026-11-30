part of 'localstore.dart';

/// The entry point for accessing a [Localstore].
///
/// You can get an instance by calling [Localstore.instance], for example:
///
/// ```dart
/// final db = Localstore.instance;
/// ```
final class Localstore._() implements LocalstoreImpl {
  final _databaseDirectory = getApplicationSupportDirectory();
  final _delegate = DocumentRef._('');
  static final Localstore _localstore = Localstore._();

  /// Returns an instance using the default [Localstore].
  static Localstore get instance => _localstore;

  Future<Directory> get databaseDirectory => _databaseDirectory;

  /// Clears the cache - needed only if filesystem has been manipulated directly
  void clearCache() {
    Utils.instance.clearCache();
    DocumentRef._clearCache();
    CollectionRef._clearCache();
  }

  @override
  CollectionRef collection(String path) => CollectionRef(path, null, _delegate);
}

/// Opt-in TUS (tus 1.0.0) resumable upload support built on top of `LogicalTask`.
///
/// Import this library explicitly (`import 'package:background_downloader/tus.dart';`)
/// and call [registerTusLogicalTaskHandler] during app startup to enable
/// resumable chunked uploads via [TusUploadTask].
///
/// Unused applications that only import
/// `package:background_downloader/background_downloader.dart` pay zero
/// code-size cost via Dart tree-shaking.
library;

export 'src/tus/tus_logical_task.dart';

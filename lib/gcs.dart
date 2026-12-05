/// Opt-in Google Cloud Storage (GCS) resumable upload support built on top
/// of `LogicalTask`.
///
/// Import this library explicitly (`import 'package:background_downloader/gcs.dart';`)
/// and call [registerGcsLogicalTaskHandler] during app startup to enable
/// resumable chunked uploads via [GcsUploadTask] (including pure-Dart handling
/// of GCS `308 Resume Incomplete` responses).
///
/// Unused applications that only import
/// `package:background_downloader/background_downloader.dart` pay zero
/// code-size cost via Dart tree-shaking.
library;

export 'src/gcs/gcs_logical_task.dart';

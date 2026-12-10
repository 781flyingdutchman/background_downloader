/// Opt-in AWS S3 (and S3-compatible) multipart upload support built on top of
/// `LogicalTask`.
///
/// Import this library explicitly (`import 'package:background_downloader/s3.dart';`)
/// and call [registerS3LogicalTaskHandler] during app startup to enable
/// concurrent multipart uploads via [S3MultipartUploadTask].
///
/// Unused applications that only import
/// `package:background_downloader/background_downloader.dart` pay zero
/// code-size cost via Dart tree-shaking.
library;

export 'src/s3/s3_logical_task.dart';

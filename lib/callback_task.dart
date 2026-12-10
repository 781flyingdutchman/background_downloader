/// Opt-in scheduled/background Dart callback support built on top of
/// `LogicalTask`.
///
/// Import this library explicitly
/// (`import 'package:background_downloader/callback_task.dart';`) and call
/// [registerCallbackLogicalTaskHandler] during app startup to execute
/// top-level or static Dart callbacks on demand or at a scheduled
/// [TaskOptions.earliestStartTime] via [CallbackTask].
///
/// Unused applications that only import
/// `package:background_downloader/background_downloader.dart` pay zero
/// code-size cost via Dart tree-shaking.
library;

export 'src/callback_task/callback_logical_task.dart';

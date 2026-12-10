/// Opt-in MPEG-DASH (`.mpd`) support built on top of `LogicalTask`.
///
/// Import this library explicitly (`import 'package:background_downloader/dash.dart';`)
/// and call [registerDashLogicalTaskHandler] during app startup to enable
/// downloading `.mpd` manifests and segments via [DashDownloadTask].
///
/// Unused applications that only import
/// `package:background_downloader/background_downloader.dart` pay zero
/// code-size cost via Dart tree-shaking.
library;

export 'src/dash/dash_logical_task.dart';
export 'src/dash/mpd_parser.dart';

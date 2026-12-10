/// Opt-in HLS (`.m3u8`) support built on top of `LogicalTask`.
///
/// Import this library explicitly (`import 'package:background_downloader/hls.dart';`)
/// and call [registerHlsLogicalTaskHandler] during app startup to enable
/// downloading `.m3u8` master/media playlists via [HlsDownloadTask].
///
/// Unused applications that only import
/// `package:background_downloader/background_downloader.dart` pay zero
/// code-size cost via Dart tree-shaking.
library;

export 'src/hls/hls_logical_task.dart';
export 'src/hls/m3u8_parser.dart';

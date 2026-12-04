import 'package:material_ui/material_ui.dart';

import '../task.dart';
import '../transfer.dart';
import 'transfer_button.dart';
import 'transfer_progress_bar.dart';

/// A plug-and-play [ListTile] displaying a [Transfer] with
/// filename, progress bar, transfer speed, and action controls.
class const TransferListTile({
  super.key,

  /// The [Transfer] to display and interact with.
  required final Transfer transfer,

  /// Optional custom leading widget. If null, a circular icon based on task type is rendered.
  final Widget? leading,

  /// Optional custom trailing widget. If null, a [TransferButton] is rendered.
  final Widget? trailing,

  /// Optional callback invoked when the tile is tapped.
  final VoidCallback? onTap,

  /// Optional padding around the [ListTile]'s contents.
  final EdgeInsetsGeometry? contentPadding,

  /// Whether to show live network speed in the progress subtitle. Defaults to `true`.
  final bool showSpeed = true,

  /// Whether to show percentage text in the progress subtitle. Defaults to `true`.
  final bool showPercentage = true,

  /// Whether to show a retry button on failed, not-found, or canceled transfers
  /// when using the default [TransferButton]. Defaults to `true`.
  final bool showRetryButton = true,
}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final title = transfer.task.displayName.isNotEmpty
        ? transfer.task.displayName
        : transfer.task.filename;

    return ListTile(
      leading: leading ?? _defaultLeading(context),
      title: Text(
        title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontWeight: FontWeight.w600),
      ),
      subtitle: Padding(
        padding: const EdgeInsets.only(top: 6.0),
        child: TransferProgressBar(
          transfer: transfer,
          showSpeed: showSpeed,
          showPercentage: showPercentage,
        ),
      ),
      trailing:
          trailing ??
          TransferButton(transfer: transfer, showRetryButton: showRetryButton),
      contentPadding: contentPadding,
      onTap: onTap,
    );
  }

  Widget _defaultLeading(BuildContext context) {
    final theme = Theme.of(context);
    final isUpload = transfer.task is UploadTask;

    return CircleAvatar(
      backgroundColor: theme.colorScheme.primaryContainer,
      foregroundColor: theme.colorScheme.onPrimaryContainer,
      child: Icon(isUpload ? Icons.upload_file : Icons.download, size: 20),
    );
  }
}

/// Alias for [TransferListTile] for backward compatibility
typedef FileTransferListTile = TransferListTile;

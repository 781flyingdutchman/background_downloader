import 'package:material_ui/material_ui.dart';

import '../models.dart';
import '../task.dart';
import '../transfer.dart';

/// An adaptive action button for a [Transfer].
///
/// Dynamically toggles between Pause, Resume, Retry, and Complete actions
/// based on the transfer's current [TaskStatus].
class const TransferButton({
  super.key,

  /// The [Transfer] to control.
  required final Transfer transfer,

  /// Icon size in logical pixels (defaults to `24.0`).
  final double iconSize = 24.0,

  /// Padding around the icon button (and completed status icon).
  final EdgeInsetsGeometry padding = const EdgeInsets.all(4.0),

  /// Color override for the icon.
  final Color? color,

  /// Optional callback invoked when the user cancels the transfer.
  ///
  /// If omitted, defaults to calling [Transfer.cancel].
  final VoidCallback? onCancel,

  /// Whether to show a retry button when the transfer is in [TaskStatus.failed],
  /// [TaskStatus.notFound], or [TaskStatus.canceled]. Defaults to `true` for
  /// backward compatibility.
  final bool showRetryButton = true,
}) extends StatelessWidget {
  static const _buttonStyle = ButtonStyle(
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    minimumSize: WidgetStatePropertyAll(Size.zero),
  );
  static const _buttonConstraints = BoxConstraints();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return ValueListenableBuilder<TaskStatus>(
      valueListenable: transfer.statusNotifier,
      builder: (context, status, _) {
        final canPause =
            (transfer.task is DownloadTask || transfer.task is LogicalTask) &&
            transfer.task.allowPause;
        return switch (status) {
          .running || .enqueued =>
            canPause
                ? IconButton(
                    icon: Icon(Icons.pause_circle_outline, size: iconSize),
                    color: color ?? theme.colorScheme.primary,
                    padding: padding,
                    constraints: _buttonConstraints,
                    style: _buttonStyle,
                    tooltip: 'Pause',
                    onPressed: () => transfer.pause(),
                  )
                : IconButton(
                    icon: Icon(Icons.cancel_outlined, size: iconSize),
                    color: color ?? theme.colorScheme.error,
                    padding: padding,
                    constraints: _buttonConstraints,
                    style: _buttonStyle,
                    tooltip: 'Cancel',
                    onPressed: onCancel ?? () => transfer.cancel(),
                  ),
          .paused || .waitingToRetry => IconButton(
            icon: Icon(Icons.play_circle_outline, size: iconSize),
            color: color ?? Colors.orange,
            padding: padding,
            constraints: _buttonConstraints,
            style: _buttonStyle,
            tooltip: 'Resume',
            onPressed: () => transfer.resume(),
          ),
          .failed || .notFound || .canceled =>
            showRetryButton
                ? IconButton(
                    icon: Icon(Icons.refresh, size: iconSize),
                    color:
                        color ??
                        (status == TaskStatus.canceled
                            ? theme.colorScheme.outline
                            : theme.colorScheme.error),
                    padding: padding,
                    constraints: _buttonConstraints,
                    style: _buttonStyle,
                    tooltip: 'Retry',
                    onPressed: () => transfer.resume(),
                  )
                : Padding(
                    padding: padding,
                    child: SizedBox.square(dimension: iconSize),
                  ),
          .complete => Padding(
            padding: padding,
            child: Icon(
              Icons.check_circle,
              size: iconSize,
              color: color ?? Colors.green,
            ),
          ),
        };
      },
    );
  }
}

/// Alias for [TransferButton] for backward compatibility
typedef FileTransferButton = TransferButton;

import 'package:material_ui/material_ui.dart';

import '../models.dart';
import '../transfer.dart';

/// A reactive progress bar widget bound to a [Transfer].
///
/// Automatically updates progress, percentage, transfer speed, and status
/// without requiring parent widget rebuilds.
class const TransferProgressBar({
  super.key,

  /// The [Transfer] to observe.
  required final Transfer transfer,

  /// Whether to display percentage text (e.g. `'45%'`). Defaults to `true`.
  final bool showPercentage = true,

  /// Whether to display the text status badge (e.g. `'Transferring'`, `'Waiting for Wi-Fi'`). Defaults to `true`.
  final bool showStatusText = true,

  /// Whether to display live network transfer speed (e.g. `'1.2 MB/s'`). Defaults to `true`.
  final bool showSpeed = true,

  /// Custom color override for the progress bar. If null, a color based on [TaskStatus] is used.
  final Color? progressColor,

  /// Background color of the progress bar track.
  final Color? backgroundColor,

  /// Custom [TextStyle] for the status, speed, and percentage labels.
  final TextStyle? textStyle,

  /// Height of the progress bar in logical pixels. Defaults to `6.0`.
  final double height = 6.0,
}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final effectiveTextStyle =
        textStyle ?? theme.textTheme.bodySmall ?? const TextStyle(fontSize: 12);

    return ValueListenableBuilder<TaskStatus>(
      valueListenable: transfer.statusNotifier,
      builder: (context, status, _) =>
          ValueListenableBuilder<TransferHoldReason>(
            valueListenable: transfer.holdReasonNotifier,
            builder: (context, holdReason, _) => ValueListenableBuilder<double?>(
              valueListenable: transfer.progressNotifier,
              builder: (context, progress, _) => ValueListenableBuilder<double>(
                valueListenable: transfer.networkSpeedNotifier,
                builder: (context, speed, _) {
                  final effectiveColor = _colorForStatus(
                    status,
                    holdReason,
                    theme,
                  );
                  final speedText =
                      showSpeed && speed > 0 && status == TaskStatus.running
                      ? _formatSpeed(speed)
                      : null;
                  final percentageText = showPercentage
                      ? switch (status) {
                          .complete => '100%',
                          .canceled => null,
                          _ =>
                            progress != null && progress >= 0.0
                                ? '${(progress * 100).toStringAsFixed(0)}%'
                                : null,
                        }
                      : null;
                  final indicatorValue = switch (status) {
                    .complete => 1.0,
                    .canceled => 0.0,
                    .failed || .notFound || .paused =>
                      progress != null && progress >= 0.0 ? progress : 0.0,
                    .enqueued || .running || .waitingToRetry =>
                      progress != null && progress >= 0.0 ? progress : null,
                  };
                  final hasMetrics =
                      speedText != null || percentageText != null;

                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(height / 2),
                        child: SizedBox(
                          height: height,
                          child: LinearProgressIndicator(
                            value: indicatorValue,
                            color: effectiveColor,
                            backgroundColor:
                                backgroundColor ??
                                theme.colorScheme.surfaceContainerHighest,
                          ),
                        ),
                      ),
                      if (showStatusText || hasMetrics) ...[
                        const SizedBox(height: 4),
                        LayoutBuilder(
                          builder: (context, constraints) {
                            final statusWidget = showStatusText
                                ? Text(
                                    _statusLabel(status, holdReason),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: effectiveTextStyle.copyWith(
                                      color: effectiveColor,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  )
                                : null;
                            final metrics = hasMetrics
                                ? Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (speedText != null)
                                        Text(
                                          speedText,
                                          maxLines: 1,
                                          style: effectiveTextStyle.copyWith(
                                            color: theme
                                                .colorScheme
                                                .onSurfaceVariant,
                                          ),
                                        ),
                                      if (speedText != null &&
                                          percentageText != null)
                                        const SizedBox(width: 6),
                                      if (percentageText != null)
                                        Text(
                                          percentageText,
                                          maxLines: 1,
                                          style: effectiveTextStyle.copyWith(
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                    ],
                                  )
                                : null;
                            final bounded = constraints.hasBoundedWidth;

                            return Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                if (statusWidget != null)
                                  if (bounded)
                                    Expanded(child: statusWidget)
                                  else
                                    statusWidget,
                                if (statusWidget != null && metrics != null)
                                  const SizedBox(width: 6),
                                if (metrics != null)
                                  ConstrainedBox(
                                    constraints: BoxConstraints(
                                      maxWidth: statusWidget != null && bounded
                                          ? (constraints.maxWidth - 6).clamp(
                                                  0.0,
                                                  double.infinity,
                                                ) *
                                                0.65
                                          : constraints.maxWidth,
                                    ),
                                    child: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      alignment: AlignmentDirectional.centerEnd,
                                      child: metrics,
                                    ),
                                  ),
                              ],
                            );
                          },
                        ),
                      ],
                    ],
                  );
                },
              ),
            ),
          ),
    );
  }

  Color _colorForStatus(
    TaskStatus status,
    TransferHoldReason holdReason,
    ThemeData theme,
  ) {
    if (progressColor != null) return progressColor!;
    if (holdReason != TransferHoldReason.none) {
      return Colors.orange;
    }
    return switch (status) {
      .complete => Colors.green,
      .failed || .notFound => theme.colorScheme.error,
      .paused || .waitingToRetry => Colors.orange,
      .running || .enqueued => theme.colorScheme.primary,
      .canceled => theme.colorScheme.outline,
    };
  }

  String _statusLabel(TaskStatus status, TransferHoldReason holdReason) =>
      switch (holdReason) {
        .waitingForWiFi => 'Waiting for Wi-Fi',
        .offline => 'Waiting for network',
        .none => switch (status) {
          .enqueued => 'Enqueued',
          .running => 'Transferring',
          .complete => 'Complete',
          .paused => 'Paused',
          .waitingToRetry => 'Waiting to retry',
          .failed => 'Failed',
          .notFound => 'Not found',
          .canceled => 'Canceled',
        },
      };

  String _formatSpeed(double mbPerSec) => switch (mbPerSec) {
    <= 0 => '',
    >= 1.0 => '${mbPerSec.toStringAsFixed(1)} MB/s',
    _ => '${(mbPerSec * 1000).round()} kB/s',
  };
}

/// Alias for [TransferProgressBar] for backward compatibility
typedef FileTransferProgressBar = TransferProgressBar;

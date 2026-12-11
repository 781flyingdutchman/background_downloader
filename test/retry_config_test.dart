import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/src/base_downloader.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('RetryConfig', () {
    test('defaults and JSON round-trip', () {
      const config = RetryConfig();
      expect(config.resetRetriesOnProgress, isTrue);
      expect(config.minProgressBytes, 1 << 20);
      expect(config.maxTotalRetries, 25);
      expect(config.firstRetryDelay, const Duration(seconds: 2));
      expect(config.maxRetryDelay, const Duration(seconds: 512));
      expect(config.jitter, 0.0);

      // Default values are omitted from JSON
      expect(config.toJson(), isEmpty);
      expect(RetryConfig.fromJson(const {}), equals(config));
    });

    test('custom values JSON round-trip', () {
      const config = RetryConfig(
        resetRetriesOnProgress: false,
        minProgressBytes: 512 * 1024,
        maxTotalRetries: 40,
        firstRetryDelay: Duration(seconds: 5),
        maxRetryDelay: Duration(seconds: 120),
        jitter: 0.25,
      );
      final roundTripped = RetryConfig.fromJson(config.toJson());
      expect(roundTripped, equals(config));
    });

    test('TransferHint.unreliableNetwork sets retries and retryConfig', () {
      final task = DownloadTask(
        url: 'https://example.com/movie.mp4',
        transferHints: {TransferHint.unreliableNetwork},
      );
      expect(task.retries, 5);
      expect(task.retriesRemaining, 5);
      expect(task.options?.retryConfig, const RetryConfig.unreliableNetwork());

      // Explicit retries and custom retryConfig are preserved
      const customConfig = RetryConfig(maxTotalRetries: 10);
      final customTask = DownloadTask(
        url: 'https://example.com/movie.mp4',
        retries: 3,
        options: TaskOptions(retryConfig: customConfig),
        transferHints: {TransferHint.unreliableNetwork},
      );
      expect(customTask.retries, 3);
      expect(customTask.options?.retryConfig, customConfig);
    });

    test('TaskOptions remains null when no hint or options given', () {
      final task = DownloadTask(url: 'https://example.com/file.bin');
      expect(task.options, isNull);
      expect(task.toJson()['options'], isNull);
    });
  });

  group('BaseDownloader.evaluateRetry', () {
    test('legacy behavior when retryConfig is null', () {
      final task = DownloadTask(url: 'https://example.com/a', retries: 3);
      final d1 = BaseDownloader.evaluateRetry(
        task: task,
        durableBytes: 5 << 20,
        highWaterMarkBytes: 0,
        totalRetriesUsed: 0,
      );
      expect(d1.willRetry, isTrue);
      expect(d1.nextRetriesRemaining, 2);
      expect(d1.delay, const Duration(seconds: 2));

      task.retriesRemaining = 0;
      final dExhausted = BaseDownloader.evaluateRetry(
        task: task,
        durableBytes: 10 << 20,
        highWaterMarkBytes: 0,
        totalRetriesUsed: 3,
      );
      expect(dExhausted.willRetry, isFalse);
    });

    test('refills retries and resets delay on >= minProgressBytes', () {
      final task = DownloadTask(
        url: 'https://example.com/a',
        retries: 2,
        options: TaskOptions(
          retryConfig: const RetryConfig(
            minProgressBytes: 1 << 20,
            maxTotalRetries: 10,
          ),
        ),
      );
      // Simulate 2 failures without progress -> retriesRemaining == 0
      task.retriesRemaining = 0;

      // Final attempt downloads 2 MB before stalling -> should refill!
      final d = BaseDownloader.evaluateRetry(
        task: task,
        durableBytes: 2 << 20,
        highWaterMarkBytes: 0,
        totalRetriesUsed: 2,
      );
      expect(d.willRetry, isTrue);
      expect(
        d.nextRetriesRemaining,
        1,
      ); // refilled to 2, minus 1 for this retry
      expect(d.delay, const Duration(seconds: 2)); // reset to firstRetryDelay
      expect(d.highWaterMarkBytes, 2 << 20);
      expect(d.totalRetriesUsed, 3);
    });

    test('blocks refill when server restarts from 0 (200 instead of 206)', () {
      final task = DownloadTask(
        url: 'https://example.com/a',
        retries: 2,
        options: TaskOptions(retryConfig: const RetryConfig()),
      );
      task.retriesRemaining = 1;

      // High-water mark is 10 MB, server returned 200 and sent 5 MB
      final d = BaseDownloader.evaluateRetry(
        task: task,
        durableBytes: 5 << 20,
        highWaterMarkBytes: 10 << 20,
        totalRetriesUsed: 1,
      );
      expect(d.willRetry, isTrue);
      expect(d.nextRetriesRemaining, 0); // did NOT refill
      expect(d.highWaterMarkBytes, 10 << 20);
      expect(d.delay, const Duration(seconds: 4)); // escalated
    });

    test('enforces maxTotalRetries hard cap', () {
      final task = DownloadTask(
        url: 'https://example.com/a',
        retries: 3,
        options: TaskOptions(
          retryConfig: const RetryConfig(maxTotalRetries: 5),
        ),
      );
      final d = BaseDownloader.evaluateRetry(
        task: task,
        durableBytes: 50 << 20,
        highWaterMarkBytes: 40 << 20,
        totalRetriesUsed: 5,
      );
      expect(d.willRetry, isFalse);
    });

    test('applies jitter within configured bounds', () {
      final task = DownloadTask(
        url: 'https://example.com/a',
        retries: 3,
        options: TaskOptions(
          retryConfig: const RetryConfig(
            firstRetryDelay: Duration(seconds: 10),
            jitter: 0.2,
          ),
        ),
      );
      final dLow = BaseDownloader.evaluateRetry(
        task: task,
        durableBytes: 0,
        highWaterMarkBytes: 0,
        totalRetriesUsed: 0,
        jitterFactorOverride: 0.8,
      );
      expect(dLow.delay, const Duration(seconds: 8));

      final dHigh = BaseDownloader.evaluateRetry(
        task: task,
        durableBytes: 0,
        highWaterMarkBytes: 0,
        totalRetriesUsed: 0,
        jitterFactorOverride: 1.2,
      );
      expect(dHigh.delay, const Duration(seconds: 12));
    });
  });
}

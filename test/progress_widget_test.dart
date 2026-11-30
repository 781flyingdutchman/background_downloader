import 'dart:async';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets(
    'H13: DownloadProgressIndicator rebuilds on status updates, ignores enqueued finish, updates stream on didUpdateWidget, and guards pause button',
    (tester) async {
      final controller1 = StreamController<TaskUpdate>.broadcast();
      final controller2 = StreamController<TaskUpdate>.broadcast();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DownloadProgressIndicator(
              controller1.stream,
              showPauseButton: true,
              showCancelButton: true,
            ),
          ),
        ),
      );

      final task1 = DownloadTask(
        taskId: 'pw_1',
        url: 'https://example.com/file1.bin',
        filename: 'file1.bin',
        allowPause: true,
      );

      // 1. Enqueued must NOT mark task as finished or show indicator
      controller1.add(TaskStatusUpdate(task1, TaskStatus.enqueued));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('file1.bin'), findsNothing);

      // 2. Running status update (status-only) MUST trigger setState and render
      controller1.add(TaskStatusUpdate(task1, TaskStatus.running));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('file1.bin'), findsOneWidget);
      expect(find.byIcon(Icons.pause), findsOneWidget);

      // 3. Paused status update toggles to play icon
      controller1.add(TaskStatusUpdate(task1, TaskStatus.paused));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byIcon(Icons.play_arrow), findsOneWidget);

      // 4. Complete hides indicator
      controller1.add(TaskStatusUpdate(task1, TaskStatus.complete));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('file1.bin'), findsNothing);

      // 5. UploadTask does not show pause button even when showPauseButton is true
      final uploadTask = UploadTask(
        taskId: 'pw_u1',
        url: 'https://example.com/u1.bin',
        filename: 'u1.bin',
      );
      controller1.add(TaskStatusUpdate(uploadTask, TaskStatus.running));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('u1.bin'), findsOneWidget);
      expect(find.byIcon(Icons.pause), findsNothing);
      expect(find.byIcon(Icons.cancel), findsOneWidget);
      controller1.add(TaskStatusUpdate(uploadTask, TaskStatus.complete));
      await tester.pump(const Duration(milliseconds: 250));

      // 6. didUpdateWidget switches stream subscription
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DownloadProgressIndicator(
              controller2.stream,
              showPauseButton: true,
            ),
          ),
        ),
      );
      final task2 = DownloadTask(
        taskId: 'pw_2',
        url: 'https://example.com/file2.bin',
        filename: 'file2.bin',
      );
      // Old stream events are ignored
      controller1.add(TaskStatusUpdate(task1, TaskStatus.running));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('file1.bin'), findsNothing);

      // New stream events render
      controller2.add(TaskStatusUpdate(task2, TaskStatus.running));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('file2.bin'), findsOneWidget);

      await controller1.close();
      await controller2.close();
    },
  );
}

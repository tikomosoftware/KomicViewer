import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:komic_viewer_flutter/screens/pdf_reader_screen.dart';
import 'package:komic_viewer_flutter/services/pdf_document.dart';

void main() {
  testWidgets('PDF reader resumes, swipes, seeks and closes its native session', (
    tester,
  ) async {
    final png = await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawRect(
        const Rect.fromLTWH(0, 0, 10, 10),
        Paint()..color = Colors.white,
      );
      final picture = recorder.endRecording();
      final image = await picture.toImage(10, 10);
      final png = (await image.toByteData(
        format: ui.ImageByteFormat.png,
      ))!.buffer.asUint8List();
      image.dispose();
      picture.dispose();
      return png;
    });
    final calls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      PdfDocument.channel,
      (call) async {
        calls.add(call);
        if (call.method == 'open') return {'id': 1, 'pages': 3};
        if (call.method == 'render') return png;
        return null;
      },
    );
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          home: PdfReaderScreen(filePath: '/sample.pdf', startPage: 1),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('2 / 3'), findsOneWidget);
    await tester.tap(find.text('次へ'));
    await tester.pumpAndSettle();
    expect(find.text('3 / 3'), findsOneWidget);
    // Right-to-left is the app default; dragging left goes to the preceding page.
    await tester.drag(find.byType(PageView), const Offset(-600, 0));
    await tester.pumpAndSettle();
    expect(find.text('2 / 3'), findsOneWidget);
    final slider = tester.getRect(find.byType(Slider));
    await tester.tapAt(Offset(slider.left + 24, slider.center.dy));
    await tester.pumpAndSettle();
    expect(find.text('1 / 3'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    expect(calls.where((c) => c.method == 'close').length, 1);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      PdfDocument.channel,
      null,
    );
  });
}

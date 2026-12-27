import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:komic_viewer_flutter/services/pdf_document.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = <MethodCall>[];
  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(PdfDocument.channel, (call) async {
          calls.add(call);
          if (call.method == 'open') return {'id': 7, 'pages': 3};
          if (call.method == 'render') {
            return Uint8List.fromList([137, 80, 78, 71]);
          }
          return null;
        });
  });
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(PdfDocument.channel, null),
  );
  test(
    'native PDF session renders only requested pages at bounded resolution',
    () async {
      final doc = await PdfDocument.open('/book.pdf');
      expect(doc.pageCount, 3);
      expect(await doc.render(2, size: 9000), isNotEmpty);
      expect(calls.last.arguments, {'id': 7, 'page': 2, 'size': 2400});
      expect(calls.where((c) => c.method == 'render').length, 1);
      await doc.close();
    },
  );
  test(
    'invalid pages and renders after close never reach the native renderer',
    () async {
      final doc = await PdfDocument.open('/book.pdf');
      await expectLater(doc.render(-1), throwsRangeError);
      await expectLater(doc.render(3), throwsRangeError);
      await doc.close();
      await doc.close();
      await expectLater(doc.render(0), throwsStateError);
      expect(calls.map((c) => c.method), ['open', 'close']);
    },
  );
  test(
    'password-protected or invalid PDF errors propagate to the reader',
    () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(PdfDocument.channel, (_) async {
            throw PlatformException(code: 'PDF_ERROR');
          });
      await expectLater(
        PdfDocument.open('/invalid.pdf'),
        throwsA(isA<PlatformException>()),
      );
    },
  );
}

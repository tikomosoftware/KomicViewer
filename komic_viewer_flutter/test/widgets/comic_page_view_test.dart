import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:komic_viewer_flutter/widgets/comic_page_view.dart';

void main() {
  testWidgets('large pages use a bounded decode size', (tester) async {
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      const MaterialApp(
        home: SizedBox(
          width: 360,
          height: 800,
          child: ComicPageView(imagePath: '/missing-page.webp'),
        ),
      ),
    );

    final image = tester.widget<Image>(find.byType(Image));
    final resizedImage = image.image as ResizeImage;

    expect(resizedImage.width, isNotNull);
    expect(resizedImage.height, isNotNull);
    expect(
      resizedImage.width! * resizedImage.height!,
      lessThanOrEqualTo(8000000),
    );
  });
}

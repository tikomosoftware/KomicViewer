import 'package:flutter_test/flutter_test.dart';
import 'package:komic_viewer_flutter/services/epub_navigation.dart';

void main() {
  test('slider endpoints reach the beginning and the last chapter end', () {
    final start = EpubPosition.fromProgress(0, 4);
    final end = EpubPosition.fromProgress(1, 4);
    expect([start.chapter, start.fraction], [0, 0.0]);
    expect([end.chapter, end.fraction], [3, 1.0]);
  });
  test('chapter boundaries and positions within chapters map correctly', () {
    final boundary = EpubPosition.fromProgress(.5, 4);
    final middle = EpubPosition.fromProgress(.625, 4);
    expect([boundary.chapter, boundary.fraction], [2, 0.0]);
    expect([middle.chapter, middle.fraction], [2, .5]);
    expect(middle.progress(4), .625);
  });
  test('a single chapter still supports seeking within its text', () {
    final position = EpubPosition.fromProgress(.75, 1);
    expect(position.chapter, 0);
    expect(position.fraction, .75);
    expect(position.progress(1), .75);
  });
  test('out of range positions clamp and invalid inputs are rejected', () {
    expect(EpubPosition.fromProgress(-1, 3).progress(3), 0);
    expect(EpubPosition.fromProgress(2, 3).progress(3), 1);
    expect(() => EpubPosition.fromProgress(double.nan, 3), throwsArgumentError);
    expect(() => EpubPosition.fromProgress(.5, 0), throwsArgumentError);
  });
}

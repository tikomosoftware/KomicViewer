import 'package:flutter/services.dart';

/// A session in Android's native PDF renderer; no whole-book image extraction.
class PdfDocument {
  static const channel = MethodChannel('komicviewer/pdf');
  final int id;
  final int pageCount;
  bool _closed = false;
  PdfDocument._(this.id, this.pageCount);

  static Future<PdfDocument> open(String path) async {
    final data = await channel.invokeMapMethod<String, dynamic>('open', {
      'path': path,
    });
    if (data == null) throw StateError('PDFを開けません');
    final document = PdfDocument._(data['id'] as int, data['pages'] as int);
    if (document.pageCount < 1) {
      await document.close();
      throw StateError('PDFにページがありません');
    }
    return document;
  }

  Future<Uint8List> render(int page, {int size = 1800}) async {
    if (_closed) throw StateError('PDFは閉じられています');
    RangeError.checkValueInInterval(page, 0, pageCount - 1, 'page');
    final bytes = await channel.invokeMethod<Uint8List>('render', {
      'id': id,
      'page': page,
      'size': size.clamp(256, 2400),
    });
    if (bytes == null || bytes.isEmpty) throw StateError('ページを表示できません');
    return bytes;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await channel.invokeMethod<void>('close', {'id': id});
  }
}

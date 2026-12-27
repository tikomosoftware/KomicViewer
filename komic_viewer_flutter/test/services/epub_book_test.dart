import 'dart:io';
import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:komic_viewer_flutter/services/epub_book.dart';

void main() {
  late Directory temp;
  setUp(() {
    temp = Directory.systemTemp.createTempSync('komic-epub-test-');
  });
  tearDown(() {
    temp.deleteSync(recursive: true);
  });

  Map<String, String> files({bool ncx = false, bool fixed = false}) => {
    'META-INF/container.xml':
        '<container><rootfiles><rootfile full-path="OPS/book.opf"/></rootfiles></container>',
    'OPS/book.opf':
        '''<package><metadata><title>検証用の本</title>${fixed ? '<meta property="rendition:layout">pre-paginated</meta>' : ''}</metadata><manifest>
      <item id="a" href="a.xhtml" media-type="application/xhtml+xml"/>
      <item id="b" href="b.xhtml" media-type="application/xhtml+xml"/>
      <item id="nav" href="${ncx ? 'toc.ncx' : 'nav.xhtml'}" ${ncx ? '' : 'properties="nav"'}/>
      </manifest><spine toc="nav"><itemref idref="b"/><itemref idref="a"/></spine></package>''',
    'OPS/a.xhtml':
        '<html xmlns="http://www.w3.org/1999/xhtml"><head><title>章A</title></head><body><p>本文&nbsp;表示</p></body></html>',
    'OPS/b.xhtml':
        '<html xmlns="http://www.w3.org/1999/xhtml"><head><title>章B</title><script>alert(1)</script></head><body onload="alert(1)"><p id="start">縦書き</p><img src="cover.svg"/></body></html>',
    'OPS/cover.svg': '<svg xmlns="http://www.w3.org/2000/svg"/>',
    'OPS/nav.xhtml':
        '<html xmlns:epub="http://www.idpf.org/2007/ops"><head/><body><nav epub:type="toc"><a href="b.xhtml#start">最初の章</a><a href="a.xhtml">次の章</a></nav></body></html>',
    'OPS/toc.ncx':
        '<ncx><navMap><navPoint><navLabel><text>旧形式目次</text></navLabel><content src="b.xhtml#start"/></navPoint></navMap></ncx>',
  };
  EpubBook open(Map<String, String> content) {
    final archive = Archive();
    for (final entry in content.entries) {
      archive.addFile(ArchiveFile.string(entry.key, entry.value));
    }
    final file = File('${temp.path}/book.epub')
      ..writeAsBytesSync(ZipEncoder().encode(archive));
    final out = Directory('${temp.path}/resources')..createSync();
    return EpubBook.open(file.path, out.path);
  }

  test('EPUB3 follows spine order and resolves TOC fragments and images', () {
    final book = open(files());
    expect(book.title, '検証用の本');
    expect(
      File(
        EpubBook.localPath(book.directory, 'OPS/a.xhtml'),
      ).readAsStringSync(),
      contains('本文\u00a0表示'),
    );
    expect(book.chapters.map((c) => c.path), ['OPS/b.xhtml', 'OPS/a.xhtml']);
    expect(book.contents.first.href, 'OPS/b.xhtml#start');
    expect(
      File(EpubBook.localPath(book.directory, 'OPS/cover.svg')).existsSync(),
      true,
    );
    final html = File(
      EpubBook.localPath(book.directory, 'OPS/b.xhtml'),
    ).readAsStringSync();
    expect(html, contains('Content-Security-Policy'));
    expect(html, contains("script-src 'none'"));
    expect(html, isNot(contains('<script')));
    expect(html, isNot(contains('onload=')));
  });
  test('EPUB parsing can run in a separate isolate', () async {
    open(files());
    final directory = Directory('${temp.path}/isolate-resources')..createSync();
    final book = await EpubBook.openAsync(
      '${temp.path}/book.epub',
      directory.path,
    );
    expect(book.chapters.first.path, 'OPS/b.xhtml');
    expect(book.contents.first.title, '最初の章');
  });
  test('EPUB2 NCX and fixed layout metadata are preserved', () {
    final book = open(files(ncx: true, fixed: true));
    expect(book.contents.first.title, '旧形式目次');
    expect(book.chapters.first.fixedLayout, true);
  });
  test('archive traversal cannot escape extraction directory', () {
    expect(
      () => open({...files(), '../escape.txt': 'invalid'}),
      throwsFormatException,
    );
    expect(File('${temp.path}/escape.txt').existsSync(), false);
  });
  test('external TOC references and DRM are rejected', () {
    expect(
      () => EpubBook.resolve('OPS/a.xhtml', 'https://example.com/book'),
      throwsFormatException,
    );
    expect(
      () => open({
        ...files(),
        'META-INF/encryption.xml':
            '<encryption><EncryptionMethod Algorithm="urn:drm"/></encryption>',
      }),
      throwsFormatException,
    );
  });
}

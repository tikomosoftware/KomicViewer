import 'dart:io';
import 'dart:isolate';
import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

class EpubChapter {
  final String path;
  final bool fixedLayout;
  const EpubChapter(this.path, this.fixedLayout);
}

class EpubTocItem {
  final String title;
  final String href;
  const EpubTocItem(this.title, this.href);
}

/// Parsed in an isolate. Only this book's temporary directory is used for resources.
class EpubBook {
  final String directory;
  final String title;
  final List<EpubChapter> chapters;
  final List<EpubTocItem> contents;
  const EpubBook(this.directory, this.title, this.chapters, this.contents);

  static String localPath(String directory, String path) {
    final name = path.replaceAll('\\', '/');
    if (name.startsWith('/') ||
        name.contains(':') ||
        name.split('/').any((s) => s == '..' || s == '.') ||
        name.contains('\u0000')) {
      throw const FormatException('EPUB内のパスが不正です');
    }
    final full = p.normalize(p.joinAll([directory, ...name.split('/')]));
    if (!p.isWithin(directory, full)) {
      throw const FormatException('EPUBの外部参照は使用できません');
    }
    return full;
  }

  static String resolve(String base, String href) {
    final uri = Uri.parse(
      'https://epub.invalid/',
    ).resolveUri(Uri(path: base)).resolve(href);
    if (uri.scheme != 'https' || uri.host != 'epub.invalid' || uri.hasQuery) {
      throw const FormatException('EPUBの外部参照は使用できません');
    }
    return Uri.decodeComponent(uri.path.substring(1)) +
        (uri.hasFragment ? '#${Uri.encodeComponent(uri.fragment)}' : '');
  }

  static Iterable<XmlElement> elements(XmlNode node, String name) => node
      .descendants
      .whereType<XmlElement>()
      .where((e) => e.name.local == name);

  // Keep the isolate closure separate from widget state and platform handles.
  static Future<EpubBook> openAsync(String filePath, String directory) =>
      Isolate.run(() => open(filePath, directory));

  static EpubBook open(String filePath, String directory) {
    final input = InputFileStream(filePath);
    try {
      final archive = ZipDecoder().decodeStream(input);
      if (archive.length > 20000) {
        throw const FormatException('EPUB内のファイル数が多すぎます');
      }
      var total = 0;
      for (final entry in archive.files.where((e) => e.isFile)) {
        if (entry.isSymbolicLink) {
          throw const FormatException('EPUB内のリンクファイルには対応していません');
        }
        total += entry.size;
        if (entry.size > 256 * 1024 * 1024 || total > 2 * 1024 * 1024 * 1024) {
          throw const FormatException('EPUBの展開サイズが上限を超えています');
        }
        final file = File(localPath(directory, entry.name));
        if (file.existsSync()) {
          throw const FormatException('EPUB内のファイル名が重複しています');
        }
        file.parent.createSync(recursive: true);
        final output = OutputFileStream(file.path);
        try {
          entry.writeContent(output);
        } finally {
          output.closeSync();
        }
      }
      XmlDocument read(String name) {
        final file = File(localPath(directory, name.split('#').first));
        if (file.lengthSync() > 16 * 1024 * 1024) {
          throw const FormatException('EPUBの本文・目次が大きすぎます');
        }
        return XmlDocument.parse(
          file.readAsStringSync(),
          entityMapping: const XmlDefaultEntityMapping.html(),
        );
      }

      final encryption = File(localPath(directory, 'META-INF/encryption.xml'));
      if (encryption.existsSync()) {
        for (final method in elements(
          read('META-INF/encryption.xml'),
          'EncryptionMethod',
        )) {
          if (!{
            'http://www.idpf.org/2008/embedding',
            'http://ns.adobe.com/pdf/enc#RC',
          }.contains(method.getAttribute('Algorithm'))) {
            throw const FormatException('暗号化されたEPUBには対応していません');
          }
        }
      }
      final container = read('META-INF/container.xml');
      final packagePath = elements(
        container,
        'rootfile',
      ).first.getAttribute('full-path');
      if (packagePath == null) {
        throw const FormatException('EPUBのパッケージ情報がありません');
      }
      final package = read(packagePath);
      final manifest = {
        for (final e in elements(package, 'item')) e.getAttribute('id'): e,
      };
      final spine = elements(package, 'spine').first;
      final fixed = elements(package, 'meta').any(
        (e) =>
            e.getAttribute('property') == 'rendition:layout' &&
            e.innerText.trim() == 'pre-paginated',
      );
      final chapters = <EpubChapter>[];
      for (final itemref in spine.childElements.where(
        (e) => e.name.local == 'itemref',
      )) {
        if (itemref.getAttribute('linear') == 'no') continue;
        final item = manifest[itemref.getAttribute('idref')];
        if (item == null ||
            !{
              'application/xhtml+xml',
              'text/html',
            }.contains(item.getAttribute('media-type'))) {
          throw const FormatException('未対応、または不正なEPUBの本文形式です');
        }
        final path = resolve(
          packagePath,
          item.getAttribute('href') ?? '',
        ).split('#').first;
        if (!File(localPath(directory, path)).existsSync()) {
          throw const FormatException('EPUBの章が見つかりません');
        }
        final properties = (itemref.getAttribute('properties') ?? '').split(
          ' ',
        );
        chapters.add(
          EpubChapter(
            path,
            properties.contains('rendition:layout-reflowable')
                ? false
                : fixed ||
                      properties.contains('rendition:layout-pre-paginated'),
          ),
        );
      }
      if (chapters.isEmpty) throw const FormatException('EPUBに表示できる章がありません');
      final toc = <EpubTocItem>[];
      final nav = manifest.values
          .where(
            (e) =>
                (e.getAttribute('properties') ?? '').split(' ').contains('nav'),
          )
          .firstOrNull;
      if (nav != null) {
        final path = resolve(packagePath, nav.getAttribute('href') ?? '');
        final document = read(path);
        final tocNode = elements(document, 'nav')
            .where(
              (e) => e.attributes.any(
                (a) =>
                    a.name.local == 'type' &&
                    a.value.split(' ').contains('toc'),
              ),
            )
            .firstOrNull;
        if (tocNode != null) {
          for (final link in elements(tocNode, 'a')) {
            final href = link.getAttribute('href');
            if (href != null) {
              toc.add(EpubTocItem(link.innerText.trim(), resolve(path, href)));
            }
          }
        }
      } else {
        final ncx = manifest[spine.getAttribute('toc')];
        if (ncx != null) {
          final path = resolve(packagePath, ncx.getAttribute('href') ?? '');
          for (final point in elements(read(path), 'navPoint')) {
            final src = point.childElements
                .where((e) => e.name.local == 'content')
                .firstOrNull
                ?.getAttribute('src');
            final label = point.childElements
                .where((e) => e.name.local == 'navLabel')
                .firstOrNull
                ?.innerText
                .trim();
            if (src != null) {
              toc.add(EpubTocItem(label ?? '章', resolve(path, src)));
            }
          }
        }
      }
      if (toc.isEmpty) {
        for (var i = 0; i < chapters.length; i++) {
          toc.add(EpubTocItem('第${i + 1}章', chapters[i].path));
        }
      }
      // Remove book scripts and inject a restrictive CSP before rendering local content.
      for (final file in Directory(
        directory,
      ).listSync(recursive: true).whereType<File>()) {
        if (!{
          '.xhtml',
          '.html',
          '.htm',
        }.contains(p.extension(file.path).toLowerCase())) {
          continue;
        }
        if (file.lengthSync() > 16 * 1024 * 1024) {
          throw const FormatException('EPUBの本文が大きすぎます');
        }
        final doc = XmlDocument.parse(
          file.readAsStringSync(),
          entityMapping: const XmlDefaultEntityMapping.html(),
        );
        for (final e in doc.descendants.whereType<XmlElement>().toList()) {
          if ({
                'script',
                'iframe',
                'object',
                'embed',
                'base',
                'form',
              }.contains(e.name.local.toLowerCase()) ||
              (e.name.local == 'meta' &&
                  e.getAttribute('http-equiv') != null)) {
            e.parent?.children.remove(e);
            continue;
          }
          e.attributes.removeWhere(
            (a) =>
                a.name.local.toLowerCase().startsWith('on') ||
                a.value.trimLeft().toLowerCase().startsWith('javascript:'),
          );
        }
        final head = elements(doc, 'head').firstOrNull;
        if (head == null) throw const FormatException('EPUB本文のhead要素がありません');
        head.children.insert(
          0,
          XmlElement(XmlName('meta'), [
            XmlAttribute(XmlName('http-equiv'), 'Content-Security-Policy'),
            XmlAttribute(
              XmlName('content'),
              "default-src 'none'; img-src file: data:; style-src file: 'unsafe-inline'; font-src file: data:; script-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'",
            ),
          ]),
        );
        // Android WebView should use the device width for reflowable chapters.
        if (elements(
          doc,
          'meta',
        ).every((e) => e.getAttribute('name') != 'viewport')) {
          head.children.add(
            XmlElement(XmlName('meta'), [
              XmlAttribute(XmlName('name'), 'viewport'),
              XmlAttribute(
                XmlName('content'),
                'width=device-width, initial-scale=1',
              ),
            ]),
          );
        }
        file.writeAsStringSync(doc.toXmlString());
      }
      return EpubBook(
        directory,
        elements(package, 'title').firstOrNull?.innerText.trim() ??
            p.basename(filePath),
        chapters,
        toc,
      );
    } finally {
      input.closeSync();
    }
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:webview_flutter/webview_flutter.dart';
import '../providers/bookshelf_provider.dart';
import '../services/epub_book.dart';
import '../services/epub_navigation.dart';

class EpubReaderScreen extends ConsumerStatefulWidget {
  final String filePath;
  final int startChapter;
  const EpubReaderScreen({
    super.key,
    required this.filePath,
    this.startChapter = 0,
  });
  @override
  ConsumerState<EpubReaderScreen> createState() => _EpubReaderScreenState();
}

class _EpubReaderScreenState extends ConsumerState<EpubReaderScreen> {
  EpubBook? _book;
  WebViewController? _controller;
  String? _error;
  bool _loading = true;
  bool _turning = false;
  bool _atEnd = false;
  String? _fragment;
  int _chapter = 0;
  int _fontSize = 20;
  Directory? _directory;
  double _chapterFraction = 0;
  double _sliderValue = 0;
  double? _pendingFraction;
  bool _isSliding = false;
  int _loadVersion = 0;
  String? _activeUrl;

  double get _progress => _book == null
      ? 0
      : EpubPosition(
          _chapter,
          _chapterFraction,
        ).progress(_book!.chapters.length);

  void _onReaderMessage(JavaScriptMessage event) {
    if (!mounted || _loading || _error != null || _isSliding) return;
    try {
      final message = jsonDecode(event.message);
      if (message is! Map<String, dynamic> ||
          message['href'] is! String ||
          _activeUrl == null) {
        return;
      }
      // A same-document anchor changes location.href without necessarily starting a load.
      if (Uri.parse(message['href'] as String).replace(fragment: '') !=
          Uri.parse(_activeUrl!).replace(fragment: '')) {
        return;
      }
      if (message['type'] == 'turn' &&
          (message['direction'] == 1 || message['direction'] == -1)) {
        unawaited(_turn((message['direction'] as num).toInt()));
      } else if (message['type'] == 'position' && message['fraction'] is num) {
        final fraction = (message['fraction'] as num).toDouble();
        if (fraction.isFinite) {
          setState(() => _chapterFraction = fraction.clamp(0.0, 1.0));
        }
      }
    } on FormatException {
      // Ignore malformed messages; only the reader's small protocol is accepted.
    }
  }

  Future<void> _seek(double progress) async {
    if (_loading || _book == null || _error != null) return;
    final position = EpubPosition.fromProgress(
      progress,
      _book!.chapters.length,
    );
    try {
      _atEnd = false;
      if (position.chapter != _chapter) {
        _pendingFraction = position.fraction;
        await _navigate(_book!.chapters[position.chapter].path);
      } else {
        await _controller!.runJavaScript(
          'window.komicNavigation.seek(${position.fraction});',
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('読書位置を移動できません: $e')));
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _open();
  }

  Future<void> _cleanup(Directory? directory) async {
    if (directory == null) return;
    try {
      if (await directory.exists()) await directory.delete(recursive: true);
    } on FileSystemException {
      /* A WebView may still be releasing its resources. */
    }
  }

  @override
  void dispose() {
    unawaited(_cleanup(_directory));
    super.dispose();
  }

  Future<void> _open() async {
    Directory? directory;
    try {
      final temp = await getTemporaryDirectory();
      final cache = await Directory(
        p.join(temp.path, 'epub'),
      ).create(recursive: true);
      directory = await cache.createTemp('book-');
      final path = widget.filePath;
      final extractionPath = directory.path;
      final book = await EpubBook.openAsync(path, extractionPath);
      if (!mounted) {
        await _cleanup(directory);
        return;
      }
      _directory = directory;
      _book = book;
      _chapter = widget.startChapter.clamp(0, book.chapters.length - 1);
      final controller = WebViewController();
      _controller = controller;
      await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
      await controller.addJavaScriptChannel(
        'KomicReader',
        onMessageReceived: _onReaderMessage,
      );
      // Book scripts are blocked by CSP; only host-injected reader controls run.
      await controller.setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) {
            final uri = Uri.tryParse(request.url);
            if (uri == null || uri.scheme != 'file' || !request.isMainFrame) {
              return NavigationDecision.prevent;
            }
            try {
              return p.isWithin(
                    book.directory,
                    uri.replace(fragment: '', query: '').toFilePath(),
                  )
                  ? NavigationDecision.navigate
                  : NavigationDecision.prevent;
            } catch (_) {
              return NavigationDecision.prevent;
            }
          },
          onPageStarted: (url) {
            _activeUrl = url;
            _loadVersion++;
            if (mounted) setState(() => _loading = true);
          },
          onPageFinished: (url) async {
            if (!mounted) return;
            if (url != _activeUrl) return;
            final version = _loadVersion;
            try {
              final local = Uri.parse(
                url,
              ).replace(fragment: '', query: '').toFilePath();
              final index = book.chapters.indexWhere(
                (c) => EpubBook.localPath(book.directory, c.path) == local,
              );
              if (index >= 0) _chapter = index;
              await _style();
              if (!mounted || version != _loadVersion) return;
              if (_fragment != null) {
                await controller.runJavaScript(
                  'document.getElementById(${jsonEncode(_fragment)})?.scrollIntoView();',
                );
                _fragment = null;
              }
              if (_atEnd) {
                _atEnd = false;
                await controller.runJavaScript(
                  'window.komicNavigation.seek(1);',
                );
              }
              if (_pendingFraction != null) {
                final fraction = _pendingFraction!;
                _pendingFraction = null;
                await controller.runJavaScript(
                  'window.komicNavigation.seek($fraction);',
                );
              }
              if (!mounted || version != _loadVersion) return;
              setState(() {
                _loading = false;
                _error = null;
              });
              await controller.runJavaScript(
                'window.komicNavigation.report();',
              );
              if (!mounted || version != _loadVersion) return;
              await ref
                  .read(bookshelfProvider.notifier)
                  .recordOpen(
                    filePath: widget.filePath,
                    fileName: p.basename(widget.filePath),
                    lastPage: _chapter,
                    totalPages: book.chapters.length,
                  );
            } catch (e) {
              if (mounted && version == _loadVersion) {
                setState(() {
                  _loading = false;
                  _error = '本文の表示に失敗しました: $e';
                });
              }
            }
          },
          onWebResourceError: (error) {
            if (error.isForMainFrame == true && mounted) {
              setState(() {
                _error = '本文を表示できません: ${error.description}';
                _loading = false;
              });
            }
          },
        ),
      );
      if (!mounted) return;
      setState(() {});
      await _navigate(book.chapters[_chapter].path);
    } catch (e) {
      await _cleanup(directory);
      if (mounted) {
        setState(() {
          _error = 'EPUBを開けませんでした: $e';
          _loading = false;
        });
      }
    }
  }

  Future<void> _navigate(String href) async {
    final book = _book;
    if (book == null || !mounted) return;
    _loadVersion++;
    final parts = href.split('#');
    _fragment = parts.length > 1 ? Uri.decodeComponent(parts[1]) : null;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await _controller!.loadFile(
        EpubBook.localPath(book.directory, parts.first),
      );
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '本文を読み込めません: $e';
        });
      }
    }
  }

  Future<void> _style() async {
    final fixed = _book!.chapters[_chapter].fixedLayout;
    await _controller!.runJavaScript('''
      (() => {
        let style=document.getElementById('komic-reader-style');
        if(!style) { style=document.createElementNS('http://www.w3.org/1999/xhtml','style'); style.id='komic-reader-style'; document.documentElement.appendChild(style); }
        if($fixed) {
          const vp=document.querySelector('meta[name="viewport"]')?.content || '';
          const w=Number(vp.match(/width\\s*=\\s*([\\d.]+)/)?.[1]); const h=Number(vp.match(/height\\s*=\\s*([\\d.]+)/)?.[1]);
          if(w>0 && h>0) { document.documentElement.style.width=w+'px'; document.documentElement.style.height=h+'px'; document.documentElement.style.zoom=Math.min(innerWidth/w,innerHeight/h); }
        } else {
          style.textContent='html { background:#faf8f2; color:#222; } body { font-size:${_fontSize}px !important; line-height:1.8; margin:0; padding:16px; box-sizing:border-box; } img,svg { max-width:100%; max-height:calc(100vh - 40px); object-fit:contain; }';
        }
      })();
    ''');
    await _controller!.runJavaScript(epubNavigationScript);
  }

  Future<void> _turn(int direction) async {
    if (_loading || _turning || _book == null || _error != null) return;
    _turning = true;
    try {
      final boundary = await _controller!.runJavaScriptReturningResult(
        'window.komicNavigation.turn($direction)',
      );
      if (!mounted) return;
      if (boundary == true || boundary.toString() == 'true') {
        final next = _chapter + direction;
        if (next >= 0 && next < _book!.chapters.length) {
          _atEnd = direction < 0;
          await _navigate(_book!.chapters[next].path);
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('ページを移動できません: $e')));
      }
    } finally {
      _turning = false;
    }
  }

  Future<void> _showContents() async {
    final item = await showModalBottomSheet<EpubTocItem>(
      context: context,
      builder: (context) => SafeArea(
        child: ListView.builder(
          itemCount: _book!.contents.length,
          itemBuilder: (context, index) {
            final item = _book!.contents[index];
            return ListTile(
              title: Text(item.title),
              onTap: () => Navigator.pop(context, item),
            );
          },
        ),
      ),
    );
    if (item != null && mounted) {
      _pendingFraction = null;
      _atEnd = false;
      await _navigate(item.href);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(_book?.title ?? 'EPUB'),
      actions: [
        IconButton(
          tooltip: '目次',
          icon: const Icon(Icons.list),
          onPressed: _book == null || _loading ? null : _showContents,
        ),
        IconButton(
          tooltip: '文字を小さく',
          icon: const Icon(Icons.text_decrease),
          onPressed: _loading || _book == null || _error != null
              ? null
              : () async {
                  _fontSize = (_fontSize - 2).clamp(12, 48);
                  await _style();
                },
        ),
        IconButton(
          tooltip: '文字を大きく',
          icon: const Icon(Icons.text_increase),
          onPressed: _loading || _book == null || _error != null
              ? null
              : () async {
                  _fontSize = (_fontSize + 2).clamp(12, 48);
                  await _style();
                },
        ),
      ],
    ),
    body: SafeArea(
      child: Stack(
        children: [
          if (_controller != null) WebViewWidget(controller: _controller!),
          if (_error != null)
            ColoredBox(
              color: Theme.of(context).scaffoldBackgroundColor,
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(_error!),
                ),
              ),
            ),
          if (_loading) const Center(child: CircularProgressIndicator()),
        ],
      ),
    ),
    bottomNavigationBar: SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Slider(
            value: _isSliding ? _sliderValue : _progress,
            label:
                '${((_isSliding ? _sliderValue : _progress) * 100).round()}%',
            semanticFormatterCallback: (value) =>
                '読書位置 ${(value * 100).round()}パーセント',
            onChangeStart: (_) => setState(() {
              _isSliding = true;
              _sliderValue = _progress;
            }),
            onChanged: _book == null || _loading || _error != null
                ? null
                : (value) => setState(() => _sliderValue = value),
            onChangeEnd: (value) {
              setState(() => _isSliding = false);
              unawaited(_seek(value));
            },
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceAround,
            children: [
              TextButton(
                onPressed: _loading ? null : () => _turn(-1),
                child: const Text('前へ'),
              ),
              Text(
                _book == null
                    ? ''
                    : '章 ${_chapter + 1} / ${_book!.chapters.length}  ${((_isSliding ? _sliderValue : _progress) * 100).round()}%',
              ),
              TextButton(
                onPressed: _loading ? null : () => _turn(1),
                child: const Text('次へ'),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}

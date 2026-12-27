import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import '../models/reading_direction.dart';
import '../providers/bookshelf_provider.dart';
import '../providers/settings_provider.dart';
import '../services/pdf_document.dart';

class PdfReaderScreen extends ConsumerStatefulWidget {
  final String filePath;
  final int startPage;
  const PdfReaderScreen({
    super.key,
    required this.filePath,
    this.startPage = 0,
  });
  @override
  ConsumerState<PdfReaderScreen> createState() => _PdfReaderScreenState();
}

class _PdfReaderScreenState extends ConsumerState<PdfReaderScreen> {
  PdfDocument? _document;
  PageController? _pages;
  String? _error;
  int _page = 0;
  double? _slider;
  bool _zoomed = false;
  int _zoomReset = 0;
  final _renders = <int, Future<Uint8List>>{};

  @override
  void initState() {
    super.initState();
    _open();
  }

  Future<void> _open() async {
    try {
      final document = await PdfDocument.open(widget.filePath);
      if (!mounted) {
        await document.close();
        return;
      }
      _document = document;
      _page = widget.startPage.clamp(0, document.pageCount - 1);
      _pages = PageController(initialPage: _page);
      setState(() {});
      await _record();
    } catch (e) {
      if (mounted) setState(() => _error = 'PDFを開けません: $e');
    }
  }

  Future<void> _record() => ref
      .read(bookshelfProvider.notifier)
      .recordOpen(
        filePath: widget.filePath,
        fileName: p.basename(widget.filePath),
        lastPage: _page,
        totalPages: _document!.pageCount,
      );

  Future<Uint8List> _render(int page) =>
      _renders.putIfAbsent(page, () => _document!.render(page));

  void _changePage(int page) {
    setState(() {
      _page = page;
      _zoomed = false;
    });
    for (final key in _renders.keys.toList()) {
      if ((key - page).abs() > 1) {
        _evict(_renders.remove(key)!);
      }
    }
    unawaited(_record());
  }

  void _evict(Future<Uint8List> render) {
    unawaited(
      render
          .then((bytes) async {
            await MemoryImage(bytes).evict();
          })
          .catchError((Object _) {}),
    );
  }

  void _go(int page) {
    if (_document == null || _pages?.hasClients != true) return;
    _pages!.jumpToPage(page.clamp(0, _document!.pageCount - 1));
  }

  @override
  void dispose() {
    for (final render in _renders.values) {
      _evict(render);
    }
    _pages?.dispose();
    unawaited(_document?.close());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final rtl =
        ref.watch(settingsProvider).direction == ReadingDirection.rightToLeft;
    final count = _document?.pageCount ?? 0;
    return Scaffold(
      appBar: AppBar(title: Text(p.basename(widget.filePath))),
      body: SafeArea(
        child: _error != null
            ? Center(child: Text(_error!))
            : _document == null
            ? const Center(child: CircularProgressIndicator())
            : Listener(
                onPointerSignal: (event) {
                  if (event is PointerScrollEvent &&
                      !_zoomed &&
                      event.scrollDelta.dy != 0) {
                    GestureBinding.instance.pointerSignalResolver.register(
                      event,
                      (_) => _go(_page + (event.scrollDelta.dy > 0 ? 1 : -1)),
                    );
                  }
                },
                child: PageView.builder(
                  controller: _pages,
                  reverse: rtl,
                  itemCount: count,
                  physics: _zoomed
                      ? const NeverScrollableScrollPhysics()
                      : const ClampingScrollPhysics(),
                  onPageChanged: _changePage,
                  itemBuilder: (context, index) => FutureBuilder<Uint8List>(
                    future: _render(index),
                    builder: (context, snapshot) {
                      if (snapshot.hasError) {
                        return const Center(child: Text('このページを表示できません'));
                      }
                      if (!snapshot.hasData) {
                        return const Center(child: CircularProgressIndicator());
                      }
                      return _PdfPageImage(
                        key: ValueKey('$_page-$index-$_zoomReset'),
                        bytes: snapshot.data!,
                        onZoomChanged: (zoomed) {
                          if (index == _page && zoomed != _zoomed) {
                            setState(() => _zoomed = zoomed);
                          }
                        },
                      );
                    },
                  ),
                ),
              ),
      ),
      bottomNavigationBar: count == 0
          ? null
          : SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Slider(
                    value: _slider ?? _page.toDouble(),
                    max: (count - 1).clamp(1, count).toDouble(),
                    label: '${(_slider ?? _page).round() + 1} / $count',
                    onChanged: count < 2
                        ? null
                        : (value) => setState(() => _slider = value),
                    onChangeEnd: (value) {
                      setState(() => _slider = null);
                      _go(value.round());
                    },
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceAround,
                    children: [
                      TextButton(
                        onPressed: _page > 0 ? () => _go(_page - 1) : null,
                        child: const Text('前へ'),
                      ),
                      Text('${_page + 1} / $count'),
                      IconButton(
                        tooltip: '拡大を解除',
                        icon: const Icon(Icons.fit_screen),
                        onPressed: () => setState(() {
                          _zoomed = false;
                          _zoomReset++;
                        }),
                      ),
                      TextButton(
                        onPressed: _page < count - 1
                            ? () => _go(_page + 1)
                            : null,
                        child: const Text('次へ'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
    );
  }
}

class _PdfPageImage extends StatefulWidget {
  final Uint8List bytes;
  final ValueChanged<bool> onZoomChanged;
  const _PdfPageImage({
    super.key,
    required this.bytes,
    required this.onZoomChanged,
  });
  @override
  State<_PdfPageImage> createState() => _PdfPageImageState();
}

class _PdfPageImageState extends State<_PdfPageImage> {
  final _transform = TransformationController();
  bool _zoomed = false;
  @override
  void initState() {
    super.initState();
    _transform.addListener(() {
      final zoomed = _transform.value.getMaxScaleOnAxis() > 1.01;
      if (zoomed != _zoomed) {
        setState(() => _zoomed = zoomed);
        widget.onZoomChanged(zoomed);
      }
    });
  }

  @override
  void dispose() {
    _transform.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => InteractiveViewer(
    transformationController: _transform,
    minScale: 1,
    maxScale: 4,
    panEnabled: _zoomed,
    child: Center(child: Image.memory(widget.bytes, fit: BoxFit.contain)),
  );
}

using Windows.Data.Pdf;
using Windows.Storage.Streams;

namespace KomicViewer.Services;

/// <summary>OS PDF rasterizer. Rendering is serialized and runs on the reader's worker threads.</summary>
internal sealed class PdfBook : IDisposable
{
    private readonly Stream _file;
    private readonly IRandomAccessStream _stream;
    private readonly PdfDocument _document;
    private readonly SemaphoreSlim _render = new(1, 1);
    private volatile bool _disposed;
    public int PageCount => checked((int)_document.PageCount);

    public PdfBook(string path)
    {
        _file = File.OpenRead(path);
        _stream = _file.AsRandomAccessStream();
        try { _document = PdfDocument.LoadFromStreamAsync(_stream).AsTask().GetAwaiter().GetResult(); }
        catch { _stream.Dispose(); _file.Dispose(); throw new InvalidDataException("PDFを開けません。破損しているか、パスワードが必要な可能性があります。"); }
    }

    public void RenderTo(Stream output, int index, CancellationToken token)
    {
        _render.Wait(token);
        try
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            using var page = _document.GetPage((uint)index);
            var scale = 2400 / Math.Max(page.Size.Width, page.Size.Height);
            var options = new PdfPageRenderOptions
            {
                DestinationWidth = (uint)Math.Max(1, Math.Round(page.Size.Width * scale)),
                DestinationHeight = (uint)Math.Max(1, Math.Round(page.Size.Height * scale)),
                BackgroundColor = Windows.UI.Color.FromArgb(255, 255, 255, 255)
            };
            using var buffer = new InMemoryRandomAccessStream();
            // Keep the stream and page alive until the native render actually finishes.
            page.RenderToStreamAsync(buffer, options).AsTask().GetAwaiter().GetResult();
            token.ThrowIfCancellationRequested();
            buffer.Seek(0);
            using var input = buffer.AsStreamForRead();
            input.CopyTo(output);
        }
        finally { _render.Release(); }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        // Closing a book must not stall the UI while a native render completes.
        _ = Task.Run(async () =>
        {
            await _render.WaitAsync();
            try { _stream.Dispose(); _file.Dispose(); }
            finally { _render.Release(); }
        });
    }
}

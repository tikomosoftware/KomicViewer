using SharpCompress.Archives;
using SharpCompress.Common;
using System.Text.RegularExpressions;
using SkiaSharp;
using LibHeifSharp;
using System.Drawing.Imaging;

namespace KomicViewer.Services;

/// <summary>
/// Reads images from archive files (ZIP, RAR, CBZ, CBR)
/// </summary>
public sealed partial class ArchiveReader : IDisposable
{
    private List<ArchiveImage> _images = new();
    private IArchive? _archive;
    private Stream? _archiveStream;
    private PdfBook? _pdf;
    private bool _disposed;
    private readonly object _sync = new();
    // One requested page and one speculative page may decode concurrently.
    private readonly SemaphoreSlim _decodeSlots = new(2, 2);
    private const long CacheBudgetBytes = 256L * 1024 * 1024;
    private const int MaxCachedPages = 6;
    private readonly LinkedList<int> _cacheOrder = new();
    private long _cachedBytes;

    public int PageCount => _images.Count;
    public bool IsLoaded => _images.Count > 0;

    /// <summary>
    /// Load an archive file and extract image entries
    /// </summary>
    public async Task<bool> LoadAsync(string filePath)
    {
        await Task.Run(() =>
        {
            lock (_sync)
            {
                ObjectDisposedException.ThrowIf(_disposed, this);
                CloseCore();

                if (!File.Exists(filePath))
                    throw new FileNotFoundException("Archive file not found", filePath);

                var ext = Path.GetExtension(filePath).ToLowerInvariant();

                if (ext == ".pdf")
                {
                    _pdf = new PdfBook(filePath);
                    _images = Enumerable.Range(0, _pdf.PageCount).Select(i => new ArchiveImage
                    {
                        Index = i, EntryKey = $"{i}.png", Pdf = _pdf
                    }).ToList();
                    return;
                }

                // Open underlying stream and keep it alive while archive is used
                _archiveStream = File.OpenRead(filePath);

                try
                {
                    if (ext == ".rar" || ext == ".cbr")
                    {
                        // Use explicit RAR opener
                        _archive = SharpCompress.Archives.Rar.RarArchive.Open(_archiveStream);
                    }
                    else
                    {
                        // For ZIP/CBZ and other supported formats, use factory on the stream
                        _archive = ArchiveFactory.Open(_archiveStream);
                    }
                }
                catch
                {
                    // If opening failed, dispose stream and rethrow
                    _archiveStream?.Dispose();
                    _archiveStream = null;
                    throw;
                }

                var imageEntries = _archive.Entries
                    .Where(e => !e.IsDirectory && IsImageFile(e.Key ?? ""))
                    .OrderBy(e => NaturalSortKey(e.Key ?? ""))
                    .ToList();

                _images = imageEntries.Select((e, i) => new ArchiveImage
                {
                    Index = i,
                    EntryKey = e.Key ?? "",
                    Entry = e
                }).ToList();
            }
        }).ConfigureAwait(false);

        return IsLoaded;
    }

    /// <summary>
    /// Get image at specified page index
    /// </summary>
    public Image? GetPage(int pageIndex) => GetPageCore(pageIndex, true);

    /// <summary>Decode and copy pages away from the UI thread. The caller owns the result.</summary>
    public Task<Image?> GetPageAsync(int pageIndex, CancellationToken cancellationToken = default)
    {
        return Task.Run(() =>
        {
            var image = GetPageCore(pageIndex, true, cancellationToken);
            if (cancellationToken.IsCancellationRequested)
            {
                image?.Dispose();
                cancellationToken.ThrowIfCancellationRequested();
            }
            return image;
        }, cancellationToken);
    }

    /// <summary>Archive reads are serialized; decoding does not block cached pages.</summary>
    public async Task PrefetchAsync(IEnumerable<int> pageIndices, CancellationToken cancellationToken = default)
    {
        foreach (var index in pageIndices)
        {
            await Task.Run(() => GetPageCore(index, false, cancellationToken), cancellationToken).ConfigureAwait(false);
        }
    }

    // Called only with _sync held. Copies have independent GDI+ lifetimes.
    private bool TryGetCachedPage(ArchiveImage entry, int index, bool returnImage, out Image? image)
    {
        image = null;
        if (entry.CachedImage == null) return false;
        _cacheOrder.Remove(index);
        _cacheOrder.AddLast(index);
        if (returnImage) image = (Image)entry.CachedImage.Clone();
        return true;
    }

    private bool IsCurrentEntry(int index, ArchiveImage entry) =>
        index < _images.Count && ReferenceEquals(_images[index], entry);

    private Image? GetPageCore(int pageIndex, bool returnImage, CancellationToken cancellationToken = default)
    {
        ArchiveImage entry;
        lock (_sync)
        {
            cancellationToken.ThrowIfCancellationRequested();
            ObjectDisposedException.ThrowIf(_disposed, this);
            if (pageIndex < 0 || pageIndex >= _images.Count) return null;
            entry = _images[pageIndex];
            if (TryGetCachedPage(entry, pageIndex, returnImage, out var cached)) return cached;
        }

        // Requests for the same page share the first decode. Unrelated cached
        // pages stay accessible while a slow WebP is being decoded.
        lock (entry)
        {
            lock (_sync)
            {
                cancellationToken.ThrowIfCancellationRequested();
                if (!IsCurrentEntry(pageIndex, entry)) return null;
                if (TryGetCachedPage(entry, pageIndex, returnImage, out var cached)) return cached;
            }

            _decodeSlots.Wait(cancellationToken);
            Image? result = null;
            try
            {
                using var ms = new MemoryStream();
                lock (_sync)
                {
                    cancellationToken.ThrowIfCancellationRequested();
                    if (!IsCurrentEntry(pageIndex, entry)) return null;
                    if (entry.Pdf == null)
                    {
                        using var entryStream = entry.Entry!.OpenEntryStream();
                        entryStream.CopyTo(ms);
                    }
                }
                entry.Pdf?.RenderTo(ms, pageIndex, cancellationToken);
                cancellationToken.ThrowIfCancellationRequested();
                if (ms.Length == 0) return null;
                ms.Position = 0;

                // The entry bytes are detached from the archive. Closing or
                // replacing the archive is safe while native decoding runs.
                var ext = Path.GetExtension(entry.EntryKey).ToLowerInvariant();
                if (ext == ".avif")
                    result = LoadAvifWithLibHeif(ms);
                else if (ext == ".webp")
                    result = LoadImageWithSkia(ms);
                else
                {
                    try
                    {
                        using var img = Image.FromStream(ms);
                        result = new Bitmap(img);
                    }
                    catch (ArgumentException)
                    {
                        ms.Position = 0;
                        result = LoadImageWithSkia(ms);
                    }
                }
                if (result == null) return null;

                lock (_sync)
                {
                    // A decode from a closed/replaced archive must not enter
                    // the new archive's cache or reach the viewer.
                    if (_disposed || !IsCurrentEntry(pageIndex, entry)) return null;
                    long bytes = (long)result.Width * result.Height * 4;
                    if (bytes > CacheBudgetBytes)
                    {
                        cancellationToken.ThrowIfCancellationRequested();
                        if (!returnImage) return null;
                        var uncached = result;
                        result = null;
                        return uncached;
                    }

                    while (_cacheOrder.Count > 0 &&
                        (_cachedBytes + bytes > CacheBudgetBytes || _cacheOrder.Count >= MaxCachedPages))
                    {
                        var oldest = _cacheOrder.First!.Value;
                        _cacheOrder.RemoveFirst();
                        var evicted = _images[oldest];
                        _cachedBytes -= (long)evicted.CachedImage!.Width * evicted.CachedImage.Height * 4;
                        evicted.CachedImage.Dispose();
                        evicted.CachedImage = null;
                    }
                    entry.CachedImage = result;
                    result = null; // The cache now owns the decoded pixels.
                    _cachedBytes += bytes;
                    _cacheOrder.AddLast(pageIndex);
                    cancellationToken.ThrowIfCancellationRequested();
                    return returnImage ? (Image)entry.CachedImage.Clone() : null;
                }
            }
            catch (OperationCanceledException) { throw; }
            catch (Exception ex)
            {
                System.Diagnostics.Debug.WriteLine($"Error loading page {pageIndex}: {ex.Message}");
                return null;
            }
            finally
            {
                result?.Dispose();
                _decodeSlots.Release();
            }
        }
    }

    private Image? LoadAvifWithLibHeif(Stream stream)
    {
        if (!Program.IsHeifAvailable)
            return LoadImageWithSkia(stream);

        try
        {
            var bytes = (stream as MemoryStream)?.ToArray() ?? Array.Empty<byte>();
            if (bytes.Length == 0)
            {
                using var ms = new MemoryStream();
                stream.CopyTo(ms);
                bytes = ms.ToArray();
            }

            if (bytes.Length == 0) return null;

            using var context = new HeifContext(bytes);
            using var imageHandle = context.GetPrimaryImageHandle();
            using var heifImage = imageHandle.Decode(HeifColorspace.Rgb, HeifChroma.InterleavedRgba32);
            
            var plane = heifImage.GetPlane(HeifChannel.Interleaved);
            var info = new SKImageInfo(heifImage.Width, heifImage.Height, SKColorType.Rgba8888, SKAlphaType.Unpremul);
            
            // Borrow libheif's RGBA plane while heifImage is alive; Skia converts
            // directly into the GDI+ bitmap, including channel order and alpha.
            using var pixels = new SKPixmap(info, plane.Scan0, plane.Stride);
            return CopyPixelsToBitmap(pixels);
        }
        catch (DllNotFoundException)
        {
            stream.Position = 0;
            return LoadImageWithSkia(stream);
        }
        catch (BadImageFormatException)
        {
            stream.Position = 0;
            return LoadImageWithSkia(stream);
        }
        catch (Exception ex)
        {
            System.Diagnostics.Debug.WriteLine($"[AVIF Decode] ERROR: {ex.Message}");
            stream.Position = 0;
            return LoadImageWithSkia(stream);
        }
    }

    private Image? LoadImageWithSkia(Stream stream)
    {
        try
        {
            // Use SKData as it handles stream lifecycle and buffering better for some codecs
            using var data = SKData.Create(stream);
            if (data == null)
            {
                System.Diagnostics.Debug.WriteLine("SkiaSharp error: Failed to create SKData from stream");
                return null;
            }

            using var codec = SKCodec.Create(data);
            if (codec == null)
            {
                System.Diagnostics.Debug.WriteLine("SkiaSharp error: SKCodec.Create returned null (Codec not found or invalid data)");
                return null;
            }

            // Decode directly into GDI+'s final buffer instead of allocating
            // an SKBitmap and copying the full-resolution pixels afterwards.
            var info = new SKImageInfo(codec.Info.Width, codec.Info.Height, SKColorType.Bgra8888, SKAlphaType.Premul);
            var result = new Bitmap(info.Width, info.Height, PixelFormat.Format32bppPArgb);
            try
            {
                var pixels = result.LockBits(new Rectangle(Point.Empty, result.Size), ImageLockMode.WriteOnly, PixelFormat.Format32bppPArgb);
                try
                {
                    var status = codec.GetPixels(info, pixels.Scan0, pixels.Stride, SKCodecOptions.Default);
                    if (status != SKCodecResult.Success && status != SKCodecResult.IncompleteInput)
                        throw new InvalidOperationException($"SkiaSharp GetPixels failed with {status}");
                }
                finally { result.UnlockBits(pixels); }
                return result;
            }
            catch
            {
                result.Dispose();
                throw;
            }
        }
        catch (Exception ex)
        {
            System.Diagnostics.Debug.WriteLine($"SkiaSharp decode error: {ex.Message}");
            return null;
        }
    }

    /// <summary>
    /// Close the current archive and release resources
    /// </summary>
    public void Close()
    {
        lock (_sync) CloseCore();
    }

    private void CloseCore()
    {
        foreach (var img in _images) img.CachedImage?.Dispose();
        _images.Clear();
        _cacheOrder.Clear();
        _cachedBytes = 0;
        _archive?.Dispose();
        _archive = null;
        _archiveStream?.Dispose();
        _archiveStream = null;
        _pdf?.Dispose();
        _pdf = null;
    }

    private static Bitmap CopyPixelsToBitmap(SKPixmap pixels)
    {
        var result = new Bitmap(pixels.Width, pixels.Height, PixelFormat.Format32bppPArgb);
        try
        {
            var data = result.LockBits(new Rectangle(Point.Empty, result.Size), ImageLockMode.WriteOnly, PixelFormat.Format32bppPArgb);
            try
            {
                var info = new SKImageInfo(pixels.Width, pixels.Height, SKColorType.Bgra8888, SKAlphaType.Premul);
                if (!pixels.ReadPixels(info, data.Scan0, data.Stride))
                    throw new InvalidOperationException("Could not convert decoded pixels to BGRA.");
            }
            finally { result.UnlockBits(data); }
            return result;
        }
        catch
        {
            result.Dispose();
            throw;
        }
    }

    private static bool IsImageFile(string fileName)
    {
        var ext = Path.GetExtension(fileName).ToLowerInvariant();
        return ext is ".jpg" or ".jpeg" or ".png" or ".gif" or ".bmp" or ".webp" or ".avif";
    }

    /// <summary>
    /// Natural sort key for proper ordering (1, 2, 10 instead of 1, 10, 2)
    /// </summary>
    private static string NaturalSortKey(string s)
    {
        return NaturalSortRegex().Replace(s, m => m.Value.PadLeft(10, '0'));
    }

    [GeneratedRegex(@"\d+")]
    private static partial Regex NaturalSortRegex();

    public void Dispose()
    {
        lock (_sync)
        {
            if (_disposed) return;
            _disposed = true;
            CloseCore();
        }
    }

    private sealed class ArchiveImage
    {
        public int Index { get; init; }
        public required string EntryKey { get; init; }
        public IArchiveEntry? Entry { get; init; }
        public PdfBook? Pdf { get; init; }
        public Image? CachedImage { get; set; }
    }
}

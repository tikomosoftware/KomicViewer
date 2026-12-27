using System.IO.Compression;
using System.Xml;
using System.Xml.Linq;

namespace KomicViewer.Services;

/// <summary>EPUB package metadata and an isolated directory for its local resources.</summary>
public sealed class EpubBook : IDisposable
{
    public sealed record Chapter(string Title, string Path, bool FixedLayout);
    public sealed record TocItem(string Title, string Href)
    {
        public override string ToString() => Title;
    }
    public string DirectoryPath { get; }
    public string Title { get; private set; } = "EPUB";
    public List<Chapter> Chapters { get; } = new();
    public List<TocItem> Contents { get; } = new();
    public bool RightToLeft { get; private set; }

    private EpubBook(string directory) => DirectoryPath = directory;

    public static EpubBook Open(string filePath, CancellationToken cancellationToken = default)
    {
        var book = new EpubBook(Path.Combine(Path.GetTempPath(), "KomicViewer", "epub", Guid.NewGuid().ToString("N")));
        Directory.CreateDirectory(book.DirectoryPath);
        try
        {
            using var zip = ZipFile.OpenRead(filePath);
            if (zip.Entries.Count > 20000) throw new InvalidDataException("EPUB内のファイル数が多すぎます。");
            long total = 0;
            var names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var entry in zip.Entries)
            {
                cancellationToken.ThrowIfCancellationRequested();
                var name = entry.FullName.Replace('\\', '/');
                if (name.EndsWith('/')) continue;
                if (!names.Add(name)) throw new InvalidDataException("EPUBに重複したファイル名があります。");
                if (entry.Length > 256L * 1024 * 1024 || (total += entry.Length) > 2L * 1024 * 1024 * 1024)
                    throw new InvalidDataException("EPUBの展開サイズが上限を超えています。");
                var path = book.LocalPath(name);
                Directory.CreateDirectory(Path.GetDirectoryName(path)!);
                entry.ExtractToFile(path);
            }
            if (File.Exists(book.LocalPath("META-INF/encryption.xml")))
            {
                var encrypted = ReadXml(book.LocalPath("META-INF/encryption.xml"));
                var methods = encrypted.Descendants().Where(e => e.Name.LocalName == "EncryptionMethod");
                if (methods.Any(e => (string?)e.Attribute("Algorithm") is not
                    ("http://www.idpf.org/2008/embedding" or "http://ns.adobe.com/pdf/enc#RC")))
                    throw new InvalidDataException("このEPUBは暗号化されています。DRMのないEPUBを開いてください。");
            }
            var container = ReadXml(book.LocalPath("META-INF/container.xml"));
            var packagePath = container.Descendants().FirstOrDefault(e => e.Name.LocalName == "rootfile")?.Attribute("full-path")?.Value
                ?? throw new InvalidDataException("EPUBのパッケージ情報が見つかりません。");
            var package = ReadXml(book.LocalPath(packagePath));
            book.Title = package.Descendants().FirstOrDefault(e => e.Name.LocalName == "title")?.Value.Trim() ?? Path.GetFileNameWithoutExtension(filePath);
            var manifest = package.Descendants().Where(e => e.Name.LocalName == "item" && e.Attribute("id") != null)
                .ToDictionary(e => e.Attribute("id")!.Value);
            var spine = package.Descendants().FirstOrDefault(e => e.Name.LocalName == "spine")
                ?? throw new InvalidDataException("EPUBの読む順序が見つかりません。");
            book.RightToLeft = (string?)spine.Attribute("page-progression-direction") == "rtl";
            var fixedLayout = package.Descendants().Any(e => e.Name.LocalName == "meta" && (string?)e.Attribute("property") == "rendition:layout" && e.Value.Trim() == "pre-paginated");
            foreach (var reference in spine.Elements().Where(e => e.Name.LocalName == "itemref"))
            {
                if ((string?)reference.Attribute("linear") == "no") continue;
                if (!manifest.TryGetValue((string?)reference.Attribute("idref") ?? "", out var item))
                    throw new InvalidDataException("EPUBの章への参照が不正です。");
                var media = (string?)item.Attribute("media-type");
                if (media is not ("application/xhtml+xml" or "text/html" or "image/svg+xml"))
                    throw new InvalidDataException($"未対応のEPUB本文形式です: {media}");
                var href = Resolve(packagePath, (string?)item.Attribute("href") ?? "");
                if (!File.Exists(book.LocalPath(href))) throw new InvalidDataException("EPUBの章ファイルが見つかりません。");
                book.Chapters.Add(new Chapter($"{book.Chapters.Count + 1}. {Path.GetFileNameWithoutExtension(href)}", href, ((string?)reference.Attribute("properties") ?? "").Contains("rendition:layout-reflowable") ? false : fixedLayout || ((string?)reference.Attribute("properties") ?? "").Contains("rendition:layout-pre-paginated")));
            }
            if (book.Chapters.Count == 0) throw new InvalidDataException("EPUBに表示できる章がありません。");
            var nav = manifest.Values.FirstOrDefault(e => ((string?)e.Attribute("properties") ?? "").Split(' ').Contains("nav"));
            if (nav != null)
            {
                var path = Resolve(packagePath, (string?)nav.Attribute("href") ?? "");
                var document = ReadXml(book.LocalPath(path));
                var toc = document.Descendants().FirstOrDefault(e => e.Name.LocalName == "nav" && e.Attributes().Any(a => a.Name.LocalName == "type" && a.Value.Split(' ').Contains("toc")));
                foreach (var a in toc?.Descendants().Where(e => e.Name.LocalName == "a") ?? Enumerable.Empty<XElement>())
                {
                    var href = (string?)a.Attribute("href");
                    if (href != null) book.Contents.Add(new TocItem(a.Value.Trim(), Resolve(path, href, true)));
                }
            }
            else if (manifest.TryGetValue((string?)spine.Attribute("toc") ?? "", out var ncx))
            {
                var path = Resolve(packagePath, (string?)ncx.Attribute("href") ?? "");
                foreach (var point in ReadXml(book.LocalPath(path)).Descendants().Where(e => e.Name.LocalName == "navPoint"))
                {
                    var src = (string?)point.Elements().FirstOrDefault(e => e.Name.LocalName == "content")?.Attribute("src");
                    var label = point.Elements().FirstOrDefault(e => e.Name.LocalName == "navLabel")?.Value.Trim();
                    if (src != null) book.Contents.Add(new TocItem(label ?? "章", Resolve(path, src, true)));
                }
            }
            if (book.Contents.Count == 0) book.Contents.AddRange(book.Chapters.Select(c => new TocItem(c.Title, c.Path)));
            return book;
        }
        catch { book.Dispose(); throw; }
    }

    private static XDocument ReadXml(string path)
    {
        using var reader = XmlReader.Create(path, new XmlReaderSettings { DtdProcessing = DtdProcessing.Ignore, XmlResolver = null, MaxCharactersInDocument = 16 * 1024 * 1024 });
        return XDocument.Load(reader);
    }

    public string LocalPath(string path)
    {
        if (path.Contains(':') || path.Split('/', '\\').Any(p => p is ".." or "." || p.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0))
            throw new InvalidDataException("EPUB内のパスが不正です。");
        var fullPath = Path.GetFullPath(Path.Combine(DirectoryPath, path.Replace('/', Path.DirectorySeparatorChar)));
        if (!fullPath.StartsWith(DirectoryPath + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("EPUBの外部へのパス参照は使用できません。");
        return fullPath;
    }

    private static string Resolve(string basePath, string href, bool fragment = false)
    {
        var root = new Uri("https://epub.invalid/");
        var baseUri = new Uri(root, string.Join('/', basePath.Split('/').Select(Uri.EscapeDataString)));
        var uri = new Uri(baseUri, href);
        if (uri.Scheme != "https" || uri.Host != root.Host || !string.IsNullOrEmpty(uri.Query))
            throw new InvalidDataException("EPUBの外部への参照は使用できません。");
        return Uri.UnescapeDataString(uri.AbsolutePath.TrimStart('/')) + (fragment ? uri.Fragment : "");
    }

    public void Dispose()
    {
        try { Directory.Delete(DirectoryPath, true); }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }
}

using System.Text.Json;
using KomicViewer.Services;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

namespace KomicViewer.Forms;

public sealed class EpubReaderForm : Form
{
    private ToolStrip? _toolbar;
    private readonly WebView2 _web = new() { Dock = DockStyle.Fill };
    private readonly ToolStripComboBox _contents = new() { DropDownStyle = ComboBoxStyle.DropDownList, Width = 280 };
    private readonly ToolStripLabel _position = new("読み込み中…");
    private readonly CancellationTokenSource _lifetime = new();
    private EpubBook? _book;
    private int _chapter;
    private int _fontSize = 20;
    private bool _ready;
    private bool _turning;
    private bool _atEnd;
    private double? _requestedProgress;
    private bool _seeking;
    private ulong _navigationId;
    private readonly string _filePath;

    public int ChapterCount => _book?.Chapters.Count ?? 0;
    public double Progress { get; private set; }
    public event EventHandler? ProgressChanged;
    public bool ContentsFocused => _contents.ComboBox.Focused;

    public async Task GoToProgressAsync(double progress)
    {
        _requestedProgress = Math.Clamp(progress, 0, 1);
        try { await ApplyRequestedProgressAsync(); }
        catch (Exception ex) when (!IsDisposed) { _position.Text = ex.Message; }
    }

    private async Task ApplyRequestedProgressAsync()
    {
        if (!_ready || _seeking || _book == null) return;
        _seeking = true;
        try
        {
            while (_requestedProgress is double progress && _ready)
            {
                var scaled = progress * ChapterCount;
                var chapter = Math.Min((int)scaled, ChapterCount - 1);
                if (chapter != _chapter)
                {
                    _atEnd = false;
                    Navigate(_book.Chapters[chapter].Path);
                    return; // NavigationCompleted applies the latest requested position.
                }
                _requestedProgress = null;
                var fraction = JsonSerializer.Serialize(scaled - chapter);
                await _web.ExecuteScriptAsync($$"""
                    (() => {
                      const mode=getComputedStyle(document.body || document.documentElement).writingMode;
                      const v=mode.startsWith('vertical'); const el=document.scrollingElement;
                      const extent=Math.max(0,v?el.scrollWidth-innerWidth:el.scrollHeight-innerHeight);
                      window.scrollTo({left:v?{{fraction}}*extent*(mode==='vertical-rl'?-1:1):0,
                        top:v?0:{{fraction}}*extent,behavior:'instant'});
                    })()
                    """);
                await ReportPositionAsync();
            }
        }
        finally { _seeking = false; }
    }

    private Task<string> ReportPositionAsync() => _web.ExecuteScriptAsync("window.komicReportPosition?.()");

    public async Task MovePageAsync(int direction)
    {
        try { await TurnAsync(direction); }
        catch (Exception ex) when (!IsDisposed) { _position.Text = ex.Message; }
    }

    public void GoToChapter(int index)
    {
        if (_ready && _book != null)
        {
            _requestedProgress = null;
            _atEnd = false;
            Navigate(_book.Chapters[Math.Clamp(index, 0, _book.Chapters.Count - 1)].Path);
        }
    }

    public EpubReaderForm(string filePath)
    {
        _filePath = filePath;
        Text = "Komic Viewer — EPUB";
        Size = new Size(1000, 800);
        MinimumSize = new Size(600, 400);
        StartPosition = FormStartPosition.CenterParent;
        var toolbar = new ToolStrip
        {
            GripStyle = ToolStripGripStyle.Hidden,
            Dock = DockStyle.Top,
            ForeColor = SystemColors.ControlText,
            BackColor = SystemColors.Control
        };
        _toolbar = toolbar;
        toolbar.Items.Add(_contents);
        AddButton(toolbar, "文字 −", async () => { _fontSize = Math.Max(12, _fontSize - 2); await ApplyStyleAsync(); });
        AddButton(toolbar, "文字 ＋", async () => { _fontSize = Math.Min(48, _fontSize + 2); await ApplyStyleAsync(); });
        toolbar.Items.Add(_position);
        Controls.Add(_web);
        Controls.Add(toolbar);
        _contents.SelectedIndexChanged += (_, _) =>
        {
            if (_ready && _book != null && _contents.SelectedItem is EpubBook.TocItem item)
                Navigate(item.Href);
        };
        Shown += async (_, _) => await LoadBookAsync();
        ResizeEnd += async (_, _) => { if (_ready) { try { await ApplyStyleAsync(); } catch (Exception) when (IsDisposed) { } } };
        _web.Resize += async (_, _) => { if (_ready) { try { await ApplyStyleAsync(); } catch (Exception) when (IsDisposed) { } } };
        FormClosed += (_, _) =>
        {
            _ready = false;
            _lifetime.Cancel();
            _web.Dispose();
            _book?.Dispose();
        };
    }

    public void ApplyTheme(bool isDark)
    {
        var background = isDark ? Color.FromArgb(35, 35, 35) : Color.FromArgb(245, 245, 245);
        var foreground = isDark ? Color.White : Color.Black;
        BackColor = background;
        ForeColor = foreground;
        _web.DefaultBackgroundColor = isDark ? Color.FromArgb(30, 30, 30) : Color.White;
        _contents.BackColor = isDark ? Color.FromArgb(50, 50, 50) : Color.White;
        _contents.ForeColor = foreground;
        if (_toolbar != null)
        {
            _toolbar.BackColor = background;
            _toolbar.ForeColor = foreground;
            _toolbar.Renderer = new ModernToolStripRenderer(isDark);
            foreach (ToolStripItem item in _toolbar.Items) item.ForeColor = foreground;
        }
    }

    private static void AddButton(ToolStrip strip, string text, Func<Task> action)
    {
        var button = new ToolStripButton(text);
        button.Click += async (_, _) =>
        {
            try { await action(); }
            catch (Exception ex) { MessageBox.Show(ex.Message, "EPUB", MessageBoxButtons.OK, MessageBoxIcon.Error); }
        };
        strip.Items.Add(button);
    }

    private async Task LoadBookAsync()
    {
        try
        {
            var book = await Task.Run(() => EpubBook.Open(_filePath, _lifetime.Token));
            if (IsDisposed) { book.Dispose(); return; }
            _book = book;
            Text = $"{book.Title} — Komic Viewer EPUB";
            var environment = await CoreWebView2Environment.CreateAsync(null,
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "KomicViewer", "WebView2"));
            if (IsDisposed) return;
            await _web.EnsureCoreWebView2Async(environment);
            if (IsDisposed) return;
            var core = _web.CoreWebView2;
            // CSP on every local response blocks book scripts while allowing host-installed input handlers.
            core.Settings.IsScriptEnabled = true;
            core.Settings.AreHostObjectsAllowed = false;
            core.Settings.AreDefaultContextMenusEnabled = false;
            core.Settings.AreDevToolsEnabled = false;
            core.AddWebResourceRequestedFilter("*", CoreWebView2WebResourceContext.All);
            core.WebResourceRequested += (_, e) =>
            {
                if (IsBookUri(e.Request.Uri))
                {
                    try
                    {
                        var path = book.LocalPath(Uri.UnescapeDataString(new Uri(e.Request.Uri).AbsolutePath.TrimStart('/')));
                        var mime = Path.GetExtension(path).ToLowerInvariant() switch
                        {
                            ".xhtml" or ".xht" => "application/xhtml+xml",
                            ".html" or ".htm" => "text/html",
                            ".css" => "text/css",
                            ".svg" => "image/svg+xml",
                            ".png" => "image/png",
                            ".jpg" or ".jpeg" => "image/jpeg",
                            ".gif" => "image/gif",
                            ".webp" => "image/webp",
                            ".avif" => "image/avif",
                            ".woff" => "font/woff",
                            ".woff2" => "font/woff2",
                            ".ttf" => "font/ttf",
                            ".otf" => "font/otf",
                            _ => "application/octet-stream"
                        };
                        const string policy = "default-src 'none'; script-src 'none'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'self' data:; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'";
                        e.Response = environment.CreateWebResourceResponse(File.OpenRead(path), 200, "OK",
                            $"Content-Type: {mime}\r\nContent-Security-Policy: {policy}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff");
                    }
                    catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException)
                    {
                        e.Response = environment.CreateWebResourceResponse(null, 404, "Not Found", "");
                    }
                }
                else if (!e.Request.Uri.StartsWith("data:", StringComparison.OrdinalIgnoreCase))
                    e.Response = environment.CreateWebResourceResponse(null, 403, "Blocked", "");
            };
            core.NavigationStarting += (_, e) => { if (!IsBookUri(e.Uri)) e.Cancel = true; else { _ready = false; _navigationId = e.NavigationId; } };
            core.NewWindowRequested += (_, e) => e.Handled = true;
            core.DownloadStarting += (_, e) => e.Cancel = true;
            core.PermissionRequested += (_, e) => e.State = CoreWebView2PermissionState.Deny;
            core.WebMessageReceived += async (_, e) =>
            {
                if (!IsBookUri(e.Source)) return;
                try
                {
                    var message = e.TryGetWebMessageAsString();
                    if (message is "next" or "prev") await TurnAsync(message == "next" ? 1 : -1);
                    else if (_ready && !_requestedProgress.HasValue && message.StartsWith("position:") &&
                        double.TryParse(message.AsSpan(9), System.Globalization.NumberStyles.Float,
                            System.Globalization.CultureInfo.InvariantCulture, out var fraction) && double.IsFinite(fraction))
                    {
                        Progress = (_chapter + Math.Clamp(fraction, 0, 1)) / ChapterCount;
                        _position.Text = $"章 {_chapter + 1} / {ChapterCount}";
                        ProgressChanged?.Invoke(this, EventArgs.Empty);
                    }
                }
                catch (Exception) { /* Navigation can invalidate a pending key event. */ }
            };
            core.NavigationCompleted += async (_, e) =>
            {
                if (IsDisposed || e.NavigationId != _navigationId) return;
                if (!e.IsSuccess) { _position.Text = "本文を表示できませんでした"; return; }
                var path = Uri.UnescapeDataString(new Uri(core.Source).AbsolutePath.TrimStart('/'));
                var index = book.Chapters.FindIndex(c => c.Path == path);
                if (index >= 0) _chapter = index;
                try { await ApplyStyleAsync(); }
                catch (Exception) when (IsDisposed || _lifetime.IsCancellationRequested) { return; }
                if (IsDisposed || e.NavigationId != _navigationId) return;
                var tocIndex = book.Contents.FindIndex(c => c.Href.Split('#')[0] == path);
                if (tocIndex >= 0) _contents.SelectedIndex = tocIndex;
                _ready = true;
                if (_atEnd) { _atEnd = false; await ScrollEndAsync(); }
                await ApplyRequestedProgressAsync();
                if (_ready) await ReportPositionAsync();
                _position.Text = $"章 {_chapter + 1} / {book.Chapters.Count}";
            };
            _contents.Items.AddRange(book.Contents.Cast<object>().ToArray());
            Navigate(book.Chapters[0].Path);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            if (IsDisposed) return;
            _position.Text = "読み込み失敗";
            MessageBox.Show(this, $"EPUBを開けませんでした。\n{ex.Message}\n\n表示にはMicrosoft Edge WebView2 Runtimeが必要です。", "EPUB", MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
    }

    private static bool IsBookUri(string address) => Uri.TryCreate(address, UriKind.Absolute, out var uri) && uri.Scheme == "https" && uri.Host == "epub.invalid" && uri.IsDefaultPort;

    private void Navigate(string href)
    {
        if (_book == null) return;
        var parts = href.Split('#', 2);
        _book.LocalPath(parts[0]); // Validate before mapping the resource.
        _ready = false;
        _web.CoreWebView2.Navigate("https://epub.invalid/" + string.Join('/', parts[0].Split('/').Select(Uri.EscapeDataString)) + (parts.Length == 2 ? "#" + parts[1] : ""));
    }

    private async Task ApplyStyleAsync()
    {
        if (_web.CoreWebView2 == null || IsDisposed) return;
        var fixedPage = _book?.Chapters[_chapter].FixedLayout == true;
        await _web.ExecuteScriptAsync($$"""
            (() => {
              let style = document.getElementById('komic-reader-style');
              if (!style) { style = document.createElementNS('http://www.w3.org/1999/xhtml','style'); style.id='komic-reader-style'; document.documentElement.appendChild(style); }
              if ({{(fixedPage ? "true" : "false")}}) {
                const vp=document.querySelector('meta[name="viewport"]')?.content || "";
                const w=Number(vp.match(/width\s*=\s*([\d.]+)/)?.[1]); const h=Number(vp.match(/height\s*=\s*([\d.]+)/)?.[1]);
                if(w>0 && h>0) { document.documentElement.style.width=w+'px'; document.documentElement.style.height=h+'px'; document.documentElement.style.zoom=Math.min(innerWidth/w,innerHeight/h); }
                style.textContent="html { background:#faf8f2; }";
              } else style.textContent = `html { background:#faf8f2; color:#222; } body { font-size:{{_fontSize}}px !important; line-height:1.8; padding:20px; margin:0 auto; box-sizing:border-box; } img, svg { max-width:100%; max-height:calc(100vh - 48px); object-fit:contain; }`;
              if (!window.komicKeys) { window.komicKeys=true; document.addEventListener('keydown', e => {
                if (e.key==='PageDown'||e.key===' '||e.key==='PageUp') { e.preventDefault(); window.chrome.webview.postMessage(e.key==='PageUp'?'prev':'next'); }
              }); }
              if (!window.komicWheel) {
                window.komicWheel=true;
                let accumulated=0, lastWheel=0, lastTurn=-Infinity;
                document.addEventListener('wheel', e => {
                  if (e.ctrlKey || !e.deltaY) return;
                  e.preventDefault();
                  const now=performance.now();
                  if(now-lastWheel>180 || Math.sign(accumulated)!==Math.sign(e.deltaY)) accumulated=0;
                  lastWheel=now;
                  accumulated+=e.deltaY*(e.deltaMode===1?16:e.deltaMode===2?innerHeight:1);
                  if(Math.abs(accumulated)>=40 && now-lastTurn>=140) {
                    window.chrome.webview.postMessage(accumulated>0?'next':'prev');
                    accumulated=0; lastTurn=now;
                  }
                }, {passive:false});
                window.komicReportPosition=() => {
                  const v=getComputedStyle(document.body || document.documentElement).writingMode.startsWith('vertical');
                  const el=document.scrollingElement;
                  const extent=Math.max(0,v?el.scrollWidth-innerWidth:el.scrollHeight-innerHeight);
                  const position=v?Math.abs(window.scrollX):window.scrollY;
                  window.chrome.webview.postMessage('position:'+(extent>0?Math.min(1,position/extent):0));
                };
                let pending=false;
                window.addEventListener('scroll', () => {
                  if(pending) return; pending=true;
                  requestAnimationFrame(() => { pending=false; window.komicReportPosition(); });
                });
              }
              window.komicReportPosition();
            })()
            """);
    }

    private Task<string> ScrollEndAsync() => _web.ExecuteScriptAsync("(() => { const mode=getComputedStyle(document.body).writingMode; const v=mode.startsWith('vertical'); window.scrollTo(v?(mode==='vertical-rl'?-1:1)*document.documentElement.scrollWidth:0,v?0:document.documentElement.scrollHeight); })()");

    private async Task TurnAsync(int direction)
    {
        if (!_ready || _turning || _seeking || _requestedProgress.HasValue || _book == null) return;
        _turning = true;
        try
        {
            var result = await _web.ExecuteScriptAsync($$"""
                (() => {
                  const v=getComputedStyle(document.body).writingMode.startsWith('vertical');
                  const rl=getComputedStyle(document.body).writingMode==='vertical-rl';
                  const el=document.scrollingElement;
                  const position=v?Math.abs(window.scrollX):window.scrollY;
                  const extent=v?el.scrollWidth-innerWidth:el.scrollHeight-innerHeight;
                  const step=(v?innerWidth:innerHeight)*0.85;
                  const end={{direction}} > 0 ? position>=extent-2 : position<=2;
                  if (!end) window.scrollBy(v?{{direction}}*step*(rl?-1:1):0,v?0:{{direction}}*step);
                  return end;
                })()
                """);
            if (JsonSerializer.Deserialize<bool>(result))
            {
                var next = _chapter + direction;
                if (next >= 0 && next < _book.Chapters.Count)
                {
                    _atEnd = direction < 0;
                    Navigate(_book.Chapters[next].Path);
                }
            }
        }
        finally { _turning = false; }
    }
}

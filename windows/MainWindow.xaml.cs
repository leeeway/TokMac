using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation.Peers;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Shell;
using System.Windows.Threading;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.Wpf;
using Microsoft.Win32;

namespace TokMac
{
    public partial class MainWindow : Window
    {
        [DllImport("dwmapi.dll")]
        private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);
        private const int DWMWA_USE_IMMERSIVE_DARK_MODE = 20;

        private bool isCompactMode = false;
        private Guid layoutChange;
        private bool isFullScreen;
        private WindowState savedWindowState;
        private WindowStyle savedWindowStyle;
        private ResizeMode savedResizeMode;
        private Rect savedBounds;
        private GridLength savedToolbarHeight;
        private string? currentDownloadedFilePath;
        private Guid? activeDownloadID;
        private BlobRequest? pendingBlob;
        private bool isCommittingDownload;
        private CoreWebView2? browser;
        private Uri? lastTrustedPage;
        private bool initializingBrowser;
        private bool closing;
        private bool recreateBrowser;
        private DateTimeOffset lastBrowserRecovery;
        private readonly WatchLaterStore watchLater = new(Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "TokMac", "watch-later.json"));
        private readonly DispatcherTimer videoActionTimer = new() { Interval = TimeSpan.FromSeconds(3) };
        private readonly HashSet<string> loadingThumbnails = [];
        private WatchLaterWindow? watchLaterWindow;
        private (SavedVideo Video, ulong? Navigation)? pendingWatchLaterDetails;

        private sealed class BlobRequest
        {
            public required string Url { get; init; }
            public required string TemporaryPath { get; init; }
            public CoreWebView2DownloadOperation? Operation { get; set; }
            public TaskCompletionSource<DownloadProgressTimeout> Started { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
            public TaskCompletionSource<bool> Completed { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
            public EventHandler<object>? ProgressHandler { get; set; }
            public EventHandler<object>? StateHandler { get; set; }
        }
        private DispatcherTimer? autoDismissTimer;
        private CancellationTokenSource? downloadCts;

        public MainWindow()
        {
            InitializeComponent();
            Loaded += MainWindow_Loaded;
            PreviewKeyDown += MainWindow_KeyDown;
            videoActionTimer.Tick += (_, _) =>
            {
                videoActionTimer.Stop();
                videoActionStatus.Visibility = Visibility.Collapsed;
            };
            Closed += (_, _) =>
            {
                closing = true;
                browser = null;
                downloadCts?.Cancel();
                autoDismissTimer?.Stop();
                videoActionTimer.Stop();
                webView.Dispose();
            };
        }

        private async void MainWindow_Loaded(object sender, RoutedEventArgs e)
        {
            EnableDarkModeTitleBar();
            await InitializeWebView();
        }

        private void EnableDarkModeTitleBar()
        {
            try
            {
                var helper = new WindowInteropHelper(this);
                int darkMode = 1;
                DwmSetWindowAttribute(helper.Handle, DWMWA_USE_IMMERSIVE_DARK_MODE, ref darkMode, sizeof(int));
            }
            catch { }
        }

        private async Task InitializeWebView()
        {
            if (closing || initializingBrowser) return;
            initializingBrowser = true;
            try
            {
                string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
                string userDataFolder = Path.Combine(localAppData, "TokMac", "WebView2Data");
                Directory.CreateDirectory(userDataFolder);

                var environment = await CoreWebView2Environment.CreateAsync(null, userDataFolder);
                if (closing) return;
                await webView.EnsureCoreWebView2Async(environment);
                if (closing) return;
                var core = webView.CoreWebView2;

                core.Settings.IsStatusBarEnabled = false;
                core.Settings.AreDevToolsEnabled = true;
                core.Settings.UserAgent =
                    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36 Edg/131.0.0.0";

                using var scriptStream = typeof(MainWindow).Assembly.GetManifestResourceStream("TokMac.tokmac.js")
                    ?? throw new InvalidOperationException("Missing bundled tokmac.js");
                using var scriptReader = new StreamReader(scriptStream);
                string script = await scriptReader.ReadToEndAsync();
                if (closing) return;
                await core.AddScriptToExecuteOnDocumentCreatedAsync(script);
                if (closing) return;
                core.Settings.IsWebMessageEnabled = false;
                core.DownloadStarting += CoreWebView2_DownloadStarting;
                core.ContextMenuRequested += (_, args) =>
                {
                    var download = environment.CreateContextMenuItem("下载当前视频 (Ctrl+S)", null, CoreWebView2ContextMenuItemKind.Command);
                    download.CustomItemSelected += async (_, _) => await TriggerVideoDownloadAsync();
                    var save = environment.CreateContextMenuItem("加入稍后看", null, CoreWebView2ContextMenuItemKind.Command);
                    save.CustomItemSelected += async (_, _) => await SaveCurrentVideoAsync();
                    var copy = environment.CreateContextMenuItem("复制当前视频链接", null, CoreWebView2ContextMenuItemKind.Command);
                    copy.CustomItemSelected += async (_, _) => await CopyCurrentVideoLinkAsync();
                    args.MenuItems.Insert(0, copy);
                    args.MenuItems.Insert(0, save);
                    args.MenuItems.Insert(0, download);
                };
                core.SourceChanged += (_, _) =>
                {
                    if (browser == core && Uri.TryCreate(core.Source, UriKind.Absolute, out var page) &&
                        DownloadFile.IsTrustedPage(page)) lastTrustedPage = page;
                };
                core.NavigationStarting += (_, args) =>
                {
                    if (browser != core || pendingWatchLaterDetails is not { } pending || pending.Navigation == args.NavigationId) return;
                    if (SavedVideo.Parse(args.Uri)?.Url == pending.Video.Url)
                        pendingWatchLaterDetails = (pending.Video, args.NavigationId);
                };
                core.NavigationCompleted += (_, args) =>
                {
                    if (browser != core) return;
                    if (args.IsSuccess) browserStatus.Visibility = Visibility.Collapsed;
                    else if (args.WebErrorStatus != CoreWebView2WebErrorStatus.OperationCanceled)
                        ShowBrowserError("页面加载失败，请重试。");
                    if (pendingWatchLaterDetails is { } pending && pending.Navigation == args.NavigationId)
                    {
                        pendingWatchLaterDetails = null;
                        if (args.IsSuccess && SavedVideo.Parse(core.Source)?.Url == pending.Video.Url)
                            _ = RefreshSavedVideoAsync(pending.Video);
                    }
                };
                core.ProcessFailed += (_, args) =>
                {
                    var kind = args.ProcessFailedKind;
                    // Return to WebView2 before disposing or reloading a control.
                    Dispatcher.BeginInvoke(new Action(() => BrowserProcessFailed(core, kind)));
                };
                browser = core;
                recreateBrowser = false;
                core.Navigate(lastTrustedPage?.AbsoluteUri ?? "https://www.tiktok.com/");
            }
            catch (Exception ex)
            {
                browser = null;
                recreateBrowser = true;
                if (!closing) ShowBrowserError($"浏览器初始化失败，请确认已安装 WebView2 Runtime。\n{ex.Message}");
            }
            finally { initializingBrowser = false; }
        }

        private void ShowBrowserError(string message)
        {
            browserStatusText.Text = message;
            browserStatus.Visibility = Visibility.Visible;
        }

        private void BrowserProcessFailed(CoreWebView2 source, CoreWebView2ProcessFailedKind kind)
        {
            if (closing || browser != source) return;
            if (kind is not (CoreWebView2ProcessFailedKind.BrowserProcessExited or
                CoreWebView2ProcessFailedKind.RenderProcessExited)) return;

            if (!isCommittingDownload) downloadCts?.Cancel();
            if (kind == CoreWebView2ProcessFailedKind.BrowserProcessExited)
            {
                recreateBrowser = true;
                browser = null;
            }
            if (DateTimeOffset.UtcNow - lastBrowserRecovery < TimeSpan.FromSeconds(30))
            {
                ShowBrowserError("网页进程反复退出，请重新加载。");
                return;
            }
            lastBrowserRecovery = DateTimeOffset.UtcNow;
            ShowBrowserError("网页进程已退出，正在恢复。");
            _ = RecoverBrowserAsync();
        }

        private async Task RecoverBrowserAsync()
        {
            if (closing || initializingBrowser) return;
            if (!recreateBrowser && browser is { } core)
            {
                try { core.Reload(); }
                catch (Exception)
                {
                    browser = null;
                    recreateBrowser = true;
                    ShowBrowserError("网页无法刷新，请重新加载浏览器。");
                }
                return;
            }
            ReplaceBrowserControl();
            await InitializeWebView();
        }

        internal void ReplaceBrowserControl()
        {
            var oldView = webView;
            var replacement = new WebView2CompositionControl();
            browser = null;
            webHost.Children.Remove(oldView);
            webView = replacement;
            webHost.Children.Insert(0, replacement);
            try { oldView.Dispose(); }
            catch (Exception error) when (error is COMException or InvalidOperationException)
            {
                Debug.WriteLine(error); // Native process may already have released the control.
            }
        }

        private void CoreWebView2_DownloadStarting(object? sender, CoreWebView2DownloadStartingEventArgs e)
        {
            var request = pendingBlob;
            var operation = e.DownloadOperation;
            // Only the exact Blob selected by the user may use the pre-approved destination.
            if (sender != browser || request == null || request.Operation != null || operation.Uri != request.Url ||
                !DownloadFile.IsTrustedPage(webView.Source) || downloadCts?.IsCancellationRequested != false)
            {
                e.Cancel = true;
                e.Handled = true;
                return;
            }
            if (!DownloadFile.IsVideoMime(operation.MimeType, allowEmpty: true))
            {
                e.Cancel = true;
                e.Handled = true;
                request.Started.TrySetException(new IOException("视频流返回了不支持的内容类型"));
                return;
            }
            request.Operation = operation;
            var transferTimeout = new DownloadProgressTimeout(TimeSpan.FromSeconds(30), TimeProvider.System);
            e.Handled = true;
            e.ResultFilePath = request.TemporaryPath;
            request.ProgressHandler = (_, _) =>
            {
                if (pendingBlob != request || downloadCts?.IsCancellationRequested != false) return;
                long received = operation.BytesReceived;
                transferTimeout.RecordBytes(received);
                long total = (long)Math.Min(operation.TotalBytesToReceive ?? 0, (ulong)long.MaxValue);
                if (total > 0) UpdateHUDProgress((double)received / total, received, total);
            };
            request.StateHandler = (_, _) =>
            {
                if (operation.State == CoreWebView2DownloadState.Completed) request.Completed.TrySetResult(true);
                else if (operation.State == CoreWebView2DownloadState.Interrupted)
                    request.Completed.TrySetException(new IOException("视频流下载中断: " + operation.InterruptReason));
            };
            operation.BytesReceivedChanged += request.ProgressHandler;
            operation.StateChanged += request.StateHandler;
            request.Started.TrySetResult(transferTimeout);
        }

        // MARK: - Actions
        private void WatchLaterMenu_Click(object sender, RoutedEventArgs e)
        {
            var button = (Button)sender;
            button.ContextMenu.PlacementTarget = button;
            button.ContextMenu.IsOpen = true;
        }

        private async void SaveVideo_Click(object sender, RoutedEventArgs e) => await SaveCurrentVideoAsync();
        private async void CopyVideoLink_Click(object sender, RoutedEventArgs e) => await CopyCurrentVideoLinkAsync();
        private async void ShowWatchLater_Click(object sender, RoutedEventArgs e) => await ShowWatchLaterAsync();

        private async Task<T?> ReadVideoScriptAsync<T>(string script) where T : class
        {
            var core = browser;
            var page = webView.Source;
            if (core != null && DownloadFile.IsTrustedPage(page) && browserStatus.Visibility != Visibility.Visible)
            {
                try
                {
                    string result = await core.ExecuteScriptAsync(script);
                    if (!closing && core == browser && Equals(webView.Source, page))
                        return JsonSerializer.Deserialize<T>(result, JsonSerializerOptions.Web);
                }
                catch (Exception error) when (error is COMException or InvalidOperationException or JsonException)
                {
                    Debug.WriteLine(error);
                }
            }
            return null;
        }

        private async Task SaveCurrentVideoAsync()
        {
            var details = await ReadVideoScriptAsync<WatchLaterDetails>("window.tokmacWatchLaterDetails?.() ?? null");
            if (details?.Video is not { } video)
            {
                ShowVideoActionStatus("当前视频没有可用链接");
                return;
            }
            try
            {
                ShowVideoActionStatus(watchLater.Add(video) ? "已加入稍后看" : "视频已在稍后看中");
                watchLaterWindow?.Reload();
                _ = LoadThumbnailAsync(details.ThumbnailUrl, video.Id);
            }
            catch (Exception error)
            {
                Debug.WriteLine(error);
                ShowVideoActionStatus("无法保存到稍后看");
            }
        }

        private async Task CopyCurrentVideoLinkAsync()
        {
            string? link = await ReadVideoScriptAsync<string>("window.tokmacCurrentVideoLink?.() ?? null");
            if (SavedVideo.Parse(link) is not { } video)
            {
                ShowVideoActionStatus("当前视频没有可用链接");
                return;
            }
            try
            {
                Clipboard.SetText(video.Url.AbsoluteUri);
                ShowVideoActionStatus("已复制当前视频链接");
            }
            catch (ExternalException error)
            {
                Debug.WriteLine(error);
                ShowVideoActionStatus("无法写入剪贴板");
            }
        }

        private async Task ShowWatchLaterAsync()
        {
            if (watchLaterWindow != null) return;
            var dialog = new WatchLaterWindow(watchLater) { Owner = this };
            watchLaterWindow = dialog;
            bool? result;
            try { result = dialog.ShowDialog(); }
            finally { watchLaterWindow = null; }
            if (result != true || dialog.SelectedVideo is not { } video) return;
            lastTrustedPage = video.Url;
            pendingWatchLaterDetails = video.NeedsDetails ? (video, null) : null;
            try
            {
                if (browser is { } core) core.Navigate(video.Url.AbsoluteUri);
                else await RecoverBrowserAsync();
            }
            catch (Exception error) when (error is COMException or InvalidOperationException)
            {
                Debug.WriteLine(error);
                ShowBrowserError("视频无法打开，请重新加载。");
            }
        }

        private async Task RefreshSavedVideoAsync(SavedVideo saved)
        {
            string link = JsonSerializer.Serialize(saved.Url.AbsoluteUri);
            var details = await ReadVideoScriptAsync<WatchLaterDetails>($"window.tokmacWatchLaterDetails?.({link}) ?? null");
            if (details?.Video is not { } video || video.Url != saved.Url) return;
            try
            {
                watchLater.Refresh(video);
                watchLaterWindow?.Reload();
                if (saved.Thumbnail == null) await LoadThumbnailAsync(details.ThumbnailUrl, video.Id);
            }
            catch (Exception error) { Debug.WriteLine(error); }
        }

        private async Task LoadThumbnailAsync(string? url, string id)
        {
            if (url == null || !loadingThumbnails.Add(id)) return;
            try
            {
                var data = await WatchLaterThumbnails.FetchAsync(url);
                if (closing || data == null) return;
                watchLater.RefreshThumbnail(id, data);
                watchLaterWindow?.Reload();
            }
            catch (Exception error) { Debug.WriteLine(error); }
            finally { loadingThumbnails.Remove(id); }
        }

        private void ShowVideoActionStatus(string message)
        {
            if (closing) return;
            videoActionText.Text = message;
            videoActionStatus.Visibility = Visibility.Visible;
            UIElementAutomationPeer.CreatePeerForElement(videoActionText)?.RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
            videoActionTimer.Stop();
            videoActionTimer.Start();
        }

        private async void BtnDownload_Click(object sender, RoutedEventArgs e)
        {
            await TriggerVideoDownloadAsync();
        }

        private async Task TriggerVideoDownloadAsync()
        {
            var core = browser;
            if (core == null || activeDownloadID != null || browserStatus.Visibility == Visibility.Visible ||
                !DownloadFile.IsTrustedPage(webView.Source)) return;
            var id = Guid.NewGuid();
            activeDownloadID = id;
            using var cts = new CancellationTokenSource();
            downloadCts = cts;
            btnDownload.IsEnabled = false;
            try
            {
                var page = webView.Source;
                var (_, author) = await ResolveVideoDownloadAsync(core, page, id, refresh: false, cts.Token);
                foreach (char c in Path.GetInvalidFileNameChars()) author = author.Replace(c, '_');
                var dialog = new SaveFileDialog
                {
                    Title = "选择保存视频的位置",
                    Filter = "视频文件 (*.mp4;*.mov;*.webm)|*.mp4;*.mov;*.webm|所有文件 (*.*)|*.*",
                    FileName = $"{author}_{DateTimeOffset.UtcNow.ToUnixTimeSeconds()}.mp4",
                    InitialDirectory = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads")
                };
                if (dialog.ShowDialog(this) != true) return;
                var (url, _) = await ResolveVideoDownloadAsync(core, page, id, refresh: true, cts.Token);
                var savedPath = url.Scheme == "blob"
                    ? await PerformBlobDownloadAsync(core, url.AbsoluteUri, dialog.FileName, cts.Token)
                    : await PerformDirectDownloadAsync(core, url.AbsoluteUri, dialog.FileName, cts.Token);
                FinishHUD(savedPath);
            }
            catch (OperationCanceledException) { HideHUD(); }
            catch (Exception) when (cts.IsCancellationRequested) { HideHUD(); }
            catch (Exception ex) { ShowHUDError("下载失败: " + ex.Message); }
            finally
            {
                if (activeDownloadID == id)
                {
                    activeDownloadID = null;
                    downloadCts = null;
                    isCommittingDownload = false;
                    btnDownload.IsEnabled = true;
                }
            }
        }

        private async Task<(Uri Url, string Author)> ResolveVideoDownloadAsync(CoreWebView2 core, Uri? page,
            Guid id, bool refresh, CancellationToken cancellation)
        {
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
            deadline.CancelAfter(TimeSpan.FromSeconds(15));
            bool reuse = refresh;
            try
            {
                while (true)
                {
                    deadline.Token.ThrowIfCancellationRequested();
                    if (browser != core || webView.Source != page)
                        throw new IOException("页面已切换，请重新选择视频");
                    string script = $"window.tokmacGetVideoDownloadInfo?.('{id:D}', {(reuse ? "true" : "false")}) ?? null";
                    string json = await core.ExecuteScriptAsync(script).WaitAsync(deadline.Token);
                    if (browser != core || webView.Source != page)
                        throw new IOException("页面已切换，请重新选择视频");
                    using var doc = JsonDocument.Parse(json);
                    var info = doc.RootElement;
                    if (info.ValueKind == JsonValueKind.Object)
                    {
                        if (info.TryGetProperty("waiting", out var waiting) && waiting.ValueKind == JsonValueKind.True)
                        {
                            reuse = true;
                            await Task.Delay(80, deadline.Token);
                            continue;
                        }
                        if (info.TryGetProperty("url", out var value) && value.ValueKind == JsonValueKind.String &&
                            Uri.TryCreate(value.GetString(), UriKind.Absolute, out var url) && DownloadFile.IsVideoSource(url, page))
                        {
                            string author = info.TryGetProperty("author", out var name) && name.ValueKind == JsonValueKind.String
                                ? name.GetString() ?? "TikTok" : "TikTok";
                            return (url, author);
                        }
                    }
                    throw new IOException(refresh ? "原视频地址已失效，请在原视频上重新下载" : "请等待视频和布局稳定后再尝试下载");
                }
            }
            catch (OperationCanceledException) when (!cancellation.IsCancellationRequested)
            {
                throw new TimeoutException("获取视频地址超时，请重试");
            }
        }

        private async Task<string> CommitDownloadAsync(string temporary, string destination, CancellationToken token)
        {
            token.ThrowIfCancellationRequested();
            isCommittingDownload = true;
            return await Task.Run(() => DownloadFile.Commit(temporary, destination));
        }

        private async Task<string> PerformDirectDownloadAsync(CoreWebView2 core, string url, string destination, CancellationToken token)
        {
            string temporary = DownloadFile.TemporaryPath(destination);
            ShowHUDStart(Path.GetFileName(destination));
            try
            {
                using var client = new DownloadHttpClient();
                using var response = await client.GetAsync(new Uri(url), core.Settings.UserAgent,
                    async target =>
                    {
                        var cookies = await core.CookieManager.GetCookiesAsync(target.AbsoluteUri).WaitAsync(token);
                        return string.Join("; ", System.Linq.Enumerable.Select(cookies, c => c.Name + "=" + c.Value));
                    }, token);
                DownloadHttpClient.ValidateVideoResponse(response);
                long? expectedBytes = response.Content.Headers.ContentLength;
                long total = expectedBytes ?? 0;
                await using (var input = await response.Content.ReadAsStreamAsync(token))
                await using (var output = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None, 65536, true))
                {
                    var lastUpdate = Stopwatch.StartNew();
                    await DownloadHttpClient.CopyBodyAsync(input, output, expectedBytes, written =>
                    {
                        if (total > 0 && (lastUpdate.ElapsedMilliseconds >= 100 || written == total))
                        {
                            UpdateHUDProgress((double)written / total, written, total);
                            lastUpdate.Restart();
                        }
                    }, TimeSpan.FromSeconds(30), token);
                    await output.FlushAsync(token);
                }
                return await CommitDownloadAsync(temporary, destination, token);
            }
            finally { DownloadFile.Cleanup(temporary); }
        }

        private async Task<string> PerformBlobDownloadAsync(CoreWebView2 core, string url, string destination, CancellationToken token)
        {
            var request = new BlobRequest { Url = url, TemporaryPath = DownloadFile.TemporaryPath(destination) };
            pendingBlob = request;
            ShowHUDIndeterminate("正在提取视频流...", Path.GetFileName(destination));
            try
            {
                DownloadProgressTimeout transferTimeout;
                using (var startDeadline = CancellationTokenSource.CreateLinkedTokenSource(token))
                {
                    startDeadline.CancelAfter(TimeSpan.FromSeconds(15));
                    try
                    {
                        // JSON encoding also handles apostrophes, backslashes, and line breaks.
                        await core.ExecuteScriptAsync($"window.tokmacDownloadBlob({JsonSerializer.Serialize(url)});")
                            .WaitAsync(startDeadline.Token);
                        transferTimeout = await request.Started.Task.WaitAsync(startDeadline.Token);
                    }
                    catch (OperationCanceledException) when (!token.IsCancellationRequested)
                    {
                        throw new TimeoutException("启动视频下载超时，请重试");
                    }
                }
                await transferTimeout.WaitAsync(request.Completed.Task, token);
                return await CommitDownloadAsync(request.TemporaryPath, destination, token);
            }
            finally
            {
                if (pendingBlob == request) pendingBlob = null;
                try
                {
                    if (request.Operation is { } operation)
                    {
                        try
                        {
                            if (operation.State == CoreWebView2DownloadState.InProgress)
                            {
                                operation.Cancel();
                                await request.Completed.Task.WaitAsync(TimeSpan.FromSeconds(5));
                            }
                        }
                        finally
                        {
                            operation.BytesReceivedChanged -= request.ProgressHandler;
                            operation.StateChanged -= request.StateHandler;
                        }
                    }
                }
                catch (Exception error) when (error is IOException or TimeoutException or COMException or InvalidOperationException)
                {
                    // Cleanup must preserve the original cancellation or timeout.
                }
                finally
                {
                    DownloadFile.Cleanup(request.TemporaryPath);
                }
            }
        }

        // MARK: - HUD UI Controls
        private void ShowHUDStart(string filename)
        {
            autoDismissTimer?.Stop();
            currentDownloadedFilePath = null;

            hudIcon.Text = "⬇️";
            hudTitle.Text = "正在下载视频 (0%)...";
            hudSubtitle.Text = filename;
            hudProgressBar.IsIndeterminate = false;
            hudProgressBar.Value = 0;
            hudProgressBar.Visibility = Visibility.Visible;
            hudRevealBtn.Visibility = Visibility.Collapsed;

            downloadHUD.Visibility = Visibility.Visible;
            taskbarInfo.ProgressState = TaskbarItemProgressState.Indeterminate;
            taskbarInfo.ProgressValue = 0;
            hudProgressBar.IsIndeterminate = true;
        }

        private void UpdateHUDProgress(double fraction, long writtenBytes, long totalBytes)
        {
            fraction = Math.Clamp(fraction, 0, 1);
            hudProgressBar.IsIndeterminate = false;
            taskbarInfo.ProgressState = TaskbarItemProgressState.Normal;
            int percent = (int)(fraction * 100);
            hudTitle.Text = $"正在下载视频 ({percent}%)";
            hudSubtitle.Text = $"{FormatBytes(writtenBytes)} / {FormatBytes(totalBytes)}";
            hudProgressBar.Value = percent;

            taskbarInfo.ProgressValue = fraction;
        }

        private void ShowHUDIndeterminate(string title, string subtitle)
        {
            autoDismissTimer?.Stop();
            currentDownloadedFilePath = null;
            hudIcon.Text = "⬇️";
            hudTitle.Text = title;
            hudSubtitle.Text = subtitle;
            hudProgressBar.IsIndeterminate = true;
            hudProgressBar.Visibility = Visibility.Visible;
            hudRevealBtn.Visibility = Visibility.Collapsed;

            downloadHUD.Visibility = Visibility.Visible;
            taskbarInfo.ProgressState = TaskbarItemProgressState.Indeterminate;
        }

        private void FinishHUD(string filePath)
        {
            currentDownloadedFilePath = filePath;
            hudIcon.Text = "🎉";
            hudTitle.Text = "视频下载完成！";
            hudSubtitle.Text = Path.GetFileName(filePath);
            hudProgressBar.Visibility = Visibility.Collapsed;
            hudRevealBtn.Visibility = Visibility.Visible;

            taskbarInfo.ProgressState = TaskbarItemProgressState.None;

            try
            {
                System.Media.SystemSounds.Asterisk.Play();
            }
            catch { }

            autoDismissTimer?.Stop();
            autoDismissTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(5) };
            autoDismissTimer.Tick += (s, e) =>
            {
                autoDismissTimer.Stop();
                HideHUD();
            };
            autoDismissTimer.Start();
        }

        private void ShowHUDError(string error)
        {
            hudIcon.Text = "⚠️";
            hudTitle.Text = "下载遇到问题";
            hudSubtitle.Text = error;
            hudProgressBar.Visibility = Visibility.Collapsed;
            hudRevealBtn.Visibility = Visibility.Collapsed;

            downloadHUD.Visibility = Visibility.Visible;
            taskbarInfo.ProgressState = TaskbarItemProgressState.Error;

            autoDismissTimer?.Stop();
            autoDismissTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(4) };
            autoDismissTimer.Tick += (s, e) =>
            {
                autoDismissTimer.Stop();
                HideHUD();
            };
            autoDismissTimer.Start();
        }

        private void HideHUD()
        {
            downloadHUD.Visibility = Visibility.Collapsed;
            taskbarInfo.ProgressState = TaskbarItemProgressState.None;
        }

        private void HudCloseBtn_Click(object sender, RoutedEventArgs e)
        {
            if (!isCommittingDownload)
            {
                downloadCts?.Cancel();
                pendingBlob?.Operation?.Cancel();
            }
            HideHUD();
        }

        private void HudRevealBtn_Click(object sender, RoutedEventArgs e)
        {
            if (!string.IsNullOrEmpty(currentDownloadedFilePath) && File.Exists(currentDownloadedFilePath))
            {
                Process.Start("explorer.exe", $"/select,\"{currentDownloadedFilePath}\"");
            }
            HideHUD();
        }

        private string FormatBytes(long bytes)
        {
            string[] sizes = { "B", "KB", "MB", "GB" };
            double len = bytes;
            int order = 0;
            while (len >= 1024 && order < sizes.Length - 1)
            {
                order++;
                len /= 1024;
            }
            return $"{len:0.#} {sizes[order]}";
        }

        // MARK: - Toolbar Actions
        private void BtnPin_Click(object sender, RoutedEventArgs e)
        {
            Topmost = !Topmost;
            btnPin.Content = Topmost ? "📌 已置顶" : "📌 置顶";
            btnPin.Background = Topmost ? System.Windows.Media.Brushes.DarkSlateGray : (System.Windows.Media.Brush)FindResource("BarDark");
        }

        private async void BtnLayout_Click(object sender, RoutedEventArgs e) => await SetLayoutAsync(!isCompactMode);

        private async Task SetLayoutAsync(bool compact)
        {
            isCompactMode = compact;
            btnLayout.Content = compact ? "💻 桌面模式" : "📱 竖屏小窗";
            var token = Guid.NewGuid();
            layoutChange = token;
            var core = browser;
            if (core != null && DownloadFile.IsTrustedPage(webView.Source))
                await RunLayoutScriptAsync(core, $"window.tokmacBeginLayoutChange?.('{token:D}')");
            if (closing || layoutChange != token) return;

            if (isFullScreen) ToggleFullScreen();
            Width = compact ? 520 : 1080;
            Height = compact ? 840 : 760;
            if (core != null && core == browser)
                await RunLayoutScriptAsync(core, $"window.tokmacFinishLayoutChange?.('{token:D}')");
        }

        private static async Task RunLayoutScriptAsync(CoreWebView2 core, string script)
        {
            try { await core.ExecuteScriptAsync(script).WaitAsync(TimeSpan.FromMilliseconds(250)); }
            catch (Exception error) when (error is COMException or InvalidOperationException or TimeoutException)
            {
                Debug.WriteLine(error);
            }
        }

        private async void BtnReload_Click(object sender, RoutedEventArgs e)
        {
            await RecoverBrowserAsync();
        }

        internal void ToggleFullScreen()
        {
            if (!isFullScreen)
            {
                savedWindowState = WindowState;
                savedWindowStyle = WindowStyle;
                savedResizeMode = ResizeMode;
                savedBounds = WindowState == WindowState.Normal ? new Rect(Left, Top, Width, Height) : RestoreBounds;
                savedToolbarHeight = toolbarRow.Height;
                WindowState = WindowState.Normal;
                WindowStyle = WindowStyle.None;
                ResizeMode = ResizeMode.NoResize;
                toolbarBar.Visibility = Visibility.Collapsed;
                toolbarRow.Height = new GridLength(0);
                WindowState = WindowState.Maximized;
                isFullScreen = true;
            }
            else
            {
                WindowState = WindowState.Normal;
                WindowStyle = savedWindowStyle;
                ResizeMode = savedResizeMode;
                if (!savedBounds.IsEmpty)
                {
                    Left = savedBounds.Left;
                    Top = savedBounds.Top;
                    Width = savedBounds.Width;
                    Height = savedBounds.Height;
                }
                toolbarBar.Visibility = Visibility.Visible;
                toolbarRow.Height = savedToolbarHeight;
                WindowState = savedWindowState;
                isFullScreen = false;
            }
        }

        private async void MainWindow_KeyDown(object sender, KeyEventArgs e)
        {
            if (Keyboard.Modifiers == (ModifierKeys.Control | ModifierKeys.Shift))
            {
                if (e.Key == Key.D)
                {
                    e.Handled = true;
                    await ShowWatchLaterAsync();
                }
                else if (e.Key == Key.L)
                {
                    e.Handled = true;
                    await CopyCurrentVideoLinkAsync();
                }
                return;
            }
            if (Keyboard.Modifiers == ModifierKeys.Control)
            {
                if (e.Key == Key.S)
                {
                    e.Handled = true;
                    await TriggerVideoDownloadAsync();
                }
                else if (e.Key == Key.T)
                {
                    e.Handled = true;
                    BtnPin_Click(sender, e);
                }
                else if (e.Key == Key.D1 || e.Key == Key.NumPad1)
                {
                    e.Handled = true;
                    if (!isCompactMode) await SetLayoutAsync(true);
                }
                else if (e.Key == Key.D2 || e.Key == Key.NumPad2)
                {
                    e.Handled = true;
                    if (isCompactMode) await SetLayoutAsync(false);
                }
                else if (e.Key == Key.R)
                {
                    e.Handled = true;
                    BtnReload_Click(sender, e);
                }
                else if (e.Key == Key.D)
                {
                    e.Handled = true;
                    await SaveCurrentVideoAsync();
                }
            }
            else if (e.Key == Key.F5)
            {
                e.Handled = true;
                BtnReload_Click(sender, e);
            }
            else if (e.Key == Key.Escape && isFullScreen)
            {
                e.Handled = true;
                ToggleFullScreen();
            }
            else if (e.Key == Key.F11)
            {
                e.Handled = true;
                ToggleFullScreen();
            }
        }
    }
}

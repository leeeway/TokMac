import WebKit
import os

@MainActor
final class StartupFeedLoad {
    nonisolated static let url = URL(string: "https://www.tiktok.com/foryou")!
    static let requestTimeout: TimeInterval = 30

    enum Status: Equatable {
        case stalled
        case failed
    }

    private enum Failure: String {
        case requestRejected, navigationError, serverError, blankPage, webProcessTerminated
    }

    private struct Attempt {
        let navigation: WKNavigation
        let isRetry: Bool
        var progress = 0.0
        var requestActivity = 0
        var requestProgress = 0
        var documentCommitted = false
        var documentFinished = false
        var waitingForRequests = false
        var didRetryProbe = false
    }

    private let webView: WKWebView
    private let feedURL: URL
    private let contentGracePeriod: TimeInterval
    private let idleTimeout: TimeInterval
    private let probeTimeout: TimeInterval
    private let probeInterval: TimeInterval
    private let updateStatus: (Status?) -> Void
    private let logger = Logger(subsystem: "cn.leeeway.TokMac", category: "startup")
    private var attempt: Attempt?
    private var exhausted = false
    private var status: Status?
    private var progressObservation: NSKeyValueObservation?
    private var idleCheck: DispatchWorkItem?
    private var contentCheck: DispatchWorkItem?
    private var probeID: UUID?

    var isManagingStartup: Bool { attempt != nil || exhausted }

    init(webView: WKWebView, url: URL = StartupFeedLoad.url, contentGracePeriod: TimeInterval = 12,
         idleTimeout: TimeInterval = 30, probeTimeout: TimeInterval = 3, probeInterval: TimeInterval = 2,
         updateStatus: @escaping (Status?) -> Void) {
        self.webView = webView
        self.feedURL = url
        self.contentGracePeriod = contentGracePeriod
        self.idleTimeout = idleTimeout
        self.probeTimeout = probeTimeout
        self.probeInterval = probeInterval
        self.updateStatus = updateStatus

        webView.configuration.userContentController.addUserScript(
            WKUserScript(source: Self.trackRequestsScript, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        progressObservation = webView.observe(\.estimatedProgress, options: .new) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in self?.observeNavigationProgress() }
        }
    }

    func start() {
        cancel()
        load(isRetry: false)
    }

    func cancel() {
        clearAttempt()
        exhausted = false
        setStatus(nil)
    }

    func navigationStarted(_ navigation: WKNavigation?) {
        if let attempt {
            if attempt.navigation !== navigation { cancel() }
        } else if exhausted, navigation != nil {
            cancel()
        }
    }

    func navigationFinished(_ navigation: WKNavigation?) {
        guard let navigation, attempt?.navigation === navigation else { return }
        attempt?.documentFinished = true
        recordProgress()
        scheduleProbe(for: navigation, after: contentGracePeriod)
    }

    func navigationCommitted(_ navigation: WKNavigation?) {
        guard let navigation, attempt?.navigation === navigation else { return }
        attempt?.documentCommitted = true
    }

    func navigationFailed(_ navigation: WKNavigation?, error: Error) {
        guard !exhausted, let navigation, attempt?.navigation === navigation else { return }
        if (error as? URLError)?.code == .cancelled {
            cancel()
        } else {
            // The process termination delegate accounts for that error once.
            guard (error as? WKError)?.code != .webContentProcessTerminated else { return }
            fail(navigation, reason: .navigationError)
        }
    }

    func receivedServerError() -> Bool {
        guard !exhausted, let navigation = attempt?.navigation else { return false }
        DispatchQueue.main.async { [weak self] in self?.fail(navigation, reason: .serverError) }
        return true
    }

    func processTerminated() -> Bool {
        // A late termination must not restart a startup that already used its retry.
        if exhausted {
            clearAttempt()
            return true
        }
        guard let navigation = attempt?.navigation else { return false }
        fail(navigation, reason: .webProcessTerminated)
        return true
    }

    private func load(isRetry: Bool) {
        let request = URLRequest(url: feedURL,
                                 cachePolicy: isRetry ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy,
                                 timeoutInterval: Self.requestTimeout)
        guard let navigation = webView.load(request) else {
            recover(isRetry: isRetry, reason: .requestRejected)
            return
        }
        attempt = Attempt(navigation: navigation, isRetry: isRetry)
        recordProgress()
    }

    private func observeNavigationProgress() {
        let progress = webView.estimatedProgress
        guard let attempt, progress > attempt.progress else { return }
        self.attempt?.progress = progress
        recordProgress()
    }

    private func recordProgress() {
        guard !exhausted, let navigation = attempt?.navigation else { return }
        setStatus(nil)
        idleCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, attempt?.navigation === navigation else { return }
            setStatus(.stalled)
            if attempt?.documentFinished == false, contentCheck == nil {
                scheduleProbe(for: navigation, after: 0)
            }
        }
        idleCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + idleTimeout, execute: work)
    }

    private func scheduleProbe(for navigation: WKNavigation, after delay: TimeInterval) {
        scheduleContentCheck(after: delay) { [weak self] in self?.checkPage(for: navigation) }
    }

    private func scheduleContentCheck(after delay: TimeInterval, action: @escaping () -> Void) {
        contentCheck?.cancel()
        let work = DispatchWorkItem(block: action)
        contentCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func checkPage(for navigation: WKNavigation) {
        guard let attempt, attempt.navigation === navigation else { return }
        guard attempt.documentCommitted || attempt.documentFinished else {
            scheduleProbe(for: navigation, after: probeInterval)
            return
        }
        let id = UUID()
        probeID = id
        scheduleContentCheck(after: probeTimeout) { [weak self] in
            guard let self, self.attempt?.didRetryProbe == false else { return }
            probeUnavailable(for: navigation, id: id)
        }
        webView.evaluateJavaScript(Self.pageStateScript, in: nil, in: .defaultClient) { [weak self] result in
            guard let self, self.attempt?.navigation === navigation, probeID == id else { return }
            guard case .success(let value) = result, let page = value as? [String: Any],
                  let state = page["state"] as? String else {
                probeUnavailable(for: navigation, id: id)
                return
            }

            probeID = nil
            self.attempt?.didRetryProbe = false
            let activity = page["activity"] as? Int ?? 0
            let activityChanged = activity != self.attempt?.requestActivity
            self.attempt?.requestActivity = activity
            if let progress = page["progress"] as? Int, progress > (self.attempt?.requestProgress ?? 0) {
                self.attempt?.requestProgress = progress
                recordProgress()
            }
            if exhausted {
                if state == "ready" { cancel() }
                else { scheduleProbe(for: navigation, after: probeInterval) }
                return
            }

            switch state {
            case "ready":
                cancel()
            case "waiting":
                self.attempt?.waitingForRequests = true
                scheduleProbe(for: navigation, after: probeInterval)
            case "blank" where self.attempt?.documentFinished == true && !webView.isLoading:
                if activityChanged || self.attempt?.waitingForRequests == true {
                    self.attempt?.waitingForRequests = false
                    scheduleProbe(for: navigation, after: contentGracePeriod)
                } else {
                    fail(navigation, reason: .blankPage)
                }
            default:
                scheduleProbe(for: navigation, after: probeInterval)
            }
        }
    }

    private func probeUnavailable(for navigation: WKNavigation, id: UUID) {
        guard let attempt, attempt.navigation === navigation, probeID == id else { return }
        probeID = nil
        if !attempt.didRetryProbe || exhausted {
            self.attempt?.didRetryProbe = true
            scheduleProbe(for: navigation, after: probeInterval)
        }
    }

    private func setStatus(_ newStatus: Status?) {
        guard status != newStatus else { return }
        status = newStatus
        updateStatus(newStatus)
    }

    private func clearAttempt() {
        attempt = nil
        cancelChecks()
    }

    private func cancelChecks() {
        probeID = nil
        idleCheck?.cancel()
        idleCheck = nil
        contentCheck?.cancel()
        contentCheck = nil
    }

    private func fail(_ navigation: WKNavigation, reason: Failure) {
        guard let attempt, attempt.navigation === navigation else { return }
        // A live document can still render after the retry budget runs out.
        if attempt.isRetry && (attempt.documentCommitted || attempt.documentFinished) && reason != .webProcessTerminated {
            cancelChecks()
        } else {
            clearAttempt()
        }
        recover(isRetry: attempt.isRetry, reason: reason)
    }

    private func recover(isRetry: Bool, reason: Failure) {
        if isRetry {
            exhausted = true
            logger.notice("Startup feed failed after retry: \(reason.rawValue, privacy: .public)")
            setStatus(.failed)
            if let navigation = attempt?.navigation {
                scheduleProbe(for: navigation, after: probeInterval)
            }
        } else {
            logger.notice("Retrying startup feed: \(reason.rawValue, privacy: .public)")
            load(isRetry: true)
        }
    }

    // The DOM load event can precede the XHR or fetch that populates the feed.
    private static let trackRequestsScript = #"""
        (() => {
            if (!/^\/foryou\/?$/.test(location.pathname)) return;
            let pending = 0;
            let activity = 0;
            let progress = 0;
            let tracking = true;
            const restorations = [];
            const publish = () => {
                document.documentElement?.setAttribute('data-tokmac-startup-requests', `${pending}:${activity}:${progress}`);
            };
            const change = (delta, advanced = false) => {
                if (!tracking) return;
                pending += delta;
                activity++;
                if (advanced) progress++;
                publish();
            };
            const trackPromise = (target, receiver, args) => {
                const promise = Reflect.apply(target, receiver, args);
                if (!tracking) return promise;
                change(1);
                return promise.then(value => {
                    change(-1, true);
                    return value;
                }, error => {
                    change(-1);
                    throw error;
                });
            };
            const wrap = (object, name, apply = trackPromise) => {
                const original = object[name];
                if (typeof original !== 'function') return;
                const proxy = new Proxy(original, { apply });
                object[name] = proxy;
                restorations.push(() => {
                    if (object[name] === proxy) object[name] = original;
                });
            };
            wrap(window, 'fetch');
            // fetch resolves at the headers; the body can still be arriving.
            for (const name of ['arrayBuffer', 'blob', 'bytes', 'formData', 'json', 'text']) {
                wrap(Response.prototype, name);
            }
            const readers = new WeakSet();
            for (const name of ['ReadableStreamDefaultReader', 'ReadableStreamBYOBReader']) {
                const prototype = window[name]?.prototype;
                if (!prototype) continue;
                const closed = Object.getOwnPropertyDescriptor(prototype, 'closed')?.get;
                if (!closed) continue;
                wrap(prototype, 'read', (target, reader, args) => {
                    const promise = Reflect.apply(target, reader, args);
                    if (!tracking) return promise;
                    if (!readers.has(reader)) {
                        // Keep a stream pending between reads, until it closes, errors or loses its lock.
                        const completion = Reflect.apply(closed, reader, []);
                        readers.add(reader);
                        change(1);
                        completion.then(() => change(-1), () => change(-1));
                    }
                    return promise.then(result => {
                        if (!result.done) change(0, true);
                        return result;
                    });
                });
            }
            if (window.ReadableStream) {
                const iterators = new WeakSet();
                const trackIterator = (target, stream, args) => {
                    const iterator = Reflect.apply(target, stream, args);
                    if (!tracking || iterators.has(iterator)) return iterator;
                    iterators.add(iterator);
                    let reading = false;
                    const finish = () => {
                        if (!reading) return;
                        reading = false;
                        change(-1);
                    };
                    const failed = error => {
                        finish();
                        throw error;
                    };
                    wrap(iterator, 'next', (next, receiver, args) => {
                        const promise = Reflect.apply(next, receiver, args);
                        if (!tracking) return promise;
                        if (!reading) {
                            reading = true;
                            change(1);
                        }
                        return promise.then(result => {
                            if (result.done) finish();
                            else change(0, true);
                            return result;
                        }, failed);
                    });
                    wrap(iterator, 'return', (end, receiver, args) => {
                        return Reflect.apply(end, receiver, args).then(result => {
                            finish();
                            return result;
                        }, failed);
                    });
                    return iterator;
                };
                wrap(ReadableStream.prototype, 'pipeTo');
                wrap(ReadableStream.prototype, 'values', trackIterator);
                wrap(ReadableStream.prototype, Symbol.asyncIterator, trackIterator);
            }
            wrap(XMLHttpRequest.prototype, 'send', (target, request, args) => {
                if (!tracking) return Reflect.apply(target, request, args);
                let finished = false;
                let received = 0;
                const onProgress = event => {
                    if (event.loaded <= received) return;
                    received = event.loaded;
                    change(0, true);
                };
                const complete = () => {
                    if (finished) return;
                    finished = true;
                    request.removeEventListener('progress', onProgress);
                    change(-1);
                };
                request.addEventListener('progress', onProgress);
                request.addEventListener('loadend', complete, { once: true });
                change(1);
                try {
                    return Reflect.apply(target, request, args);
                } catch (error) {
                    request.removeEventListener('loadend', complete);
                    complete();
                    throw error;
                }
            });
            document.addEventListener('tokmac-startup-content-ready', () => {
                tracking = false;
                restorations.forEach(restore => restore());
            }, { once: true });
            document.addEventListener('DOMContentLoaded', publish, { once: true });
        })()
        """#

    private static let pageStateScript = #"""
        (() => {
            const tracker = document.documentElement?.getAttribute('data-tokmac-startup-requests');
            const [pending, activity, progress] = (tracker || '0:0:0').split(':').map(Number);
            const result = state => ({state, activity, progress});
            if (location.href === 'about:blank') return result('blank');
            if (!/^\/foryou\/?$/.test(location.pathname)) return result('ready');
            const visible = element => {
                const rect = element.getBoundingClientRect();
                const style = getComputedStyle(element);
                return rect.width >= 32 && rect.height >= 32 && style.visibility === 'visible' && style.opacity !== '0';
            };
            const feedCard = '[data-e2e="feed-video"], [data-e2e="recommend-list-item-container"], [data-e2e="feed-item"], article';
            const videoReady = Array.from(document.querySelectorAll('video'))
                .some(video => video.readyState >= 2 && visible(video));
            const photoReady = Array.from(document.querySelectorAll('img'))
                .some(img => img.complete && img.naturalWidth > 0 && img.closest(feedCard) && visible(img));
            if (videoReady || photoReady) {
                document.dispatchEvent(new Event('tokmac-startup-content-ready'));
                return result('ready');
            }
            if (document.readyState !== 'complete' || !tracker || pending > 0) return result('waiting');
            // Visible controls and loading placeholders do not prove that the feed recovered.
            const hasContent = document.body?.innerText.trim() ||
                Array.from(document.querySelectorAll('video, img, canvas, iframe')).some(visible);
            return result(hasContent ? 'visible' : 'blank');
        })()
        """#
}

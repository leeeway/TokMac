import WebKit
import os

@MainActor
final class StartupFeedLoad {
    nonisolated static let url = URL(string: "https://www.tiktok.com/foryou")!
    static let requestTimeout: TimeInterval = 30

    enum Status: Equatable {
        case stalled
        case workerStatusUnknown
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
        var waitingOnlyForWorkers = false
        var didRetryProbe = false
        var navigationCancelled = false
    }

    private struct ProcessCheck {
        let id = UUID()
        let confirm: () -> Void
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
    private var processCheck: ProcessCheck?
    private var deferredProcessExit: (() -> Void)?
    private var exhausted = false
    private var status: Status?
    private var progressObservation: NSKeyValueObservation?
    private var loadingObservation: NSKeyValueObservation?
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
        webView.configuration.userContentController.addUserScript(
            WKUserScript(source: "globalThis.tokMacDocumentLoaded = location.href !== 'about:blank'", injectionTime: .atDocumentStart,
                         forMainFrameOnly: true, in: .defaultClient)
        )
        progressObservation = webView.observe(\.estimatedProgress, options: .new) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in self?.observeNavigationProgress() }
        }
        loadingObservation = webView.observe(\.isLoading, options: .new) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in self?.resolveDeferredProcessExit() }
        }
    }

    func start() {
        cancel()
        load(isRetry: false)
    }

    func cancel() {
        processCheck = nil
        finish()
    }

    private func finish() {
        clearAttempt()
        exhausted = false
        setStatus(nil)
    }

    func navigationStarted(_ navigation: WKNavigation?) {
        if let attempt {
            if attempt.navigation !== navigation { cancel() }
        } else if navigation != nil {
            cancel()
        }
    }

    func navigationFinished(_ navigation: WKNavigation?) {
        guard let navigation, attempt?.navigation === navigation else { return }
        navigationCommitted(navigation)
        attempt?.documentFinished = true
        attempt?.navigationCancelled = false
        recordProgress()
        scheduleProbe(for: navigation, after: contentGracePeriod)
    }

    func navigationCommitted(_ navigation: WKNavigation?) {
        guard let navigation, attempt?.navigation === navigation else { return }
        attempt?.documentCommitted = true
        // A new commit proves the replacement survived a provisional exit notification.
        deferredProcessExit = nil
    }

    func navigationFailed(_ navigation: WKNavigation?, error: Error, onConfirmedExit: () -> Void = {}) {
        guard let navigation, let attempt, attempt.navigation === navigation else { return }
        let processError = (error as? WKError)?.code == .webContentProcessTerminated
        if processError {
            if attempt.documentCommitted {
                if let confirm = processCheck?.confirm ?? deferredProcessExit {
                    confirm()
                    return
                }
                onConfirmedExit()
            }
            if exhausted {
                clearAttempt()
            } else {
                // The error identifies this navigation. A provisional failure alone
                // does not prove the document behind it or its downloads are gone.
                fail(navigation, reason: .webProcessTerminated)
            }
        } else if !exhausted {
            if (error as? URLError)?.code == .cancelled {
                self.attempt?.navigationCancelled = true
                cancelChecks()
                resolveDeferredProcessExit()
            } else {
                fail(navigation, reason: .navigationError)
            }
        }
    }

    func receivedServerError() -> Bool {
        guard !exhausted, let attempt, !attempt.navigationCancelled else { return false }
        let navigation = attempt.navigation
        DispatchQueue.main.async { [weak self] in
            guard let self, !exhausted, let currentAttempt = self.attempt,
                  currentAttempt.navigation === navigation, !currentAttempt.navigationCancelled else { return }
            fail(navigation, reason: .serverError)
        }
        return true
    }

    func processTerminated(onConfirmedExit: @escaping () -> Void = {}, reloadIfNeeded: @escaping () -> Void = {}) -> Bool {
        let confirm: () -> Void = { [weak self] in
            self?.confirmDocumentExit(onConfirmedExit: onConfirmedExit, reloadIfNeeded: reloadIfNeeded)
        }
        if exhausted {
            // Keep watching a live retry even after its automatic retry budget is spent.
            if attempt != nil || webView.url != nil { checkDocumentProcess(confirm: confirm) }
            return true
        }
        if let attempt {
            if !attempt.documentCommitted && webView.isLoading {
                // A provisional load can still replace the document that produced this notification.
                deferredProcessExit = confirm
            } else {
                checkDocumentProcess(confirm: confirm)
            }
        } else {
            // The notification can arrive after the user has switched documents.
            guard webView.url != nil else { return false }
            checkDocumentProcess(confirm: confirm)
        }
        return true
    }

    private func checkDocumentProcess(confirm: @escaping () -> Void, retriesRemaining: Int = 3) {
        let check = ProcessCheck(confirm: confirm)
        processCheck = check
        let timeout = DispatchWorkItem { [weak self] in
            self?.retryDocumentProcess(check, retriesRemaining: retriesRemaining)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + probeTimeout, execute: timeout)
        // A live document can answer from its isolated world even after startup reports ready.
        webView.evaluateJavaScript("globalThis.tokMacDocumentLoaded === true", in: nil, in: .defaultClient) { [weak self] result in
            timeout.cancel()
            guard let self, processCheck?.id == check.id else { return }
            switch result {
            case .success(let value) where value as? Bool == true:
                processCheck = nil
                if let attempt, attempt.navigationCancelled || (!attempt.documentCommitted && !webView.isLoading) {
                    finish()
                }
            case .success(let value) where value as? Bool == false:
                check.confirm()
            case .failure(let error) where (error as? WKError)?.code == .webContentProcessTerminated:
                check.confirm()
            default:
                // A transient evaluation error does not establish that the document has exited.
                DispatchQueue.main.asyncAfter(deadline: .now() + probeInterval) { [weak self] in
                    self?.retryDocumentProcess(check, retriesRemaining: retriesRemaining)
                }
            }
        }
    }

    private func retryDocumentProcess(_ check: ProcessCheck, retriesRemaining: Int) {
        guard processCheck?.id == check.id else { return }
        guard retriesRemaining > 0 else {
            processCheck = nil
            return
        }
        checkDocumentProcess(confirm: check.confirm, retriesRemaining: retriesRemaining - 1)
    }

    private func confirmDocumentExit(onConfirmedExit: () -> Void, reloadIfNeeded: () -> Void) {
        processCheck = nil
        deferredProcessExit = nil
        onConfirmedExit()
        if exhausted {
            clearAttempt()
        } else if let navigation = attempt?.navigation {
            fail(navigation, reason: .webProcessTerminated)
        } else {
            reloadIfNeeded()
        }
    }

    private func resolveDeferredProcessExit() {
        if !webView.isLoading { checkDeferredProcessExit() }
    }

    private func checkDeferredProcessExit() {
        guard let confirm = deferredProcessExit else { return }
        deferredProcessExit = nil
        checkDocumentProcess(confirm: confirm)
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
            guard let self, let attempt, attempt.navigation === navigation else { return }
            setStatus(attempt.waitingOnlyForWorkers ? .workerStatusUnknown : .stalled)
            if !attempt.documentFinished, contentCheck == nil {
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
        guard let attempt, attempt.navigation === navigation, !attempt.navigationCancelled else { return }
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
            let waitingOnlyForWorkers = page["waitingOnlyForWorkers"] as? Bool == true
            self.attempt?.waitingOnlyForWorkers = waitingOnlyForWorkers
            if let progress = page["progress"] as? Int, progress > (self.attempt?.requestProgress ?? 0) {
                self.attempt?.requestProgress = progress
                recordProgress()
            }
            if exhausted {
                if state == "ready" { finish() }
                else { scheduleProbe(for: navigation, after: probeInterval) }
                return
            }

            switch state {
            case "ready":
                finish()
            case "waiting":
                self.attempt?.waitingForRequests = true
                if status == .stalled || status == .workerStatusUnknown {
                    setStatus(waitingOnlyForWorkers ? .workerStatusUnknown : .stalled)
                }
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
        self.attempt?.didRetryProbe = true
        // An explicit error can recover. A timed-out follow-up keeps its in-flight
        // result instead of queuing evaluations on an unresponsive renderer.
        scheduleProbe(for: navigation, after: attempt.didRetryProbe ? 2 * probeInterval : probeInterval)
    }

    private func setStatus(_ newStatus: Status?) {
        guard status != newStatus else { return }
        status = newStatus
        updateStatus(newStatus)
    }

    private func clearAttempt() {
        attempt = nil
        deferredProcessExit = nil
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
        processCheck = nil
        deferredProcessExit = nil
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
            let pendingWorkers = 0;
            let activity = 0;
            let progress = 0;
            let tracking = true;
            const restorations = [];
            const publish = () => {
                document.documentElement?.setAttribute('data-tokmac-startup-requests',
                    `${pending}:${activity}:${progress}:${pendingWorkers}`);
            };
            const change = (delta, advanced = false) => {
                if (!tracking) return;
                pending += delta;
                activity++;
                if (advanced) progress++;
                publish();
            };
            const trackOperation = (promise, settled = () => {}) => {
                if (!tracking) return promise;
                change(1);
                return promise.then(value => {
                    settled();
                    change(-1, true);
                    return value;
                }, error => {
                    settled();
                    change(-1);
                    throw error;
                });
            };
            const trackPromise = (target, receiver, args) => trackOperation(Reflect.apply(target, receiver, args));
            const installProxy = (object, name, handler) => {
                const original = object[name];
                if (typeof original !== 'function') return;
                const proxy = new Proxy(original, handler);
                object[name] = proxy;
                restorations.push(() => {
                    if (object[name] === proxy) object[name] = original;
                });
            };
            const wrap = (object, name, apply = trackPromise) => installProxy(object, name, { apply });
            wrap(window, 'fetch');
            if (window.Worker) {
                const workers = new WeakMap();
                const listeners = new AbortController();
                restorations.push(() => listeners.abort());
                const jobID = data => {
                    if (!data || typeof data !== 'object') return undefined;
                    const id = Object.getOwnPropertyDescriptor(data, 'jobId')?.value ??
                        Object.getOwnPropertyDescriptor(data, 'job')?.value;
                    return (typeof id === 'string' && id.length > 0) || Number.isSafeInteger(id) ? id : undefined;
                };
                const reportWorkerMessage = (jobs, data) => {
                    const id = jobID(data);
                    const previous = jobs.get(id);
                    if (data?.type === 'done' && id !== undefined) {
                        if (!previous || previous.loaded === 0 || previous.finished) return;
                        if (previous.queuedReads > 0) {
                            // Start the next read's count at zero. A repeated done before its
                            // first bytes must not consume another queued read.
                            previous.queuedReads--;
                            previous.loaded = 0;
                        } else {
                            previous.finished = true;
                        }
                        return;
                    }
                    if (data?.type !== 'progress' || !Number.isFinite(data.loaded) || data.loaded <= 0) return;
                    // Reused identifiers can restart their byte count after completion.
                    if (previous && (data.loaded === previous.loaded || (!previous.finished && data.loaded < previous.loaded))) return;
                    jobs.set(id, {loaded: data.loaded, finished: false, queuedReads: previous?.queuedReads ?? 0});
                    change(0, true);
                };
                installProxy(window, 'Worker', {
                    construct(target, args, newTarget) {
                        const worker = Reflect.construct(target, args, newTarget);
                        if (tracking) {
                            // A job completion does not identify the worker's lifetime or its other reads.
                            const jobs = new Map();
                            workers.set(worker, jobs);
                            pendingWorkers++;
                            change(1);
                            worker.addEventListener('message', ({isTrusted, data}) => {
                                if (tracking && isTrusted && workers.has(worker)) reportWorkerMessage(jobs, data);
                            }, {signal: listeners.signal});
                        }
                        return worker;
                    }
                });
                wrap(Worker.prototype, 'postMessage', (target, worker, args) => {
                    const result = Reflect.apply(target, worker, args);
                    const jobs = workers.get(worker);
                    const id = jobID(args[0]);
                    if (!tracking || id === undefined || !jobs) return result;
                    const previous = jobs.get(id);
                    // An older read may still be pending even before it reports its first bytes.
                    if (previous?.finished) jobs.set(id, {loaded: 0, finished: false, queuedReads: 0});
                    else if (previous) previous.queuedReads++;
                    else jobs.set(id, {loaded: 0, finished: false, queuedReads: 1});
                    return result;
                });
                wrap(Worker.prototype, 'terminate', (target, worker, args) => {
                    const result = Reflect.apply(target, worker, args);
                    if (tracking && workers.delete(worker)) {
                        pendingWorkers--;
                        change(-1);
                    }
                    return result;
                });
            }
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
                const pipes = new WeakMap();
                if (window.WritableStream) {
                    installProxy(window, 'WritableStream', {
                        construct(target, args, newTarget) {
                            const sink = args[0];
                            if (!tracking || !sink || !['object', 'function'].includes(typeof sink)) {
                                return Reflect.construct(target, args, newTarget);
                            }
                            let destination;
                            // Keep native pipeTo backpressure, abort and lock handling.
                            // Observe the chunks delivered to the existing JS sink instead.
                            const adapter = Object.create(null);
                            for (const name of ['type', 'start', 'write', 'close', 'abort']) {
                                if (!Reflect.has(sink, name)) continue;
                                Object.defineProperty(adapter, name, { get() {
                                    const value = Reflect.get(sink, name);
                                    if (name === 'type' || typeof value !== 'function') return value;
                                    return (...values) => {
                                        if (name === 'write' && pipes.has(destination)) change(0, true);
                                        return Reflect.apply(value, sink, values);
                                    };
                                }});
                            }
                            destination = Reflect.construct(target, [adapter, ...args.slice(1)], newTarget);
                            return destination;
                        }
                    });
                }
                wrap(ReadableStream.prototype, 'pipeTo', (target, stream, args) => {
                    const promise = Reflect.apply(target, stream, args);
                    const destination = args[0];
                    if (!tracking || !destination || typeof destination !== 'object') return promise;
                    pipes.set(destination, (pipes.get(destination) || 0) + 1);
                    return trackOperation(promise, () => {
                        const remaining = pipes.get(destination) - 1;
                        if (remaining === 0) pipes.delete(destination);
                        else pipes.set(destination, remaining);
                    });
                });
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
            const [pending, activity, progress, workers] = (tracker || '0:0:0:0').split(':').map(Number);
            const waitingOnlyForWorkers = pending > 0 && pending === workers && document.readyState === 'complete';
            const result = state => ({state, activity, progress, waitingOnlyForWorkers});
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

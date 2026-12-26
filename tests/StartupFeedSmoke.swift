import AppKit
import WebKit

private final class StartupProbeWebView: WKWebView {
    var exitChecksToDelay = 0
    var firstDelayedExitCheck: (@MainActor @Sendable (Any?, (any Error)?) -> Void)?

    override func __evaluateJavaScript(_ script: String, inFrame frame: WKFrameInfo?, in world: WKContentWorld,
                                       completionHandler: (@MainActor @Sendable (Any?, (any Error)?) -> Void)? = nil) {
        if exitChecksToDelay > 0, script == "globalThis.tokMacDocumentLoaded === true" {
            exitChecksToDelay -= 1
            if firstDelayedExitCheck == nil { firstDelayedExitCheck = completionHandler }
            return
        }
        super.__evaluateJavaScript(script, inFrame: frame, in: world, completionHandler: completionHandler)
    }
}

// Exercise the production loader with local WebKit navigations and an ephemeral data store.
@MainActor
private final class StartupFeedProbe: NSObject, WKNavigationDelegate, WKURLSchemeHandler {
    enum Scenario: String, CaseIterable {
        case retryNetworkError, retryEmptyPage, stopAfterRetry, keepVisiblePage, keepPageWithSlowProbe, followUserNavigation
        case finishSlowPage, stopAfterTwoBlankPages
        case stalledThenResumed, waitForFetchBody, waitForXHR, retryAfterSlowBlankProbe, stopAfterWebProcessExit
        case resumedBetweenRequests, waitForStream, waitForStreamIterator, recoverVideoAfterFailure
        case exitAfterBlankRecheck, exitDuringBlankRecheck
        case resumePipe, recoverAfterProbeErrors, waitForWorkerStream, stopAfterWorkerEnds, manualRetryAfterWorkerCloses
        case latePreviousExit, latePreviousExitAfterCommit, exitBeforeOldNavigationError, latePreviousExitAfterReady
        case cancelBeforeProcessExit, exitFromRecoveredPage
        case silentWorkerExit, parallelWorkerReads, latePreviousExitAfterFailure, latePreviousExitAfterSwitch
        case workerHeartbeatAfterClose, workerStartsOwnRead, latePreviousExitAfterRestart
        case workerProgressByJob, workerDuplicateCompletion, lateExitDuringRestartCancellation, currentRetryExitAfterOldError
        case workerReusesJobId, autonomousWorkerDuplicateDone, cancelAfterQueuedServerError, retryServerError
        case workerReusesSameByteCount, lateExitWithProbeError
        case workerReusesIdBeforeDone, lateExitWithTwoProbeErrors, exitConfirmedAfterTwoProbeErrors
        case workerReusesIdBeforeFirstProgress, lateExitWithThreeProbeErrors, exitConfirmedAfterThreeProbeErrors
        case workerQueuesSameIdTwice, lateExitWithProbeTimeouts, exitConfirmedAfterProbeTimeouts

        var expectedRequests: Int {
            switch self {
            case .latePreviousExitAfterRestart, .lateExitDuringRestartCancellation, .cancelAfterQueuedServerError: return 3
            case .retryNetworkError, .retryEmptyPage, .stopAfterRetry, .stopAfterTwoBlankPages,
                 .retryAfterSlowBlankProbe, .stopAfterWebProcessExit, .recoverVideoAfterFailure,
                 .exitAfterBlankRecheck, .exitDuringBlankRecheck, .latePreviousExit, .latePreviousExitAfterCommit,
                 .exitBeforeOldNavigationError, .latePreviousExitAfterReady, .cancelBeforeProcessExit, .exitFromRecoveredPage,
                 .stopAfterWorkerEnds, .manualRetryAfterWorkerCloses, .silentWorkerExit,
                 .latePreviousExitAfterFailure, .latePreviousExitAfterSwitch, .workerHeartbeatAfterClose,
                 .currentRetryExitAfterOldError, .retryServerError, .lateExitWithProbeError,
                 .lateExitWithTwoProbeErrors, .exitConfirmedAfterTwoProbeErrors,
                 .lateExitWithThreeProbeErrors, .exitConfirmedAfterThreeProbeErrors,
                 .lateExitWithProbeTimeouts, .exitConfirmedAfterProbeTimeouts:
                return 2
            default:
                return 1
            }
        }

        var usesHTTP: Bool {
            switch self {
            case .waitForFetchBody, .waitForXHR, .resumedBetweenRequests, .waitForStream, .waitForStreamIterator,
                 .resumePipe, .waitForWorkerStream, .stopAfterWorkerEnds, .manualRetryAfterWorkerCloses,
                 .silentWorkerExit, .parallelWorkerReads, .workerHeartbeatAfterClose, .workerStartsOwnRead,
                 .workerProgressByJob, .workerDuplicateCompletion, .workerReusesJobId,
                 .autonomousWorkerDuplicateDone, .workerReusesSameByteCount, .workerReusesIdBeforeDone,
                 .workerReusesIdBeforeFirstProgress, .workerQueuesSameIdTwice: return true
            default: return false
            }
        }

        var expectsFailure: Bool {
            switch self {
            case .stopAfterRetry, .stopAfterTwoBlankPages, .stopAfterWebProcessExit, .recoverVideoAfterFailure,
                 .exitAfterBlankRecheck, .exitDuringBlankRecheck, .cancelBeforeProcessExit, .stopAfterWorkerEnds,
                 .latePreviousExitAfterFailure, .currentRetryExitAfterOldError: return true
            default: return false
            }
        }

        var timesOutFirstProbe: Bool {
            if exitProbeErrorCount != nil || checksExitAfterProbeTimeouts { return true }
            switch self {
            case .retryAfterSlowBlankProbe, .exitAfterBlankRecheck, .exitDuringBlankRecheck,
                 .latePreviousExit, .latePreviousExitAfterCommit, .exitBeforeOldNavigationError,
                 .latePreviousExitAfterReady, .cancelBeforeProcessExit, .exitFromRecoveredPage,
                 .latePreviousExitAfterSwitch, .latePreviousExitAfterRestart, .lateExitDuringRestartCancellation,
                 .currentRetryExitAfterOldError, .cancelAfterQueuedServerError: return true
            default: return false
            }
        }

        var idleTimeout: TimeInterval {
            if self == .workerHeartbeatAfterClose { return 1.5 }
            if usesGatedStream || usesManualWorkerReload || checksParallelWorkers { return 0.8 }
            return self == .stalledThenResumed || self == .recoverAfterProbeErrors ? 0.4 : 30
        }

        var usesGatedStream: Bool {
            self == .resumedBetweenRequests || self == .resumePipe || usesGatedWorkerStream
        }

        var usesGatedWorkerStream: Bool {
            self == .waitForWorkerStream || self == .workerProgressByJob || self == .workerReusesJobId ||
                usesGatedEqualByteCount
        }
        var usesGatedEqualByteCount: Bool {
            self == .workerReusesSameByteCount || self == .workerReusesIdBeforeDone ||
                self == .workerReusesIdBeforeFirstProgress || self == .workerQueuesSameIdTwice
        }
        var recoversVideoAfterFailure: Bool { self == .recoverVideoAfterFailure || self == .latePreviousExitAfterFailure }
        var usesManualWorkerReload: Bool {
            self == .silentWorkerExit || self == .workerHeartbeatAfterClose || self == .manualRetryAfterWorkerCloses
        }
        var checksParallelWorkers: Bool {
            self == .parallelWorkerReads || self == .workerStartsOwnRead || self == .workerDuplicateCompletion ||
                self == .autonomousWorkerDuplicateDone
        }
        var cancelsRestart: Bool { self == .lateExitDuringRestartCancellation || self == .cancelAfterQueuedServerError }
        var restartsAfterRecovery: Bool { self == .latePreviousExitAfterRestart || cancelsRestart }
        var exitProbeErrorCount: Int? {
            switch self {
            case .lateExitWithProbeError: return 1
            case .lateExitWithTwoProbeErrors, .exitConfirmedAfterTwoProbeErrors: return 2
            case .lateExitWithThreeProbeErrors, .exitConfirmedAfterThreeProbeErrors: return 3
            default: return nil
            }
        }
        var confirmsExitAfterProbeErrors: Bool {
            self == .exitConfirmedAfterTwoProbeErrors || self == .exitConfirmedAfterThreeProbeErrors
        }
        var checksExitAfterProbeTimeouts: Bool {
            self == .lateExitWithProbeTimeouts || self == .exitConfirmedAfterProbeTimeouts
        }
        var switchesAfterRecovery: Bool {
            self == .latePreviousExitAfterSwitch || exitProbeErrorCount != nil || checksExitAfterProbeTimeouts
        }

        var expectsReadyRetry: Bool {
            if exitProbeErrorCount != nil || checksExitAfterProbeTimeouts { return true }
            switch self {
            case .latePreviousExit, .latePreviousExitAfterCommit, .exitBeforeOldNavigationError,
                 .latePreviousExitAfterReady, .exitFromRecoveredPage, .manualRetryAfterWorkerCloses,
                 .silentWorkerExit, .latePreviousExitAfterSwitch, .workerHeartbeatAfterClose,
                 .latePreviousExitAfterRestart, .lateExitDuringRestartCancellation, .cancelAfterQueuedServerError: return true
            default: return false
            }
        }
    }

    private let scenario: Scenario
    private let onSuccess: () -> Void
    private let url: URL
    private var requests = 0
    private var failures = 0
    private var verificationScheduled = false
    private var slowTask: WKURLSchemeTask?
    private var resumeStalledResponse: (() -> Void)?
    private var slowPageCommitted = false
    private var initialNavigation: WKNavigation?
    private var currentNavigation: WKNavigation?
    private var sawStalled = false
    private var sawFirstChunkWhileActive = false
    private var releasedMiddleChunk = false
    private var clearedBetweenRequests = false
    private var receivedStreamBytes = 0
    private var fallbackReloads = 0
    private var confirmedProcessExits = 0
    private var manualReloadRequested = false
    private var releasedParallelStream = false
    private var status: StartupFeedLoad.Status?

    private lazy var webView: StartupProbeWebView = {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(self, forURLScheme: "tokmac-test")
        let webView = StartupProbeWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: configuration)
        webView.navigationDelegate = self
        return webView
    }()

    private lazy var feed = StartupFeedLoad(
        webView: webView, url: url, contentGracePeriod: 0.2,
        idleTimeout: scenario.idleTimeout,
        probeTimeout: scenario.timesOutFirstProbe ? 0.15 : 3,
        probeInterval: 0.15
    ) { [weak self] status in
        self?.updateStatus(status)
    }

    private func updateStatus(_ status: StartupFeedLoad.Status?) {
        self.status = status
        if status == .stalled {
            sawStalled = true
            let resume = resumeStalledResponse
            resumeStalledResponse = nil
            resume?()
        }
        if status == .workerStatusUnknown, scenario.usesManualWorkerReload, requests == 1 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                guard self.status == .workerStatusUnknown, requests == 1 else {
                    fail("Quiet worker exit did not settle on the manual recovery prompt")
                }
                if scenario == .workerHeartbeatAfterClose {
                    webView.evaluateJavaScript("Number(document.documentElement.dataset.heartbeats || 0)") { [weak self] result, _ in
                        guard let self else { return }
                        guard let count = result as? Int, count > 2 else { fail("Worker heartbeats were not observed") }
                        reloadFromWorkerPrompt()
                    }
                } else if scenario == .manualRetryAfterWorkerCloses {
                    webView.evaluateJavaScript("document.documentElement.dataset.workerFinished === 'true'") { [weak self] result, _ in
                        guard let self else { return }
                        guard result as? Bool == true else { fail("Worker did not report its job completion before closing") }
                        reloadFromWorkerPrompt()
                    }
                } else {
                    reloadFromWorkerPrompt()
                }
            }
        }
        guard status == .failed else { return }
        failures += 1
        if scenario == .stopAfterTwoBlankPages || scenario == .stopAfterWebProcessExit ||
            scenario == .exitAfterBlankRecheck || scenario == .exitDuringBlankRecheck || scenario == .cancelBeforeProcessExit {
            guard feed.processTerminated(), feed.processTerminated() else {
                fail("Late process exit escaped the exhausted startup's retry limit")
            }
        }
        if scenario.recoversVideoAfterFailure {
            if scenario == .latePreviousExitAfterFailure {
                reportAmbiguousExit()
                feed.navigationFailed(initialNavigation, error: WKError(.webContentProcessTerminated))
            }
            reportLateVideoReadiness()
        } else {
            verify(after: 0.6)
        }
    }

    private func reloadFromWorkerPrompt() {
        manualReloadRequested = true
        feed.start()
    }

    init(scenario: Scenario, port: String, onSuccess: @escaping () -> Void) {
        self.scenario = scenario
        self.onSuccess = onSuccess
        self.url = URL(string: scenario.usesHTTP
            ? "http://127.0.0.1:\(port)/foryou?test=\(scenario.rawValue)"
            : "tokmac-test://fixture/foryou")!
    }

    func start() { feed.start() }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { fail("Missing request URL") }
        if url.path == "/foryou" {
            requests += 1
            if requests > scenario.expectedRequests { fail("Unexpected extra startup request") }
            if scenario == .stopAfterRetry || (scenario == .retryNetworkError && requests == 1) {
                task.didFailWithError(URLError(.notConnectedToInternet))
                return
            }
        }
        let blank = scenario == .stopAfterTwoBlankPages || scenario == .exitDuringBlankRecheck ||
            scenario.recoversVideoAfterFailure ||
            (url.path == "/foryou" && requests == 1 &&
                (scenario == .retryEmptyPage || scenario == .followUserNavigation || scenario.timesOutFirstProbe))
        let html: String
        if blank {
            html = "<div id='feed'></div>"
        } else if scenario == .stalledThenResumed || scenario.expectsReadyRetry {
            html = """
                <article><img width="320" height="180"
                  src="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='1' height='1'%3E%3C/svg%3E"></article>
                """
        } else if scenario == .exitAfterBlankRecheck {
            html = "<p>Loading recommendations...</p><iframe width='320' height='180' src='about:blank'></iframe>"
        } else {
            html = """
                <video width="320" height="180"></video>
                <script>Object.defineProperty(document, 'body', {get() { throw new Error('page override'); }});</script>
                """
        }
        if scenario == .finishSlowPage || scenario == .stalledThenResumed {
            slowTask = task
            let header = Data("<!doctype html><html><head>".utf8)
            let body = Data("</head><body>\(html)</body></html>".utf8)
            task.didReceive(URLResponse(url: url, mimeType: "text/html", expectedContentLength: -1,
                                        textEncodingName: "utf-8"))
            task.didReceive(header)
            if scenario == .finishSlowPage {
                sendSlowPage(to: task, remainingChunks: 5, body: body)
            } else {
                let resume = { [weak self] in
                    guard let self, slowTask === task else { return }
                    slowTask = nil
                    task.didReceive(body)
                    task.didFinish()
                }
                if status == .stalled {
                    resume()
                } else {
                    resumeStalledResponse = resume
                }
            }
            return
        }
        let data = Data("<!doctype html><html><body>\(html)</body></html>".utf8)
        let response = URLResponse(url: url, mimeType: "text/html", expectedContentLength: data.count, textEncodingName: "utf-8")
        if (requests == 2 && (scenario == .latePreviousExit || scenario == .cancelBeforeProcessExit ||
                               scenario == .currentRetryExitAfterOldError)) ||
            (requests == 3 && scenario.restartsAfterRecovery) {
            deliverProvisionalRetry(task, response: response, data: data)
            return
        }
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    private func deliverProvisionalRetry(_ task: WKURLSchemeTask, response: URLResponse, data: Data) {
        slowTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, slowTask === task else { return }
            guard !slowPageCommitted, webView.isLoading else { fail("The retry must still be provisional") }
            if scenario == .cancelBeforeProcessExit {
                guard let currentNavigation else { fail("Missing retry navigation") }
                feed.navigationFailed(currentNavigation, error: URLError(.cancelled))
                guard feed.processTerminated() else { fail("Cancellation discarded the used retry budget") }
                // The navigation's own error confirms the cancelled retry also lost its process.
                feed.navigationFailed(currentNavigation, error: WKError(.webContentProcessTerminated))
                slowTask = nil
                task.didFailWithError(URLError(.cancelled))
            } else if scenario == .currentRetryExitAfterOldError {
                let error = WKError(.webContentProcessTerminated)
                feed.navigationFailed(initialNavigation, error: error)
                guard feed.processTerminated() else { fail("Retry exit escaped startup recovery") }
                slowTask = nil
                task.didFailWithError(error)
                verify(after: 0.9)
            } else if scenario.cancelsRestart {
                webView.evaluateJavaScript("globalThis.tokMacDocumentLoaded === true", in: nil, in: .defaultClient) { [weak self] result in
                    guard let self, slowTask === task else { return }
                    guard case .success(let value) = result, value as? Bool == true, webView.isLoading else {
                        fail("The old document must still be alive before cancellation")
                    }
                    reportAmbiguousExit()
                    if scenario == .cancelAfterQueuedServerError {
                        guard let currentNavigation, feed.receivedServerError() else {
                            fail("Could not schedule the provisional server error")
                        }
                        feed.navigationFailed(currentNavigation, error: URLError(.cancelled))
                    }
                    webView.stopLoading()
                    waitForRecoveredFeed(until: ProcessInfo.processInfo.systemUptime + 8)
                }
            } else {
                reportAmbiguousExit()
                slowTask = nil
                task.didReceive(response)
                task.didReceive(data)
                task.didFinish()
            }
        }
    }

    private func reportLateVideoReadiness() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            // Report video readiness in the probe's isolated world so the headless test
            // can exercise recovery independently of the media decoder.
            webView.evaluateJavaScript("""
                const video = document.createElement('video');
                video.width = 320;
                video.height = 180;
                Object.defineProperty(video, 'readyState', { value: 2 });
                document.body.append(video);
                """, in: nil, in: .defaultClient) { [weak self] result in
                    guard let self else { return }
                    guard case .success = result else { fail("Could not report late video readiness") }
                    verify(after: 0.6)
                }
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        if slowTask === task {
            slowTask = nil
            resumeStalledResponse = nil
        }
    }

    private func sendSlowPage(to task: WKURLSchemeTask, remainingChunks: Int, body: Data) {
        // Keep transferring past the old 30-second watchdog without closing the response.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.5) { [weak self] in
            guard let self, slowTask === task else { return }
            if remainingChunks == 0 {
                guard slowPageCommitted, webView.isLoading else { fail("Slow page did not commit while loading") }
                slowTask = nil
                task.didReceive(body)
                task.didFinish()
            } else {
                task.didReceive(Data(repeating: 0x20, count: 4096))
                sendSlowPage(to: task, remainingChunks: remainingChunks - 1, body: body)
            }
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        feed.navigationStarted(navigation)
        currentNavigation = navigation
        if initialNavigation == nil { initialNavigation = navigation }
        if scenario.usesHTTP {
            requests += 1
            if requests > scenario.expectedRequests { fail("Unexpected request while data was loading") }
            if scenario.usesManualWorkerReload, requests == 2, !manualReloadRequested {
                fail("Unknown worker status caused an automatic reload")
            }
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        feed.navigationCommitted(navigation)
        if slowTask != nil { slowPageCommitted = true }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        feed.navigationFinished(navigation)
        if scenario == .retryServerError, requests == 1 {
            guard feed.receivedServerError() else { fail("Active server error was not accepted") }
        } else if scenario == .followUserNavigation, webView.url?.path == "/foryou" {
            webView.load(URLRequest(url: URL(string: "tokmac-test://fixture/following")!))
        } else if let errors = scenario.exitProbeErrorCount, webView.url?.path == "/following" {
            verifyExitProbeRecovery(errors: errors)
        } else if scenario.checksExitAfterProbeTimeouts, webView.url?.path == "/following" {
            verifyExitProbeTimeoutRecovery()
        } else if scenario == .latePreviousExitAfterSwitch, webView.url?.path == "/following" {
            verifyLatePreviousExit()
        } else if scenario == .recoverAfterProbeErrors {
            recoverAfterProbeErrors()
        } else if scenario == .keepPageWithSlowProbe {
            // Keep the committed page's renderer busy past the probe deadline.
            webView.evaluateJavaScript("const until = performance.now() + 3900; while (performance.now() < until) {}")
            verify(after: 5)
        } else if (scenario.timesOutFirstProbe && requests == 1) || scenario == .exitDuringBlankRecheck {
            webView.evaluateJavaScript("const until = performance.now() + 900; while (performance.now() < until) {}")
            if scenario == .exitDuringBlankRecheck {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self] in
                    guard let self else { return }
                    guard feed.processTerminated() else { fail("Exit during a probe escaped startup recovery") }
                    feed.navigationFailed(navigation, error: WKError(.webContentProcessTerminated))
                }
            }
        } else if scenario == .exitAfterBlankRecheck {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self else { return }
                feed.navigationFailed(navigation, error: WKError(.webContentProcessTerminated))
                guard feed.processTerminated() else { fail("Loading placeholder discarded the used retry budget") }
            }
        } else if scenario == .latePreviousExitAfterCommit || scenario == .exitBeforeOldNavigationError {
            let error = WKError(.webContentProcessTerminated)
            if scenario == .latePreviousExitAfterCommit { feed.navigationFailed(initialNavigation, error: error) }
            reportAmbiguousExit()
            if scenario == .exitBeforeOldNavigationError { feed.navigationFailed(initialNavigation, error: error) }
            waitForRecoveredFeed(until: ProcessInfo.processInfo.systemUptime + 8)
        } else if scenario == .stopAfterWebProcessExit {
            let error = WKError(.webContentProcessTerminated)
            feed.navigationFailed(navigation, error: error)
            guard feed.processTerminated() else { fail("Startup process exit escaped its retry limit") }
        } else if scenario.restartsAfterRecovery {
            if requests == 3 { reportAmbiguousExit() }
            waitForRecoveredFeed(until: ProcessInfo.processInfo.systemUptime + 8)
        } else if scenario.usesGatedStream {
            checkGatedStream(until: ProcessInfo.processInfo.systemUptime + 12)
        } else if scenario.checksParallelWorkers {
            checkParallelWorker(until: ProcessInfo.processInfo.systemUptime + 12)
        } else if scenario == .stalledThenResumed || (scenario.expectsReadyRetry && requests == scenario.expectedRequests) {
            waitForRecoveredFeed(until: ProcessInfo.processInfo.systemUptime + 8)
        } else if scenario.usesHTTP {
            if requests == scenario.expectedRequests && !scenario.expectsFailure { verifyDelayedContent() }
        } else if requests == scenario.expectedRequests && !scenario.expectsFailure {
            verify(after: 0.6)
        }
    }

    private func waitForRecoveredFeed(until deadline: TimeInterval) {
        if !feed.isManagingStartup && status == nil {
            if scenario == .latePreviousExitAfterReady {
                verifyLatePreviousExit()
            } else if scenario.switchesAfterRecovery {
                feed.cancel()
                webView.load(URLRequest(url: URL(string: "tokmac-test://fixture/following")!))
            } else if scenario.restartsAfterRecovery, requests == 2 {
                feed.start()
            } else if scenario == .exitFromRecoveredPage {
                // Simulate the live document marker disappearing on a real exit.
                webView.evaluateJavaScript("delete globalThis.tokMacDocumentLoaded", in: nil, in: .defaultClient) { [weak self] result in
                    guard let self else { return }
                    guard case .success(let value) = result, value as? Bool == true else {
                        fail("Could not remove the recovered document marker")
                    }
                    let reload = {
                        self.fallbackReloads += 1
                        self.verify(after: 0.3)
                    }
                    let confirmed = { self.confirmedProcessExits += 1 }
                    guard feed.processTerminated(onConfirmedExit: confirmed, reloadIfNeeded: reload),
                          feed.processTerminated(onConfirmedExit: confirmed, reloadIfNeeded: reload) else {
                        fail("Exit was not checked against the replacement")
                    }
                }
            } else {
                verify(after: 0)
            }
        } else if ProcessInfo.processInfo.systemUptime < deadline {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.waitForRecoveredFeed(until: deadline)
            }
        } else {
            fail("The stall hint did not clear after the feed rendered")
        }
    }

    private func reportAmbiguousExit() {
        let reload: () -> Void = { [self] in fail("A previous process exit reached the generic reload") }
        let confirmed: () -> Void = { [self] in fail("A previous process exit reached download cancellation") }
        if !feed.processTerminated(onConfirmedExit: confirmed, reloadIfNeeded: reload) { reload() }
    }

    private func verifyLatePreviousExit() {
        reportAmbiguousExit()
        feed.navigationFailed(initialNavigation, error: WKError(.webContentProcessTerminated))
        webView.evaluateJavaScript("true", in: nil, in: .defaultClient) { [weak self] _ in
            self?.verify(after: 0)
        }
    }

    private func verifyExitProbeRecovery(errors: Int) {
        let documentAlive = !scenario.confirmsExitAfterProbeErrors
        webView.evaluateJavaScript("""
            globalThis.exitProbeCalls = 0;
            Object.defineProperty(globalThis, 'tokMacDocumentLoaded', {
                get() {
                    if (++globalThis.exitProbeCalls <= \(errors)) throw new Error('Transient probe failure');
                    return \(documentAlive);
                }
            });
            true;
            """, in: nil, in: .defaultClient) { [weak self] result in
                guard let self else { return }
                guard case .success = result else { fail("Could not simulate a transient exit probe error") }
                if documentAlive {
                    reportAmbiguousExit()
                } else {
                    let confirmed = { self.confirmedProcessExits += 1 }
                    let reload = { self.fallbackReloads += 1 }
                    guard feed.processTerminated(onConfirmedExit: confirmed, reloadIfNeeded: reload) else {
                        fail("The exit was not checked")
                    }
                }
                waitForExitProbeRecovery(expectedChecks: errors + 1, until: ProcessInfo.processInfo.systemUptime + 5)
            }
    }

    private func waitForExitProbeRecovery(expectedChecks: Int, until deadline: TimeInterval) {
        guard ProcessInfo.processInfo.systemUptime < deadline else { fail("The exit probe did not recover") }
        webView.evaluateJavaScript("globalThis.exitProbeCalls", in: nil, in: .defaultClient) { [weak self] result in
            guard let self else { return }
            if case .success(let value) = result, value as? Int == expectedChecks {
                verify(after: 0.2)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    self?.waitForExitProbeRecovery(expectedChecks: expectedChecks, until: deadline)
                }
            }
        }
    }

    private func verifyExitProbeTimeoutRecovery() {
        let documentAlive = scenario == .lateExitWithProbeTimeouts
        webView.evaluateJavaScript("""
            globalThis.exitProbeCalls = 0;
            Object.defineProperty(globalThis, 'tokMacDocumentLoaded', {
                get() { ++globalThis.exitProbeCalls; return \(documentAlive); }
            });
            true;
            """, in: nil, in: .defaultClient) { [weak self] result in
                guard let self else { return }
                guard case .success = result else { fail("Could not arrange a delayed exit probe") }
                webView.exitChecksToDelay = 3
                if documentAlive {
                    reportAmbiguousExit()
                } else {
                    let confirmed = { self.confirmedProcessExits += 1 }
                    let reload = { self.fallbackReloads += 1 }
                    guard feed.processTerminated(onConfirmedExit: confirmed, reloadIfNeeded: reload) else {
                        fail("The exit was not checked")
                    }
                }
                waitForExitProbeRecovery(expectedChecks: 1, until: ProcessInfo.processInfo.systemUptime + 5)
            }
    }

    private func checkGatedStream(until deadline: TimeInterval) {
        guard ProcessInfo.processInfo.systemUptime < deadline else {
            fail("Stream did not stall, resume and render (bytes=\(receivedStreamBytes), status=\(String(describing: status)), released=\(releasedMiddleChunk), cleared=\(clearedBetweenRequests))")
        }
        webView.evaluateJavaScript("""
            [Number(document.documentElement.dataset.receivedBytes || 0), document.querySelector('video') !== null,
             document.documentElement.dataset.firstJobFinished === 'true']
            """) { [weak self] result, _ in
            guard let self else { return }
            if let values = result as? [Any], values.count == 3 {
                receivedStreamBytes = values[0] as? Int ?? 0
                if values[1] as? Bool == true {
                    verify(after: 0)
                    return
                }
                let sameByteCount = scenario.usesGatedEqualByteCount
                if sameByteCount, !releasedMiddleChunk, values[2] as? Bool == true, status == .workerStatusUnknown {
                    releasedMiddleChunk = true
                    releaseStreamGate(0)
                } else if !sameByteCount, !releasedMiddleChunk, receivedStreamBytes >= 65536 {
                    // Wait for the stall after the first chunk, even if the prior request also stalled.
                    if status == nil { sawFirstChunkWhileActive = true }
                    let idleStatus: StartupFeedLoad.Status = scenario.usesGatedWorkerStream ? .workerStatusUnknown : .stalled
                    if sawFirstChunkWhileActive, status == idleStatus {
                        releasedMiddleChunk = true
                        releaseStreamGate(0)
                    }
                } else if releasedMiddleChunk, !clearedBetweenRequests, status == nil,
                          receivedStreamBytes >= (sameByteCount ? 65536 : 65537) {
                    // Match actual progress even if the hint cleared before this chunk reached the DOM.
                    clearedBetweenRequests = true
                    releaseStreamGate(1)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.checkGatedStream(until: deadline)
            }
        }
    }

    private func checkParallelWorker(until deadline: TimeInterval) {
        guard ProcessInfo.processInfo.systemUptime < deadline else {
            fail("Parallel reads did not finish without a reload")
        }
        webView.evaluateJavaScript("Number(document.documentElement.dataset.completedJobs || 0)") { [weak self] result, _ in
            guard let self else { return }
            if !releasedParallelStream, result as? Int == 1, status == .workerStatusUnknown {
                releasedParallelStream = true
                releaseStreamGate(0)
                releaseStreamGate(1)
            } else if releasedParallelStream, result as? Int == 2, status == nil {
                verify(after: 0)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.checkParallelWorker(until: deadline)
            }
        }
    }

    private func releaseStreamGate(_ gate: Int) {
        var endpoint = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        endpoint.path = "/release-stream"
        endpoint.queryItems = [URLQueryItem(name: "test", value: scenario.rawValue),
                               URLQueryItem(name: "gate", value: String(gate))]
        URLSession.shared.dataTask(with: endpoint.url!) { [weak self] _, response, error in
            guard error == nil, (response as? HTTPURLResponse)?.statusCode == 200 else {
                DispatchQueue.main.async { [weak self] in self?.fail("Could not release stream gate \(gate)") }
                return
            }
        }.resume()
    }

    private func recoverAfterProbeErrors() {
        webView.evaluateJavaScript("""
            const originalStyle = window.getComputedStyle;
            Object.defineProperty(document.querySelector('video'), 'readyState', { value: 2 });
            window.getComputedStyle = () => {
                document.documentElement.dataset.probeErrors =
                    Number(document.documentElement.dataset.probeErrors || 0) + 1;
                throw new Error('Temporary probe failure');
            };
            setTimeout(() => { window.getComputedStyle = originalStyle; }, 900);
            """, in: nil, in: .defaultClient) { [weak self] result in
                guard let self else { return }
                guard case .success = result else { fail("Could not simulate temporary probe errors") }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                    guard let self else { return }
                    webView.evaluateJavaScript("Number(document.documentElement.dataset.probeErrors || 0) >= 2") { result, _ in
                        guard result as? Bool == true else { self.fail("Expected multiple explicit probe errors") }
                        self.verify(after: 0)
                    }
                }
            }
    }

    private func verifyDelayedContent() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
            guard let self else { return }
            webView.evaluateJavaScript("document.querySelector('video') !== null") { result, _ in
                guard result as? Bool == true else { self.fail("Delayed recommendation content did not render") }
                self.verify(after: 0)
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        feed.navigationFailed(navigation, error: error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        feed.navigationFailed(navigation, error: error)
    }

    private func verify(after delay: TimeInterval) {
        guard !verificationScheduled else { return }
        verificationScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
            let expectedFailures = scenario.expectsFailure ? 1 : 0
            guard requests == scenario.expectedRequests, failures == expectedFailures else {
                fail("Received \(requests) requests and \(failures) terminal errors")
            }
            if scenario == .followUserNavigation || scenario.switchesAfterRecovery,
               webView.url?.path != "/following" {
                fail("Startup retry replaced the user's navigation")
            }
            if scenario == .stalledThenResumed, !sawStalled || status != nil {
                fail("Stall hint did not clear after the original request resumed")
            }
            if scenario.usesGatedStream, !clearedBetweenRequests {
                fail("Stall hint survived renewed network progress")
            }
            if scenario.recoversVideoAfterFailure, status != nil || feed.isManagingStartup {
                fail("Failure hint survived late video recovery")
            }
            if scenario == .recoverAfterProbeErrors, !sawStalled || status != nil || feed.isManagingStartup {
                fail("The probe stopped watching before the renderer recovered")
            }
            if scenario.expectsReadyRetry, status != nil || feed.isManagingStartup {
                fail("The startup retry did not reach ready")
            }
            if scenario.checksExitAfterProbeTimeouts {
                guard webView.exitChecksToDelay == 0, let complete = webView.firstDelayedExitCheck else {
                    fail("The expected exit probe timeouts were not exercised")
                }
                webView.firstDelayedExitCheck = nil
                complete(false, nil)
            }
            if scenario == .exitFromRecoveredPage || scenario.confirmsExitAfterProbeErrors ||
                scenario == .exitConfirmedAfterProbeTimeouts,
               fallbackReloads != 1 || confirmedProcessExits != 1 {
                fail("The current process exit did not confirm cleanup and request one generic reload")
            }
            feed.cancel()
            webView.stopLoading()
            print("Startup WebKit check passed: \(scenario.rawValue)")
            onSuccess()
        }
    }

    private func fail(_ message: String) -> Never {
        print("Startup WebKit check failed: \(scenario.rawValue): \(message)")
        exit(1)
    }
}

@main
struct StartupFeedSmoke {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let scenarios: [StartupFeedProbe.Scenario] = [.finishSlowPage] +
            StartupFeedProbe.Scenario.allCases.filter { $0 != .finishSlowPage }
        var next = 0
        var remaining = scenarios.count
        var probes: [StartupFeedProbe] = []
        func startNext() {
            guard next < scenarios.count else { return }
            let scenario = scenarios[next]
            next += 1
            let probe = StartupFeedProbe(scenario: scenario, port: CommandLine.arguments[1]) {
                remaining -= 1
                if remaining == 0 { exit(0) }
                startNext()
            }
            probes.append(probe)
            probe.start()
        }
        for _ in 0..<4 { startNext() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 75) {
            print("Startup WebKit checks timed out with \(remaining) unfinished scenarios")
            exit(2)
        }
        app.run()
    }
}

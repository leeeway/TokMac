import AppKit
import WebKit

// Exercise the production loader with local WebKit navigations and an ephemeral data store.
@MainActor
private final class StartupFeedProbe: NSObject, WKNavigationDelegate, WKURLSchemeHandler {
    enum Scenario: String, CaseIterable {
        case retryNetworkError, retryEmptyPage, stopAfterRetry, keepVisiblePage, keepPageWithSlowProbe, followUserNavigation
        case finishSlowPage, stopAfterTwoBlankPages
        case stalledThenResumed, waitForFetchBody, waitForXHR, retryAfterSlowBlankProbe, stopAfterWebProcessExit

        var expectedRequests: Int {
            switch self {
            case .retryNetworkError, .retryEmptyPage, .stopAfterRetry, .stopAfterTwoBlankPages,
                 .retryAfterSlowBlankProbe, .stopAfterWebProcessExit:
                return 2
            default:
                return 1
            }
        }

        var usesHTTP: Bool { self == .waitForFetchBody || self == .waitForXHR }
        var expectsFailure: Bool { self == .stopAfterRetry || self == .stopAfterTwoBlankPages || self == .stopAfterWebProcessExit }
    }

    private let scenario: Scenario
    private let onSuccess: () -> Void
    private let url: URL
    private var requests = 0
    private var failures = 0
    private var verificationScheduled = false
    private var slowTask: WKURLSchemeTask?
    private var slowPageCommitted = false
    private var sawStalled = false
    private var status: StartupFeedLoad.Status?

    private lazy var webView: WKWebView = {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(self, forURLScheme: "tokmac-test")
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: configuration)
        webView.navigationDelegate = self
        return webView
    }()

    private lazy var feed = StartupFeedLoad(
        webView: webView, url: url, contentGracePeriod: 0.2,
        idleTimeout: scenario == .stalledThenResumed ? 0.4 : 30,
        probeTimeout: scenario == .retryAfterSlowBlankProbe ? 0.15 : 3,
        probeInterval: 0.15
    ) { [weak self] status in
        self?.updateStatus(status)
    }

    private func updateStatus(_ status: StartupFeedLoad.Status?) {
        self.status = status
        if status == .stalled { sawStalled = true }
        guard status == .failed else { return }
        failures += 1
        if scenario == .stopAfterTwoBlankPages || scenario == .stopAfterWebProcessExit {
            guard feed.processTerminated(), feed.processTerminated() else {
                fail("Late process exit escaped the exhausted startup's retry limit")
            }
        }
        verify(after: 0.6)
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
        let blank = scenario == .stopAfterTwoBlankPages || (url.path == "/foryou" && requests == 1 &&
            (scenario == .retryEmptyPage || scenario == .followUserNavigation || scenario == .retryAfterSlowBlankProbe))
        let html: String
        if blank {
            html = "<div id='feed'></div>"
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
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
                    guard let self, slowTask === task else { return }
                    guard status == .stalled else { fail("Expected a persistent stall hint before the response resumes") }
                    slowTask = nil
                    task.didReceive(body)
                    task.didFinish()
                }
            }
            return
        }
        let data = Data("<!doctype html><html><body>\(html)</body></html>".utf8)
        task.didReceive(URLResponse(url: url, mimeType: "text/html", expectedContentLength: data.count,
                                    textEncodingName: "utf-8"))
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        if slowTask === task { slowTask = nil }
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
        if scenario.usesHTTP {
            requests += 1
            if requests > scenario.expectedRequests { fail("Unexpected request while data was loading") }
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if slowTask != nil { slowPageCommitted = true }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        feed.navigationFinished(navigation)
        if scenario == .followUserNavigation, webView.url?.path == "/foryou" {
            webView.load(URLRequest(url: URL(string: "tokmac-test://fixture/following")!))
        } else if scenario == .keepPageWithSlowProbe {
            // Keep the committed page's renderer busy past the probe deadline.
            webView.evaluateJavaScript("const until = performance.now() + 3900; while (performance.now() < until) {}")
            verify(after: 5)
        } else if scenario == .retryAfterSlowBlankProbe && requests == 1 {
            webView.evaluateJavaScript("const until = performance.now() + 900; while (performance.now() < until) {}")
        } else if scenario == .stopAfterWebProcessExit {
            let error = WKError(.webContentProcessTerminated)
            feed.navigationFailed(navigation, error: error)
            guard feed.processTerminated() else { fail("Startup process exit escaped its retry limit") }
        } else if scenario.usesHTTP {
            verifyDelayedContent()
        } else if requests == scenario.expectedRequests && !scenario.expectsFailure {
            verify(after: 0.6)
        }
    }

    private func verifyDelayedContent() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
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
            if scenario == .followUserNavigation, webView.url?.path != "/following" {
                fail("Startup retry replaced the user's navigation")
            }
            if scenario == .stalledThenResumed, !sawStalled || status != nil {
                fail("Stall hint did not clear after the original request resumed")
            }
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
        var remaining = StartupFeedProbe.Scenario.allCases.count
        let probes = StartupFeedProbe.Scenario.allCases.map { scenario in
            StartupFeedProbe(scenario: scenario, port: CommandLine.arguments[1]) {
                remaining -= 1
                if remaining == 0 { exit(0) }
            }
        }
        probes.forEach { $0.start() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 55) {
            print("Startup WebKit checks timed out with \(remaining) unfinished scenarios")
            exit(2)
        }
        withExtendedLifetime(probes) { app.run() }
    }
}

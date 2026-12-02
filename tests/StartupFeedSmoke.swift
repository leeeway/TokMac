import AppKit
import WebKit

// Exercise the production loader with local WebKit navigations and an ephemeral data store.
@MainActor
private final class StartupFeedProbe: NSObject, WKNavigationDelegate, WKURLSchemeHandler {
    enum Scenario: String, CaseIterable {
        case retryNetworkError, retryEmptyPage, stopAfterRetry, keepVisiblePage, keepPageWithSlowProbe, followUserNavigation
        case finishSlowPage, stopAfterTwoBlankPages

        var expectedRequests: Int {
            switch self {
            case .retryNetworkError, .retryEmptyPage, .stopAfterRetry, .stopAfterTwoBlankPages: return 2
            case .keepVisiblePage, .keepPageWithSlowProbe, .followUserNavigation, .finishSlowPage: return 1
            }
        }
    }

    private let scenario: Scenario
    private let onSuccess: () -> Void
    private let url = URL(string: "tokmac-test://fixture/foryou")!
    private var requests = 0
    private var failures = 0
    private var verificationScheduled = false
    private var slowTask: WKURLSchemeTask?
    private var slowPageCommitted = false

    private lazy var webView: WKWebView = {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(self, forURLScheme: "tokmac-test")
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: configuration)
        webView.navigationDelegate = self
        return webView
    }()

    private lazy var feed = StartupFeedLoad(webView: webView, url: url, contentGracePeriod: 0.2) { [weak self] in
        guard let self else { return }
        failures += 1
        verify(after: 0.6)
    }

    init(scenario: Scenario, onSuccess: @escaping () -> Void) {
        self.scenario = scenario
        self.onSuccess = onSuccess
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
            (scenario == .retryEmptyPage || scenario == .followUserNavigation))
        let html: String
        if blank {
            html = "<div id='feed'></div>"
        } else {
            html = """
                <video width="320" height="180"></video>
                <script>Object.defineProperty(document, 'body', {get() { throw new Error('page override'); }});</script>
                """
        }
        if scenario == .finishSlowPage {
            slowTask = task
            let header = Data("<!doctype html><html><head>".utf8)
            let body = Data("</head><body>\(html)</body></html>".utf8)
            task.didReceive(URLResponse(url: url, mimeType: "text/html", expectedContentLength: -1,
                                        textEncodingName: "utf-8"))
            task.didReceive(header)
            sendSlowPage(to: task, remainingChunks: 5, body: body)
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
        } else if requests == scenario.expectedRequests {
            verify(after: 0.6)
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
            let expectedFailures = scenario == .stopAfterRetry || scenario == .stopAfterTwoBlankPages ? 1 : 0
            guard requests == scenario.expectedRequests, failures == expectedFailures else {
                fail("Received \(requests) requests and \(failures) terminal errors")
            }
            if scenario == .followUserNavigation, webView.url?.path != "/following" {
                fail("Startup retry replaced the user's navigation")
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
            StartupFeedProbe(scenario: scenario) {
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

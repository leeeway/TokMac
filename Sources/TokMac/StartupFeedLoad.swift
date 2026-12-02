import WebKit
import os

@MainActor
final class StartupFeedLoad {
    nonisolated static let url = URL(string: "https://www.tiktok.com/foryou")!
    static let requestTimeout: TimeInterval = 30

    private enum Failure: String {
        case requestRejected, navigationError, serverError, blankPage, webProcessTerminated
    }

    private struct Attempt {
        let navigation: WKNavigation
        let isRetry: Bool
    }

    private let webView: WKWebView
    private let feedURL: URL
    private let contentGracePeriod: TimeInterval
    private let showFailure: () -> Void
    private let logger = Logger(subsystem: "cn.leeeway.TokMac", category: "startup")
    private var attempt: Attempt?
    private var check: DispatchWorkItem?

    init(webView: WKWebView, url: URL = StartupFeedLoad.url, contentGracePeriod: TimeInterval = 12,
         showFailure: @escaping () -> Void) {
        self.webView = webView
        self.feedURL = url
        self.contentGracePeriod = contentGracePeriod
        self.showFailure = showFailure
    }

    func start() {
        cancel()
        load(isRetry: false)
    }

    func cancel() {
        attempt = nil
        check?.cancel()
        check = nil
    }

    func navigationStarted(_ navigation: WKNavigation?) {
        if let attempt, attempt.navigation !== navigation { cancel() }
    }

    func navigationFinished(_ navigation: WKNavigation?) {
        guard let navigation, attempt?.navigation === navigation else { return }
        // A committed document can still be empty while its response is arriving.
        scheduleCheck(after: contentGracePeriod) { [weak self] in self?.checkPage(for: navigation) }
    }

    func navigationFailed(_ navigation: WKNavigation?, error: Error) {
        guard let navigation, attempt?.navigation === navigation else { return }
        if (error as? URLError)?.code == .cancelled {
            cancel()
        } else {
            fail(navigation, reason: .navigationError)
        }
    }

    func receivedServerError() -> Bool {
        guard let navigation = attempt?.navigation else { return false }
        DispatchQueue.main.async { [weak self] in self?.fail(navigation, reason: .serverError) }
        return true
    }

    func processTerminated() -> Bool {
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
    }

    private func scheduleCheck(after delay: TimeInterval, action: @escaping () -> Void) {
        check?.cancel()
        let work = DispatchWorkItem(block: action)
        check = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func checkPage(for navigation: WKNavigation) {
        guard attempt?.navigation === navigation, !webView.isLoading else { return }

        // A busy renderer can fail to answer even while the page is visible.
        scheduleCheck(after: 3) { [weak self] in
            guard let self, self.attempt?.navigation === navigation else { return }
            logger.debug("Startup content check timed out after navigation finished")
            cancel()
        }
        webView.evaluateJavaScript(Self.hasPageContentScript, in: nil, in: .defaultClient) { [weak self] result in
            guard let self, self.attempt?.navigation === navigation else { return }
            switch result {
            case .success(let content) where (content as? Bool) == false && !webView.isLoading:
                fail(navigation, reason: .blankPage)
            case .failure:
                logger.debug("Startup content check could not inspect the finished page")
                cancel()
            default:
                cancel()
            }
        }
    }

    private func fail(_ navigation: WKNavigation, reason: Failure) {
        guard let attempt, attempt.navigation === navigation else { return }
        cancel()
        recover(isRetry: attempt.isRetry, reason: reason)
    }

    private func recover(isRetry: Bool, reason: Failure) {
        if isRetry {
            logger.notice("Startup feed failed after retry: \(reason.rawValue, privacy: .public)")
            showFailure()
        } else {
            logger.notice("Retrying startup feed: \(reason.rawValue, privacy: .public)")
            load(isRetry: true)
        }
    }

    private static let hasPageContentScript = """
        (() => {
            if (document.readyState !== 'complete') return null;
            if (location.href === 'about:blank') return false;
            if (location.pathname.replace(/\\/$/, '') !== '/foryou') return true;
            if (document.body?.innerText.trim()) return true;
            return Array.from(document.querySelectorAll('video, img, canvas, iframe')).some(element => {
                const rect = element.getBoundingClientRect();
                return rect.width >= 32 && rect.height >= 32 && getComputedStyle(element).visibility === 'visible';
            });
        })()
        """
}

import Foundation

struct StartupFeedLoad<Navigation: AnyObject> {
    enum Attempt {
        case initial, retry

        var request: URLRequest {
            URLRequest(url: StartupFeedLoad.url,
                       cachePolicy: self == .initial ? .useProtocolCachePolicy : .reloadIgnoringLocalCacheData,
                       timeoutInterval: 30)
        }
    }

    static var url: URL { URL(string: "https://www.tiktok.com/foryou")! }

    private var active: (navigation: Navigation, attempt: Attempt)?
    var navigation: Navigation? { active?.navigation }

    mutating func track(_ navigation: Navigation, as attempt: Attempt) {
        active = (navigation, attempt)
    }

    mutating func cancel() {
        active = nil
    }

    mutating func take(_ navigation: Navigation) -> Attempt? {
        guard let active, active.navigation === navigation else { return nil }
        self.active = nil
        return active.attempt
    }

    static var hasPageContentScript: String {
        """
        (() => {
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
}

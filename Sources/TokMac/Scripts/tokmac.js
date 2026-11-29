(function() {
    if (window.__tokmac_injected) return;
    window.__tokmac_injected = true;

    if (window !== window.top || !isTrustedPage()) return;

    function isTrustedPage() {
        const host = window.location.hostname;
        return window.location.protocol === 'https:' &&
            (host === 'tiktok.com' || host.endsWith('.tiktok.com'));
    }

    function installStyle() {
        if (document.getElementById('__tokmac_clean_style')) return;
        const parent = document.head || document.documentElement;
        if (!parent) return;
        const style = document.createElement('style');
        style.id = '__tokmac_clean_style';
        style.textContent = `/* TokMac Clean & Lightweight CSS */

/* Hide distracting download banners and app promotion prompts */
div[class*="DivBannerContainer"],
div[class*="DivDownloadLinkContainer"],
div[class*="DivMobileAppWrapper"],
div[class*="DivGetAppContainer"],
div[class*="DivDesktopDownloadPrompt"],
div[id*="get-app"],
div[class*="DivAppBannerContainer"],
div[class*="DivTopNavDownloadLink"] {
    display: none !important;
}

/* Sleek macOS scrollbar styling */
::-webkit-scrollbar {
    width: 6px;
    height: 6px;
}
::-webkit-scrollbar-track {
    background: transparent;
}
::-webkit-scrollbar-thumb {
    background: rgba(255, 255, 255, 0.2);
    border-radius: 4px;
}
::-webkit-scrollbar-thumb:hover {
    background: rgba(255, 255, 255, 0.4);
}`;
        parent.appendChild(style);
    }
    if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', installStyle, { once: true });
    } else {
        installStyle();
    }

    // Allow native right click on all elements including video
    window.addEventListener('contextmenu', function(e) {
        e.stopImmediatePropagation();
    }, true);

    function getActiveVideo() {
        const { innerWidth: width, innerHeight: height } = window;
        let best = null;
        for (const video of document.querySelectorAll('video')) {
            const rect = video.getBoundingClientRect();
            const visibleWidth = Math.min(rect.right, width) - Math.max(rect.left, 0);
            const visibleHeight = Math.min(rect.bottom, height) - Math.max(rect.top, 0);
            if (visibleWidth <= 0 || visibleHeight <= 0) continue;
            const area = visibleWidth * visibleHeight;
            if (area < 0.1 * Math.min(rect.width * rect.height, width * height)) continue;
            const style = window.getComputedStyle?.(video);
            if (style?.visibility === 'hidden' || style?.visibility === 'collapse' || style?.opacity === '0') continue;

            const playing = video.paused === false && !video.ended;
            const distance = Math.hypot((rect.left + rect.right - width) / 2, (rect.top + rect.bottom - height) / 2);
            if (!best || (playing && !best.playing) ||
                (playing === best.playing && (area > best.area || (area === best.area && distance < best.distance)))) {
                best = { video, playing, area, distance };
            }
        }
        return best?.video ?? null;
    }

    function videoCard(video) {
        return video.closest('[data-e2e="recommend-list-item-container"], article, [data-e2e="feed-item"]');
    }

    function videoPermalink(value) {
        if (!value) return null;
        try {
            const url = new URL(value, window.location.href);
            if (url.protocol !== 'https:' || url.port || url.username || url.password ||
                (url.hostname !== 'tiktok.com' && !url.hostname.endsWith('.tiktok.com'))) return null;
            const path = url.pathname.match(/^\/@([A-Za-z0-9._]{1,64})\/video\/([0-9]{1,32})\/?$/);
            return path ? `https://www.tiktok.com/@${path[1]}/video/${path[2]}` : null;
        } catch (_) { return null; }
    }

    function activeVideoLink(video, card) {
        if (!video) return null;
        const directLink = videoPermalink(video.closest('a[href]')?.href);
        if (directLink) return directLink;

        const links = new Set(Array.from(card?.querySelectorAll('a[href]') ?? [], link => videoPermalink(link.href))
            .filter(Boolean));
        if (links.size === 1) return links.values().next().value;
        const detailLink = videoPermalink(window.location.href);
        if (detailLink && (links.has(detailLink) ||
            (links.size === 0 && (video.closest('[role="dialog"], [data-e2e="browse-video"]') ||
                document.querySelectorAll('video').length === 1)))) return detailLink;
        return null;
    }

    window.tokmacCurrentVideoLink = function() {
        const video = getActiveVideo();
        return activeVideoLink(video, video && videoCard(video));
    };

    window.tokmacWatchLaterDetails = function(expectedLink = null) {
        const detailLink = videoPermalink(window.location.href);
        if (expectedLink !== null && detailLink !== expectedLink) return null;
        const video = getActiveVideo();
        const card = video && videoCard(video);
        const activeLink = activeVideoLink(video, card);
        const url = expectedLink ?? activeLink;
        if (!url) return null;

        const metadata = matchingMetadata(videoID(url));
        const isDetail = url === detailLink;
        const scope = url === activeLink ? card || video?.closest('[data-e2e="browse-video"], [role="dialog"]') : null;
        const descriptions = scope?.querySelectorAll('[data-e2e="video-desc"], [data-e2e="browse-video-desc"]');
        const description = descriptions?.length === 1 ? descriptions[0].textContent : null;
        const meta = name => isDetail ? document.querySelector(`meta[property="${name}"]`)?.content : null;
        const title = [metadata?.title, metadata?.desc, description, meta('og:description'), meta('og:title')]
            .find(value => typeof value === 'string' && value.trim());
        const thumbnailUrl = [metadata?.video?.cover, url === activeLink ? video?.poster : null, meta('og:image')]
            .map(coverURL).find(Boolean);
        const caption = title?.trim().slice(0, 1024).replace(/[\uD800-\uDBFF]$/, '');
        return { url, title: caption || null, thumbnailUrl: thumbnailUrl || null };
    };

    function coverURL(value) {
        if (typeof value !== 'string' || !value || value.length > 4096) return null;
        try {
            const url = new URL(value, window.location.href);
            const domains = ['tiktokcdn.com', 'tiktokcdn-us.com', 'tiktokcdn-eu.com'];
            return url.protocol === 'https:' && !url.port && !url.username && !url.password &&
                domains.some(domain => url.hostname === domain || url.hostname.endsWith('.' + domain)) ? url.href : null;
        } catch (_) { return null; }
    }

    const nextFeedControl = '[data-e2e="feed-arrow-down"], [data-e2e="feed-navigation-next"]';
    const previousFeedControl = '[data-e2e="feed-arrow-up"], [data-e2e="feed-navigation-prev"]';
    const nextVideoLabel = 'button[aria-label="Next video" i], button[aria-label="下一个视频"]';
    const previousVideoLabel = 'button[aria-label="Previous video" i], button[aria-label="上一个视频"]';
    const feedNavigationControls = [nextFeedControl, previousFeedControl, nextVideoLabel, previousVideoLabel].join(', ');

    function navigateVideo(direction, video) {
        const feedControl = direction > 0 ? nextFeedControl : previousFeedControl;
        const videoLabel = direction > 0 ? nextVideoLabel : previousVideoLabel;
        const dialog = video.closest('[role="dialog"]');
        const feed = video.closest('[data-e2e="recommend-list"], [data-e2e="feed-list"], main');
        const scope = dialog || feed || document;
        const button = scope.querySelector(feedControl) ||
            (!dialog && isForYouFeed() && document.querySelector(feedControl)) ||
            scope.querySelector(videoLabel);
        if (button && !button.disabled && button.getAttribute?.('aria-disabled') !== 'true') {
            button.click();
            return;
        }
        // Scroll the container owning this player instead of the page or an unrelated carousel.
        for (let parent = video.parentElement; parent && parent !== document.body; parent = parent.parentElement) {
            if (parent.scrollHeight > parent.clientHeight &&
                /^(auto|scroll|overlay)$/.test(window.getComputedStyle?.(parent)?.overflowY ?? '')) {
                parent.scrollBy({ top: direction * parent.clientHeight * 0.85, behavior: 'smooth' });
                return;
            }
            if (parent === dialog) return;
        }
        if (!dialog) window.scrollBy({ top: direction * window.innerHeight * 0.85, behavior: 'smooth' });
    }

    window.tokmacTogglePlay = function() {
        const v = layoutChange ? findAnchoredVideo(layoutChange.anchor) : getActiveVideo();
        if (!v) return;
        if (layoutChange) layoutChange.anchor.paused = !v.paused;
        if (v.paused) v.play();
        else v.pause();
    };

    window.tokmacToggleMute = function() {
        const v = getActiveVideo();
        if (!v) return;
        v.muted = !v.muted;
    };

    window.tokmacToggleComments = function() {
        const video = getActiveVideo();
        if (!video) return;
        const selector = 'button[data-e2e="feed-comment-icon"], span[data-e2e="comment-icon"], ' +
            '[data-e2e="feed-comment-button"], button[aria-label*="Comment"], button[aria-label*="评论"]';
        const card = videoCard(video);
        const commentBtn = card?.querySelector(selector);
        if (commentBtn) {
            commentBtn.click();
        } else if (document.querySelectorAll('video').length === 1) {
            // A dedicated video page may put its comment control beside the player.
            const buttons = document.querySelectorAll(selector);
            if (buttons.length === 1) buttons[0].click();
        }
    };

    function isTextEntry(element) {
        return !!element && (element.isContentEditable ||
            !!element.closest?.('input, textarea, select, [role="textbox"], [role="combobox"]'));
    }

    function isEditing(element) {
        return isTextEntry(element) || !!element?.closest?.('button, a[href], [role="button"]');
    }

    function isForYouFeed() {
        return ['/', '/foryou', '/foryou/'].includes(window.location.pathname);
    }

    const feedCardSelector = '[data-e2e="feed-video"], [data-e2e="recommend-list-item-container"], [data-e2e="feed-item"], article';
    const overlaySelector = '[data-e2e="anchoring-chrome-host"]';
    const adScopeSelector = `${feedCardSelector}, ${overlaySelector}`;
    const overlayIDAttribute = 'data-more-menu-item-id';
    const adMarkerSelector = '[data-e2e="ad-tag"], [data-e2e="ttam-ads-cta"]';
    const sponsoredLabels = ['ad', 'sponsored', 'sponsored ad', '广告', '廣告', '赞助', '贊助', '赞助广告', '贊助廣告'];
    const adBadgeSelector = [
        adMarkerSelector, '[data-e2e="sponsored-tag"], [data-e2e="sponsored-label"], [data-e2e="ad-label"]',
        ...sponsoredLabels.map(label => `[aria-label="${label}" i]`)
    ].join(', ');

    function feedItem(video = getActiveVideo()) {
        if (!video || video.closest('[role="dialog"], [data-e2e="browse-video"]')) return null;
        const card = video.closest('[data-e2e="feed-video"]') || videoCard(video);
        if (!card) return null;
        const wrapper = video.closest('[id^="xgwrapper-"]');
        const playerID = wrapper?.id.match(/^xgwrapper-\d+-(\d+)$/)?.[1];
        const id = playerID || videoID(activeVideoLink(video, card));
        return { video, card, playerID, id, key: id || video };
    }

    function isVisibleAdBadge(badge) {
        if (badge.getClientRects().length === 0 || badge.closest('[hidden], [aria-hidden="true"]') ||
            window.getComputedStyle(badge).visibility !== 'visible') return false;
        for (let node = badge; node; node = node.parentElement) {
            if (window.getComputedStyle(node).opacity === '0') return false;
        }
        return true;
    }

    let layoutChange = null;
    let downloadSelection = null;

    function playbackVideoID(video) {
        return feedItem(video)?.id || videoID(activeVideoLink(video, videoCard(video)));
    }

    function playbackSource(video) {
        return video.currentSrc || video.src || video.querySelector?.('source[src]')?.src;
    }

    function playbackAnchor(video) {
        return video && {
            video, id: playbackVideoID(video), source: playbackSource(video),
            time: video.currentTime, paused: video.paused
        };
    }

    function findAnchoredVideo(anchor) {
        if (!anchor) return null;
        const matches = video => anchor.id ? playbackVideoID(video) === anchor.id :
            video === anchor.video && !!anchor.source && playbackSource(video) === anchor.source;
        const active = getActiveVideo();
        if (active && matches(active)) return active;
        if (anchor.video.isConnected && matches(anchor.video)) return anchor.video;
        return Array.from(document.querySelectorAll('video')).find(matches);
    }

    function endLayoutChange() {
        if (!layoutChange) return;
        window.clearTimeout(layoutChange.timer);
        layoutChange = null;
        feedNavigation.schedule();
        playbackRecovery.consider(getActiveVideo());
    }

    window.tokmacBeginLayoutChange = function(token) {
        const url = window.location.href;
        const previous = layoutChange?.url === url ? layoutChange.anchor : null;
        const video = previous ? null : getActiveVideo();
        // Let an advance already issued by the ad watcher move the feed forward.
        const anchor = previous || (video?.ended || feedNavigation.isLeavingAd(video) ? null : playbackAnchor(video));
        playbackRecovery.cancel();
        if (layoutChange) window.clearTimeout(layoutChange.timer);
        layoutChange = { token, url, forYou: isForYouFeed(), anchor, timer: window.setTimeout(endLayoutChange, 1500) };
        return true;
    };

    window.tokmacFinishLayoutChange = function(token) {
        const change = layoutChange;
        if (change?.token !== token) return;
        window.clearTimeout(change.timer);
        const until = window.performance.now() + 450;
        function restore() {
            if (layoutChange !== change) return;
            if (window.location.href !== change.url && !(change.forYou && isForYouFeed())) {
                endLayoutChange();
                return;
            }
            const anchor = change.anchor;
            if (anchor) {
                const video = findAnchoredVideo(anchor);
                if (video?.ended) {
                    endLayoutChange();
                    return;
                }
                if (video && video.getClientRects().length > 0) {
                    const item = feedItem(video);
                    const rect = video.getBoundingClientRect();
                    const midpoint = window.innerHeight / 2;
                    if (item && (rect.top > midpoint || rect.bottom < midpoint || getActiveVideo() !== video)) {
                        item.card.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' });
                    }
                    if (video.readyState >= 1 && getActiveVideo() === video) {
                        if (Number.isFinite(anchor.time) && video.currentTime + 0.3 < anchor.time) {
                            video.currentTime = Number.isFinite(video.duration) ? Math.min(anchor.time, video.duration) : anchor.time;
                        }
                        if (anchor.paused && !video.paused) video.pause();
                        if (anchor.paused === false && video.paused) video.play().catch(() => {});
                    }
                }
            }
            if (window.performance.now() < until) change.timer = window.setTimeout(restore, 80);
            else endLayoutChange();
        }
        change.timer = window.setTimeout(restore, 32);
    };

    document.addEventListener('ended', event => {
        // Give the page's own end-of-video navigation precedence over layout restoration.
        if (event.target?.ended && event.target === findAnchoredVideo(layoutChange?.anchor)) endLayoutChange();
    }, true);
    window.addEventListener('popstate', endLayoutChange);

    function watchForPlaybackStalls() {
        const startupTimeout = 12000;
        const startupPosition = 0.25;
        const haveFutureData = 3;
        const playedSources = new WeakMap();
        const retriedIDs = new Set();
        const retriedPlayers = new WeakMap();
        let pending = null;
        let scrollTimer = null;

        function cancel() {
            if (pending) window.clearTimeout(pending.timer);
            pending = null;
        }

        function isStalledAtStart(video) {
            if (layoutChange || scrollTimer !== null || document.hidden || video?.localName !== 'video' || !video.isConnected ||
                video.paused !== false || video.ended || video.seeking || video.error || video.srcObject ||
                video.playbackRate <= 0 || video.duration === Infinity ||
                !(video.currentTime < startupPosition && video.readyState < haveFutureData) ||
                getActiveVideo() !== video || feedNavigation.isLeavingAd(video)) return false;
            const { top, bottom } = video.getBoundingClientRect();
            const midpoint = window.innerHeight / 2;
            return top <= midpoint && bottom >= midpoint;
        }

        function consider(video) {
            if (!isStalledAtStart(video)) return;
            const source = playbackSource(video);
            const direct = httpURL(source);
            if (!direct && !source?.startsWith(`blob:${window.location.origin}/`)) return;
            const id = playbackVideoID(video);
            const previousID = retriedPlayers.get(video);
            if (retriedIDs.has(id) || (previousID !== undefined && (!previousID || !id)) ||
                playedSources.get(video) === source) return;
            const page = window.location.href;
            if (pending?.video === video && pending.source === source && pending.id === id && pending.page === page) return;
            cancel();
            const timer = window.setTimeout(() => {
                pending = null;
                if (window.location.href !== page || !isStalledAtStart(video) ||
                    playbackSource(video) !== source || playbackVideoID(video) !== id) return;
                if (id) retriedIDs.add(id);
                retriedPlayers.set(video, id);
                if (direct) video.load();
                // Loading a Blob-backed player can detach the site's MediaSource.
                else video.pause();
                video.play().catch(() => {});
            }, startupTimeout);
            pending = { video, source, id, page, timer };
        }

        for (const name of ['play', 'waiting', 'stalled', 'loadedmetadata']) {
            document.addEventListener(name, event => consider(event.target), true);
        }
        for (const name of ['pause', 'seeking', 'ended', 'emptied', 'playing']) {
            document.addEventListener(name, event => {
                if (pending?.video === event.target) cancel();
            }, true);
        }
        document.addEventListener('timeupdate', ({ target: video }) => {
            if (video.localName !== 'video' || video.currentTime < startupPosition) return;
            playedSources.set(video, playbackSource(video));
            if (pending?.video === video) cancel();
        }, true);
        document.addEventListener('visibilitychange', () => {
            cancel();
            consider(getActiveVideo());
        });
        document.addEventListener('scroll', () => {
            if (scrollTimer !== null) window.clearTimeout(scrollTimer);
            scrollTimer = window.setTimeout(() => {
                scrollTimer = null;
                consider(getActiveVideo());
            }, 180);
        }, { capture: true, passive: true });
        consider(getActiveVideo());
        return { consider, cancel };
    }

    function watchForFeedAds() {
        const badgeOwners = new WeakMap();
        let moving = null;
        let issuingNavigation = false;
        let lastMetadataID;
        let lastMetadataSource;
        let lastMetadataElement;
        let metadataIsAd = false;
        let lastGesture = -Infinity;
        let suppressGesture = false;
        let timer = null;

        function hasAdBadge(container, owner, addedNodes = []) {
            if (!container || !owner) return false;
            let found = false;
            for (const badge of container.querySelectorAll(adBadgeSelector)) {
                if (badge.closest(adScopeSelector) !== container || addedNodes.some(node => node.contains(badge))) continue;
                if (!badge.matches(adMarkerSelector)) {
                    const labels = [badge.getAttribute('aria-label'), badge.textContent];
                    if (!labels.some(label => sponsoredLabels.includes(label?.trim().toLowerCase())) ||
                        badge.closest('[data-e2e="video-desc"], [data-e2e="browse-video-desc"], [data-e2e="comment-level-1"]')) continue;
                }
                // A retained badge node belongs to the item it was first seen on.
                if (!badgeOwners.has(badge)) badgeOwners.set(badge, owner);
                if (badgeOwners.get(badge) === owner && isVisibleAdBadge(badge)) found = true;
            }
            return found;
        }

        function hasCurrentAd(item) {
            const overlay = item.playerID && document.querySelector(overlaySelector);
            const overlayID = overlay?.querySelector(`[${overlayIDAttribute}]`)?.getAttribute(overlayIDAttribute);
            // Remember the badge's previous owner even while the player and overlay disagree.
            const overlayAd = hasAdBadge(overlay, overlayID);
            const cardAd = hasAdBadge(item.card, item.key);
            return cardAd || (overlayAd && overlayID === item.playerID);
        }

        function schedule() {
            if (!isForYouFeed()) {
                moving = null;
                lastGesture = -Infinity;
                return;
            }
            if (timer === null && !document.hidden && !layoutChange) {
                timer = window.setTimeout(skipCurrentAd, 180);
            }
        }

        function postpone() {
            if (timer !== null) window.clearTimeout(timer);
            timer = null;
            schedule();
        }

        function prepareNavigation(video, isUserInput = true) {
            const item = isForYouFeed() && feedItem(video);
            if (!item) return true;
            if (moving?.key === item.key && moving.automatic && window.performance.now() < moving.until) {
                return !isUserInput;
            }
            hasCurrentAd(item);
            moving = { key: item.key, automatic: false };
            postpone();
            return true;
        }

        function navigate(direction, video) {
            issuingNavigation = true;
            try { navigateVideo(direction, video); }
            finally { issuingNavigation = false; }
        }

        function skipCurrentAd() {
            timer = null;
            if (layoutChange || document.hidden || document.fullscreenElement || !isForYouFeed() ||
                document.designMode === 'on' || isTextEntry(document.activeElement)) return;
            const item = feedItem();
            if (!item || item.video.webkitDisplayingFullscreen) return;
            const rect = item.video.getBoundingClientRect();
            const center = window.innerHeight / 2;
            if (rect.top > center || rect.bottom < center) return;
            const markedAd = hasCurrentAd(item);
            if (moving?.key === item.key) return;
            moving = null;
            if (!markedAd) {
                const source = window.__UNIVERSAL_DATA_FOR_REHYDRATION__;
                const element = document.getElementById('__UNIVERSAL_DATA_FOR_REHYDRATION__');
                if (lastMetadataID !== item.id || lastMetadataSource !== source || lastMetadataElement !== element) {
                    lastMetadataID = item.id;
                    lastMetadataSource = source;
                    lastMetadataElement = element;
                    metadataIsAd = matchingMetadata(item.id)?.isAd === true;
                }
                if (!metadataIsAd) return;
            }

            moving = { key: item.key, automatic: true, until: window.performance.now() + 800 };
            navigate(1, item.video);
            schedule();
        }

        // Wait for scrolling to settle before using the active player.
        document.addEventListener('scroll', postpone, { capture: true, passive: true });
        function onFeedGesture(event) {
            if (!isForYouFeed() || !event.target?.closest?.(feedCardSelector)) return;
            const now = window.performance.now();
            // A wheel or touch gesture can keep firing after the new item begins rendering.
            if (now - lastGesture >= 180) suppressGesture = !prepareNavigation();
            lastGesture = now;
            if (suppressGesture && event.cancelable) {
                event.preventDefault();
                event.stopImmediatePropagation();
            } else {
                if (!suppressGesture && event.isTrusted) endLayoutChange();
                postpone();
            }
        }
        for (const event of ['wheel', 'touchmove']) {
            document.addEventListener(event, onFeedGesture, { capture: true, passive: false });
        }
        document.addEventListener('click', event => {
            if (issuingNavigation || !event.target?.closest?.(feedNavigationControls)) return;
            if (prepareNavigation(undefined, event.isTrusted)) { endLayoutChange(); return; }
            event.preventDefault();
            event.stopImmediatePropagation();
        }, true);
        document.addEventListener('playing', schedule, true);
        for (const event of ['transitionend', 'animationend']) {
            document.addEventListener(event, event => {
                if (event.target?.closest?.(adScopeSelector)) schedule();
            }, true);
        }
        document.addEventListener('focusout', schedule);
        document.addEventListener('visibilitychange', schedule);
        window.addEventListener('popstate', schedule);
        window.addEventListener('pageshow', schedule);
        new MutationObserver(records => {
            let addedNodes;
            let check = false;
            for (const record of records) {
                if (record.type === 'characterData' && !record.target.parentElement?.closest(adBadgeSelector)) continue;
                check = true;
                if (record.attributeName === overlayIDAttribute && record.oldValue) {
                    // A fresh badge inserted in the same update belongs to the new overlay.
                    addedNodes ??= records.flatMap(change => Array.from(change.addedNodes));
                    hasAdBadge(record.target.closest(overlaySelector), record.oldValue, addedNodes);
                }
            }
            if (check) schedule();
        }).observe(document, {
            subtree: true,
            childList: true,
            characterData: true,
            attributes: true,
            attributeOldValue: true,
            attributeFilter: ['data-e2e', overlayIDAttribute, 'aria-label', 'hidden', 'aria-hidden', 'src', 'id']
        });
        schedule();
        function navigateManually(direction) {
            const video = getActiveVideo();
            if (video && prepareNavigation(video)) {
                endLayoutChange();
                navigate(direction, video);
            }
        }
        function isLeavingAd(video) {
            return !!video && isForYouFeed() && !!moving?.automatic && feedItem(video)?.key === moving.key;
        }
        return { navigateManually, schedule, isLeavingAd };
    }

    window.addEventListener('keydown', function(event) {
        if (!event.isTrusted || event.defaultPrevented || event.isComposing || event.keyCode === 229 ||
            event.metaKey || event.ctrlKey || event.altKey || event.shiftKey ||
            document.designMode === 'on' || isEditing(event.target) || isEditing(document.activeElement)) return;
        const action = {
            j: window.tokmacNextVideo, ArrowDown: window.tokmacNextVideo,
            k: window.tokmacPrevVideo, ArrowUp: window.tokmacPrevVideo,
            ' ': window.tokmacTogglePlay, m: window.tokmacToggleMute, c: window.tokmacToggleComments
        }[event.key];
        if (!action || !getActiveVideo()) return;
        event.preventDefault();
        event.stopImmediatePropagation();
        if (!event.repeat) action();
    }, true);

    function httpURL(value) {
        if (typeof value !== 'string') return null;
        try {
            const url = new URL(value);
            return url.protocol === 'https:' || url.protocol === 'http:' ? url.href : null;
        } catch (_) { return null; }
    }

    function videoID(value) {
        return typeof value === 'string' ? value.match(/\/video\/(\d+)/)?.[1] : null;
    }

    // Only use metadata belonging to the visible card (or to a dedicated video page).
    // Never take the first unrelated recommendation from the hydration payload.
    function matchingMetadata(id) {
        if (!id) return null;
        const seen = new WeakSet();
        const stack = [window.__UNIVERSAL_DATA_FOR_REHYDRATION__];
        const payload = document.getElementById('__UNIVERSAL_DATA_FOR_REHYDRATION__');
        if (payload) {
            try { stack.push(JSON.parse(payload.textContent)); } catch (_) {}
        }
        let visited = 0;
        while (stack.length && visited++ < 20000) {
            const node = stack.pop();
            if (!node || typeof node !== 'object' || seen.has(node)) continue;
            seen.add(node);
            if (String(node.id ?? node.aweme_id ?? '') === id && node.video) return node;
            for (const child of Object.values(node)) {
                if (child && typeof child === 'object') stack.push(child);
            }
        }
        return null;
    }

    function downloadInfo(video, id) {
        if (!video) return null;
        const card = videoCard(video);
        const metadata = matchingMetadata(id);
        const src = video.currentSrc || video.src;
        let url = httpURL(src);
        if (!url) {
            for (const source of video.querySelectorAll('source')) {
                url = httpURL(source.src);
                if (url) break;
            }
        }
        if (!url && metadata) {
            url = httpURL(metadata.video.downloadAddr) || httpURL(metadata.video.playAddr);
        }
        if (!url && typeof src === 'string' && src.startsWith('blob:')) {
            try {
                if (new URL(src).origin === window.location.origin) url = src;
            } catch (_) {}
        }
        if (!url) return null;
        const authorEl = card?.querySelector('[data-e2e="video-author-uniqueid"], [data-e2e="user-title"]');
        return {
            url,
            author: metadata?.author?.uniqueId || authorEl?.textContent?.trim() || 'TikTok',
            isBlob: url.startsWith('blob:')
        };
    }

    window.tokmacGetVideoDownloadInfo = function(token, reuse = false) {
        if (!token) return null;
        if (!reuse && downloadSelection?.token !== token) {
            const video = layoutChange ? null : getActiveVideo();
            const anchor = layoutChange ? layoutChange.anchor :
                feedNavigation.isLeavingAd(video) ? null : playbackAnchor(video);
            downloadSelection = { token, url: window.location.href, anchor };
        }
        const selection = downloadSelection;
        if (selection?.token !== token || selection.url !== window.location.href || !selection.anchor) return null;
        if (layoutChange) return { waiting: true };
        return downloadInfo(findAnchoredVideo(selection.anchor), selection.anchor.id);
    };

    // The browser streams Blob bytes directly to its native download implementation.
    // No file paths, file contents, or native write privileges are exposed to JavaScript.
    window.tokmacDownloadBlob = function(url) {
        if (typeof url !== 'string' || !url.startsWith('blob:') ||
            new URL(url).origin !== window.location.origin) throw new Error('Invalid Blob origin');
        const anchor = document.createElement('a');
        anchor.href = url;
        anchor.download = 'TikTok_video.mp4';
        document.body.appendChild(anchor);
        anchor.click();
        anchor.remove();
    };

    const feedNavigation = watchForFeedAds();
    const playbackRecovery = watchForPlaybackStalls();
    window.tokmacNextVideo = () => feedNavigation.navigateManually(1);
    window.tokmacPrevVideo = () => feedNavigation.navigateManually(-1);
})();

const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');
const script = fs.readFileSync(path.join(__dirname, '../Sources/TokMac/Scripts/tokmac.js'), 'utf8');

function fixture({ headReady = true, source = 'blob:https://www.tiktok.com/current', id = null, metadata, host = 'www.tiktok.com', frame = false } = {}) {
    const events = {};
    const timers = new Map();
    let nextTimer = 0;
    let now = 0;
    const styles = [];
    const anchors = [];
    function listen(name, callback) {
        const earlier = events[name];
        events[name] = earlier ? event => { earlier(event); callback(event); } : callback;
    }
    const links = id ? [{ href: `https://www.tiktok.com/@user/video/${id}` }] : [];
    const card = {
        querySelector: selector => selector.includes('/video/') ? links[0] ?? null : null,
        querySelectorAll: selector => selector === 'a[href]' ? links : []
    };
    const video = { localName: 'video', currentSrc: source, closest: () => card, querySelectorAll: () => [],
        getClientRects: () => [{}],
        getBoundingClientRect: () => ({ top: 0, bottom: 800, left: 0, right: 500, width: 500, height: 800 }) };
    const videos = [video];
    const window = {
        location: { protocol: 'https:', hostname: host, origin: `https://${host}`, pathname: '/foryou' },
        innerWidth: 1000, innerHeight: 800, addEventListener: listen, scrollBy() {},
        getComputedStyle: node => ({ visibility: 'visible', opacity: node.opacity ?? '1' }),
        performance: { now: () => now },
        setTimeout(callback, delay) {
            const id = ++nextTimer;
            timers.set(id, { callback, due: now + delay });
            return id;
        },
        clearTimeout: id => timers.delete(id),
        __UNIVERSAL_DATA_FOR_REHYDRATION__: metadata
    };
    window.top = frame ? {} : window;
    const document = {
        readyState: headReady ? 'complete' : 'loading',
        head: headReady ? { appendChild: style => styles.push(style) } : null,
        documentElement: null,
        body: { appendChild: anchor => anchors.push(anchor) },
        getElementById: () => null,
        createElement: () => ({ click() { this.clicked = true; }, remove() { this.removed = true; } }),
        addEventListener: listen,
        querySelectorAll: () => videos,
        querySelector: () => null
    };
    class MutationObserver {
        constructor(callback) { events.mutation = (records = [{ type: 'childList' }]) => callback(records); }
        observe() {}
    }
    vm.runInNewContext(script, { window, document, URL, MutationObserver });
    function flushTimers(elapsed = 180) {
        now += elapsed;
        for (const [id, { callback, due }] of Array.from(timers)) {
            if (due <= now && timers.delete(id)) callback();
        }
    }
    let downloadNumber = 0;
    const downloadInfo = () => window.tokmacGetVideoDownloadInfo(`request-${++downloadNumber}`);
    return { window, document, styles, anchors, events, video, videos, flushTimers, downloadInfo };
}

test('document-created injection registers helpers before head exists, then installs CSS', () => {
    const f = fixture({ headReady: false });
    assert.equal(typeof f.window.tokmacGetVideoDownloadInfo, 'function');
    assert.equal(f.styles.length, 0);
    f.document.head = { appendChild: style => f.styles.push(style) };
    f.events.DOMContentLoaded();
    assert.equal(f.styles[0].id, '__tokmac_clean_style');
});

test('unrelated recommendations never replace the visible Blob source', () => {
    const f = fixture({ metadata: { recommendations: [{ id: '999', video: { downloadAddr: 'https://cdn.example/other.mp4' } }] } });
    assert.equal(f.downloadInfo().url, 'blob:https://www.tiktok.com/current');
});

test('matches the visible video ID rather than the first recommendation', () => {
    const f = fixture({ id: '123', metadata: { recommendations: [
        { id: '999', video: { downloadAddr: 'https://cdn.example/other.mp4' } },
        { id: '123', video: { downloadAddr: 'https://cdn.example/current.mp4' }, author: { uniqueId: "O'Connor" } }
    ] } });
    const info = f.downloadInfo();
    assert.equal(info.url, 'https://cdn.example/current.mp4');
    assert.equal(info.author, "O'Connor");
});

test('uses the actual video source before hydration metadata', () => {
    const f = fixture({ source: 'https://cdn.example/playing.mp4', id: '123', metadata: { id: '123', video: { downloadAddr: 'https://cdn.example/old.mp4' } } });
    assert.equal(f.downloadInfo().url, 'https://cdn.example/playing.mp4');
});

test('current-video links use the active card and remove tracking parameters', () => {
    const f = fixture();
    f.window.location.href = 'https://www.tiktok.com/foryou';
    const other = { ...f.video, closest: () => ({ href: '/@other/video/999' }), paused: true };
    f.videos.unshift(other);
    f.video.paused = false;
    f.video.closest = selector => selector.includes('recommend-list-item-container') ? {
        querySelectorAll: () => [
            { href: '/@current/video/123?is_copy_url=1#more' },
            { href: 'https://m.tiktok.com/@current/video/123/' },
            { href: 'https://tiktok.com.evil.example/@other/video/999' }
        ]
    } : null;
    assert.equal(f.window.tokmacCurrentVideoLink(), 'https://www.tiktok.com/@current/video/123');
});

test('current-video links reject ambiguous cards and unrelated detail pages', () => {
    const f = fixture();
    f.window.location.href = 'https://www.tiktok.com/@previous/video/789';
    const links = [{ href: '/@first/video/123' }, { href: '/@second/video/456' }];
    f.video.closest = selector => selector.includes('recommend-list-item-container') ? { querySelectorAll: () => links } : null;
    assert.equal(f.window.tokmacCurrentVideoLink(), null);
    f.window.location.href = 'https://www.tiktok.com/@second/video/456?ref=feed';
    assert.equal(f.window.tokmacCurrentVideoLink(), 'https://www.tiktok.com/@second/video/456');
    links.length = 0;
    f.videos.push({ ...f.video });
    assert.equal(f.window.tokmacCurrentVideoLink(), null);
});

test('current-video links accept a dedicated player but reject untrusted permalinks', () => {
    const f = fixture();
    f.video.closest = () => null;
    for (const url of [
        'http://www.tiktok.com/@user/video/123', 'https://www.tiktok.com:8443/@user/video/123',
        'https://user@www.tiktok.com/@user/video/123', 'https://tiktok.com.evil.example/@user/video/123',
        'https://www.tiktok.com/@user/video/123/related', 'https://www.tiktok.com/@user/photo/123'
    ]) {
        f.window.location.href = url;
        assert.equal(f.window.tokmacCurrentVideoLink(), null);
    }
    f.window.location.href = 'https://www.tiktok.com/@user/video/123?from=profile';
    assert.equal(f.window.tokmacCurrentVideoLink(), 'https://www.tiktok.com/@user/video/123');
});

test('watch-later details use matched video metadata and skip untrusted cover URLs', () => {
    const f = fixture({ metadata: { items: [
        { id: '123', desc: '  Active video title  ', video: { cover: 'https://tiktokcdn.com.evil.example/cover.jpg' } },
        { id: '999', desc: 'Unrelated video', video: { cover: 'https://images.tiktokcdn.com/other.jpg' } }
    ] } });
    f.window.location.href = 'https://www.tiktok.com/foryou';
    f.video.closest = selector => selector === 'a[href]' ? { href: '/@active/video/123' } : null;
    f.video.poster = 'https://images.tiktokcdn-us.com/poster.jpg?signature=123';
    f.document.querySelector = () => ({ content: 'Generic page metadata' });
    const details = f.window.tokmacWatchLaterDetails();
    assert.equal(details.url, 'https://www.tiktok.com/@active/video/123');
    assert.equal(details.title, 'Active video title');
    assert.equal(details.thumbnailUrl, f.video.poster);
});

test('watch-later details can read an old bookmark on its own detail page before the player loads', () => {
    const f = fixture();
    const oldLink = 'https://www.tiktok.com/@legacy/video/123';
    f.videos.length = 0;
    f.window.location.href = oldLink + '?share=1';
    f.document.querySelector = selector => ({
        'meta[property="og:title"]': { content: 'Legacy video title' },
        'meta[property="og:image"]': { content: 'https://images.tiktokcdn-eu.com/cover.jpg' }
    })[selector];
    const details = f.window.tokmacWatchLaterDetails(oldLink);
    assert.equal(details.title, 'Legacy video title');
    assert.equal(details.thumbnailUrl, 'https://images.tiktokcdn-eu.com/cover.jpg');
    assert.equal(f.window.tokmacWatchLaterDetails('https://www.tiktok.com/@other/video/456'), null);
    assert.equal(f.window.tokmacWatchLaterDetails(), null);
});

test('watch-later details keep a link when title and cover are unavailable', () => {
    const f = fixture();
    f.window.location.href = 'https://www.tiktok.com/foryou';
    const scope = {
        querySelectorAll: () => [{ textContent: 'Other video' }, { textContent: 'Another video' }]
    };
    f.video.closest = selector => selector === 'a[href]' ? { href: '/@active/video/123' } : scope;
    f.video.poster = 'http://images.tiktokcdn.com/poster.jpg';
    const details = f.window.tokmacWatchLaterDetails();
    assert.equal(details.url, 'https://www.tiktok.com/@active/video/123');
    assert.equal(details.title, null);
    assert.equal(details.thumbnailUrl, null);
});

test('cyclic metadata terminates and cannot select an unrelated URL', () => {
    const metadata = { id: '999', video: { downloadAddr: 'https://cdn.example/other.mp4' } };
    metadata.self = metadata;
    const f = fixture({ id: '123', metadata });
    assert.equal(f.downloadInfo().isBlob, true);
});

test('hidden videos are not selected for download', () => {
    const f = fixture();
    f.video.getBoundingClientRect = () => ({ top: 0, bottom: 0, left: 0, right: 0, width: 0, height: 0 });
    assert.equal(f.downloadInfo(), null);
});

test('native Blob download uses DOM properties and handles quotes without script interpolation', () => {
    const f = fixture();
    const url = "blob:https://www.tiktok.com/o'connor";
    f.window.tokmacDownloadBlob(url);
    assert.equal(f.anchors[0].href, url);
    assert.equal(f.anchors[0].clicked, true);
    assert.equal(f.anchors[0].removed, true);
});

test('foreign Blob and non-Blob native download requests are rejected', () => {
    const f = fixture();
    for (const url of ['blob:https://evil.example/id', 'file:///etc/passwd', 'javascript:alert(1)']) {
        assert.throws(() => f.window.tokmacDownloadBlob(url));
    }
    assert.equal(f.anchors.length, 0);
});

test('untrusted pages and subframes receive no native download helpers', () => {
    assert.equal(fixture({ host: 'tiktok.com.evil.example' }).window.tokmacDownloadBlob, undefined);
    assert.equal(fixture({ frame: true }).window.tokmacDownloadBlob, undefined);
});

function keyEvent(key, extra = {}) {
    return { key, isTrusted: true, target: { closest: () => null }, preventDefault() { this.prevented = true; },
        stopImmediatePropagation() { this.stopped = true; }, ...extra };
}

test('unmodified playback keys work without handling system shortcuts', () => {
    const f = fixture();
    const event = keyEvent('m');
    f.events.keydown(event);
    assert.equal(f.video.muted, true);
    assert.equal(event.prevented, true);
    assert.equal(event.stopped, true);
    for (const key of ['c', 'm', 'a', 'v', 'z']) {
        const system = keyEvent(key, { metaKey: true });
        f.events.keydown(system);
        assert.equal(system.prevented, undefined);
    }
});

test('comments, search fields, editable descendants and IME retain their keys', () => {
    const f = fixture();
    for (const key of [' ', 'm', 'c', 'j', 'ArrowDown']) {
        for (const target of [{ closest: () => ({}) }, { isContentEditable: true, closest: () => null }]) {
            const event = keyEvent(key, { target });
            f.events.keydown(event);
            assert.equal(event.prevented, undefined);
        }
        const composing = keyEvent(key, { isComposing: true });
        f.events.keydown(composing);
        assert.equal(composing.prevented, undefined);
        f.document.activeElement = { isContentEditable: true };
        const focused = keyEvent(key);
        f.events.keydown(focused);
        assert.equal(focused.prevented, undefined);
        f.document.activeElement = null;
    }
    assert.equal(f.video.muted, undefined);
});

test('held playback keys do not repeatedly toggle state', () => {
    const f = fixture();
    f.events.keydown(keyEvent('m'));
    f.events.keydown(keyEvent('m', { repeat: true }));
    assert.equal(f.video.muted, true);
});

test('download and comments target the playing card instead of an edge preview or a different card', () => {
    const f = fixture({ source: 'https://cdn.example/playing.mp4' });
    const clicks = [];
    f.video.paused = false;
    f.video.closest = () => ({ querySelectorAll: () => [], querySelector: selector => selector.includes('feed-comment')
        ? { click() { clicks.push('active'); } } : null });
    const preview = {
        ...f.video, paused: true, currentSrc: 'https://cdn.example/preview.mp4',
        getBoundingClientRect: () => ({ top: 300, bottom: 500, left: 999, right: 1100, width: 101, height: 200 }),
        closest: () => ({ querySelectorAll: () => [], querySelector: selector => selector.includes('feed-comment')
            ? { click() { clicks.push('preview'); } } : null })
    };
    f.videos.unshift(preview);
    f.document.querySelector = () => ({ click() { clicks.push('global'); } });
    assert.equal(f.downloadInfo().url, 'https://cdn.example/playing.mp4');
    f.window.tokmacToggleComments();
    assert.deepEqual(clicks, ['active']);

    f.video.paused = true;
    preview.paused = false;
    assert.equal(f.downloadInfo().url, 'https://cdn.example/playing.mp4');
});

test('a fully visible playing clip wins over a larger paused clip', () => {
    const f = fixture({ source: 'https://cdn.example/paused.mp4' });
    f.video.paused = true;
    f.videos.push({
        ...f.video, paused: false, currentSrc: 'https://cdn.example/playing.mp4',
        getBoundingClientRect: () => ({ top: 300, bottom: 550, left: 600, right: 900, width: 300, height: 250 })
    });
    assert.equal(f.downloadInfo().url, 'https://cdn.example/playing.mp4');
});

test('comments do not fall back to another card when the active card has no button', () => {
    const f = fixture();
    f.videos.push({ ...f.video, paused: true });
    f.document.querySelectorAll = selector => selector === 'video' ? f.videos : [{ click() { assert.fail('wrong card clicked'); } }];
    f.window.tokmacToggleComments();
});

test('next and previous video leave photo carousel buttons alone', () => {
    const f = fixture();
    f.video.closest = () => null;
    const actions = [];
    f.document.querySelector = selector => {
        if (selector.includes('aria-label*="Next"')) return { click: () => actions.push('photo') };
        if (selector.includes('feed-arrow-down')) return { click: () => actions.push('next video') };
        if (selector.includes('feed-arrow-up')) return { click: () => actions.push('previous video') };
        return null;
    };
    f.events.keydown(keyEvent('ArrowDown'));
    f.events.keydown(keyEvent('ArrowUp'));
    assert.deepEqual(actions, ['next video', 'previous video']);
});

test('fallback scrolls the container that owns the active player', () => {
    const f = fixture();
    f.video.closest = () => null;
    const moves = [];
    f.video.parentElement = { scrollHeight: 1200, clientHeight: 600, scrollBy: ({ top }) => moves.push(top) };
    f.window.getComputedStyle = () => ({ overflowY: 'auto' });
    f.window.scrollBy = () => assert.fail('unrelated page scrolled');
    f.window.tokmacNextVideo();
    f.window.tokmacPrevVideo();
    assert.deepEqual(moves, [510, -510]);
});

function adFixture() {
    const f = fixture();
    const card = { querySelectorAll: selector => card.badges.filter(badge => badge.matches(selector)), badges: [] };
    let advances = 0;
    f.window.location.href = 'https://www.tiktok.com/foryou';
    f.video.closest = selector => selector.includes('recommend-list-item-container') ? card : null;
    const nextClick = (isTrusted = true) => keyEvent('', { isTrusted, target: {
        closest: selector => selector.includes('feed-navigation-next') ? {} : null
    }});
    function clickNext(isTrusted) {
        const event = nextClick(isTrusted);
        f.events.click(event);
        if (!event.prevented) advances++;
        return event;
    }
    f.document.querySelector = selector => selector.includes('feed-navigation-next') ? {
        click: () => clickNext(false)
    } : null;
    return { ...f, card, nextClick, clickNext, advances: () => advances };
}

function adBadge(scope, marker, textContent = '', label = null) {
    const badge = {
        textContent,
        getAttribute: name => name === 'aria-label' ? label : null,
        getClientRects: () => [{}],
        matches: selector => selector.includes(`data-e2e="${marker}"`) ||
            (!!label && selector.includes(`aria-label="${label.toLowerCase()}"`)),
        closest: selector => {
            if (selector.includes('aria-hidden')) return badge.hidden ? badge : null;
            if (selector.includes('anchoring-chrome-host') || selector.includes('feed-video')) return scope;
            return badge.caption && selector.includes('video-desc') ? badge : null;
        }
    };
    return badge;
}

function sharedOverlay(f, initialID = '123') {
    const player = { id: 'xgwrapper-0-' + initialID };
    const overlay = {
        itemID: initialID, badges: [],
        matches: selector => selector.includes('anchoring-chrome-host'),
        querySelector: selector => selector === '[data-more-menu-item-id]' ? { getAttribute: () => overlay.itemID } : null,
        querySelectorAll: selector => overlay.badges.filter(badge => badge.matches(selector))
    };
    const findControl = f.document.querySelector;
    f.document.querySelector = selector => selector.includes('anchoring-chrome-host') ? overlay : findControl(selector);
    f.video.closest = selector => ({
        '[data-e2e="feed-video"]': f.card,
        '[id^="xgwrapper-"]': player
    })[selector] ?? null;
    return { player, overlay };
}

test('only a visible ad marker in the active card causes an automatic advance', () => {
    const f = adFixture();
    f.card.textContent = 'Ad Sponsored 广告';
    f.card.badges = [adBadge(f.card, 'sponsored-tag', 'Paid partnership')];
    f.flushTimers();
    assert.equal(f.advances(), 0, 'captions and Creator Paid Partnership labels are not feed ads');
    const offscreen = {
        ...f.video,
        closest: () => ({ querySelectorAll: () => [adBadge(f.card, 'ad-tag')] }),
        getBoundingClientRect: () => ({ top: 810, bottom: 1200, left: 0, right: 500, width: 500, height: 390 })
    };
    f.videos.push(offscreen);
    f.events.playing({ target: offscreen });
    f.flushTimers();
    assert.equal(f.advances(), 0, 'another card is not the active ad');

    const badge = adBadge(f.card, 'ad-tag');
    badge.hidden = true;
    f.card.badges = [badge];
    f.events.mutation();
    f.flushTimers();
    assert.equal(f.advances(), 0);
    badge.hidden = false;
    f.events.mutation();
    f.flushTimers();
    assert.equal(f.advances(), 1);
    f.video.currentSrc = 'blob:https://www.tiktok.com/reloaded';
    f.events.playing({ target: f.video });
    f.events.scroll();
    f.flushTimers();
    assert.equal(f.advances(), 1, 'a stalled advance must not click again on playback or scroll signals');
});

test('a shared overlay must identify the active player before skipping consecutive ads', () => {
    const f = adFixture();
    const { player, overlay } = sharedOverlay(f);
    overlay.badges = [adBadge(overlay, 'ttam-ads-cta')];
    f.flushTimers();
    assert.equal(f.advances(), 1);
    player.id = 'xgwrapper-0-456';
    f.events.scroll();
    f.flushTimers();
    assert.equal(f.advances(), 1, 'the overlay may still show the ad just skipped');
    overlay.itemID = '456';
    f.events.mutation();
    f.flushTimers();
    assert.equal(f.advances(), 1, 'an updated overlay ID alone cannot transfer the old badge');
    overlay.badges = [adBadge(overlay, 'sponsored-tag', 'Sponsored')];
    f.events.mutation();
    f.flushTimers();
    assert.equal(f.advances(), 2);
    player.id = 'xgwrapper-0-789';
    overlay.itemID = '789';
    overlay.badges = [];
    f.events.mutation();
    f.flushTimers();
    assert.equal(f.advances(), 2, 'stop on the first regular video');
});

test('overlay changes before the first check distinguish retained badges from newly inserted badges', () => {
    for (const fresh of [false, true]) {
        const f = adFixture();
        const { overlay } = sharedOverlay(f, '456');
        const badge = adBadge(overlay, 'ad-tag');
        overlay.badges = [badge];
        const records = [{
            attributeName: 'data-more-menu-item-id', oldValue: '123', addedNodes: [], target: { closest: () => overlay }
        }];
        if (fresh) records.push({ addedNodes: [{ contains: node => node === badge }] });
        f.events.mutation(records);
        f.flushTimers();
        assert.equal(f.advances(), fresh ? 1 : 0);
    }
});

test('manual navigation holds auto-skip until playback moves to another item', () => {
    for (const viaPageButton of [false, true]) {
        const f = adFixture();
        const { player } = sharedOverlay(f);
        f.card.badges = [adBadge(f.card, 'ad-tag')];
        if (viaPageButton) f.clickNext(true);
        else f.window.tokmacNextVideo();
        f.flushTimers();
        f.events.playing({ target: f.video });
        f.flushTimers();
        assert.equal(f.advances(), 1, 'the old ad can stay on screen after a manual advance');
        player.id = 'xgwrapper-0-456';
        f.card.badges = [adBadge(f.card, 'ad-tag')];
        f.events.mutation();
        f.flushTimers();
        assert.equal(f.advances(), 2);
    }
});

test('a pending auto-skip absorbs a late manual click on the same item', () => {
    const f = adFixture();
    f.card.badges = [adBadge(f.card, 'ad-tag')];
    f.flushTimers();
    const click = f.nextClick();
    f.events.click(click);
    assert.equal(click.prevented, true);
    f.window.tokmacNextVideo();
    assert.equal(f.advances(), 1);
    for (let i = 0; i < 5; i++) f.flushTimers();
    f.window.tokmacNextVideo();
    assert.equal(f.advances(), 2, 'manual retry remains available if the page stalled');
});

test('page-driven auto-scroll and ad skipping request one advance on the same card', () => {
    const f = adFixture();
    const { player } = sharedOverlay(f);
    f.card.badges = [adBadge(f.card, 'ad-tag')];
    f.flushTimers();
    assert.equal(f.advances(), 1);

    const pageClick = f.clickNext(false);
    assert.equal(pageClick.prevented, true);
    assert.equal(pageClick.stopped, true);
    assert.equal(f.advances(), 1);
    assert.equal(f.clickNext(true).prevented, true, 'physical inputs still avoid double advances');

    player.id = 'xgwrapper-0-456';
    f.card.badges = [];
    f.events.scroll();
    f.flushTimers(800);
    assert.equal(f.advances(), 1, 'the pending page request must not skip the following regular video');

    assert.equal(f.clickNext(false).prevented, undefined, 'the next regular video can still auto-scroll');
    assert.equal(f.advances(), 2);
    player.id = 'xgwrapper-0-789';
    f.card.badges = [adBadge(f.card, 'ad-tag')];
    f.events.scroll();
    f.flushTimers();
    assert.equal(f.advances(), 3, 'ad detection resumes on the next item');
});

test('a page advance that starts first suppresses a simultaneous ad skip', () => {
    const f = adFixture();
    sharedOverlay(f);
    f.card.badges = [adBadge(f.card, 'ad-tag')];
    assert.equal(f.clickNext(false).prevented, undefined);
    f.flushTimers();
    assert.equal(f.advances(), 1);
});

test('a stalled page advance gives the ad watcher one attempt after the deadline', () => {
    const f = adFixture();
    sharedOverlay(f);
    f.card.badges = [adBadge(f.card, 'ad-tag')];
    f.clickNext(false);
    f.flushTimers(799);
    assert.equal(f.advances(), 1);
    f.flushTimers(1);
    f.flushTimers(180);
    assert.equal(f.advances(), 2, 'the original ad stayed centered after the page request');
    assert.equal(f.clickNext(false).prevented, true);
    f.flushTimers(800);
    f.events.mutation();
    f.flushTimers(1000);
    assert.equal(f.advances(), 2, 'a stalled retry must not cause a retry loop');
});

test('a page advance that succeeds before the deadline cannot skip the next regular video', () => {
    const f = adFixture();
    const { player, overlay } = sharedOverlay(f);
    f.card.badges = [adBadge(f.card, 'ad-tag')];
    f.clickNext(false);
    f.flushTimers(180);
    player.id = 'xgwrapper-0-456';
    overlay.itemID = '456';
    f.card.badges = [];
    f.events.scroll();
    f.flushTimers(800);
    f.flushTimers(180);
    assert.equal(f.advances(), 1);
});

test('a delayed end-of-ad advance does not advance the next card, which can still finish normally', () => {
    for (const viaKey of [false, true]) {
        const f = adFixture();
        const { player, overlay } = sharedOverlay(f);
        f.card.badges = [adBadge(f.card, 'ad-tag')];
        f.video.ended = true;
        f.events.ended({ target: f.video });
        f.flushTimers();
        assert.equal(f.advances(), 1);

        player.id = 'xgwrapper-0-456';
        overlay.itemID = '456';
        f.video.currentSrc = 'https://cdn.example/normal.mp4';
        f.video.ended = false;
        f.card.badges = [];
        f.events.scroll();
        f.flushTimers(900);
        const pageAdvance = () => {
            if (!viaKey) return f.clickNext(false);
            const event = keyEvent('ArrowDown', { isTrusted: false });
            f.events.keydown(event);
            return event;
        };
        assert.equal(pageAdvance().prevented, true);
        assert.equal(f.advances(), 1);

        f.video.ended = true;
        f.events.ended({ target: f.video });
        assert.equal(pageAdvance().prevented, undefined, 'the next item now owns its end-of-video advance');
    }
});

for (const settled of ['side-panel', 'snapback', 'next-item']) {
    test(`a coalesced page advance checks the settled card after ${settled}`, () => {
        const f = adFixture();
        const { player, overlay } = sharedOverlay(f);
        f.card.badges = [adBadge(f.card, 'ad-tag')];
        f.flushTimers();
        assert.equal(f.clickNext(false).prevented, true);
        assert.equal(f.clickNext(false).prevented, true);
        f.flushTimers(799);
        assert.equal(f.advances(), 1);
        const originalRect = f.video.getBoundingClientRect;
        if (settled !== 'side-panel') {
            f.video.getBoundingClientRect = () => ({ ...originalRect(), top: -30, bottom: 770 });
        }
        f.events.scroll({ target: { id: settled === 'side-panel' ? 'side-panel-scroll' : 'feed-scroll' } });
        f.video.getBoundingClientRect = originalRect;
        if (settled === 'next-item') {
            player.id = 'xgwrapper-0-456';
            overlay.itemID = '456';
            f.card.badges = [];
        }
        f.flushTimers(1);
        assert.equal(f.advances(), 1, 'the retry waits for the scroll to settle');
        f.flushTimers(180);
        const expected = settled === 'next-item' ? 1 : 2;
        assert.equal(f.advances(), expected, settled);
        f.flushTimers(800);
        assert.equal(f.advances(), expected, 'a buffered page advance can only be replayed once');
    });
}

test('an ad leaving the viewport can end after the next regular card is already settled', () => {
    for (const viaKey of [false, true]) {
        const f = adFixture();
        const { overlay } = sharedOverlay(f);
        f.card.badges = [adBadge(f.card, 'ad-tag')];
        f.flushTimers();
        assert.equal(f.advances(), 1);

        const normalCard = { querySelectorAll: () => [] };
        const normal = {
            ...f.video, paused: false, currentSrc: 'https://cdn.example/normal.mp4',
            closest: selector => selector === '[data-e2e="feed-video"]' ? normalCard :
                selector === '[id^="xgwrapper-"]' ? { id: 'xgwrapper-0-456' } : null
        };
        f.video.getBoundingClientRect = () => ({ top: -650, bottom: 150, left: 0, right: 500, width: 500, height: 800 });
        f.videos.push(normal);
        overlay.itemID = '456';
        f.events.scroll();
        f.flushTimers(180);

        const pageAdvance = () => {
            if (!viaKey) return f.clickNext(false);
            const event = keyEvent('ArrowDown', { isTrusted: false });
            f.events.keydown(event);
            return event;
        };
        f.video.ended = true;
        f.events.ended({ target: f.video });
        assert.equal(pageAdvance().prevented, true);
        assert.equal(f.advances(), 1);
        normal.ended = true;
        f.events.ended({ target: normal });
        assert.equal(pageAdvance().prevented, undefined, 'the regular card can still advance from its own end');
    }
});

test('a pending ad retry waits through a layout change and resumes once for the same ad', () => {
    const f = adFixture();
    sharedOverlay(f);
    f.card.badges = [adBadge(f.card, 'ad-tag')];
    f.flushTimers();
    assert.equal(f.clickNext(false).prevented, true);
    f.flushTimers(700);
    f.window.tokmacBeginLayoutChange('portrait');
    f.window.tokmacFinishLayoutChange('portrait');
    f.flushTimers(100);
    assert.equal(f.advances(), 1);
    for (let i = 0; i < 4; i++) f.flushTimers(180);
    assert.equal(f.advances(), 2);
    f.events.mutation();
    f.flushTimers(1000);
    assert.equal(f.advances(), 2);
});

test('a queued page advance cannot hit a recycled player with a stale ad ID', () => {
    for (const change of ['source', 'overlay', 'element']) {
        const f = adFixture();
        const { overlay } = sharedOverlay(f);
        f.card.badges = [adBadge(f.card, 'ad-tag')];
        f.flushTimers();
        assert.equal(f.clickNext(false).prevented, true);
        if (change === 'source') f.video.currentSrc = 'blob:https://www.tiktok.com/following-video';
        if (change === 'overlay') overlay.itemID = '456';
        if (change === 'element') f.videos[0] = { ...f.video };
        f.flushTimers(800);
        f.flushTimers(180);
        assert.equal(f.advances(), 1, change);
    }
});

test('playback shortcuts leave page-generated keyboard navigation to the page', () => {
    const f = adFixture();
    const pageKey = keyEvent('ArrowDown', { isTrusted: false });
    f.events.keydown(pageKey);
    assert.equal(pageKey.prevented, undefined);
    assert.equal(pageKey.stopped, undefined);
    assert.equal(f.advances(), 0);
    assert.equal(f.clickNext(false).prevented, undefined, 'the page can delegate the key event to its button');
    assert.equal(f.advances(), 1);
});

test('a page-generated next key is coalesced with the pending ad advance', () => {
    const f = adFixture();
    sharedOverlay(f);
    f.card.badges = [adBadge(f.card, 'ad-tag')];
    f.flushTimers();
    const pageKey = keyEvent('ArrowDown', { isTrusted: false });
    f.events.keydown(pageKey);
    assert.equal(pageKey.prevented, true);
    assert.equal(pageKey.stopped, true);
    assert.equal(f.advances(), 1);
});

test('scroll input on the active ad does not schedule a second advance', () => {
    const f = adFixture();
    const { player } = sharedOverlay(f);
    f.card.badges = [adBadge(f.card, 'ad-tag')];
    const wheel = () => keyEvent('', {
        cancelable: true,
        target: { closest: selector => selector.includes('feed-video') ? f.card : null }
    });
    const initial = wheel();
    f.events.wheel(initial);
    f.flushTimers();
    assert.equal(initial.prevented, undefined);
    assert.equal(f.advances(), 0, 'manual scroll keeps the old ad locked until the item moves');

    player.id = 'xgwrapper-0-456';
    f.card.badges = [adBadge(f.card, 'ad-tag')];
    f.events.mutation();
    f.flushTimers();
    const late = wheel();
    f.events.wheel(late);
    assert.equal(late.prevented, true, 'a late gesture on the departing ad is consumed');
    assert.equal(f.advances(), 1);
});

test('transparent ad markers only count after the badge and its parent are visible', () => {
    const f = adFixture();
    const badge = adBadge(f.card, 'ad-tag');
    badge.opacity = '0';
    badge.parentElement = { opacity: '0' };
    f.card.badges = [badge];
    f.flushTimers();
    assert.equal(f.advances(), 0);
    badge.opacity = '1';
    f.events.mutation();
    f.flushTimers();
    assert.equal(f.advances(), 0);
    badge.parentElement.opacity = '1';
    f.events.transitionend({ target: { closest: () => f.card } });
    f.flushTimers();
    assert.equal(f.advances(), 1);
});

test('explicit sponsored badges and matching isAd metadata are recognized', () => {
    for (const badgeType of ['text', 'accessible', 'metadata', 'ordinary-caption', 'other-video-metadata']) {
        const f = adFixture();
        sharedOverlay(f);
        if (badgeType === 'text') f.card.badges = [adBadge(f.card, 'sponsored-label', '  赞助  ', 'About this ad')];
        if (badgeType === 'accessible') f.card.badges = [adBadge(f.card, 'other', '', 'Sponsored')];
        if (badgeType === 'ordinary-caption') {
            const badge = adBadge(f.card, 'other', '', 'Sponsored');
            badge.caption = true;
            f.card.badges = [badge];
        }
        if (badgeType.endsWith('metadata')) {
            const id = badgeType === 'metadata' ? '123' : '456';
            f.window.__UNIVERSAL_DATA_FOR_REHYDRATION__ = { videoList: [{ id, isAd: true, video: {} }] };
        }
        f.flushTimers();
        assert.equal(f.advances(), ['text', 'accessible', 'metadata'].includes(badgeType) ? 1 : 0, badgeType);
    }
});

test('auto-skip waits for the For You feed, a centered video and text editing to finish', () => {
    const f = adFixture();
    f.card.badges = [adBadge(f.card, 'ad-tag')];
    f.window.location.pathname = '/@user/video/123';
    f.flushTimers();
    assert.equal(f.advances(), 0);
    f.window.location.pathname = '/foryou';
    f.document.activeElement = { isContentEditable: true };
    f.events.popstate();
    f.flushTimers();
    assert.equal(f.advances(), 0);

    const visibleRect = f.video.getBoundingClientRect;
    f.video.getBoundingClientRect = () => ({ top: 550, bottom: 1350, left: 0, right: 500, width: 500, height: 800 });
    f.document.activeElement = null;
    f.events.focusout();
    f.flushTimers();
    assert.equal(f.advances(), 0);
    f.video.getBoundingClientRect = visibleRect;
    f.document.hidden = true;
    f.events.scroll();
    f.flushTimers();
    assert.equal(f.advances(), 0);
    f.document.hidden = false;
    f.events.visibilitychange();
    f.flushTimers();
    assert.equal(f.advances(), 1);
});

test('layout switching returns to the same video and restores playback after a re-render', () => {
    const f = adFixture();
    sharedOverlay(f);
    f.window.__UNIVERSAL_DATA_FOR_REHYDRATION__ = { id: '123', video: { downloadAddr: 'https://cdn.example/102-new.mp4' } };
    f.video.currentTime = 32;
    f.video.paused = false;
    f.window.tokmacBeginLayoutChange('portrait');

    let scrolls = 0;
    const visible = f.video.getBoundingClientRect;
    const hidden = () => ({ top: 850, bottom: 1650, right: 500, left: 0, width: 500, height: 800 });
    const replacement = {
        ...f.video, isConnected: true, paused: true, readyState: 1, duration: 100, currentTime: 0,
        currentSrc: 'https://cdn.example/102-new.mp4',
        getBoundingClientRect: hidden, getClientRects: () => [{}],
        play() { this.paused = false; return Promise.resolve(); }
    };
    const otherCard = { querySelectorAll: () => [adBadge(otherCard, 'ad-tag')] };
    const preview = {
        ...f.video, paused: false,
        currentSrc: 'https://cdn.example/101.mp4',
        closest: selector => selector === '[data-e2e="feed-video"]' ? otherCard : null
    };
    f.videos.splice(0, 1, replacement, preview);
    f.card.scrollIntoView = ({ behavior }) => {
        assert.equal(behavior, 'instant');
        replacement.getBoundingClientRect = visible;
        preview.getBoundingClientRect = hidden;
        scrolls++;
    };
    f.events.playing({ target: preview });
    f.flushTimers();
    assert.equal(f.advances(), 0, 'an ad shown during a resize must not advance the feed');
    assert.equal(f.window.tokmacGetVideoDownloadInfo('request').waiting, true);
    f.window.tokmacFinishLayoutChange('portrait');
    f.flushTimers();
    assert.equal(scrolls, 1);
    assert.equal(replacement.currentTime, 32);
    assert.equal(replacement.paused, false);

    replacement.currentTime = 36;
    f.flushTimers();
    assert.equal(scrolls, 1);
    assert.equal(replacement.currentTime, 36, 'continuing playback must not be rewound');
    for (let i = 0; i < 3; i++) f.flushTimers();
    assert.equal(f.window.tokmacGetVideoDownloadInfo('request', true).url, 'https://cdn.example/102-new.mp4');
});

test('layout restoration ignores replaced requests and leaves intentional navigation alone', () => {
    const f = adFixture();
    sharedOverlay(f);
    f.video.isConnected = true;
    f.video.getClientRects = () => [{}];
    f.video.readyState = 1;
    f.video.currentTime = 24;
    f.video.paused = true;
    f.window.tokmacBeginLayoutChange('portrait');
    f.window.tokmacBeginLayoutChange('desktop');
    f.video.currentTime = 0;
    f.window.tokmacFinishLayoutChange('portrait');
    f.flushTimers();
    assert.equal(f.video.currentTime, 0, 'an obsolete resize cannot restore playback');
    f.window.tokmacFinishLayoutChange('desktop');
    f.flushTimers();
    assert.equal(f.video.currentTime, 24);

    f.window.tokmacBeginLayoutChange('another-resize');
    f.video.currentTime = 1;
    f.window.tokmacNextVideo();
    f.window.tokmacFinishLayoutChange('another-resize');
    f.flushTimers();
    assert.equal(f.video.currentTime, 1);

    f.window.tokmacBeginLayoutChange('navigation');
    f.window.location.pathname = '/following';
    f.window.location.href = 'https://www.tiktok.com/following';
    f.video.currentTime = 0;
    f.window.tokmacFinishLayoutChange('navigation');
    f.flushTimers();
    assert.equal(f.video.currentTime, 0);
});

test('layout restoration releases a finished video so the page can auto-scroll', () => {
    for (const endedBeforeResize of [false, true]) {
        const f = adFixture();
        sharedOverlay(f);
        Object.assign(f.video, { isConnected: true, duration: 40, currentTime: 39, readyState: 1, paused: false });
        f.video.ended = endedBeforeResize;
        f.window.tokmacBeginLayoutChange('portrait');
        f.window.tokmacFinishLayoutChange('portrait');

        if (!endedBeforeResize) {
            f.events.ended?.({ target: { ended: true } });
            assert.equal(f.window.tokmacGetVideoDownloadInfo('before-end').waiting, true,
                'an unrelated preloaded video ending does not cancel the layout');
            f.video.ended = true;
            f.events.ended?.({ target: f.video });
        }

        f.video.paused = true;
        f.video.play = () => assert.fail('a finished video must not be restarted');
        f.card.scrollIntoView = () => assert.fail('layout restoration must not scroll back to the finished video');
        f.video.getBoundingClientRect = () => ({ top: 500, bottom: 1300, left: 0, right: 500, width: 500, height: 800 });
        f.flushTimers();
    }
});

test('download confirmation keeps the original Blob after layout and rejects a reused player', () => {
    const f = adFixture();
    const { player, overlay } = sharedOverlay(f);
    const download = (token, refresh = false) => f.window.tokmacGetVideoDownloadInfo(token, refresh);
    assert.equal(download('request').url, 'blob:https://www.tiktok.com/current');

    f.window.tokmacBeginLayoutChange('desktop');
    assert.equal(download('request', true).waiting, true);
    f.window.tokmacFinishLayoutChange('desktop');
    for (let i = 0; i < 4; i++) f.flushTimers();
    assert.equal(download('request', true).url, 'blob:https://www.tiktok.com/current');

    f.video.currentSrc = 'blob:https://www.tiktok.com/other';
    assert.equal(download('request', true), null, 'a new Blob cannot inherit an unchanged player or overlay ID');

    overlay.itemID = '456';
    assert.equal(download('request', true).waiting, true, 'disagreeing identifiers must settle before accepting a download');
    player.id = 'xgwrapper-0-456';
    assert.equal(download('request', true), null);
    assert.equal(download('lost-page-request', true), null);
    assert.equal(download('new-request').url, 'blob:https://www.tiktok.com/other');
});

test('a download started after layout still selects the paused centered post over a playing edge preview', () => {
    const f = adFixture();
    const { overlay } = sharedOverlay(f);
    f.video.paused = true;
    f.window.tokmacBeginLayoutChange('desktop');
    f.window.tokmacFinishLayoutChange('desktop');
    for (let i = 0; i < 4; i++) f.flushTimers();

    const previewCard = { querySelectorAll: selector => selector === 'a[href]'
        ? [{ href: 'https://www.tiktok.com/@next/video/456' }] : [] };
    const preview = {
        ...f.video, paused: false, currentSrc: 'https://cdn.example/preview.mp4',
        getBoundingClientRect: () => ({ top: 680, bottom: 1480, left: 0, right: 500, width: 500, height: 800 }),
        closest: selector => selector === '[data-e2e="feed-video"]' ? previewCard :
            selector === '[id^="xgwrapper-"]' ? { id: 'xgwrapper-0-456' } : null
    };
    f.videos.push(preview);
    overlay.itemID = null;
    const download = (token, reuse = false) => f.window.tokmacGetVideoDownloadInfo(token, reuse);
    assert.equal(download('request').url, f.video.currentSrc);
    assert.equal(download('request', true).url, f.video.currentSrc);

    f.videos.shift();
    assert.equal(download('only-edge-preview'), null, 'an off-center preview is not a download candidate');
});

test('a new download after layout waits when the post ID updates before its playback source', () => {
    for (const remounted of [false, true]) {
        const f = adFixture();
        const { player, overlay } = sharedOverlay(f);
        const download = (reuse = false) => f.window.tokmacGetVideoDownloadInfo('request', reuse);
        f.window.tokmacBeginLayoutChange('desktop');
        f.window.tokmacFinishLayoutChange('desktop');
        for (let i = 0; i < 4; i++) f.flushTimers();

        player.id = 'xgwrapper-0-456';
        overlay.itemID = '456';
        const current = remounted ? { ...f.video } : f.video;
        f.videos[0] = current;
        assert.equal(download().waiting, true);
        assert.equal(download(true).waiting, true, 'the old URL must not be saved for the new item');
        current.currentSrc = 'blob:https://www.tiktok.com/456';
        assert.equal(download(true).url, current.currentSrc);
        current.currentSrc = 'blob:https://www.tiktok.com/other';
        assert.equal(download(true), null, 'the request binds to the verified new source only once');
    }
});

test('a temporarily missing post ID cannot claim a previously owned playback source', () => {
    const f = adFixture();
    const { player, overlay } = sharedOverlay(f);
    const download = (reuse = false) => f.window.tokmacGetVideoDownloadInfo('request', reuse);
    f.window.tokmacBeginLayoutChange('desktop');
    f.window.tokmacFinishLayoutChange('desktop');
    for (let i = 0; i < 4; i++) f.flushTimers();
    player.id = 'xgwrapper-loading';
    overlay.itemID = null;
    assert.equal(download().waiting, true);
    player.id = 'xgwrapper-0-456';
    overlay.itemID = '456';
    assert.equal(download(true).waiting, true);
    f.video.currentSrc = 'blob:https://www.tiktok.com/456';
    assert.equal(download(true), null, 'an ambiguous request must not follow the next item');
});

test('a mismatched overlay blocks save confirmation when the player changes source during layout', () => {
    const f = adFixture();
    const { player, overlay } = sharedOverlay(f);
    const download = (token, refresh = false) => f.window.tokmacGetVideoDownloadInfo(token, refresh);
    assert.equal(download('request').url, 'blob:https://www.tiktok.com/current');
    f.window.tokmacBeginLayoutChange('desktop');
    f.video.currentSrc = 'https://cdn.example/other.mp4';
    overlay.itemID = '456';
    f.window.tokmacFinishLayoutChange('desktop');
    for (let i = 0; i < 4; i++) f.flushTimers();
    assert.equal(download('request', true).waiting, true);
    player.id = 'xgwrapper-0-456';
    assert.equal(download('request', true), null);
    assert.equal(download('new-request').url, 'https://cdn.example/other.mp4');
});

test('layout does not restore an ad that is already leaving and the next ad can still be skipped', () => {
    const f = adFixture();
    const { overlay } = sharedOverlay(f);
    f.card.badges = [adBadge(f.card, 'ad-tag')];
    f.video.currentSrc = 'https://cdn.example/old-ad.mp4';
    f.video.isConnected = true;
    f.video.getClientRects = () => [{}];
    f.card.scrollIntoView = () => assert.fail('the departing ad must not be restored');
    const visible = f.video.getBoundingClientRect;
    f.flushTimers();
    assert.equal(f.advances(), 1);
    f.window.tokmacBeginLayoutChange('portrait');
    assert.equal(f.window.tokmacGetVideoDownloadInfo('departing-ad'), null);
    const following = {
        ...f.video, currentSrc: 'https://cdn.example/following.mp4',
        closest: selector => selector === '[data-e2e="feed-video"]' ? followingCard :
            selector === '[id^="xgwrapper-"]' ? { id: 'xgwrapper-0-456' } : null,
        getBoundingClientRect: visible
    };
    const followingCard = { querySelectorAll: () => followingCard.badges, badges: [] };
    f.video.getBoundingClientRect = () => ({ top: -800, bottom: 0, left: 0, right: 500, width: 500, height: 800 });
    f.videos.push(following);
    overlay.itemID = '456';
    f.window.tokmacFinishLayoutChange('portrait');
    for (let i = 0; i < 5; i++) f.flushTimers();
    assert.equal(f.downloadInfo().url, 'https://cdn.example/following.mp4');
    assert.equal(f.advances(), 1);
    followingCard.badges = [adBadge(followingCard, 'ad-tag')];
    f.events.mutation();
    f.flushTimers();
    assert.equal(f.advances(), 2);
});

test('non-navigation keys keep the ad watcher paused until layout settles', () => {
    const f = adFixture();
    sharedOverlay(f);
    f.card.badges = [adBadge(f.card, 'ad-tag')];
    f.window.tokmacBeginLayoutChange('portrait');
    f.events.keydown(keyEvent('Shift', { isTrusted: true }));
    f.events.keydown(keyEvent('s', { isTrusted: true, metaKey: true }));
    f.flushTimers();
    assert.equal(f.advances(), 0);

    f.window.tokmacFinishLayoutChange('portrait');
    for (let i = 0; i < 5; i++) f.flushTimers();
    assert.equal(f.advances(), 1);
});

function startupFixture(source = 'blob:https://www.tiktok.com/current') {
    const f = adFixture();
    const { player } = sharedOverlay(f);
    const actions = [];
    Object.assign(f.video, {
        localName: 'video', isConnected: true, paused: false, currentTime: 0, playbackRate: 1,
        readyState: 1, duration: 30, currentSrc: source,
        load() { actions.push('load'); this.paused = true; },
        pause() { actions.push('pause'); this.paused = true; },
        play() { actions.push('play'); this.paused = false; return Promise.resolve(); }
    });
    const signal = (name, target = f.video) => f.events[name]({ target });
    return { ...f, player, signal, actions };
}

test('trusted page playback input takes precedence over the old layout snapshot', () => {
    for (const isTrusted of [true, false]) {
        const f = startupFixture();
        f.video.readyState = 4;
        f.video.currentTime = 24;
        f.window.tokmacBeginLayoutChange('portrait');
        f.window.tokmacFinishLayoutChange('portrait');
        f.flushTimers(32);

        f.events.pointerdown(keyEvent('', { target: f.video, isTrusted }));
        f.video.pause();
        f.signal('pause');
        f.video.currentTime = 5;
        f.signal('seeking');
        f.flushTimers(80);
        assert.equal(f.video.paused, isTrusted);
        assert.equal(f.video.currentTime, isTrusted ? 5 : 24);
    }
});

test('a persistent startup stall retries the same player without moving the feed', () => {
    for (const [source, retry] of [
        ['https://cdn.example/current.mp4', ['load', 'play']],
        ['blob:https://www.tiktok.com/current', ['pause', 'play']]
    ]) {
        const f = startupFixture(source);
        f.signal('play');
        f.flushTimers(10000);
        f.signal('waiting');
        f.flushTimers(1999);
        assert.deepEqual(f.actions, []);
        f.flushTimers(1);
        assert.deepEqual(f.actions, retry);
        assert.equal(f.video.currentSrc, source);
        assert.equal(f.advances(), 0);

        f.video.currentSrc = 'blob:https://www.tiktok.com/rebound';
        f.signal('stalled');
        f.flushTimers(12000);
        const rebuilt = { ...f.video };
        f.videos[0] = rebuilt;
        f.signal('waiting', rebuilt);
        f.flushTimers(12000);
        assert.deepEqual(f.actions, retry, 'a new player or source for the same post does not get a second retry');
    }
});

test('normal buffering, replay and pause never trigger recovery', () => {
    const f = startupFixture();
    f.signal('waiting');
    f.flushTimers(1000);
    f.video.readyState = 3;
    f.signal('playing');
    f.video.currentTime = 1;
    f.signal('timeupdate');
    f.flushTimers(12000);
    f.video.currentTime = 0;
    f.video.readyState = 1;
    f.signal('waiting');
    f.flushTimers(12000);
    assert.deepEqual(f.actions, [], 'a video that already played should not be restarted during a loop');

    f.player.id = 'xgwrapper-0-456';
    f.video.currentSrc = 'https://cdn.example/new.mp4';
    f.signal('waiting');
    f.flushTimers(11999);
    f.video.paused = true;
    f.signal('pause');
    f.flushTimers(12000);
    assert.deepEqual(f.actions, [], 'a deliberate pause must remain paused');
    assert.equal(f.advances(), 0);
});

test('returning to a video gives it a fresh retry without retrying the same viewing twice', () => {
    const f = startupFixture();
    f.signal('waiting');
    f.flushTimers(12000);
    assert.deepEqual(f.actions, ['pause', 'play']);

    f.player.id = 'xgwrapper-0-456';
    f.videos[0] = { ...f.video, readyState: 4, currentTime: 10, currentSrc: 'blob:https://www.tiktok.com/other' };
    f.events.scroll();
    f.flushTimers(180);

    f.player.id = 'xgwrapper-0-123';
    const revisited = { ...f.video, currentSrc: 'blob:https://www.tiktok.com/revisited' };
    f.videos[0] = revisited;
    f.signal('waiting', revisited);
    f.flushTimers(12000);
    f.signal('stalled', revisited);
    f.flushTimers(12000);
    assert.deepEqual(f.actions, ['pause', 'play', 'pause', 'play']);
    assert.equal(f.advances(), 0);
});

test('scrolling through an item without a player also ends the previous viewing', () => {
    const f = startupFixture();
    f.signal('waiting');
    f.flushTimers(12000);
    f.videos.pop();
    f.events.scroll();
    f.flushTimers(180);
    f.videos.push(f.video);
    f.signal('waiting');
    f.flushTimers(12000);
    assert.deepEqual(f.actions, ['pause', 'play', 'pause', 'play']);
});

test('startup recovery revalidates the current player, source, post and page', () => {
    for (const change of [
        f => { f.video.isConnected = false; },
        f => { f.video.currentSrc = 'https://cdn.example/different.mp4'; },
        f => { f.player.id = 'xgwrapper-0-456'; },
        f => { f.window.location.href = 'https://www.tiktok.com/following'; },
        f => { f.video.getBoundingClientRect = () => ({ top: 500, bottom: 1300, left: 0, right: 500, width: 500, height: 800 }); }
    ]) {
        const f = startupFixture('https://cdn.example/current.mp4');
        f.signal('waiting');
        change(f);
        f.flushTimers(12000);
        assert.deepEqual(f.actions, []);
        assert.equal(f.advances(), 0);
    }
});

test('a preloaded video is only eligible for retry after it becomes the active card', () => {
    const f = startupFixture();
    const activeRect = f.video.getBoundingClientRect;
    const hidden = () => ({ top: 900, bottom: 1700, left: 0, right: 500, width: 500, height: 800 });
    f.video.getBoundingClientRect = hidden;
    f.signal('waiting');
    f.flushTimers(12000);
    assert.deepEqual(f.actions, []);

    f.video.getBoundingClientRect = activeRect;
    f.events.scroll();
    f.flushTimers(180);
    f.flushTimers(12000);
    assert.deepEqual(f.actions, ['pause', 'play']);
    assert.equal(f.advances(), 0);
});

test('page visibility and layout changes give a stalled player a fresh startup window', () => {
    for (const mode of ['layout', 'visibility']) {
        const f = startupFixture();
        f.signal('waiting');
        f.flushTimers(11999);
        if (mode === 'layout') {
            f.window.tokmacBeginLayoutChange('portrait');
            f.window.tokmacFinishLayoutChange('portrait');
            for (let tick = 0; tick < 3; tick++) f.flushTimers();
        } else {
            f.document.hidden = true;
            f.signal('visibilitychange');
            f.flushTimers(12000);
            f.document.hidden = false;
            f.signal('visibilitychange');
        }
        f.flushTimers(11999);
        assert.deepEqual(f.actions, []);
        f.flushTimers(1);
        assert.deepEqual(f.actions, ['pause', 'play']);
        assert.equal(f.advances(), 0);
    }
});

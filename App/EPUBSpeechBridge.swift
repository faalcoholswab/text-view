import Foundation
import WebKit

/// Uses the reader's existing isolated WebKit world. Speech and highlighting share the same DOM
/// snapshot, so neither markup extraction nor a scroll percentage has to stand in for a text offset.
@MainActor
final class EPUBSpeechBridge {
    private let focus: ReaderNativeKeyFocus
    private var snapshotID: String?
    private weak var snapshotView: WKWebView?
    private var isSpeechSnapshot = true

    init(focus: ReaderNativeKeyFocus) { self.focus = focus }

    /// `start` (a chapter UTF-16 offset) overrides `fromViewport`; `end` cuts the text there, so
    /// the segment stops short of the chapter's end.
    func segment(
        title: String, chapter: Int, fromViewport: Bool, from start: Int? = nil, upTo end: Int? = nil
    ) async throws -> TTSReaderSegment {
        try await makeSegment(
            title: title, chapter: chapter, fromViewport: fromViewport, start: start, end: end, speech: true
        )
    }

    /// Shares speech's DOM/UTF-16 mapping without installing a speech highlight.
    func rsvpSegment(title: String, chapter: Int, fromViewport: Bool = true) async throws -> TTSReaderSegment {
        try await makeSegment(title: title, chapter: chapter, fromViewport: fromViewport, start: nil, end: nil, speech: false)
    }

    private func makeSegment(
        title: String, chapter: Int, fromViewport: Bool, start: Int?, end: Int?, speech: Bool
    ) async throws -> TTSReaderSegment {
        guard let webView = focus.surface as? WKWebView else { throw BridgeError.unavailable }
        if snapshotID != nil, isSpeechSnapshot != speech { clear() }
        let id = UUID().uuidString
        snapshotView = webView
        snapshotID = id
        isSpeechSnapshot = speech
        let result = try await webView.callAsyncJavaScript(
            Self.script,
            arguments: [
                "id": id, "fromViewport": fromViewport, "speech": speech,
                "rangeStart": start.map { max($0, 0) } ?? -1, "rangeEnd": end.map { max($0, 0) } ?? -1
            ],
            in: nil, contentWorld: .defaultClient
        )
        try Task.checkCancellation()
        guard snapshotID == id, focus.surface === webView,
              let result = result as? [String: Any], let text = result["text"] as? String,
              let offset = result["offset"] as? Int else { throw BridgeError.unavailable }
        return TTSReaderSegment(
            title: title, text: text, sourceID: UInt64(chapter), sourceUTF16Offset: offset, endsChapter: end == nil
        )
    }

    func follow(_ position: TTSReaderPosition, token: Int) {
        guard isSpeechSnapshot, let webView = snapshotView, focus.surface === webView, let snapshotID else { return }
        let range = position.spokenRange
        ReaderMetrics.event("EPUB/HTML TTS Follow Dispatch")
        webView.callAsyncJavaScript(
            "window.__tvSpeech?.follow(id, start, end, token); return null;",
            arguments: ["id": snapshotID, "start": range.location, "end": NSMaxRange(range), "token": token],
            in: nil, in: .defaultClient
        )
    }

    /// `utf16Offset` is absolute within the chapter snapshot (including the segment's base offset).
    func revealRSVPPosition(utf16Offset: Int, token: Int) async throws -> Bool {
        guard !isSpeechSnapshot, let webView = snapshotView, focus.surface === webView, let snapshotID else { return false }
        let result = try await webView.callAsyncJavaScript(
            "return window.__tvRSVP?.reveal(id, offset, token) ?? false;",
            arguments: ["id": snapshotID, "offset": utf16Offset, "token": token],
            in: nil, contentWorld: .defaultClient
        )
        return self.snapshotID == snapshotID && focus.surface === webView && (result as? Bool == true)
    }

    func clear() {
        guard let snapshotID else { return }
        self.snapshotID = nil
        let webView = snapshotView
        snapshotView = nil
        webView?.callAsyncJavaScript(
            isSpeechSnapshot ? "window.__tvSpeech?.clear(id); return null;" : "window.__tvRSVP?.clear(id); return null;",
            arguments: ["id": snapshotID], in: nil, in: .defaultClient
        )
    }

    private enum BridgeError: Error { case unavailable }

    private static let script = #"""
    if (!window.__tvGo) { return null; }
    if (speech) { window.__tvSpeech?.clear(); } else { window.__tvRSVP?.clear(); }
    const root = document.body;
    if (!root) { return { text: '', offset: 0 }; }
    const ns = 'http://www.w3.org/1999/xhtml';
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT);
    const entries = [], chunks = [];
    const styles = new WeakMap();
    let length = 0, block = null;
    function info(element) {
        if (!element) { return { hidden: false, block: null }; }
        if (styles.has(element)) { return styles.get(element); }
        const parent = info(element.parentElement);
        const style = getComputedStyle(element);
        const result = {
            hidden: parent.hidden || element.matches('script,style,noscript,template,[hidden]')
                || style.display === 'none' || style.visibility !== 'visible'
                || style.contentVisibility === 'hidden',
            block: /^(block|list-item|table|flex|grid|flow-root)/.test(style.display) ? element : parent.block,
            preserveNewlines: /^(pre|break-spaces)/.test(style.whiteSpace),
        };
        styles.set(element, result);
        return result;
    }
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
        if (node.nodeType === Node.ELEMENT_NODE) {
            if (node.localName === 'br' && !info(node).hidden) { chunks.push('\n\n'); length += 2; }
            continue;
        }
        const style = info(node.parentElement);
        const value = style.preserveNewlines ? node.data : node.data.replace(/[\r\n]/g, ' ');
        if (!value || style.hidden) { continue; }
        const blank = !/\S/.test(value);
        // Structural breaks must survive the native hard-wrap joining; node offsets stay in UTF-16.
        if (!blank && length && style.block !== block) { chunks.push('\n\n'); length += 2; }
        if (!blank) { block = style.block; }
        entries.push({ node, start: length, end: length + value.length, blank });
        chunks.push(value);
        length += value.length;
    }

    const range = document.createRange();
    const visible = rect => rect.width > 0 && rect.height > 0 &&
        rect.bottom > 1 && rect.right > 1 && rect.top < innerHeight - 1 && rect.left < innerWidth - 1;
    let offset = 0;
    if (rangeStart >= 0) {
        offset = Math.min(rangeStart, length);
    } else if (fromViewport && entries.length) {
        offset = length;
        for (const entry of entries) {
            if (entry.blank) { continue; }
            const node = entry.node;
            range.selectNodeContents(node);
            const rects = Array.from(range.getClientRects());
            if (rects.some(visible)) {
                // Find the first visible UTF-16 code unit, even partway through a long paragraph.
                let lo = 1, hi = node.length;
                while (lo < hi) {
                    const mid = Math.floor((lo + hi) / 2);
                    range.setEnd(node, mid);
                    if (Array.from(range.getClientRects()).some(visible)) { hi = mid; }
                    else { lo = mid + 1; }
                }
                let index = lo - 1;
                if (index > 0 && /[\uDC00-\uDFFF]/.test(node.data[index])) { index--; }
                offset = entry.start + index;
                break;
            }
            if (rects.some(rect => rect.width > 0 && rect.height > 0 && window.__tvRectAhead(rect))) {
                offset = entry.start; // The viewport is artwork; start at the next text.
                break;
            }
        }
    }
    function entryAt(index) {
        let lo = 0, hi = entries.length;
        while (lo < hi) {
            const mid = (lo + hi) >>> 1;
            if (entries[mid].end <= index) { lo = mid + 1; } else { hi = mid; }
        }
        return entries[lo];
    }
    const text = chunks.join('').slice(offset, rangeEnd >= 0 ? Math.max(offset, Math.min(rangeEnd, length)) : length);
    if (!speech) {
        window.__tvRSVP = {
            clear(snapshotID) {
                if (snapshotID == null || snapshotID === id) { delete window.__tvRSVP; }
            },
            reveal(snapshotID, index, token) {
                if (snapshotID !== id || !entries.length) { return false; }
                const entry = entryAt(index) || entries.findLast(candidate => !candidate.blank);
                if (!entry?.node.isConnected || !entry.node.length) { return false; }
                let start = Math.max(0, Math.min(entry.node.length - 1, index - entry.start));
                if (start > 0 && /[\uDC00-\uDFFF]/.test(entry.node.data[start])) { start--; }
                const width = entry.node.data.codePointAt(start) > 0xFFFF ? 2 : 1;
                range.setStart(entry.node, start);
                range.setEnd(entry.node, start + width);
                return window.__tvRevealRSVP?.(range, token) ?? false;
            }
        };
        return { text, offset };
    }
    const highlightName = 'tv-reader-speech';
    const nativeHighlight = window.CSS?.highlights && typeof Highlight === 'function';
    const style = document.createElementNS(ns, 'style');
    // The reader updates this palette variable in place, including while speech is paused.
    style.textContent = '::highlight(tv-reader-speech) { background-color: var(--tv-highlight); }';
    if (nativeHighlight) { (document.head || root).appendChild(style); }
    const marks = [];
    let markedRange = null;
    function erase() {
        if (nativeHighlight) { CSS.highlights.delete(highlightName); }
        while (marks.length) { marks.pop().remove(); }
    }
    function paintFallback() {
        while (marks.length) { marks.pop().remove(); }
        if (!markedRange || !markedRange.startContainer.isConnected) { return; }
        for (const rect of Array.from(markedRange.getClientRects()).filter(visible)) {
            const mark = document.createElementNS(ns, 'span');
            mark.setAttribute('aria-hidden', 'true');
            mark.style.cssText = `position:fixed!important;pointer-events:none!important;z-index:2147483647!important;
                left:${rect.left}px!important;top:${rect.top}px!important;width:${rect.width}px!important;
                height:${rect.height}px!important;background-color:var(--tv-highlight)!important`;
            document.documentElement.appendChild(mark);
            marks.push(mark);
        }
    }
    const snapshot = {
        clear(snapshot) {
            if (snapshot != null && snapshot !== id) { return; }
            erase();
            style.remove();
            delete window.__tvSpeech;
        },
        refresh() {
            if (!nativeHighlight) { paintFallback(); }
        },
        follow(snapshotID, start, end, token) {
            if (snapshotID !== id || end <= start || !window.__tvCanFollowSpeech(token)) { return; }
            const first = entryAt(start), last = entryAt(end - 1);
            if (!first?.node.isConnected || !last?.node.isConnected) { return; }
            range.setStart(first.node, Math.max(0, start - first.start));
            range.setEnd(last.node, Math.min(last.node.length, end - last.start));
            const spoken = range.cloneRange();
            window.__tvRevealSpeech(spoken, token, snapshot);
            if (nativeHighlight) {
                CSS.highlights.set(highlightName, new Highlight(spoken));
            } else {
                markedRange = spoken;
                paintFallback();
            }
        },
    };
    window.__tvSpeech = snapshot;
    window.__tvSpeechDidStart?.();
    return { text, offset };
    """#
}

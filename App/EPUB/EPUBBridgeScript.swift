import ArchiveKit
import CoreGraphics
import Foundation
import ReaderCore

struct EPUBPageTurn: Equatable {
    let spreadMinimumWidth: Double
    let spreadSide: Double
    let curl: Bool

    @MainActor
    init(settings: ViewerSettings, textScale: Double, reduceMotion: Bool) {
        let text = settings.text
        let fontSize = max(8, text.fontSize * (textScale.isFinite && textScale > 0 ? textScale : 1))
        let spreads = text.pageSpread == .automatic && settings.readingMode == .paged
            && !text.writingDirection.turnsPagesRightToLeft
        spreadMinimumWidth = spreads
            ? TextSpreadLayout.minimumSpreadWidth(horizontalMargin: text.horizontalMargin, fontSize: fontSize) : 0
        spreadSide = TextSpreadLayout.spreadSide(horizontalMargin: text.horizontalMargin, fontSize: fontSize)
        curl = settings.reader.pageTransition.resolved(
            reduceMotion: reduceMotion, reducedPower: ReaderPowerPolicy.shared.reduced
        ) == .curl
    }

    func showsSpread(in size: CGSize) -> Bool {
        spreadMinimumWidth > 0 && size.width > size.height && Double(size.width) >= spreadMinimumWidth
    }

    func layoutObject(_ style: EPUBReaderStyle, pageProgression: EPUBPageProgressionDirection) -> [String: Any] {
        style.layout.object(pageProgression: pageProgression).merging([
            "spreadMinimumWidth": spreadMinimumWidth, "spreadSide": spreadSide, "curl": curl,
            "footnotePopupEnabled": style.footnotePopupEnabled
        ]) { $1 }
    }
}

// Book markup cannot see the app script or handler in `WKContentWorld.defaultClient`.
enum EPUBBridgeScript {
    static func source(
        token: Int, style: EPUBReaderStyle, pageTurn: EPUBPageTurn, pageProgression: EPUBPageProgressionDirection,
        target: EPUBScrollTarget, pageKeys: [String: Bool], prePaginated: Bool
    ) -> String {
        var config: [String: Any] = [
            "token": token, "css": style.css, "target": targetObject(target), "pageKeys": pageKeys,
            "prePaginated": prePaginated,
            "layout": pageTurn.layoutObject(style, pageProgression: pageProgression), "colors": style.colors.object
        ]
        config["family"] = style.customFontFamily
        let json = (try? JSONSerialization.data(withJSONObject: config)).flatMap { String(data: $0, encoding: .utf8) }
            ?? "{\"token\":\(token),\"css\":\"\",\"target\":{}}"
        return template.replacingOccurrences(of: "__TV_CONFIG__", with: json)
    }

    static func targetObject(_ target: EPUBScrollTarget) -> [String: Any] {
        switch target {
        case let .progress(progress): return ["progress": progress.isFinite ? min(max(progress, 0), 1) : 0]
        case let .fragment(fragment): return ["fragment": fragment]
        case let .annotation(start, end, quote, context):
            return ["annotation": annotationObject(start: start, end: end, quote: quote, context: context)]
        case let .text(query, occurrence, expectedCount):
            var object: [String: Any] = ["query": query, "occurrence": max(occurrence, 0)]
            if let expectedCount { object["expected"] = expectedCount }
            return object
        case let .image(source, occurrence, dataIndex):
            var object: [String: Any] = ["occurrence": max(occurrence, 0)]
            if let source { object["source"] = source }
            if let dataIndex { object["dataIndex"] = max(dataIndex, 0) }
            return ["image": object]
        }
    }

    static func annotationObject(start: Int, end: Int, quote: String, context: EPUBQuoteContext?) -> [String: Any] {
        var value: [String: Any] = ["start": start, "end": end, "quote": quote]
        if let context {
            value["context"] = [
                "occurrence": context.occurrence, "occurrenceCount": context.occurrenceCount,
                "fingerprint": context.fingerprint, "prefix": context.prefix, "suffix": context.suffix,
                "contextIsUnique": context.contextIsUnique
            ] as [String: Any]
        }
        return value
    }

    private static let template = #"""
    (() => {
      'use strict';
      if (window.__tvBridge) { return; }
      window.__tvBridge = true;
      const cfg = __TV_CONFIG__;
      const XHTML = 'http://www.w3.org/1999/xhtml';
      const SVG = 'http://www.w3.org/2000/svg';
      const XLINK = 'http://www.w3.org/1999/xlink';
      const OPS = 'http://www.idpf.org/2007/ops';
      // The same element classes as ArchiveKit's EPUBTextExtractor, which builds the search index.
      const SKIPPED = new Set(['script', 'style', 'head', 'template', 'noscript', 'iframe', 'title', 'object',
        'embed', 'audio', 'video', 'canvas', 'select', 'button', 'math']);
      const BLOCKS = new Set(['address', 'article', 'aside', 'blockquote', 'body', 'caption', 'dd', 'details',
        'dialog', 'div', 'dl', 'dt', 'fieldset', 'figcaption', 'figure', 'footer', 'form', 'h1', 'h2', 'h3', 'h4',
        'h5', 'h6', 'header', 'hgroup', 'hr', 'html', 'legend', 'li', 'main', 'nav', 'ol', 'p', 'pre', 'section',
        'summary', 'table', 'tbody', 'td', 'tfoot', 'th', 'thead', 'tr', 'ul']);
      // BEGIN spreadPaging (pure; Tests/EPUBSpreadPagingCheck.mjs runs this block)
      // A paged chapter is `columns` columns shown `perScreen` (1, or 2 in a spread) per screen.
      // Positions count columns, so a spread, a single page and a rotated layout reopen on the
      // screen holding the same text; the last screen is always the chapter's end (1).
      const spreadPaging = {
        progress(screen, screens, columns, perScreen) {
          if (screens <= 1) { return 0; }
          if (screen >= screens - 1) { return 1; }
          return Math.min(1, Math.max(0, screen) * perScreen / Math.max(1, columns - 1));
        },
        screen(progress, screens, columns, perScreen) {
          const clamped = Math.min(1, Math.max(0, Number(progress) || 0));
          const column = Math.round(clamped * Math.max(0, columns - 1));
          return Math.min(Math.max(0, screens - 1), Math.floor(column / Math.max(1, perScreen)));
        },
        // A spread's last screen may hold a single column.
        layout(scrollWidth, viewportWidth, perScreen) {
          const columns = Math.max(1, Math.round(scrollWidth / (viewportWidth / perScreen)));
          return { columns, screens: Math.ceil(columns / perScreen) };
        },
        // A fixed-layout (pre-paginated) chapter: the package says so, or one of the document's
        // viewport metas sets a pixel page size. The server's own `width=device-width` tag never does.
        isPrePaginated(packageSays, viewportContents) {
          if (packageSays) { return true; }
          return Array.from(viewportContents || []).some((value) => {
            const content = String(value || '');
            return /(^|[,;\s])width\s*=\s*\d/i.test(content) && /(^|[,;\s])height\s*=\s*\d/i.test(content);
          });
        },
        // A paged chapter's end is on screen only once its layout is final: the document, its fonts
        // and its visible images have loaded and no relayout is due, so late content can no longer
        // add pages after the shown one.
        showsEnd(state) {
          return !!state.loaded && !state.relayoutDue && !state.fontsLoading &&
            (!state.paged || state.screen >= state.screens - 1) && !state.imagesPending;
        },
      };
      // END spreadPaging
      let token = cfg.token;
      let target = cfg.target || {};
      let pageKeys = cfg.pageKeys || {};
      let layout = cfg.layout || {};
      // `currentPage` increases in reading order, regardless of the sign of scrollLeft.
      let pageCount = 1;
      let currentPage = 0;
      // Columns of the paged chapter and how many each screen shows (`spreadPaging`).
      let columnCount = 1;
      let screenColumns = 1;
      let prePaginatedDocument = null;
      let pageEnd = null;
      let pageStep = 1;
      let pageLimit = 0;
      let baseCSS = cfg.css;
      // The theme colors, as custom properties in a style element of their own (see colorCSS).
      let colors = cfg.colors || null;
      let colorStyle = null;
      let relayoutFrame = 0;
      let preserveViewport = false;
      let imageRelayoutTimer = 0;
      let contentReflowed = false;
      let laidOutWidth = 0, laidOutHeight = 0;
      let laidOutScrollWidth = 0;
      let laidOutBodyScrollWidth = 0;
      let savedAnchor = null;
      let savedFlowInset = null;
      let pendingSpeechReveal = null;
      let chapterTurnPosted = false;
      // Until then a scroll is still the momentum of the reader's own drag.
      let flingUntil = 0;
      // Whether the book's text runs right to left, before pagination normalizes the root.
      let bookRTL = false;
      // Whether slides are on and the chapter positions something `fixed` (see hasFixedContent).
      let fixedContent = false;
      let fixedContentDirty = true;
      let lastProgress = typeof target.progress === 'number' ? target.progress : 0;
      let userUntil = 0;
      let manualMovePending = false;
      let manualMoveToken = 0;
      // A manual move stays open, absorbing the rest of its gesture, until nothing has scrolled
      // for MOVE_SETTLE_MS with no finger down; then `manualMoveSettled` tells the app where it landed.
      const MOVE_SETTLE_MS = 250;
      const MOVE_TOUCH_HOLD_MS = 2000;
      let manualMoveSettling = false;
      let manualMoveSettleTimer = 0;
      let touchesDown = 0;
      let lastTouchAt = 0;
      let manualScrolling = false;
      // Touch, wheel, and key inputs are numbered. `speechInput` is the newest one a read-aloud
      // session has already accounted for: the input that stopped it, or the last one before it started.
      let inputSerial = 0;
      let speechInput = -1;
      let interacted = false;
      let timer = 0;
      let style = null;
      let missed = false;
      let appliedFamily = null;
      const originalStyles = new Map();
      let documentLoaded = false;
      let visibilityFrame = 0;
      let fullyVisibleToken = null;

      const post = (message) => {
        try { window.webkit.messageHandlers.tvReader.postMessage(message); } catch (e) {}
      };
      // Check the key's target here, before WebKit runs its default action or focus changes again.
      document.addEventListener('keydown', (event) => {
        if (!event.isTrusted || event.defaultPrevented || event.isComposing ||
            event.altKey || event.ctrlKey || event.metaKey || (event.shiftKey && event.key !== ' ')) { return; }
        let step;
        switch (event.key) {
          case 'ArrowLeft': step = layout.pageRTL ? 1 : -1; break;
          case 'ArrowRight': step = layout.pageRTL ? -1 : 1; break;
          case 'ArrowUp': case 'ArrowDown':
            if (!isPaged() || !verticalWriting() || !inlineScrollLimit()) { return; }
            break;
          case 'PageUp': step = -1; break;
          case 'PageDown': step = 1; break;
          case ' ': step = event.shiftKey ? -1 : 1; break;
          default: return;
        }
        if (event.composedPath().some(node => node instanceof Element && (node.isContentEditable ||
            node.matches('input,textarea,select,button,iframe,object,embed')))) { return; }
        event.preventDefault();
        if (step === undefined) {
          if (panInline(scroller().scrollTop + (event.key === 'ArrowUp' ? -1 : 1) * window.innerHeight * 0.85)) {
            post({ type: 'keyTurn', token });
          }
          return;
        }
        if (!event.repeat) { turn(step, true); }
      }, { capture: true });
      const scroller = () => document.scrollingElement || document.documentElement;
      const isProgressTarget = () => !target.fragment && !target.query && !target.annotation && !target.image;

      // A standalone SVG chapter has no head or body; its style element is an SVG one.
      const isSVGRoot = () => !!document.documentElement && document.documentElement.namespaceURI === SVG;
      const wantsPages = () => !!layout.paged && !isSVGRoot();
      const isPaged = () => wantsPages() && !!document.body;
      const verticalWriting = () => !!layout.verticalWriting && !isSVGRoot();
      const pageWidth = () => Math.max(1, window.innerWidth);
      const inlineScrollLimit = () => Math.max(0, scroller().scrollHeight - window.innerHeight);
      const clampInlineScroll = (y) => Math.min(inlineScrollLimit(), Math.max(0, y));
      const scrollSpan = () => verticalWriting() ? pageWidth() : window.innerHeight;
      const maxScroll = () => Math.max(0, verticalWriting()
        ? scroller().scrollWidth - pageWidth() : scroller().scrollHeight - window.innerHeight);
      // vertical-rl starts at the right edge (zero) and WebKit scrolls left into negative X.
      const clampDistance = (distance, max = maxScroll()) => Math.min(max, Math.max(0, distance));
      const scrollDistance = (max) => clampDistance(verticalWriting() ? -scroller().scrollLeft : scroller().scrollTop, max);
      const moveAlongFlow = (distance, animated, y = scroller().scrollTop) => {
        const next = clampDistance(distance);
        if (verticalWriting()) { moveTo(-next, clampInlineScroll(y), animated); } else { moveTo(0, next, animated); }
      };
      // Settled once the head is parsed.
      const prePaginated = () => {
        if (prePaginatedDocument !== null) { return prePaginatedDocument; }
        const metas = document.head ? document.head.querySelectorAll('meta[name="viewport" i]') : [];
        const value = spreadPaging.isPrePaginated(!!cfg.prePaginated,
          Array.from(metas, (meta) => meta.getAttribute('content')));
        if (document.readyState !== 'loading') { prePaginatedDocument = value; }
        return value;
      };
      // Two pages side by side (TextSpreadLayout): paged horizontal chapters in a landscape
      // viewport at least `spreadMinimumWidth` wide; each screen is one spread. Fixed-layout
      // documents keep their single pages.
      const spread = () => wantsPages() && !verticalWriting() && Number(layout.spreadMinimumWidth) > 0 &&
        window.innerWidth > window.innerHeight && window.innerWidth >= Number(layout.spreadMinimumWidth) &&
        !prePaginated();
      // Lines stay at most 760px long, as in scroll mode; the side margin grows on wide screens.
      // A spread's margins and half its gutter are `spreadSide`, grown the same way per page.
      const pageSide = () => spread()
        ? Math.max(Number(layout.spreadSide) || 0, (pageWidth() / 2 - 760) / 2)
        : Math.max(Number(layout.side) || 0, (pageWidth() - 760) / 2);
      const verticalSide = () => Math.min(Math.max(0, Number(layout.side) || 0), pageWidth() / 4);
      const verticalInset = () => Math.min(
        Math.max(Number(layout.vertical) || 0, (window.innerHeight - 760) / 2), window.innerHeight / 4);

      const measured = () => {
        if (isPaged()) { return spreadPaging.progress(currentPage, pageCount, columnCount, screenColumns); }
        const max = maxScroll();
        return max <= 0 ? 0 : scrollDistance(max) / max;
      };
      const scrollToProgress = (p) => {
        const clamped = Math.min(1, Math.max(0, p));
        if (isPaged()) { showPage(spreadPaging.screen(clamped, pageCount, columnCount, screenColumns), false, 0); return; }
        moveAlongFlow(Math.round(clamped * maxScroll()), false, 0);
      };

      // Column width plus gap is exactly the viewport width, so page k's column starts at
      // k * innerWidth + side with no rounding drift; the body is one viewport tall. A spread
      // has two columns per viewport, each half of it including the gap.
      function pageCSS() {
        const w = pageWidth();
        const h = Math.max(1, window.innerHeight);
        const vertical = Math.max(0, Number(layout.vertical) || 0);
        const slide = layout.animated && !fixedContent && wantsPages() ? 'body { will-change: transform; }' : '';
        if (verticalWriting()) {
          const side = verticalSide();
          const inset = verticalInset();
          // Multicol overflow advances along the inline axis (down in vertical-rl). Use natural
          // block overflow instead: new text lines extend left, and each page samples that strip.
          return `
    html { width: ${w}px !important; height: ${h}px !important; margin: 0 !important; padding: 0 !important;
    overflow-x: auto !important; overflow-y: auto !important; scroll-behavior: auto !important; }
    body { box-sizing: border-box !important; width: ${w}px !important; height: ${h}px !important;
    min-width: 0 !important; max-width: none !important; min-height: 0 !important; max-height: none !important;
    margin: 0 !important; padding: ${inset}px ${side}px !important; overflow: visible !important;
    column-count: auto !important; column-width: auto !important; }
    img, svg, video, canvas { max-width: ${Math.max(1, w - 2 * side)}px !important;
    max-height: ${Math.max(1, h - 2 * inset)}px !important; object-fit: contain; }
    ${slide}`;
        }
        const side = pageSide();
        const room = Math.max(40, h - 2 * vertical - 8);
        // Pages always advance to the right; right-to-left text keeps its direction inside them.
        // The zero-specificity rule yields to any direction the book sets on a block itself.
        const rtl = bookRTL ? ':where(body > *:not([dir])) { direction: rtl; }' : '';
        const columns = spread() ? 'column-count: 2 !important; column-width: auto !important;'
          : `column-count: auto !important; column-width: ${Math.max(1, w - 2 * side)}px !important;`;
        return rtl + `
    html { width: ${w}px !important; height: ${h}px !important; margin: 0 !important; padding: 0 !important; overflow: visible !important; }
    body { box-sizing: border-box !important; width: ${w}px !important; min-width: 0 !important; max-width: none !important; \
    height: ${h}px !important; min-height: 0 !important; max-height: none !important; margin: 0 !important; \
    padding: ${vertical}px ${side}px !important; overflow: visible !important; ${columns} \
    column-gap: ${2 * side}px !important; column-fill: auto !important; }
    img, svg, video, canvas { max-width: 100% !important; max-height: ${room}px !important; object-fit: contain; }
    img, svg, figure, table, pre, video { break-inside: avoid; }
    ${slide}`;
      }

      function mayFixPosition(style) {
        const value = style?.getPropertyValue('position');
        return !!value && (/^fixed$/i.test(value) || value.includes('('));
      }

      function rulesMayFixPosition(rules) {
        if (!rules) { return true; }
        for (const rule of rules) {
          if (mayFixPosition(rule.style)) { return true; }
          if (rule.type === CSSRule.IMPORT_RULE && rulesMayFixPosition(rule.styleSheet?.cssRules)) { return true; }
          if (rule.cssRules && rulesMayFixPosition(rule.cssRules)) { return true; }
        }
        return false;
      }

      function mayHaveFixedContent() {
        try {
          for (const sheet of document.styleSheets) {
            if (rulesMayFixPosition(sheet.cssRules)) { return true; }
          }
        } catch (e) {
          // An unreadable stylesheet cannot rule out fixed boxes.
          return true;
        }
        for (const element of document.querySelectorAll('[style]')) {
          if (mayFixPosition(element.style)) { return true; }
        }
        return false;
      }

      // `will-change: transform` makes the body the containing block of `position: fixed`
      // descendants, which would move them off the viewport; such chapters turn instantly. That
      // includes fixed ::before / ::after boxes, also those of html and body themselves. One pass in
      // document order that stops at the first fixed box.
      function hasFixedContent() {
        const body = document.body;
        if (!body || !mayHaveFixedContent()) { return false; }
        const fixed = (element, pseudo) => getComputedStyle(element, pseudo).position === 'fixed';
        const fixedPseudo = (element) => fixed(element, '::before') || fixed(element, '::after');
        if (document.documentElement && fixedPseudo(document.documentElement)) { return true; }
        if (fixedPseudo(body)) { return true; }
        for (const element of body.getElementsByTagName('*')) {
          if (fixed(element, null) || fixedPseudo(element)) { return true; }
        }
        return false;
      }

      // Hex values from the app's palette; a change rewrites only this rule, which repaints the
      // chapter without a new layout.
      function colorCSS() {
        if (!colors) { return ''; }
        return `:root { color-scheme: ${colors.dark ? 'dark' : 'light'}; --tv-bg: ${colors.background} !important; \
    --tv-text: ${colors.text} !important; --tv-secondary: ${colors.secondary} !important; \
    --tv-accent: ${colors.accent} !important; --tv-highlight: ${colors.highlight} !important; }`;
      }

      function writeStyle() {
        const parent = document.head || document.documentElement;
        if (!parent) { return; }
        if (!style) {
          style = document.createElementNS(isSVGRoot() ? SVG : XHTML, 'style');
          colorStyle = document.createElementNS(isSVGRoot() ? SVG : XHTML, 'style');
        }
        const css = baseCSS + (wantsPages() || verticalWriting() ? pageCSS() : '');
        if (style.textContent !== css) { style.textContent = css; }
        if (parent.lastElementChild !== style) { parent.appendChild(style); }
        const palette = colorCSS();
        if (colorStyle.textContent !== palette) { colorStyle.textContent = palette; }
        if (colorStyle.nextSibling !== style) { parent.insertBefore(colorStyle, style); }
      }

      function applyStyle(css) {
        baseCSS = css;
        writeStyle();
      }

      // A paged turn is a push: the scroll position jumps to the new page and the body, which
      // holds every column, starts translated back to where the old page was and eases to zero,
      // so the old page and the new one move together on the compositor. The body keeps its own
      // layer while turns animate (`will-change` in pageCSS), so a turn neither creates nor drops
      // a layer, which would repaint the page at the start and end of every slide. Chapters with
      // fixed-position content keep no such layer and turn instantly instead.
      const SLIDE_MS = 280;
      let slideTimer = 0;
      let slideStyles = null;
      function clearSlideTransform() {
        if (slideTimer) { clearTimeout(slideTimer); slideTimer = 0; }
        if (!slideStyles) { return; }
        const [body, properties] = slideStyles;
        for (const [property, value, priority] of properties) {
          if (value) { body.style.setProperty(property, value, priority); }
          else { body.style.removeProperty(property); }
        }
        slideStyles = null;
      }

      // How far the body is drawn from its place right now; nonzero only during a slide.
      function slideOffset() {
        const target = document.body;
        if (!slideTimer || !target || !target.style.transform) { return 0; }
        const current = getComputedStyle(target).transform;
        if (!current || current === 'none') { return 0; }
        try { return new DOMMatrixReadOnly(current).m41 || 0; } catch (e) { return 0; }
      }

      function moveTo(x, y, animated, onCommit) {
        // A turn during a slide continues from what is on screen, so quick turns never queue or jump.
        const inFlight = animated ? slideOffset() : 0;
        clearSlideTransform();
        const element = scroller();
        const fromX = element.scrollLeft;
        const fromY = element.scrollTop;
        if (!animated || isPaged()) {
          scrollInstantly(x, y);
          onCommit?.();
          const start = x - fromX + inFlight;
          const body = document.body;
          if (!animated || fixedContent || !body || Math.abs(y - fromY) >= 1 || Math.abs(start) < 1) { return; }
          const target = body;
          slideStyles = [target, ['transition', 'transform'].map(property =>
            [property, target.style.getPropertyValue(property), target.style.getPropertyPriority(property)])];
          target.style.transition = 'none';
          target.style.transform = 'translate3d(' + start + 'px, 0, 0)';
          void target.offsetWidth;
          target.style.transition = 'transform ' + SLIDE_MS + 'ms cubic-bezier(0.2, 0.8, 0.3, 1)';
          target.style.transform = 'translate3d(0, 0, 0)';
          slideTimer = setTimeout(() => {
            slideTimer = 0;
            clearSlideTransform();
          }, SLIDE_MS + 40);
          return;
        }
        window.scrollTo({ left: x, top: y, behavior: 'smooth' });
      }

      // A curl turn (`layout.curl`): the app pictures the page as it is now, then the move runs, so
      // the picture can peel away over the new page. A move waits at most CURL_WAIT_MS for the
      // app; a newer turn, relayout or jump runs it at once, so turns never queue.
      const CURL_WAIT_MS = 150;
      let curlSerial = 0;
      let pendingCurl = null;
      function flushCurl() {
        const pending = pendingCurl;
        if (!pending) { return false; }
        pendingCurl = null;
        clearTimeout(pending.timer);
        pending.move();
        return true;
      }
      function curlTurn(step, move) {
        flushCurl();
        const id = ++curlSerial;
        pendingCurl = { id, move, timer: setTimeout(() => { if (pendingCurl?.id === id) { flushCurl(); } }, CURL_WAIT_MS) };
        post({ type: 'curl', token, step, id });
      }
      window.__tvCurlGo = (displayToken, id) => displayToken === token && pendingCurl?.id === id && flushCurl();

      function scrollInstantly(x, y) {
        // Numeric scrollTo inherits the book's scroll-behavior; hit tests need the new viewport now.
        window.scrollTo({ left: x, top: y, behavior: 'instant' });
      }

      function showPage(index, animated, y = scroller().scrollTop, onCommit) {
        currentPage = Math.min(Math.max(0, Math.round(index) || 0), pageCount - 1);
        const distance = Math.min(currentPage * pageStep, pageLimit);
        moveTo(verticalWriting() ? -distance : distance, verticalWriting() ? clampInlineScroll(y) : 0, animated, onCommit);
      }

      // Inline book declarations (including !important) can otherwise change the axis/origin.
      // Restore only the overridden properties before reading the book's own direction.
      const flowOverrides = [];
      function overrideFlow(element, property, value) {
        flowOverrides.push([element, property, element.style.getPropertyValue(property), element.style.getPropertyPriority(property)]);
        element.style.setProperty(property, value, 'important');
      }
      function restoreRootFlow() {
        for (const [element, property, value, priority] of flowOverrides) {
          if (value) { element.style.setProperty(property, value, priority); }
          else { element.style.removeProperty(property); }
        }
        flowOverrides.length = 0;
      }
      function applyRootFlow() {
        if (!document.body || isSVGRoot()) { return; }
        const vertical = verticalWriting();
        for (const element of [document.documentElement, document.body]) {
          overrideFlow(element, 'writing-mode', vertical ? 'vertical-rl' : 'horizontal-tb');
          if (vertical) { overrideFlow(element, 'text-orientation', 'mixed'); }
          if (vertical || (isPaged() && bookRTL)) { overrideFlow(element, 'direction', 'ltr'); }
          // A publisher's own inline page color would otherwise hide the sepia page.
          if (layout.rootBackground) {
            // Setting the color drops an inline `background` shorthand written with var(); restoring
            // runs in order, so the shorthand comes back after the color.
            const shorthand = [element.style.getPropertyValue('background'), element.style.getPropertyPriority('background')];
            overrideFlow(element, 'background-color', 'var(--tv-bg)');
            if (shorthand[0]) { flowOverrides.push([element, 'background', ...shorthand]); }
          }
        }
        if (vertical) {
          // Normalize prose, not inline typography (ruby, text-combine-upright, etc.) or artwork.
          const exempt = 'svg,math,[role="img"],img,picture,video,audio,canvas,object,embed,iframe,ruby,input,textarea,select,button';
          const block = /^(?:block|flow-root|list-item|flex|grid|-webkit-box|table(?:-row|-row-group|-header-group|-footer-group|-cell|-caption)?)(?: |$)/;
          const overrides = Array.from(document.body.querySelectorAll('*')).filter(element => {
            if (element.namespaceURI !== XHTML || element.closest(exempt)) { return false; }
            const computed = getComputedStyle(element);
            return computed.writingMode !== 'vertical-rl' && block.test(computed.display);
          });
          for (const element of overrides) { overrideFlow(element, 'writing-mode', 'vertical-rl'); }
        }
      }

      // Horizontal multicol needs an end marker to extend the last page through its margin.
      // The vertical strip instead clamps the last step to its real overflow, never a blank page.
      function layoutPages() {
        laidOutWidth = window.innerWidth;
        laidOutHeight = window.innerHeight;
        restoreRootFlow();
        bookRTL = !!document.body && (wantsPages() || verticalWriting()) &&
          getComputedStyle(document.body).direction === 'rtl';
        if (fixedContentDirty && layout.animated && isPaged()) {
          fixedContent = hasFixedContent();
          fixedContentDirty = false;
        }
        writeStyle();
        applyRootFlow();
        if (pageEnd && (!isPaged() || verticalWriting())) { pageEnd.remove(); pageEnd = null; }
        columnCount = 1;
        screenColumns = 1;
        if (!isPaged()) {
          pageCount = 1;
          currentPage = 0;
          if (verticalWriting() && document.body) {
            laidOutScrollWidth = scroller().scrollWidth;
            laidOutBodyScrollWidth = document.body.scrollWidth;
          }
          return;
        }
        const w = pageWidth();
        if (verticalWriting()) {
          // One line of overlap keeps the glyphs at a viewport seam readable on one of its pages.
          const line = parseFloat(getComputedStyle(document.body).lineHeight) || 0;
          pageStep = Math.max(1, w - Math.min(w / 2, Math.ceil(line)));
          pageLimit = maxScroll();
          pageCount = Math.ceil(pageLimit / pageStep) + 1;
          columnCount = pageCount;
        } else {
          if (!pageEnd) {
            pageEnd = document.createElementNS(XHTML, 'div');
            pageEnd.setAttribute('aria-hidden', 'true');
            pageEnd.style.cssText = 'position:absolute;top:0;width:1px;height:1px;margin:0;padding:0;border:0;visibility:hidden;pointer-events:none;';
            document.documentElement.appendChild(pageEnd);
          }
          pageEnd.style.display = 'none';
          // The end marker extends a spread's last screen to a full one when it holds one column.
          screenColumns = spread() ? 2 : 1;
          const counts = spreadPaging.layout(scroller().scrollWidth, w, screenColumns);
          columnCount = counts.columns;
          pageCount = counts.screens;
          pageStep = w;
          pageLimit = (pageCount - 1) * w;
          pageEnd.style.left = (pageCount * w - 1) + 'px';
          pageEnd.style.display = 'block';
        }
        currentPage = Math.min(currentPage, pageCount - 1);
        laidOutScrollWidth = scroller().scrollWidth;
        // The end marker can mask changes to the width of the columns themselves.
        laidOutBodyScrollWidth = document.body.scrollWidth;
      }

      const firstRect = (item) => {
        const rects = item.getClientRects();
        return rects.length ? rects[0] : item.getBoundingClientRect();
      };

      const inViewport = rect => rect && rect.right > 0 && rect.left < window.innerWidth &&
        rect.bottom > 0 && rect.top < window.innerHeight;

      // Leading edge of a rect in logical coordinates, measured from the viewport's reading edge.
      const blockStart = (rect) => verticalWriting() ? pageWidth() - rect.right : rect.top;
      function reveal(rect, inset = scrollSpan() / 3) {
        let y = scroller().scrollTop;
        if (verticalWriting() && (rect.top < 0 || rect.bottom > window.innerHeight)) {
          y += rect.top - verticalInset();
        }
        if (isPaged()) {
          const leading = verticalWriting()
            ? blockStart(rect) - scroller().scrollLeft : rect.left + scroller().scrollLeft;
          showPage(verticalWriting() && leading + 1 >= pageLimit
            ? pageCount - 1 : Math.floor((leading + 1) / pageStep), false, y);
          return;
        }
        moveAlongFlow(scrollDistance() + blockStart(rect) - inset, false, y);
      }

      // A visible DOM character is independent of page count, font metrics and scroll axis.
      function viewportAnchor() {
        if (!document.caretRangeFromPoint || isSVGRoot()) { return null; }
        const w = pageWidth(), h = window.innerHeight;
        const vertical = verticalWriting();
        const side = vertical ? w - verticalSide() - 4 : Math.min(w - 2, pageSide() + 4);
        const top = vertical ? verticalInset() + 8 : Math.max(0, Number(layout.vertical) || 0) + 8;
        const xs = [side, vertical ? w * 2 / 3 : w / 3, w / 2];
        const ys = [top, h / 3, h / 2];
        for (const block of vertical ? xs : ys) {
          for (const inline of vertical ? ys : xs) {
            const range = document.caretRangeFromPoint(vertical ? block : inline, vertical ? inline : block);
            const node = range?.startContainer;
            if (!node || node.nodeType !== 3 || !node.length) { continue; }
            let start = Math.min(range.startOffset, node.length - 1);
            if (/[\uDC00-\uDFFF]/.test(node.data[start]) && start > 0) { start--; }
            range.setStart(node, start);
            range.setEnd(node, start + (node.data.codePointAt(start) > 0xFFFF ? 2 : 1));
            const rect = firstRect(range);
            if (rect.width > 0 && rect.height > 0 && rect.left >= 0 && rect.right <= w &&
                rect.top >= 0 && rect.bottom <= h) { return range; }
          }
        }
        return null;
      }

      const canKeepViewport = () => interacted || (isProgressTarget() && lastProgress > 0 && lastProgress < 1);
      function rememberAnchor(range) {
        savedAnchor = range;
        savedFlowInset = null;
        if (range && !isPaged()) {
          const fraction = blockStart(firstRect(range)) / Math.max(1, scrollSpan());
          if (fraction >= 0 && fraction < 1) { savedFlowInset = fraction; }
        }
      }

      function restoreAfterLayout(anchor, keepPageIndex) {
        // Ignore scroll events from the new layout even during the previous gesture's grace period.
        userUntil = 0;
        const rect = anchor?.startContainer.isConnected ? firstRect(anchor) : null;
        if (rect && rect.width > 0 && rect.height > 0) {
          // Retain the on-screen position as well as the character in continuous flow.
          const preserveInset = keepPageIndex && !isPaged() && anchor === savedAnchor && savedFlowInset != null;
          const margin = verticalWriting() ? verticalSide() : Math.max(0, Number(layout.vertical) || 0);
          reveal(rect, preserveInset ? savedFlowInset * scrollSpan() : margin);
        } else if (interacted && keepPageIndex && isPaged()) {
          showPage(currentPage, false);
        } else if (interacted || isProgressTarget()) {
          scrollToProgress(lastProgress);
        } else {
          applyTarget();
        }
        const speechMoved = flushSpeechReveal();
        window.__tvSpeech?.refresh();
        if (speechMoved || interacted || rect || !isProgressTarget()) {
          if (timer) { clearTimeout(timer); timer = 0; }
          report(false);
          // Consecutive reflows should follow the same character, not drift toward
          // the start of the chapter by picking a new page boundary on each resize.
          if (rect && rect.width > 0 && rect.height > 0 && !speechMoved) { rememberAnchor(anchor); }
        }
        else { reportPages(); }
      }

      const scheduleRelayout = (keepViewport = false) => {
        preserveViewport ||= keepViewport;
        if (relayoutFrame) { return; }
        relayoutFrame = requestAnimationFrame(() => {
          relayoutFrame = 0;
          flushCurl();
          // The app's curl picture shows the old layout.
          post({ type: 'relayout', token });
          clearSlideTransform();
          const anchor = (interacted || (preserveViewport && canKeepViewport())) ? savedAnchor : null;
          preserveViewport = false;
          layoutPages();
          restoreAfterLayout(anchor, true);
          checkFullVisibility();
        });
      };

      // Publisher CSS can disable the browser's scroll anchoring. Follow the actual
      // character only if it left the viewport while the reader was stationary.
      function lostReadingAnchor() {
        if (timer || slideTimer || manualMoveSettling || window.__tvAutoScroll ||
            (touchesDown && Date.now() - lastTouchAt < MOVE_TOUCH_HOLD_MS) || Date.now() < flingUntil) { return false; }
        const anchor = !interacted && target.query ? searchSelection : (canKeepViewport() ? savedAnchor : null);
        if (!anchor?.startContainer.isConnected) { return false; }
        const rect = firstRect(anchor);
        return rect.width > 0 && rect.height > 0 && !inViewport(rect);
      }

      function scheduleImageRelayout() {
        contentReflowed = true;
        if (imageRelayoutTimer) { clearTimeout(imageRelayoutTimer); }
        imageRelayoutTimer = setTimeout(() => {
          imageRelayoutTimer = 0;
          // A line can move between columns even when the total stays the same.
          const lostAnchor = lostReadingAnchor();
          if (lostAnchor || ((isPaged() || verticalWriting()) && (scroller().scrollWidth !== laidOutScrollWidth ||
              document.body.scrollWidth !== laidOutBodyScrollWidth || (!interacted && target.query)))) {
            scheduleRelayout(lostAnchor);
          } else {
            reportPages();
          }
          checkFullVisibility();
        }, 120);
      }

      // The report reads the page through hit testing, so it waits for a running slide to land.
      const scheduleReport = () => {
        interacted = true;
        lastProgress = measured();
        if (timer) { clearTimeout(timer); }
        timer = setTimeout(() => { timer = 0; report(false); }, slideTimer ? SLIDE_MS + 60 : 220);
      };

      function acceptManualMove() {
        // More of the same gesture, its momentum, or a smooth scroll still running: one move.
        if (manualMovePending || manualMoveSettling) { scheduleManualMoveSettled(); return; }
        // Follow calls already queued in WebKit must not undo the move before Swift stops speech.
        manualMovePending = true;
        manualMoveSettling = true;
        pendingSpeechReveal = null;
        window.__tvSpeech?.clear();
        post({ type: 'manualMove', token, moveToken: ++manualMoveToken });
        scheduleManualMoveSettled();
      }

      // Debounced on every scroll and touch change while a move is open.
      function scheduleManualMoveSettled() {
        if (manualMoveSettleTimer) { clearTimeout(manualMoveSettleTimer); }
        manualMoveSettleTimer = setTimeout(() => {
          manualMoveSettleTimer = 0;
          if (!manualMoveSettling) { return; }
          // A finger resting still for a while (or a touch end WebKit never delivered) no longer holds it open.
          const touching = touchesDown > 0 && Date.now() - lastTouchAt < MOVE_TOUCH_HOLD_MS;
          if (touching || slideTimer || relayoutFrame) { scheduleManualMoveSettled(); return; }
          manualMoveSettling = false;
          post({ type: 'manualMoveSettled', token, moveToken: manualMoveToken });
        }, MOVE_SETTLE_MS);
      }

      function cancelManualMoveSettle() {
        if (manualMoveSettleTimer) { clearTimeout(manualMoveSettleTimer); manualMoveSettleTimer = 0; }
        manualMoveSettling = false;
      }

      function manualMoveAllowed() {
        return !window.__tvSpeech || !!layout.allowManualPageTurn;
      }

      // UIKit disables native panning for paged chapters; expose only the inline (Y) overflow
      // here, without moving to a different X page. Continuous chapters have native panning.
      function panInline(y) {
        if (!manualMoveAllowed()) { return false; }
        const next = clampInlineScroll(y);
        if (next === scroller().scrollTop) { return false; }
        acceptManualMove();
        clearSlideTransform();
        scrollInstantly(scroller().scrollLeft, next);
        rememberAnchor(viewportAnchor());
        scheduleReport();
        return true;
      }

      // One page (paged) or most of one screen (scroll) in `step`'s direction; past the
      // chapter's edge the app opens the adjacent chapter, once per document request.
      function turn(step, keyboard = false) {
        if (window.__tvSpeech && !manualMoveAllowed()) { return; }
        cancelLongPress();
        flushCurl();
        if (isPaged()) {
          const next = currentPage + step;
          if (next >= 0 && next < pageCount) {
            acceptManualMove();
            post({ type: 'pageTurn', token, step });
            const move = () => {
              // Hit-test the destination before the body is translated for the visual slide.
              showPage(next, !!layout.animated, 0, () => { rememberAnchor(viewportAnchor()); });
              scheduleReport();
            };
            if (layout.curl) { curlTurn(step, move); } else { move(); }
            if (keyboard) { post({ type: 'keyTurn', token }); }
            return;
          }
        } else if (!isSVGRoot()) {
          const distance = scrollDistance();
          const max = maxScroll();
          if (step > 0 ? distance < max - 0.5 : distance > 0.5) {
            acceptManualMove();
            post({ type: 'pageTurn', token, step });
            manualScrolling = true;
            speechInput = inputSerial;
            userUntil = Date.now() + 900;
            moveAlongFlow(distance + step * scrollSpan() * 0.85, !!layout.smooth);
            savedAnchor = null;
            scheduleReport();
            if (keyboard) { post({ type: 'keyTurn', token }); }
            return;
          }
        }
        if (chapterTurnPosted || !pageKeys[step < 0 ? 'previous' : 'next']) { return; }
        chapterTurnPosted = true;
        post({ type: 'chapterTurn', token, step, keyboard });
      }

      // A search highlight is set by the reader. It must not block page turns, chrome or links.
      // Keep the normal selection guard for text the reader selects manually.
      const isSearchRange = (range) => !!searchSelection &&
        range.compareBoundaryPoints(Range.START_TO_START, searchSelection) === 0 &&
        range.compareBoundaryPoints(Range.END_TO_END, searchSelection) === 0;
      const hasSelection = () => {
        const selection = window.getSelection();
        if (!selection || selection.isCollapsed) { return false; }
        if (selection.rangeCount === 1 && isSearchRange(selection.getRangeAt(0))) { return false; }
        return selection.toString().length > 0;
      };

      // The same zones as ReaderCore's TapZoneLayout.action. leftRight: the bottom strip and right
      // side turn forward, the left side back, the middle toggles the reader controls. topBottom:
      // outside the center box, the upper half turns back. diagonal splits on x + y.
      // `reversed` swaps back and forward except for the bottom strip and allNext.
      function zoneAt(x, y) {
        const finite = (value) => Number.isFinite(value) ? Math.min(1, Math.max(0, value)) : 0.5;
        const nx = finite(x / pageWidth());
        const ny = finite(y / Math.max(1, window.innerHeight));
        const center = nx > 0.33 && nx < 0.67 && ny > 0.30 && ny < 0.70;
        switch (layout.tapLayout) {
          case 'topBottom':
            if (center) { return 0; }
            return (ny < 0.5) !== !!layout.reversed ? -1 : 1;
          case 'diagonal':
            if (center) { return 0; }
            return (nx + ny < 1) !== !!layout.reversed ? -1 : 1;
          case 'allNext':
            return center ? 0 : 1;
          default:
            if (ny >= 0.78) { return 1; }
            if (nx >= 0.67) { return layout.reversed ? -1 : 1; }
            if (nx <= 0.33) { return layout.reversed ? 1 : -1; }
            return 0;
        }
      }

      function resetBookFontOverrides() {
        for (const [element, original] of originalStyles) {
          if (original === null) { element.removeAttribute('style'); }
          else { element.setAttribute('style', original); }
        }
        originalStyles.clear();
      }

      function applyReaderFont(family) {
        if (family === appliedFamily) { return; }
        if (!document.body) {
          if (!family) {
            resetBookFontOverrides();
            appliedFamily = null;
          }
          return;
        }
        if (!family) {
          resetBookFontOverrides();
        } else {
          if (!appliedFamily) {
            const preserved = new Set();
            const text = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_CDATA_SECTION);
            for (let node = text.nextNode(); node; node = text.nextNode()) {
              const element = node.parentElement;
              if (!element || element.namespaceURI !== XHTML || !/\S/.test(node.data) || preserved.has(element)) { continue; }
              // Leave code, drawings, pseudo-elements and private-use icon glyphs to the book.
              if (element.closest('svg, math, pre, code, kbd, samp, script, style, textarea, [role="img"], [aria-hidden="true"]') ||
                  /\p{Co}/u.test(node.data)) {
                preserved.add(element);
                originalStyles.delete(element);
              } else if (!originalStyles.has(element)) {
                originalStyles.set(element, element.getAttribute('style'));
              }
            }
          }
          // Inline important beats both stylesheet and inline book declarations. Keep the original
          // attribute verbatim so resetting also restores shorthands, priorities, and missing styles.
          for (const element of originalStyles.keys()) {
            element.style.removeProperty('font-family');
            element.style.setProperty('font-family', family, 'important');
          }
        }
        appliedFamily = family;
      }

      function checkFullVisibility() {
        const awaitingLayout = () => relayoutFrame || ((isPaged() || verticalWriting()) && imageRelayoutTimer);
        if (!documentLoaded || visibilityFrame || awaitingLayout() ||
            fullyVisibleToken === token || document.visibilityState !== 'visible') { return; }
        const requestedToken = token;
        // Wait beyond the first layout: a restore request or the DOM-ready height alone proves nothing.
        visibilityFrame = requestAnimationFrame(() => {
          visibilityFrame = requestAnimationFrame(() => {
            visibilityFrame = 0;
            if (requestedToken !== token) { checkFullVisibility(); return; }
            if (awaitingLayout()) { return; }
            if (document.visibilityState !== 'visible' || window.innerWidth <= 0 || window.innerHeight <= 0) { return; }
            const fits = (!isPaged() || pageCount <= 1) && inlineScrollLimit() === 0 &&
              scroller().scrollWidth <= pageWidth();
            if (document.fonts.status === 'loading') { document.fonts.ready.then(checkFullVisibility); return; }
            if (!fits) { return; }
            for (const image of document.getElementsByTagName('img')) {
              if (!image.complete && image.getClientRects().length) { return; }
            }
            fullyVisibleToken = token;
            post({ type: 'fullyVisible', token });
          });
        });
      }

      function visibleText(anchor) {
        const prefix = (root, offset = 0, startNode = null) => {
          const limit = 160;
          const walker = root instanceof Element
            ? document.createTreeWalker(root, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_CDATA_SECTION) : null;
          if (walker && startNode) { walker.currentNode = startNode; }
          let result = '';
          for (let node = startNode || (walker ? walker.nextNode() : root); node; node = walker?.nextNode(), offset = 0) {
            for (; offset < node.length; offset += limit) {
              const part = node.substringData(offset, limit).replace(/\s+/g, ' ');
              result += !result || result.endsWith(' ') ? part.trimStart() : part;
              // A space at the cutoff belongs to the preview only if more non-space text follows.
              if (result.trimEnd().length >= limit) { return result.slice(0, limit); }
            }
          }
          return result.trimEnd();
        };
        if (anchor) {
          // In a paragraph spanning several screens, a bookmark starts at the visible character.
          // Keep collecting text across inline runs in the same block.
          const start = anchor.startContainer;
          let block = start.parentElement;
          while (block && !BLOCKS.has(block.localName) && block.parentElement) { block = block.parentElement; }
          const text = prefix(block || start, anchor.startOffset, start);
          if (text) { return text; }
        }
        if (!document.caretRangeFromPoint) { return ''; }
        const xs = [window.innerWidth / 2, Math.min(48, window.innerWidth / 4)];
        for (const y of [32, 96, 160]) {
          for (const x of xs) {
            const range = document.caretRangeFromPoint(x, y);
            const node = range ? range.startContainer : null;
            const element = node ? (node.nodeType === 3 ? node.parentElement : node) : null;
            if (!element || element === document.body || element === document.documentElement) { continue; }
            const text = prefix(element);
            if (text) { return text; }
          }
        }
        return '';
      }

      // The chapter text exactly as the search index sees it: block elements and <br> end a
      // paragraph, paragraphs are joined by "\n", collapsible spaces fold into one, and <pre>
      // line breaks end a paragraph. Search visits unchanged text in runs and records only
      // hit endpoints. Annotations also need the reverse map for every UTF-16 unit.
      function textIndex(map = true, matches = null) {
        const chars = [], nodes = [], offsets = [];
        let buffer = '';
        let length = 0, cursor = 0;
        const emit = (text, node, offset) => {
          const limit = length + text.length;
          if (matches) {
            while (cursor < matches.length && matches[cursor].end < length) { cursor += 1; }
            // Adjacent hits can share a source run after normalization.
            for (let i = cursor; node && i < matches.length && matches[i].start < limit; i += 1) {
              const hit = matches[i];
              if (!hit.first) { hit.first = [node, offset + Math.max(0, hit.start - length)]; }
              hit.last = [node, offset + Math.min(text.length - 1, hit.end - length)];
            }
          } else {
            buffer += text;
            if (buffer.length >= 4096) { chars.push(buffer); buffer = ''; }
            if (map) {
              for (let i = 0; i < text.length; i += 1) { nodes.push(node); offsets.push(offset + i); }
            }
          }
          length = limit;
        };
        let paragraphs = 0;
        let empty = true;
        let pending = null;
        let pre = 0;
        const breakParagraph = () => {
          pending = null;
          if (!empty) { paragraphs += 1; empty = true; }
        };
        const appendText = (text, node, offset) => {
          if (empty && paragraphs > 0) { emit('\n', null, 0); }
          if (pending) { emit(' ', pending[0], pending[1]); pending = null; }
          emit(text, node, offset);
          empty = false;
        };
        const spaces = /[ \t\n\r\f\u00a0]+/g;
        const append = (node) => {
          const value = node.nodeValue || '';
          if (!value) { return; }
          // A single internal ASCII space is already in the indexed form.
          if (!/^ | $|  |[\t\n\r\f\u00a0]/.test(value)) { appendText(value, node, 0); return; }
          let offset = 0, run;
          spaces.lastIndex = 0;
          while ((run = spaces.exec(value))) {
            if (matches && cursor === matches.length) { return; }
            if (run.index > offset) { appendText(value.slice(offset, run.index), node, offset); }
            if (pre > 0 && run[0].includes('\n')) { breakParagraph(); }
            else if (!empty && !pending) { pending = [node, run.index]; }
            offset = spaces.lastIndex;
          }
          if (offset < value.length) { appendText(value.slice(offset), node, offset); }
        };
        const walk = (parent) => {
          for (let child = parent.firstChild; child; child = child.nextSibling) {
            if (matches && cursor === matches.length) { return; }
            const type = child.nodeType;
            if (type === 3 || type === 4) { append(child); continue; }
            if (type !== 1 || child === style) { continue; }
            const name = String(child.localName || '').toLowerCase();
            if (SKIPPED.has(name) || child.hasAttribute('data-tv-image-alt')) { continue; }
            const block = name === 'br' || BLOCKS.has(name);
            if (block) { breakParagraph(); }
            if (name === 'pre') { pre += 1; }
            walk(child);
            if (name === 'pre') { pre -= 1; }
            if (block) { breakParagraph(); }
          }
        };
        walk(document);
        if (matches) { return; }
        chars.push(buffer);
        return { text: chars.join(''), nodes, offsets };
      }

      // Book markup cannot mutate the DOM. Cache the same paragraph/UTF-16 map that search
      // uses: neither the speech painter nor our markers wrap or split any text node.
      let annotationIndex = null;
      let annotationRanges = [];
      let annotationStyle = null;
      let annotationMarkers = [];
      let annotationFrame = 0;
      let searchSelection = null;
      const annotationColors = {
        yellow: 'rgba(255,201,41,.32)', green: 'rgba(56,209,105,.32)', blue: 'rgba(69,168,255,.32)',
        pink: 'rgba(255,97,161,.32)', purple: 'rgba(173,112,255,.32)'
      };
      const supportsHighlight = !!window.CSS?.highlights && typeof Highlight === 'function';
      const annotationMap = () => annotationIndex || (annotationIndex = textIndex());

      const quoteContextLimit = 32;

      function* quoteMatches(text, quote) {
        for (let at = text.indexOf(quote); at >= 0; at = text.indexOf(quote, at + 1)) { yield at; }
      }

      // Cache a fingerprint of the exact indexed text. An ordinal is only authoritative
      // in the extraction it came from, not just wherever the quote has the same match count.
      function annotationFingerprint(index) {
        if (index.fingerprint === undefined) {
          let a = 0x811c9dc5, b = 0x9e3779b9;
          for (let i = 0; i < index.text.length; i += 1) {
            const unit = index.text.charCodeAt(i);
            a = Math.imul(a ^ unit, 0x01000193);
            b = Math.imul(b ^ unit, 0x85ebca77);
          }
          index.fingerprint = `${index.text.length}:${a >>> 0}:${b >>> 0}`;
        }
        return index.fingerprint;
      }

      function captureQuoteContext(index, start, end, quote) {
        let left = Math.max(0, start - quoteContextLimit);
        let right = Math.min(index.text.length, end + quoteContextLimit);
        // Do not split a surrogate pair when sending the context through the bridge.
        if (left < start && /[\uDC00-\uDFFF]/.test(index.text[left])) { left += 1; }
        if (right > end && /[\uD800-\uDBFF]/.test(index.text[right - 1])) { right -= 1; }
        const prefix = index.text.slice(left, start), suffix = index.text.slice(end, right);
        let occurrence = -1, occurrenceCount = 0, contextCount = 0;
        for (const at of quoteMatches(index.text, quote)) {
          if (at === start) { occurrence = occurrenceCount; }
          if (matchesQuoteContext(index.text, at, at + quote.length, prefix, suffix)) { contextCount += 1; }
          occurrenceCount += 1;
        }
        return {
          occurrence, occurrenceCount, fingerprint: annotationFingerprint(index),
          prefix, suffix, contextIsUnique: contextCount === 1
        };
      }

      function matchesQuoteContext(text, at, after, prefix, suffix) {
        return (prefix ? text.endsWith(prefix, at) : at === 0)
          && (suffix ? text.startsWith(suffix, after) : after === text.length);
      }

      function annotationOffset(index, { start, end, quote, context }) {
        if (!Number.isSafeInteger(start) || !Number.isSafeInteger(end) || start < 0 || start >= end || !quote) {
          return -1;
        }
        const text = index.text;
        if (!context) {
          // Legacy annotations only have the interval and quote.
          if (end <= text.length && text.slice(start, end) === quote) { return start; }
          const first = text.indexOf(quote);
          return first >= 0 && text.indexOf(quote, first + 1) < 0 ? first : -1;
        }
        const { occurrenceCount, fingerprint, prefix, suffix, contextIsUnique } = context;
        if (fingerprint === annotationFingerprint(index)) {
          // The saved interval already picks the occurrence in this exact extraction.
          return end <= text.length && text.slice(start, end) === quote
            && matchesQuoteContext(text, start, end, prefix, suffix) ? start : -1;
        }
        let count = 0, only = -1, contextual = -1, contextCount = 0;
        for (const at of quoteMatches(text, quote)) {
          const after = at + quote.length;
          if (matchesQuoteContext(text, at, after, prefix, suffix)) {
            contextual = at;
            contextCount += 1;
          }
          only = at;
          count += 1;
        }
        if (contextIsUnique && contextCount === 1) { return contextual; }
        // A repeated passage cannot be inferred from position or count in a changed extraction.
        return count === 1 && occurrenceCount === 1 ? only : -1;
      }

      function annotationRange(index, annotation) {
        let start = annotationOffset(index, annotation);
        if (start < 0) { return null; }
        let end = start + annotation.quote.length;
        while (start < end && !index.nodes[start]) { start += 1; }
        while (end > start && !index.nodes[end - 1]) { end -= 1; }
        if (start === end) { return null; }
        const range = document.createRange();
        range.setStart(index.nodes[start], index.offsets[start]);
        range.setEnd(index.nodes[end - 1], index.offsets[end - 1] + 1);
        return { range, start, end };
      }

      // Collects client rects per text-node piece so multi-paragraph fallback ranges never paint or
      // hit-test intermediate block boxes or embedded images.
      function annotationClientRects(start, end) {
        const index = annotationMap();
        const rects = [];
        let node = null;
        let firstOffset = 0;
        let lastOffset = 0;
        const flush = () => {
          if (!node) { return; }
          const piece = document.createRange();
          piece.setStart(node, firstOffset);
          piece.setEnd(node, Math.min(lastOffset + 1, (node.nodeValue || '').length));
          for (const rect of piece.getClientRects()) { rects.push(rect); }
          node = null;
        };
        for (let i = start; i < end; i += 1) {
          const itemNode = index.nodes[i];
          if (!itemNode) { flush(); continue; }
          const itemOffset = index.offsets[i];
          if (itemNode !== node) {
            flush();
            node = itemNode;
            firstOffset = itemOffset;
            lastOffset = itemOffset;
          } else {
            lastOffset = itemOffset;
          }
        }
        flush();
        return rects;
      }

      // Empty, out-of-flow inline markers don't change chapter text, line breaks, or live
      // DOM Ranges held by search, selection handles, or the speech bridge.
      function refreshAnnotationMarkers() {
        if (supportsHighlight || annotationFrame) { return; }
        if (!annotationRanges.length && !annotationMarkers.length) { return; }
        annotationFrame = requestAnimationFrame(() => {
          annotationFrame = 0;
          while (annotationMarkers.length) { annotationMarkers.pop().remove(); }
          for (const { start, end, color } of annotationRanges) {
            for (const rect of annotationClientRects(start, end)) {
              if (rect.width <= 0 || rect.height <= 0 || rect.right <= 0 || rect.bottom <= 0 ||
                  rect.left >= innerWidth || rect.top >= innerHeight) { continue; }
              const marker = document.createElementNS(XHTML, 'span');
              marker.setAttribute('aria-hidden', 'true');
              marker.style.cssText = `all:initial!important;position:fixed!important;pointer-events:none!important;z-index:2147483646!important;
                display:inline-block!important;left:${rect.left}px!important;top:${rect.top}px!important;
                width:${rect.width}px!important;height:${rect.height}px!important;background:${annotationColors[color]}!important`;
              document.documentElement.appendChild(marker);
              annotationMarkers.push(marker);
            }
          }
        });
      }

      window.__tvAnnotations = (values, displayToken) => {
        if (displayToken !== token) { return; }
        annotationRanges = [];
        if (values.length && !annotationStyle && supportsHighlight) {
          annotationStyle = document.createElementNS(XHTML, 'style');
          annotationStyle.textContent = Object.entries(annotationColors).map(([name, color]) =>
            `::highlight(tv-annotation-${name}) { background-color: ${color}; }`).join('\n');
          (document.head || document.documentElement).appendChild(annotationStyle);
        }
        for (const value of values) {
          if (!Object.hasOwn(annotationColors, value.color)) { continue; }
          const resolved = annotationRange(annotationMap(), value);
          if (resolved) {
            annotationRanges.push({
              id: value.id, color: value.color, range: resolved.range, start: resolved.start, end: resolved.end
            });
          }
        }
        if (supportsHighlight) {
          for (const color of Object.keys(annotationColors)) {
            const key = 'tv-annotation-' + color;
            const ranges = annotationRanges.filter(item => item.color === color).map(item => item.range);
            CSS.highlights.delete(key);
            if (ranges.length) {
              const fill = new Highlight();
              // Default-priority speech remains above stored annotations.
              fill.priority = -1;
              for (const range of ranges) { fill.add(range); }
              CSS.highlights.set(key, fill);
            }
          }
        }
        refreshAnnotationMarkers();
      };

      function annotationAt(x, y) {
        for (let i = annotationRanges.length - 1; i >= 0; i -= 1) {
          const { id, start, end } = annotationRanges[i];
          if (annotationClientRects(start, end).some(rect =>
              rect.width > 0 && rect.height > 0 && x >= rect.left && x < rect.right && y >= rect.top && y < rect.bottom)) {
            post({ type: 'annotationTap', token, id });
            return true;
          }
        }
        return false;
      }

      function annotationBoundary(index, range, start) {
        const point = range.cloneRange();
        point.collapse(start);
        let low = 0, high = index.nodes.length;
        while (low < high) {
          const mid = (low + high) >>> 1;
          // A synthetic paragraph break has no DOM node and sorts with the next unit.
          const unit = index.nodes[mid] ? mid : mid + 1;
          if (unit < index.nodes.length && point.comparePoint(index.nodes[unit], index.offsets[unit]) < 0) {
            low = mid + 1;
          } else {
            high = mid;
          }
        }
        return low;
      }

      window.__tvClearAnnotationSelection = (displayToken) => {
        if (displayToken !== token) { return; }
        if (target.query) {
          // Keep the reading point, not the old search command. Font changes and
          // late images must not recreate a highlight after the user closes search.
          if (!interacted && searchSelection) {
            rememberAnchor(searchSelection);
            interacted = true;
          }
          lastProgress = measured();
          target = { progress: lastProgress };
          searchSelection = null;
          searchIndex = null;
        }
        window.getSelection()?.removeAllRanges();
      };
      document.addEventListener('selectionchange', () => {
        const selection = window.getSelection();
        if (!selection || selection.isCollapsed || !selection.rangeCount) {
          searchSelection = null;
          post({ type: 'annotationSelection', token });
          return;
        }
        const range = selection.getRangeAt(0);
        if (isSearchRange(range)) { return; }
        searchSelection = null;
        const index = annotationMap();
        let start = annotationBoundary(index, range, true);
        let end = annotationBoundary(index, range, false);
        while (start < end && /\s/.test(index.text[start])) { start += 1; }
        while (end > start && /\s/.test(index.text[end - 1])) { end -= 1; }
        const text = index.text.slice(start, end);
        if (text && text.length <= 32000) {
          const context = captureQuoteContext(index, start, end, text);
          post({ type: 'annotationSelection', token, start, end, text, context });
        }
        else { post({ type: 'annotationSelection', token }); }
      });

      // Match the native length-preserving scalar fold. Only dotted I can expand, and a
      // capital sigma can be context-sensitive when lowercasing a whole string.
      const folded = (text) => {
        if (!/[\u0130\u03A3]/.test(text)) { return text.toLowerCase(); }
        let out = '';
        for (const c of text) {
          const lower = c.toLowerCase();
          out += lower.length === c.length ? lower : c;
        }
        return out;
      };

      // Convert the sorted NFC match offsets back to whole source runs, including jamo
      // or combining marks split across different text nodes. Both cursors only advance.
      const RUN = /[^\p{M}\u1160-\u11FF][\p{M}\u1160-\u11FF]*|[\p{M}\u1160-\u11FF]+/gsu;
      function sourceBounds(text, nfc, matches) {
        // A fully decomposed chapter (common in Korean files) can be mapped in
        // contiguous slices when every normalized scalar is a whole source run.
        if (!/[\p{M}\u1160-\u11FF]/u.test(nfc) && text === text.normalize('NFD')) {
          let cursor = 0, source = 0;
          for (const hit of matches) {
            source += nfc.slice(cursor, hit.start).normalize('NFD').length;
            cursor = hit.end + 1;
            const length = nfc.slice(hit.start, cursor).normalize('NFD').length;
            hit.start = source;
            source += length;
            hit.end = source - 1;
          }
          return;
        }
        let start = 0, end = 0, length = 0;
        for (const match of text.matchAll(RUN)) {
          length += match[0].normalize('NFC').length;
          while (start < matches.length && matches[start].start < length) {
            matches[start++].start = match.index;
          }
          while (end < matches.length && matches[end].end < length) {
            matches[end++].end = match.index + match[0].length - 1;
          }
          if (end === matches.length) { return; }
        }
      }

      // The document text is immutable. Keep only the current needle and at most one
      // result window of DOM endpoints, never a second permanent copy of the chapter.
      let searchIndex = null;
      const searchLimit = 500;
      function searchMatches(needle, occurrence) {
        const base = Math.floor(occurrence / searchLimit) * searchLimit;
        if (searchIndex?.needle === needle && searchIndex.base === base) { return searchIndex; }
        const text = annotationIndex?.text ?? textIndex(false).text;
        const nfc = text.normalize('NFC');
        const haystack = folded(nfc);
        const matches = [];
        let count = 0;
        for (let at = haystack.indexOf(needle); at >= 0; at = haystack.indexOf(needle, at + needle.length)) {
          if (count >= base && matches.length < searchLimit) {
            matches.push({ start: at, end: at + needle.length - 1 });
          }
          count += 1;
        }
        if (matches.length) {
          if (text !== nfc || /[\p{M}\u1160-\u11FF]/u.test(text)) { sourceBounds(text, nfc, matches); }
          textIndex(false, matches);
        }
        searchIndex = { needle, base, matches, count };
        return searchIndex;
      }

      // The occurrence in a changed chapter is untrustworthy. Never select a different hit.
      function findText(query, occurrence, expected) {
        const needle = folded(String(query).trim().normalize('NFC'));
        if (!needle || !document.documentElement || !Number.isSafeInteger(occurrence) || occurrence < 0) { return false; }
        const { base, matches, count } = searchMatches(needle, occurrence);
        if (typeof expected === 'number' && count !== expected) { return false; }
        const { first, last } = matches[occurrence - base] || {};
        if (!first || !last) { return false; }
        const [endNode, end] = last;
        const range = document.createRange();
        range.setStart(first[0], first[1]);
        range.setEnd(endNode, end + 1);
        reveal(firstRect(range));
        const selection = window.getSelection();
        if (selection) {
          searchSelection = range.cloneRange();
          selection.removeAllRanges();
          selection.addRange(range);
        }
        return true;
      }

      // A standalone copy of an inline drawing for the zoom view: the outermost <svg>, its image
      // references made absolute (they still point into this book), and its laid-out size kept
      // when it declares none. Too large a drawing yields nothing.
      function serializeSVG(element) {
        let root = element;
        for (let up = root.parentElement ? root.parentElement.closest('svg') : null; up;
             up = up.parentElement ? up.parentElement.closest('svg') : null) { root = up; }
        const copy = root.cloneNode(true);
        for (const node of copy.querySelectorAll('image, use, feImage')) {
          for (const [space, name] of [[XLINK, 'href'], [null, 'href']]) {
            const raw = space ? node.getAttributeNS(space, name) : node.getAttribute(name);
            if (!raw || raw.startsWith('#')) { continue; }
            try {
              const absolute = new URL(raw, document.baseURI).href;
              if (space) { node.setAttributeNS(space, 'xlink:href', absolute); } else { node.setAttribute(name, absolute); }
            } catch (e) {}
          }
        }
        const rect = root.getBoundingClientRect();
        if (!copy.getAttribute('width') && rect.width > 0) { copy.setAttribute('width', String(Math.round(rect.width))); }
        if (!copy.getAttribute('height') && rect.height > 0) { copy.setAttribute('height', String(Math.round(rect.height))); }
        // XMLSerializer declares the SVG and XLink namespaces itself.
        let markup = '';
        try { markup = new XMLSerializer().serializeToString(copy); } catch (e) { return ''; }
        return markup.length > 4000000 ? '' : markup;
      }

      function applyTarget() {
        missed = false;
        if (target.annotation) {
          const resolved = annotationRange(annotationMap(), target.annotation);
          if (resolved) { reveal(firstRect(resolved.range)); return; }
          missed = true;
          scrollToProgress(0);
          return;
        }
        if (target.fragment) {
          const element = document.getElementById(target.fragment) || document.getElementsByName(target.fragment)[0];
          if (element) {
            if (isPaged() || verticalWriting()) { reveal(firstRect(element), 0); }
            else { element.scrollIntoView({ block: 'start' }); }
            return;
          }
        }
        if (target.image) {
          if (isSVGRoot()) { return; }
          let element = null;
          if (target.image.dataIndex != null) {
            const wantedIndex = Number(target.image.dataIndex) || 0;
            let dataIndex = 0;
            for (const node of document.querySelectorAll('img, image')) {
              const raw = catalogImageSource(node);
              if (isSupportedDataImage(raw)) {
                if (dataIndex === wantedIndex) { element = node; break; }
                dataIndex += 1;
              }
            }
          } else {
            const wanted = normalizeImageKey(String(target.image.source || ''));
            const occurrence = Number(target.image.occurrence) || 0;
            const matches = [];
            for (const node of document.querySelectorAll('img, image')) {
              if (normalizeImageKey(catalogImageSource(node)) === wanted) { matches.push(node); }
            }
            element = matches[occurrence] || matches[0];
          }
          if (element) {
            if (isPaged() || verticalWriting()) { reveal(firstRect(element), 0); }
            else { element.scrollIntoView({ block: 'center' }); }
            return;
          }
        }
        if (target.query) {
          if (findText(target.query, target.occurrence || 0, target.expected)) { return; }
          // Never another occurrence: the chapter top, and the app tells the reader.
          missed = true;
          scrollToProgress(0);
          return;
        }
        scrollToProgress(lastProgress);
      }

      // Pages are columns: the shown screen's first one, how many there are and how many a screen
      // shows. A standalone SVG chapter in paged mode is one page.
      const pageReport = () => {
        const rect = target.query && searchSelection && !missed && !interacted ? firstRect(searchSelection) : null;
        const visibleMatch = inViewport(rect);
        const matchPosition = visibleMatch ? {
          matchY: Math.min(1, Math.max(0, (rect.top + rect.bottom) / (2 * Math.max(1, window.innerHeight))))
        } : {};
        if (!layout.paged) {
          const max = maxScroll();
          const readingScreens = Math.ceil(max / Math.max(1, scrollSpan())) + 1;
          return {
            pageIndex: 0, pageCount: 0, screenColumns: 1, readingScreens, ...matchPosition,
            flowOffset: scrollDistance(max), flowMax: max, flowHorizontal: verticalWriting()
          };
        }
        const pages = {
          pageIndex: currentPage * screenColumns, pageCount: columnCount, screenColumns, ...matchPosition,
          layoutWidth: laidOutWidth, layoutHeight: laidOutHeight,
          pagesSettled: documentLoaded && !relayoutFrame && !imageRelayoutTimer && document.fonts?.status !== 'loading'
        };
        if (pages.pagesSettled && contentReflowed) {
          // Previously resolved hits in this chapter may now be on different pages.
          pages.contentReflowed = true;
          contentReflowed = false;
        }
        if (isPaged() && visibleMatch) {
          // On a spread, report the column containing the hit.
          const column = screenColumns > 1 && rect.left >= pageWidth() / 2 ? 1 : 0;
          pages.matchPageIndex = Math.min(columnCount - 1, pages.pageIndex + column);
        }
        return pages;
      };
      const reportPages = () => {
        post({ type: 'pages', token, ...pageReport() });
        checkLastPage();
      };

      // Tells the app once per request when a paged chapter's settled layout shows its last page;
      // checked after every report and whenever a pending layout step finishes.
      let lastPageToken = null;
      const layoutShowsEnd = (paged) => spreadPaging.showsEnd({
        loaded: documentLoaded, relayoutDue: !!relayoutFrame || !!imageRelayoutTimer,
        fontsLoading: !!document.fonts && document.fonts.status === 'loading',
        get imagesPending() {
          // A lazy image on a skipped spread may never load.
          return Array.prototype.some.call(document.images || [], image => !image.complete &&
            Array.prototype.some.call(image.getClientRects(), rect =>
              rect.right > 0 && rect.left < window.innerWidth && rect.bottom > 0 && rect.top < window.innerHeight));
        },
        paged, screen: currentPage, screens: pageCount });
      function checkLastPage() {
        if (!layout.paged) { return; }
        if (!layoutShowsEnd(isPaged())) { lastPageToken = null; return; }
        if (lastPageToken === token) { return; }
        lastPageToken = token;
        post({ type: 'lastPage', token });
      }

      // A requested progress is reported as requested, so restoring never rewrites a saved
      // position before images are laid out; any other position is measured. A page count of
      // 0 means the chapter scrolls.
      function report(ready) {
        refreshAnnotationMarkers();
        if (!(ready && isProgressTarget() && !interacted)) { lastProgress = measured(); }
        rememberAnchor(viewportAnchor());
        post({
          type: 'position', token, progress: lastProgress, text: visibleText(savedAnchor), ready, missed: ready && missed,
          ...pageReport()
        });
        checkLastPage();
      }

      function settle(reuseLayout = false) {
        // Same-chapter jumps only change the viewport. A pending resize or resource
        // invalidation must still be measured before the new target is revealed.
        const needsLayout = !reuseLayout || !documentLoaded || relayoutFrame || imageRelayoutTimer ||
          document.fonts?.status === 'loading' || laidOutWidth !== window.innerWidth || laidOutHeight !== window.innerHeight;
        if (relayoutFrame) { cancelAnimationFrame(relayoutFrame); relayoutFrame = 0; }
        flushCurl();
        post({ type: 'relayout', token });
        preserveViewport = false;
        if (needsLayout) { layoutPages(); }
        applyTarget();
        flushSpeechReveal();
        window.__tvSpeech?.refresh();
        report(true);
        checkFullVisibility();
      }

      // Scrolling counts as reading only right after a touch, wheel, or key; layout shifts and
      // programmatic scrolls are not reported.
      // A tap alone (one that only shows the controls) moves nothing, so it does not count;
      // paged chapters move only through `turn`, which marks the interaction itself.
      const markUser = () => {
        if (Date.now() > userUntil) { manualScrolling = false; }
        inputSerial += 1;
        userUntil = Date.now() + 900;
        if (!layout.paged) { interacted = true; }
      };
      for (const type of ['touchmove', 'wheel', 'keydown']) {
        window.addEventListener(type, markUser, { capture: true, passive: true });
      }
      document.addEventListener('wheel', (event) => {
        if (!isPaged() || !verticalWriting() || !inlineScrollLimit() || event.ctrlKey ||
            Math.abs(event.deltaY) <= Math.abs(event.deltaX)) { return; }
        const unit = event.deltaMode === 2 ? window.innerHeight : event.deltaMode === 1 ? 16 : 1;
        if (panInline(scroller().scrollTop + event.deltaY * unit) && event.cancelable) { event.preventDefault(); }
      }, { passive: false });
      for (const type of ['touchstart', 'touchmove', 'touchend', 'touchcancel']) {
        document.addEventListener(type, (event) => {
          touchesDown = event.touches.length;
          lastTouchAt = Date.now();
          if (manualMoveSettling) { scheduleManualMoveSettled(); }
        }, { capture: true, passive: true });
      }
      window.addEventListener('scroll', () => {
        if (manualMoveSettling) { scheduleManualMoveSettled(); }
        refreshAnnotationMarkers();
        cancelLongPress();
        // Only a drag along the reading axis can start a fling.
        if (touch && touch.movedAlongFlow) { touch.scrolled = true; }
        if (Date.now() < flingUntil) { flingUntil = Date.now() + 150; }
        if (window.__tvAutoScroll) {
          lastProgress = measured();
          savedAnchor = null;
          interacted = true;
          if (!timer) { timer = setTimeout(() => { timer = 0; report(false); }, 200); }
          return;
        }
        // Paged turns report themselves once they land.
        if (isPaged() || relayoutFrame || Date.now() > userUntil) { return; }
        // Read-aloud restarted during the previous gesture's grace period stops only on input
        // newer than its start; momentum from an earlier drag does not count.
        if (!manualScrolling || (window.__tvSpeech && inputSerial !== speechInput)) {
          manualScrolling = true;
          speechInput = inputSerial;
          if (manualMoveAllowed()) { acceptManualMove(); }
        }
        savedAnchor = null;
        lastProgress = measured();
        userUntil = Date.now() + 900;
        if (!timer) { timer = setTimeout(() => { timer = 0; report(false); }, 200); }
      }, { passive: true });
      window.addEventListener('resize', () => {
        checkFullVisibility();
        // Viewport media queries can change which fixed rules apply.
        fixedContentDirty = true;
        scheduleRelayout(true);
      });
      document.addEventListener('DOMContentLoaded', () => {
        fixedContentDirty = true;
        applyStyle(cfg.css);
        applyReaderFont(cfg.family || null);
        settle();
      });
      window.addEventListener('load', () => {
        documentLoaded = true;
        fixedContentDirty = true;
        if (cfg.family && !appliedFamily) { applyReaderFont(cfg.family); }
        if (!interacted && !preserveViewport) { settle(); }
        else { scheduleRelayout(); checkFullVisibility(); }
      });
      document.addEventListener('visibilitychange', checkFullVisibility);
      for (const type of ['load', 'error']) {
        document.addEventListener(type, (event) => {
          const resource = event.target;
          if (resource.localName === 'img' || resource.localName === 'image') {
            scheduleImageRelayout();
            return;
          }
          const stylesheet = resource.matches?.('link[rel~="stylesheet" i]');
          if (stylesheet) { fixedContentDirty = true; contentReflowed = true; }
          if (isPaged() || verticalWriting()) { scheduleRelayout(); }
          else if (stylesheet && lostReadingAnchor()) { scheduleRelayout(true); }
          checkFullVisibility();
        }, true);
      }
      if (document.fonts && document.fonts.addEventListener) {
        const fontsSettled = () => {
          const lostAnchor = lostReadingAnchor();
          if (!isPaged() && !verticalWriting() && !lostAnchor) { return; }
          fixedContentDirty = true;
          contentReflowed = true;
          scheduleRelayout(lostAnchor);
        };
        document.fonts.addEventListener('loadingdone', fontsSettled);
        document.fonts.addEventListener('loadingerror', fontsSettled);
      }

      const SUPPORTED_DATA_IMAGE_TYPES = new Set([
        'image/png', 'image/jpeg', 'image/gif', 'image/webp', 'image/svg+xml'
      ]);
      const isSupportedDataImage = (raw) => {
        if (!raw || raw.slice(0, 5).toLowerCase() !== 'data:') { return false; }
        const comma = raw.indexOf(',');
        if (comma < 0) { return false; }
        const mime = raw.slice(5, comma).split(';')[0].trim().toLowerCase();
        return SUPPORTED_DATA_IMAGE_TYPES.has(mime);
      };
      const catalogImageSource = (element) => {
        if (!element) { return ''; }
        const name = (element.localName || '').toLowerCase();
        let raw = '';
        if (name === 'img') {
          raw = element.getAttribute('src') || '';
        } else if (name === 'image') {
          raw = element.getAttributeNS(XLINK, 'href') || element.getAttribute('href') || '';
        }
        raw = raw.trim();
        if (!raw) { return ''; }
        if (raw.slice(0, 5).toLowerCase() === 'data:') { return raw; }
        try { return new URL(raw, document.baseURI).href; } catch (e) { return ''; }
      };
      const imageSource = (element) => {
        if (!element) { return ''; }
        let source = typeof element.currentSrc === 'string' && element.currentSrc ? element.currentSrc
          : (typeof element.src === 'string' ? element.src : '');
        if (!source) {
          source = catalogImageSource(element);
        }
        return source ? String(source) : '';
      };
      const normalizeImageKey = (raw) => {
        if (!raw) { return ''; }
        if (raw.slice(0, 5).toLowerCase() === 'data:') { return raw; }
        try {
          const parsed = new URL(raw, document.baseURI);
          try { return parsed.origin + decodeURIComponent(parsed.pathname); }
          catch (e) { return parsed.origin + parsed.pathname; }
        } catch (e) {
          return raw;
        }
      };
      const imageOccurrence = (element, catalogSource) => {
        const key = normalizeImageKey(catalogSource);
        let count = 0;
        for (const node of document.querySelectorAll('img, image')) {
          if (node === element) { return count; }
          if (normalizeImageKey(catalogImageSource(node)) === key) { count += 1; }
        }
        return 0;
      };
      const wrappedRasterImage = (svg) => {
        const images = svg.querySelectorAll('image');
        if (images.length !== 1) { return null; }
        if (svg.querySelector('path, circle, ellipse, rect, polygon, polyline, line, text, foreignObject, use')) {
          return null;
        }
        return images[0];
      };
      // The zoom view for a picture: the whole chapter when it is a standalone SVG, an inline
      // drawing, or an image. Pictures inside links belong to the link. Returns whether it opened.
      const zoomMode = () => (layout.imageZoom === 'tap' || layout.imageZoom === 'off') ? layout.imageZoom : 'longPress';
      function openZoom(origin, longPress) {
        if (!origin || !origin.closest || origin.closest('a')) { return false; }
        if (isSVGRoot()) {
          const url = String(document.URL);
          post({ type: 'image', token, src: url, catalogSrc: url, occurrence: 0, longPress });
          return true;
        }
        let element = origin.closest('img, image');
        if (!element) {
          const inline = origin.closest('svg');
          if (inline) {
            const wrapped = wrappedRasterImage(inline);
            if (wrapped) {
              element = wrapped;
            } else {
              const markup = serializeSVG(inline);
              if (markup) { post({ type: 'svg', token, markup, longPress }); }
              return !!markup;
            }
          }
        }
        if (!element) { return false; }
        const catalogSrc = catalogImageSource(element);
        const source = imageSource(element) || catalogSrc;
        if (!source) { return false; }
        const matchSrc = catalogSrc || source;
        post({
          type: 'image', token, src: source, catalogSrc: matchSrc,
          occurrence: imageOccurrence(element, matchSrc), longPress
        });
        return true;
      }
      const isPicture = (origin) => isSVGRoot() || (!!origin && !!origin.closest && !!origin.closest('img, image, svg')
        && !origin.closest('a'));

      // Long-press zoom: one finger held still on a picture for 450 ms opens it; the touch then
      // neither turns the page nor toggles the controls, and its click is swallowed.
      let longPressTimer = 0;
      const cancelLongPress = () => {
        if (longPressTimer) { clearTimeout(longPressTimer); longPressTimer = 0; }
      };
      // A handled touch swallows the one click WebKit may still send for it. That click can land on
      // another node (an SVG child, say), so it is matched by request and point, not by target.
      const CLICK_SLOP = 12;
      let suppressedClick = null;
      const suppressClick = (x, y) => { suppressedClick = { token, x, y, until: Date.now() + 600 }; };
      const takeSuppressedClick = (event) => {
        const pending = suppressedClick;
        suppressedClick = null;
        return !!pending && pending.token === token && Date.now() < pending.until &&
          Math.abs(event.clientX - pending.x) <= CLICK_SLOP && Math.abs(event.clientY - pending.y) <= CLICK_SLOP;
      };

      // Taps and horizontal swipes turn pages; the middle of the page toggles the reader controls.
      // Links, form controls, and text selection keep their own behavior. Pictures open in the
      // zoom view as the reader chose: on a long press (default), on a tap anywhere, or never.
      let touch = null;
      const elementOf = (node) => node?.nodeType === 1 ? node : node?.parentElement || null;
      const interactiveTarget = (node) =>
        elementOf(node)?.closest('a, button, input, textarea, select, label, summary, video, audio, [contenteditable]');
      const primaryClick = (event) => event.isTrusted && event.button === 0 &&
        !event.metaKey && !event.ctrlKey && !event.altKey && !event.shiftKey;
      // What a tap at a release or click point means: the node there, or the event's own target where
      // the point hits nothing. Either one being a link or control leaves the tap to it.
      function tapHit(x, y, fallback) {
        const target = elementOf(fallback);
        const hit = elementOf(document.elementFromPoint(x, y));
        return { element: hit || target, interactive: !!(interactiveTarget(hit) || interactiveTarget(target)) };
      }
      const tapContent = (hit, x, y) => annotationAt(x, y) ||
        (zoomMode() === 'tap' && isPicture(hit.element) && openZoom(hit.element, false));

      const hasToken = (value, token) => (value || '').toLowerCase().split(/[ \t\n\f\r]+/).includes(token);
      const hasEPUBType = (element, token) => hasToken(element.getAttribute('epub:type'), token) ||
        hasToken(element.getAttributeNS(OPS, 'type'), token);
      const hasRole = (element, token) => hasToken(element.getAttribute('role'), token);
      const linkClasses = (element) => (element.getAttribute('class') || '').toLowerCase();
      const isBacklink = (element) => hasEPUBType(element, 'backlink') || hasRole(element, 'doc-backlink') ||
        linkClasses(element).includes('backlink');
      const cleanFootnoteLine = (text) => text.replace(/[↩↑][\uFE0E\uFE0F]?/gu, '')
        .replace(/(^|\s)\^+(?=\s|$)/gu, '$1').trim().replace(/\s+/gu, ' ');
      const noteContainers = 'p, li, aside, dd';
      const fallbackNoteContainers = 'div, section';
      const noteDefinitions = `a, ${noteContainers}, ${fallbackNoteContainers}`.split(', ')
        .flatMap(name => [`${name}[id]`, `${name}[name]`]).concat('span[id]').join(', ');
      // The same tokens as ArchiveKit's EPUBFootnoteExtractor, which reads notes in other files.
      const noteTypes = ['footnote', 'footnotes', 'endnote', 'endnotes', 'rearnote', 'rearnotes'];
      const noteRoles = ['doc-footnote', 'doc-endnote', 'doc-rearnote'];
      const noteClasses = ['footnote', 'footnotes', 'endnote', 'endnotes'];
      const hasNoteSemantics = (element) => noteTypes.some(type => hasEPUBType(element, type)) ||
        noteRoles.some(role => hasRole(element, role)) ||
        noteClasses.some(name => hasToken(element.getAttribute('class'), name));

      // Destination evidence for a reference whose ID alone does not say it is a note.
      function hasNoteContext(target, container) {
        for (let node = target; node; node = node.parentElement) {
          if (hasNoteSemantics(node)) { return true; }
        }
        return [container, ...container.querySelectorAll('a[href]')].some(link =>
          link.localName?.toLowerCase() === 'a' && isBacklink(link) &&
          /[^ \t\n\f\r]/.test(link.getAttribute('href') || ''));
      }

      // An <a>, or a <span> found by its id, only marks where its note starts: the note is the nearest
      // p/li/aside/dd, else div/section, unless that also holds another definition.
      function footnoteContainer(target, fragment) {
        const name = target.localName?.toLowerCase();
        if (name !== 'a' && !(name === 'span' && target.getAttribute('id') === fragment)) { return target; }
        const parent = target.parentElement;
        const container = parent?.closest(noteContainers) || parent?.closest(fallbackNoteContainers);
        if (!container) { return target; }
        for (const candidate of container.querySelectorAll(noteDefinitions)) {
          if (!candidate.contains(target) && !target.contains(candidate)) { return target; }
        }
        return container;
      }

      function footnoteText(target) {
        const root = target.cloneNode(true);
        const paragraphs = [];
        let parts = [];
        const finishParagraph = () => {
          const line = cleanFootnoteLine(parts.join(''));
          if (line) { paragraphs.push(line); }
          parts = [];
        };
        for (let node = root; node;) {
          const name = node.localName?.toLowerCase();
          const ignored = name === 'script' || name === 'style' || (name === 'a' && isBacklink(node));
          if (!ignored) {
            if (node.nodeType === 3 || node.nodeType === 4) { parts.push(node.nodeValue); }
            if (BLOCKS.has(name) || name === 'br') { finishParagraph(); }
            if (node.firstChild) { node = node.firstChild; continue; }
          }
          while (node !== root && !node.nextSibling) {
            node = node.parentNode;
            if (BLOCKS.has(node.localName?.toLowerCase())) { finishParagraph(); }
          }
          node = node === root ? null : node.nextSibling;
        }
        finishParagraph();
        return paragraphs.join('\n\n');
      }

      function footnoteLink(link) {
        const href = link.getAttribute('href')?.trim() || '';
        const hash = href.indexOf('#');
        if (hash < 0 || hash === href.length - 1 || /^[a-z][a-z\d+.-]*:|^\/\/|[\\\u0000-\u001f\u007f]/i.test(href) ||
            isBacklink(link)) { return null; }
        for (let ancestor = link.parentElement; ancestor; ancestor = ancestor.parentElement) {
          if (hasRole(ancestor, 'doc-toc') ||
              (ancestor.localName?.toLowerCase() === 'nav' && hasEPUBType(ancestor, 'toc'))) { return null; }
        }
        let fragment;
        let destination;
        const current = new URL(document.URL);
        try {
          fragment = decodeURIComponent(href.slice(hash + 1));
          destination = new URL(href, current);
        } catch { return null; }
        if (destination.protocol !== current.protocol || destination.host !== current.host) { return null; }
        const marked = hasEPUBType(link, 'noteref') || hasRole(link, 'doc-noteref') ||
          /noteref|footnote|endnote|fnref/.test(linkClasses(link));
        const superscript = hash === 0 && (link.closest('sup') || link.querySelector('sup'));
        if (!marked && !superscript && !/^(?:fn|footnote|note|endnote|nt|n)[-_]?[0-9]+$/i.test(fragment)) { return null; }
        // Books also number ordinary sections `n1`, superscripted or not.
        const requiresFootnoteContext = !marked && /^n[-_]?[0-9]+$/i.test(fragment);
        const label = cleanFootnoteLine(link.textContent);
        const sameFile = destination.pathname === current.pathname;
        if (!sameFile) {
          return { href, label, bodyText: '', isTruncated: false, needsCrossChapterLookup: true, requiresFootnoteContext };
        }
        const target = document.getElementById(fragment) || document.getElementsByName(fragment)[0];
        if (!target) { return null; }
        const container = footnoteContainer(target, fragment);
        if (requiresFootnoteContext && !hasNoteContext(target, container)) { return null; }
        const text = footnoteText(container);
        if (!text) { return null; }
        let bodyText = '';
        let count = 0;
        for (const { segment } of new Intl.Segmenter().segment(text)) {
          if (count === 1800) { break; }
          bodyText += segment;
          count += 1;
        }
        return { href, label, bodyText, isTruncated: bodyText.length < text.length, needsCrossChapterLookup: false };
      }

      function openFootnote(event) {
        if (layout.footnotePopupEnabled === false || event.defaultPrevented || !primaryClick(event)) { return false; }
        const handlers = window.webkit?.messageHandlers;
        if (!handlers?.footnoteActivated && !handlers?.linkActivated) { return false; }
        const link = elementOf(event.target)?.closest('a[href]');
        if (!link || hasSelection()) { return false; }
        const payload = footnoteLink(link);
        if (!payload) { return false; }
        for (const [handler, message] of [
          [handlers.footnoteActivated, { ...payload, token }],
          [handlers.linkActivated, { href: payload.href }]
        ]) {
          if (!handler) { continue; }
          try { handler.postMessage(message); return true; } catch {}
        }
        return false;
      }

      document.addEventListener('touchstart', (event) => {
        cancelLongPress();
        // New input: a click a finished long press may have left behind is no longer pending.
        suppressedClick = null;
        if (event.touches.length !== 1) { touch = null; return; }
        const point = event.touches[0];
        touch = {
          x: point.clientX, y: point.clientY, time: Date.now(), moved: false, target: event.target,
          // A tap that stops a fling only stops it.
          stopsScroll: !layout.paged && Date.now() < flingUntil
        };
        const origin = elementOf(event.target);
        if (zoomMode() === 'longPress' && isPicture(origin)) {
          const held = touch;
          longPressTimer = setTimeout(() => {
            longPressTimer = 0;
            // The setting may have changed while the finger was down.
            if (touch !== held || held.moved || hasSelection() || zoomMode() !== 'longPress') { return; }
            if (openZoom(origin, true)) { held.zoomed = true; }
          }, 450);
        }
      }, { capture: true, passive: true });
      document.addEventListener('touchmove', (event) => {
        if (!touch) { return; }
        if (event.touches.length !== 1) { cancelLongPress(); touch = null; return; }
        const point = event.touches[0];
        const dx = Math.abs(point.clientX - touch.x);
        const dy = Math.abs(point.clientY - touch.y);
        // A hold ends once the finger has travelled 10 px in any direction.
        if (dx * dx + dy * dy >= 100) { cancelLongPress(); }
        if (dx >= 12 || dy >= 12) { touch.moved = true; }
        if ((verticalWriting() ? dx : dy) >= 12) { touch.movedAlongFlow = true; }
        if (!touch.inlinePan && isPaged() && verticalWriting() && inlineScrollLimit() &&
            dy >= 12 && dy > dx * 1.4 && !touch.zoomed && !hasSelection() && !interactiveTarget(touch.target)) {
          touch.inlinePan = true;
          touch.inlineStart = scroller().scrollTop;
        }
        if (touch.inlinePan) {
          if (event.cancelable) { event.preventDefault(); }
          panInline(touch.inlineStart + touch.y - point.clientY);
        }
      }, { capture: true, passive: false });
      document.addEventListener('touchcancel', () => { cancelLongPress(); touch = null; }, { capture: true, passive: true });
      // The page's own callout and menu never appear over a picture the reader holds.
      document.addEventListener('contextmenu', (event) => {
        const origin = event.target;
        if (isPicture(origin && origin.nodeType === 1 ? origin : null)) { event.preventDefault(); }
      }, true);
      document.addEventListener('touchend', (event) => {
        cancelLongPress();
        const start = touch;
        touch = null;
        if (!start) { return; }
        if (start.inlinePan) {
          if (event.cancelable) { event.preventDefault(); }
          return;
        }
        const point = event.changedTouches[0] || { clientX: start.x, clientY: start.y };
        const consume = () => {
          if (event.cancelable) { event.preventDefault(); }
          suppressClick(point.clientX, point.clientY);
        };
        if (start.zoomed) { consume(); return; }
        if (event.touches.length > 0 || event.changedTouches.length !== 1) { return; }
        const dx = point.clientX - start.x;
        const dy = point.clientY - start.y;
        const elapsed = Date.now() - start.time;
        // A drag that scrolled the text may keep it moving after the finger lifts.
        if (!layout.paged && start.moved && start.scrolled) { flingUntil = Date.now() + 150; }
        if (interactiveTarget(start.target) || hasSelection()) { return; }
        if (layout.paged && Math.abs(dx) >= 40 && Math.abs(dx) > Math.abs(dy) * 1.4 && elapsed < 800) {
          if (event.cancelable) { event.preventDefault(); }
          turn((dx < 0) !== !!layout.pageRTL ? 1 : -1);
          return;
        }
        if (start.moved || Math.abs(dx) >= 12 || Math.abs(dy) >= 12 || elapsed >= 450) { return; }
        const hit = tapHit(point.clientX, point.clientY, start.target);
        if (hit.interactive) { return; }
        if (start.stopsScroll || tapContent(hit, point.clientX, point.clientY)) { consume(); return; }
        const zone = zoneAt(point.clientX, point.clientY);
        consume();
        if (zone === 0) { post({ type: 'toggleChrome', token }); } else { turn(zone); }
      }, { capture: true, passive: false });

      document.addEventListener('click', (event) => {
        if (takeSuppressedClick(event) || openFootnote(event)) {
          event.preventDefault();
          event.stopPropagation();
          return;
        }
        if (!primaryClick(event)) { return; }
        const hit = tapHit(event.clientX, event.clientY, event.target);
        if (hit.interactive || hasSelection() || !tapContent(hit, event.clientX, event.clientY)) { return; }
        event.preventDefault();
        event.stopPropagation();
      }, true);

      window.__tvColors = (nextColors) => {
        colors = nextColors || null;
        writeStyle();
      };
      window.__tvApply = (css, family, nextLayout, nextColors) => {
        if (nextColors) { colors = nextColors; }
        flushCurl();
        clearSlideTransform();
        // A hold that began under another zoom setting never opens.
        cancelLongPress();
        const anchor = canKeepViewport() ? (savedAnchor || viewportAnchor()) : null;
        const sameFlow = !!nextLayout && !!nextLayout.paged === !!layout.paged &&
          !!nextLayout.verticalWriting === !!layout.verticalWriting;
        if (!sameFlow) { stopAutoRun(); }
        // The position the reader moved to, measured in the outgoing layout before it changes.
        if (interacted) { lastProgress = measured(); }
        if (relayoutFrame) { cancelAnimationFrame(relayoutFrame); relayoutFrame = 0; }
        preserveViewport = false;
        if (timer) { clearTimeout(timer); timer = 0; }
        restoreRootFlow();
        if (nextLayout) { layout = nextLayout; }
        fixedContentDirty = true;
        baseCSS = css;
        cfg.family = family || null;
        applyReaderFont(family);
        layoutPages();
        restoreAfterLayout(anchor, sameFlow);
        checkFullVisibility();
      };
      // Continuous vertical-rl chapters scroll themselves along negative X: the app sends only run
      // changes, never frames. A run belongs to the request it started in and ends once, after the
      // chapter's settled end is on screen; a halted run restarts without the elapsed gap.
      const AUTO_SCROLL_FRAME_MS = 50;
      let autoRun = null;
      let cancelFlowSettle = null;
      function stopFlowSettle() {
        const cancel = cancelFlowSettle;
        cancelFlowSettle = null;
        cancel?.();
      }
      function stopAutoRun() {
        if (autoRun?.frame) { cancelAnimationFrame(autoRun.frame); }
        autoRun = null;
        stopFlowSettle();
      }
      function autoScrollFrame(run, time) {
        if (autoRun !== run) { return; }
        run.frame = 0;
        if (run.token !== token || isPaged() || !verticalWriting() || !document.body) { stopAutoRun(); return; }
        const elapsed = run.last === null ? 0 : Math.min(Math.max(0, time - run.last), AUTO_SCROLL_FRAME_MS);
        run.last = time;
        const max = maxScroll();
        const offset = scrollDistance(max);
        if (run.position === null || Math.abs(run.position - offset) >= 1) { run.position = offset; }
        run.position = Math.min(max, run.position + elapsed / 1000 * run.speed);
        if (max - run.position > 0.5) {
          moveAlongFlow(run.position, false);
        } else {
          run.position = max;
          if (offset !== max) { moveAlongFlow(max, false); }
          if (max - scrollDistance(max) <= 0.5 && layoutShowsEnd(false)) {
            autoRun = null;
            if (timer) { clearTimeout(timer); timer = 0; }
            report(false);
            post({ type: 'autoScrollEnd', token, run: run.id });
            return;
          }
        }
        run.frame = requestAnimationFrame((next) => autoScrollFrame(run, next));
      }
      window.__tvSetAutoScroll = (active, displayToken, run) => {
        if (displayToken !== token) { return; }
        window.__tvAutoScroll = !!active;
        if (!active || !run) { stopAutoRun(); return; }
        const speed = Math.max(0, Number(run.speed) || 0);
        if (autoRun && autoRun.id === run.id) { autoRun.speed = speed; return; }
        stopAutoRun();
        const started = { id: run.id, token, speed, last: null, position: null, frame: 0 };
        autoRun = started;
        started.frame = requestAnimationFrame((time) => autoScrollFrame(started, time));
      };
      // The scrolling chapter's extent once its document, fonts, visible images and relayouts have
      // settled; null once another request or paged layout replaces it.
      window.__tvFlowSettled = (displayToken) => new Promise((resolve) => {
        stopFlowSettle();
        let frame = 0;
        let done = false;
        const finish = (value) => {
          if (done) { return; }
          done = true;
          if (frame) { cancelAnimationFrame(frame); frame = 0; }
          if (cancelFlowSettle === cancel) { cancelFlowSettle = null; }
          resolve(value);
        };
        const cancel = () => finish(null);
        cancelFlowSettle = cancel;
        const check = () => {
          frame = 0;
          if (done) { return; }
          if (displayToken !== token || layout.paged) { finish(null); return; }
          if (layoutShowsEnd(false)) { finish(pageReport()); return; }
          frame = requestAnimationFrame(check);
        };
        check();
      });
      window.__tvTurn = (step) => { turn(step < 0 ? -1 : 1); };
      window.__tvSpeechDidStart = () => { speechInput = inputSerial; };
      window.__tvCanFollowSpeech = (displayToken) => displayToken === token && !manualMovePending && !manualMoveSettling;
      window.__tvAcknowledgeManualMove = (displayToken, moveToken) => {
        if (displayToken === token && (moveToken == null || moveToken === manualMoveToken)) {
          // A snapshot may have finished installing while the manual signal was in flight.
          window.__tvSpeech?.clear();
          manualMovePending = false;
        }
      };
      window.__tvRectAhead = (rect) => verticalWriting() ? rect.right <= 0
        : (isPaged() ? rect.left >= pageWidth() : rect.top >= window.innerHeight);
      function flushSpeechReveal() {
        const pending = pendingSpeechReveal;
        pendingSpeechReveal = null;
        if (!pending || pending.displayToken !== token || pending.snapshot !== window.__tvSpeech ||
            manualMovePending || !pending.range.startContainer.isConnected || !pending.range.endContainer.isConnected) { return false; }
        const rects = Array.from(pending.range.getClientRects()).filter(rect => rect.width > 0 && rect.height > 0);
        if (!rects.length || rects.some(rect => rect.bottom > 1 && rect.right > 1 &&
            rect.top < window.innerHeight - 1 && rect.left < pageWidth() - 1)) { return false; }
        userUntil = 0;
        reveal(rects[0]);
        interacted = true;
        rememberAnchor(viewportAnchor());
        return true;
      }
      window.__tvRevealSpeech = (range, displayToken, snapshot) => {
        if (displayToken !== token || snapshot !== window.__tvSpeech || manualMovePending) { return; }
        // Retain only the newest range; a viewport rect would be stale after layout.
        pendingSpeechReveal = {range, displayToken, snapshot};
        if (!relayoutFrame && flushSpeechReveal()) { scheduleReport(); }
      };
      window.__tvSetPageKeys = (displayToken, availability) => {
        if (displayToken === token) { pageKeys = availability; }
      };
      window.__tvGo = (next, nextToken, availability) => {
        // A pending curl move belongs to the shown request; a report still pending from it must
        // not speak for this one.
        flushCurl();
        if (timer) { clearTimeout(timer); timer = 0; }
        clearSlideTransform();
        pendingSpeechReveal = null;
        // A scripted jump ends the gesture in progress and is no fling: the next tap counts.
        flingUntil = 0;
        cancelLongPress();
        touch = null;
        stopAutoRun();
        token = nextToken;
        window.getSelection()?.removeAllRanges();
        searchSelection = null;
        pageKeys = availability;
        target = next || {};
        interacted = false;
        userUntil = 0;
        manualMovePending = false;
        cancelManualMoveSettle();
        manualScrolling = false;
        fullyVisibleToken = null;
        chapterTurnPosted = false;
        savedAnchor = null;
        lastProgress = typeof target.progress === 'number' ? target.progress : 0;
        settle(true);
        return true;
      };
      // The current position for the app when the reader leaves; null when nothing was scrolled
      // since the last confirmed report.
      window.__tvSample = () => {
        flushCurl();
        if (timer) { clearTimeout(timer); timer = 0; }
        if (!interacted) { return null; }
        lastProgress = measured();
        return { token, progress: lastProgress, text: visibleText(savedAnchor || viewportAnchor()) };
      };

      applyStyle(cfg.css);
    })();
    """#
}

import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

const source = readFileSync(new URL('../App/EPUB/EPUBBridgeScript.swift', import.meta.url), 'utf8');
const template = source.match(/private static let template = #"""\n([\s\S]*?)\n +"""#/);
assert.ok(template, 'Swift bridge template not found');

const OPS = 'http://www.idpf.org/2007/ops';
const XHTML = 'http://www.w3.org/1999/xhtml';
const SVG = 'http://www.w3.org/2000/svg';
const url = 'tv-epub://book/OEBPS/chapter.xhtml?c=1&g=7';

// Like CSSOM for an inline `background` shorthand written with var(): its longhands read empty, and
// setting or removing one of them drops the shorthand.
class Style {
  #values = new Map();
  #background = null;
  getPropertyValue(name) { return (name === 'background' ? this.#background : this.#values.get(name))?.[0] ?? ''; }
  getPropertyPriority(name) { return (name === 'background' ? this.#background : this.#values.get(name))?.[1] ?? ''; }
  setProperty(name, value, priority = '') {
    if (name === 'background') { this.#background = [String(value), priority]; return; }
    if (name.startsWith('background-')) { this.#background = null; }
    this.#values.set(name, [String(value), priority]);
  }
  removeProperty(name) {
    if (name === 'background' || name.startsWith('background-')) { this.#background = null; }
    this.#values.delete(name);
  }
}

class Node {
  constructor(localName, attributes, children = []) {
    this.localName = localName;
    this.nodeType = localName ? 1 : 3;
    this.attributes = localName ? { ...attributes } : {};
    this.nodeValue = localName ? null : attributes;
    this.namespaceURI = localName ? XHTML : null;
    this.style = new Style();
    this.childNodes = [];
    for (const child of children) { this.appendChild(typeof child === 'string' ? new Node(null, child) : child); }
    if (localName === 'svg') {
      for (const node of [this, ...this.descendants()]) { if (node.nodeType === 1) { node.namespaceURI = SVG; } }
    }
  }
  get parentElement() { return this.parentNode ?? null; }
  get firstChild() { return this.childNodes[0] ?? null; }
  get lastElementChild() { return this.childNodes.filter(child => child.nodeType === 1).at(-1) ?? null; }
  get nextSibling() {
    const siblings = this.parentNode?.childNodes;
    return siblings?.[siblings.indexOf(this) + 1] ?? null;
  }
  get textContent() { return this.nodeValue ?? this.childNodes.map(child => child.textContent).join(''); }
  set textContent(value) {
    this.childNodes = [];
    this.appendChild(new Node(null, String(value)));
  }
  getAttribute(name) { return this.attributes[name] ?? null; }
  getAttributeNS(namespace, name) { return this.getAttribute(`{${namespace}}${name}`); }
  hasAttribute(name) { return this.getAttribute(name) !== null; }
  setAttribute(name, value) { this.attributes[name] = String(value); }
  setAttributeNS(namespace, name, value) { this.attributes[`{${namespace}}${name.split(':').at(-1)}`] = String(value); }
  removeAttribute(name) { delete this.attributes[name]; }
  appendChild(child) { return this.insertBefore(child, null); }
  insertBefore(child, reference) {
    child.remove();
    const index = reference ? this.childNodes.indexOf(reference) : -1;
    this.childNodes.splice(index < 0 ? this.childNodes.length : index, 0, child);
    child.parentNode = this;
    return child;
  }
  remove() {
    const siblings = this.parentNode?.childNodes;
    if (siblings) { siblings.splice(siblings.indexOf(this), 1); }
    this.parentNode = undefined;
  }
  getClientRects() { return this.rects ?? []; }
  getBoundingClientRect() { return this.rects?.[0] ?? { left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0 }; }
  cloneNode(deep) {
    return new Node(this.localName, this.nodeValue ?? this.attributes, deep ? this.childNodes.map(n => n.cloneNode(true)) : []);
  }
  matches(selectors) {
    if (this.nodeType !== 1) { return false; }
    return selectors.split(',').some(selector => {
      const parsed = selector.trim().match(/^([a-z*]*)(?:\[([a-z:-]+)(?:="([^"]*)")?(?: i)?\])?$/i);
      if (!parsed) { return false; }
      const [, tag, attribute, value] = parsed;
      const attributeValue = attribute ? this.getAttribute(attribute) : null;
      return (!tag || tag === '*' || this.localName === tag) &&
        (!attribute || (value === undefined ? attributeValue !== null : attributeValue === value));
    });
  }
  closest(selectors) {
    for (let node = this; node; node = node.parentElement) {
      if (node.matches(selectors)) { return node; }
    }
    return null;
  }
  * descendants() {
    for (const child of this.childNodes) {
      yield child;
      yield* child.descendants();
    }
  }
  querySelector(selector) {
    for (const child of this.descendants()) {
      if (child.matches(selector)) { return child; }
    }
    return null;
  }
  querySelectorAll(selector) {
    return [...this.descendants()].filter(node => node.matches(selector));
  }
  contains(node) {
    return this === node || [...this.descendants()].includes(node);
  }
}

const el = (name, attributes, ...children) => new Node(name, attributes, children);
const link = (href, attributes = {}, ...label) => el('a', { href, ...attributes }, ...(label.length ? label : ['[3]']));

// Runs the shipped bridge against a small DOM with a fake clock, timers, animation frames and a
// scrolling element that clamps like WebKit (vertical-rl scrolls from 0 into negative X).
function bridge(content, {
  handlers = ['footnoteActivated'], layout = {}, brokenHandler, hit = () => null, scroll = {},
  viewport = { width: 100, height: 100 }, svgRoot = false
} = {}) {
  const messages = [];
  const listeners = { window: new Map(), document: new Map() };
  const listen = (scope) => (type, handle) => {
    if (!scope.has(type)) { scope.set(type, []); }
    scope.get(type).push(handle);
  };
  const clock = { now: 0 };
  const timers = new Map();
  const frames = new Map();
  let serial = 0;
  let selected = false;
  const rects = new Map();
  const head = el('head', {});
  const body = svgRoot ? null : el('body', {}, content);
  const html = svgRoot ? content : el('html', {}, head, body);
  const root = { scrollLeft: 0, scrollTop: 0, scrollWidth: viewport.width, scrollHeight: viewport.height, ...scroll };
  if (body) { Object.defineProperty(body, 'scrollWidth', { get: () => root.scrollWidth }); }
  const all = () => [html, ...html.descendants()].filter(node => node.nodeType === 1);
  const dispatch = (type, fields, scopes = ['window', 'document']) => {
    const event = {
      cancelable: true, isTrusted: true, defaultPrevented: false, button: 0, composedPath: () => [],
      preventDefault() { this.defaultPrevented = true; }, stopPropagation() {}, ...fields
    };
    for (const scope of scopes) {
      for (const handler of listeners[scope].get(type) ?? []) { handler(event); }
    }
    return event;
  };
  const document = {
    URL: url, baseURI: url, readyState: 'complete', documentElement: html, head: svgRoot ? null : head, body,
    scrollingElement: root, firstChild: html, images: [],
    fonts: { status: 'loaded', addEventListener() {} },
    addEventListener: listen(listeners.document),
    createElementNS(namespace, name) {
      const node = el(name, {});
      node.namespaceURI = namespace;
      return node;
    },
    createRange: () => ({
      setStart(node) { this.node = node; },
      setEnd() {},
      getClientRects() { return rects.get(this.node) ?? []; }
    }),
    elementFromPoint: (x, y) => hit(x, y),
    getElementById: id => all().find(node => node.getAttribute('id') === id) ?? null,
    getElementsByName: name => all().filter(node => node.getAttribute('name') === name),
    getElementsByTagName: name => all().filter(node => node.localName === name),
    querySelectorAll: selector => all().filter(node => node.matches(selector))
  };
  const window = {
    innerWidth: viewport.width, innerHeight: viewport.height,
    addEventListener: listen(listeners.window),
    getSelection: () => ({
      isCollapsed: !selected, rangeCount: 0, toString: () => selected ? 'selected' : '',
      removeAllRanges() { selected = false; }
    }),
    scrollTo({ left, top }) {
      const before = [root.scrollLeft, root.scrollTop];
      const maxX = Math.max(0, root.scrollWidth - window.innerWidth);
      const x = Number(left);
      root.scrollLeft = (layout.verticalWriting ? Math.min(0, Math.max(-maxX, x)) : Math.min(maxX, Math.max(0, x))) + 0;
      root.scrollTop = Math.min(Math.max(0, root.scrollHeight - window.innerHeight), Math.max(0, Number(top))) + 0;
      if (root.scrollLeft !== before[0] || root.scrollTop !== before[1]) { dispatch('scroll', {}, ['window']); }
    },
    webkit: {
      messageHandlers: Object.fromEntries(['tvReader', ...handlers].map(name => [
        name, { postMessage: payload => {
          if (name === brokenHandler) { throw new Error('Handler unavailable'); }
          messages.push({ name, payload });
        } }
      ]))
    }
  };
  const computed = {
    direction: 'ltr', writingMode: layout.verticalWriting ? 'vertical-rl' : 'horizontal-tb', display: 'block',
    lineHeight: '20px', position: 'static', transform: 'none'
  };
  const config = { token: 7, css: '', layout: { imageZoom: 'off', ...layout }, pageKeys: { previous: true, next: true } };
  new Function(
    'window', 'document', 'Date', 'setTimeout', 'clearTimeout', 'requestAnimationFrame', 'cancelAnimationFrame',
    'getComputedStyle', 'XMLSerializer', 'NodeFilter', 'Range',
    template[1].replace('__TV_CONFIG__', JSON.stringify(config))
  )(
    window, document, { now: () => clock.now },
    (callback, delay = 0) => { timers.set(++serial, { at: clock.now + delay, callback }); return serial; },
    id => timers.delete(id),
    callback => { frames.set(++serial, callback); return serial; },
    id => frames.delete(id),
    () => computed,
    class { serializeToString(node) { return `<${node.localName}/>`; } },
    { SHOW_TEXT: 4, SHOW_CDATA_SECTION: 8 }, { START_TO_START: 0, END_TO_END: 2 }
  );
  const touches = (x, y) => [{ clientX: x, clientY: y }];
  const reader = {
    messages, html, head, body, root, rects, clock, window, document,
    get types() { return messages.filter(m => m.name === 'tvReader').map(m => m.payload.type); },
    get pendingFrameCount() { return frames.size; },
    click: (target, fields) => dispatch('click', { target, ...fields }, ['document']),
    press: (target, x, y) => dispatch('touchstart', { target, touches: touches(x, y) }),
    move: (target, x, y) => dispatch('touchmove', { target, touches: touches(x, y) }),
    release: (target, x, y) => dispatch('touchend', { target, touches: [], changedTouches: touches(x, y) }),
    tap: (x, y, target = content) => {
      reader.press(target, x, y);
      return reader.release(target, x, y);
    },
    key: (key) => dispatch('keydown', { key, target: body }),
    load: () => {
      dispatch('DOMContentLoaded', {}, ['document']);
      dispatch('load', {}, ['window']);
    },
    resourceLoaded: (target) => dispatch('load', { target }, ['document']),
    scrolled: () => dispatch('scroll', {}, ['window']),
    select: (value) => { selected = value; },
    frame(ms = 16) {
      clock.now += ms;
      const due = [...frames.values()];
      frames.clear();
      for (const callback of due) { callback(clock.now); }
    },
    frames(count, ms = 50) {
      for (let i = 0; i < count; i += 1) { reader.frame(ms); }
    },
    advance(ms) {
      const end = clock.now + ms;
      for (;;) {
        const next = [...timers.entries()].filter(([, timer]) => timer.at <= end)
          .sort(([a, x], [b, y]) => x.at - y.at || a - b)[0];
        if (!next) { break; }
        timers.delete(next[0]);
        clock.now = Math.max(clock.now, next[1].at);
        next[1].callback();
      }
      clock.now = end;
    }
  };
  return reader;
}

const preview = (href, bodyText, options = {}) => ({
  name: 'footnoteActivated',
  payload: { href, label: '[3]', bodyText, isTruncated: false, needsCrossChapterLookup: false, token: 7, ...options }
});

test('EPUB noteref displays a clean aside without mutating the visible document', () => {
  const ref = link('#chapter-note', { 'epub:type': 'biblioref noteref' }, ' \n[3]\t');
  const returnLink = link('#ref', { role: 'doc-backlink' }, 'Return');
  const opsReturn = link('#ref', { 'epub:type': 'other backlink' }, 'Back');
  const note = el('aside', { id: 'chapter-note' },
    el('p', {}, '한국어 ', el('em', {}, '日本語'), '\u00a0👋🏽 ', returnLink, opsReturn, ' ↩ ↑ ^'),
    el('script', {}, 'hidden'), el('style', {}, 'hidden'), el('p', {}, '<img src=x onerror=alert(1)> & text'));
  const reader = bridge(el('main', {}, ref, note));
  assert.equal(reader.click(ref.firstChild).defaultPrevented, true);
  assert.deepEqual(reader.messages, [preview('#chapter-note', '한국어 日本語 👋🏽\n\n<img src=x onerror=alert(1)> & text')]);
  assert.match(note.textContent, /ReturnBack/);
});

test('doc-noteref resolves exactly the referenced list item', () => {
  const ref = link('#%E6%B3%A8', { role: 'link doc-noteref' });
  const notes = el('ol', {}, el('li', {}, 'Other text'), el('li', { id: '注' }, 'This note.'));
  const reader = bridge(el('main', {}, ref, notes));
  assert.equal(reader.click(ref).defaultPrevented, true);
  assert.deepEqual(reader.messages, [preview('#%E6%B3%A8', 'This note.')]);
});

test('a superscript wrapper or child resolves a named empty anchor to its paragraph', () => {
  for (const wrapsLink of [true, false]) {
    const namedAnchor = el('a', { name: 'legacy' });
    const superscript = wrapsLink ? el('sup', {}, link('#legacy')) : link('#legacy', {}, el('sup', {}, '[3]'));
    const note = el('p', {}, '3. ', namedAnchor, 'Explanation.');
    const reader = bridge(el('main', {}, superscript, note));
    assert.equal(reader.click(superscript.firstChild).defaultPrevented, true);
    assert.deepEqual(reader.messages, [preview('#legacy', '3. Explanation.')]);
  }
});

test('namespaced noteref is recognized even when the source uses a different prefix', () => {
  const ref = link('#target', { [`{${OPS}}type`]: 'noteref' });
  const reader = bridge(el('main', {}, ref, el('p', { id: 'target' }, 'Namespaced note.')));
  assert.equal(reader.click(ref).defaultPrevented, true);
  assert.deepEqual(reader.messages, [preview('#target', 'Namespaced note.')]);
});

test('labeled anchors include the note body without swallowing sibling definitions', () => {
  const ref = link('#fn3');
  const anchor = () => link('#ref', { id: 'fn3' }, '3');
  const other = () => link('#other', { id: 'fn4' }, '4');
  for (const [notes, expected] of [
    [el('section', {}, el('p', {}, anchor(), ' Note body.'), el('p', {}, other(), ' Another note.')), '3 Note body.'],
    [el('section', {}, el('div', {}, anchor(), ' Standalone note.')), '3 Standalone note.'],
    [el('section', {}, anchor(), ' First note.', el('br', {}), other(), ' Another note.'), '3']
  ]) {
    const reader = bridge(el('main', {}, ref, notes));
    assert.equal(reader.click(ref).defaultPrevented, true);
    assert.deepEqual(reader.messages, [preview('#fn3', expected)]);
  }
});

test('same-file paths and conventional fragment IDs work, and a note is capped without splitting emoji', () => {
  const ref = link('chapter.xhtml#fn_23');
  const text = '字'.repeat(1799) + '👨‍👩‍👧‍👦';
  const reader = bridge(el('main', {}, ref, el('p', { id: 'fn_23' }, text + '끝')));
  assert.equal(reader.click(ref).defaultPrevented, true);
  assert.deepEqual(reader.messages, [preview('chapter.xhtml#fn_23', text, { isTruncated: true })]);
});

test('cross-chapter endnotes request lookup even when the current page reuses the ID', () => {
  const ref = link('endnotes.xhtml#fn3');
  const reader = bridge(el('main', {}, ref, el('aside', { id: 'fn3' }, 'Wrong file.')));
  assert.equal(reader.click(ref).defaultPrevented, true);
  assert.deepEqual(reader.messages, [
    preview('endnotes.xhtml#fn3', '', { needsCrossChapterLookup: true, requiresFootnoteContext: false })
  ]);
});

test('backlinks, TOC entries, missing notes, and external or executable URLs keep native navigation', () => {
  const cases = [
    ref => el('nav', { 'epub:type': 'landmarks toc' }, ref),
    ref => el('div', { role: 'doc-toc' }, ref),
    () => link('#fn3', { class: 'footnote-backlink', 'epub:type': 'noteref' }),
    () => link('#fn3', { role: 'doc-backlink', class: 'fnref' }),
    () => link('#fn99'),
    () => link('#ordinary'),
    ...['http://book/fn#fn3', 'https://book/fn#fn3', 'mailto:test@example.org#fn3',
      '//elsewhere/fn#fn3', 'javascript:alert(1)#fn3', '#%FF'].map(href => () => link(href, { role: 'doc-noteref' }))
  ];
  for (const build of cases) {
    const origin = build(link('#fn3'));
    const reader = bridge(el('main', {}, origin, el('p', { id: 'fn3' }, 'Note.'), el('p', { id: 'ordinary' }, 'Section.')));
    const target = origin.localName === 'a' ? origin : origin.querySelector('a');
    assert.equal(reader.click(target).defaultPrevented, false, target.getAttribute('href'));
    assert.deepEqual(reader.messages, []);
  }
});

test('the popup preference and untrusted events do not intercept links', () => {
  const ref = link('#unusual-id', { class: 'chapter-endnote-ref' });
  const content = el('main', {}, ref, el('p', { id: 'unusual-id' }, 'Note.'));
  const enabled = bridge(content);
  assert.equal(enabled.click(ref, { isTrusted: false }).defaultPrevented, false);
  assert.equal(enabled.click(ref).defaultPrevented, true);
  assert.deepEqual(enabled.messages, [preview('#unusual-id', 'Note.')]);
  const disabled = bridge(content, { layout: { footnotePopupEnabled: false } });
  assert.equal(disabled.click(ref).defaultPrevented, false);
  assert.deepEqual(disabled.messages, []);
});

test('missing or failing footnote handler falls back without blocking native navigation', () => {
  const ref = link('#fn3');
  const content = el('main', {}, ref, el('aside', { id: 'fn3' }, 'Note.'));
  for (const options of [
    { handlers: ['linkActivated'] },
    { handlers: ['footnoteActivated', 'linkActivated'], brokenHandler: 'footnoteActivated' }
  ]) {
    const fallback = bridge(content, options);
    assert.equal(fallback.click(ref).defaultPrevented, true);
    assert.deepEqual(fallback.messages, [{ name: 'linkActivated', payload: { href: '#fn3' } }]);
  }
  for (const options of [{ handlers: [] }, { brokenHandler: 'footnoteActivated' }]) {
    const native = bridge(content, options);
    assert.equal(native.click(ref).defaultPrevented, false);
    assert.deepEqual(native.messages, []);
  }
});

test('diagonal touch zones toggle chrome in the center and reverse the page directions', () => {
  for (const [x, y, reversed, type, step] of [
    [50, 50, false, 'toggleChrome'], [50, 50, true, 'toggleChrome'],
    [15, 20, false, 'chapterTurn', -1], [80, 90, false, 'chapterTurn', 1],
    [15, 20, true, 'chapterTurn', 1], [80, 90, true, 'chapterTurn', -1],
    [25, 75, false, 'chapterTurn', 1], [25, 75, true, 'chapterTurn', -1],
    [33, 50, false, 'chapterTurn', -1]
  ]) {
    const reader = bridge(el('main', {}), { layout: { tapLayout: 'diagonal', reversed } });
    assert.equal(reader.tap(x, y).defaultPrevented, true);
    const payload = { type, token: 7, ...(step === undefined ? {} : { step, keyboard: false }) };
    assert.deepEqual(reader.messages, [{ name: 'tvReader', payload }], `tap at ${x}, ${y}, reversed=${reversed}`);
  }
});

const autoScroller = ({ scroll = {} } = {}) => {
  const reader = bridge(el('main', {}, el('p', {}, '縦書き')), {
    layout: { verticalWriting: true, pageRTL: true }, viewport: { width: 400, height: 300 },
    scroll: { scrollWidth: 1000, scrollHeight: 400, ...scroll }
  });
  reader.load();
  reader.root.scrollTop = 37;
  return reader;
};
const autoScrollEnds = (reader) => reader.messages.filter(m => m.payload.type === 'autoScrollEnd').map(m => m.payload);
const lastPosition = (reader) => reader.messages.filter(m => m.payload.type === 'position').at(-1).payload;

test('vertical auto-scroll moves along negative X, keeps Y, and ends once after reporting the end', () => {
  const reader = autoScroller();
  reader.window.__tvSetAutoScroll(true, 7, { id: 1, speed: 100 });
  reader.frame(50);
  assert.equal(reader.root.scrollLeft, 0);
  reader.frames(40);
  assert.deepEqual([reader.root.scrollLeft, reader.root.scrollTop], [-200, 37]);
  reader.frames(80);
  assert.deepEqual([reader.root.scrollLeft, reader.root.scrollTop], [-600, 37]);
  reader.frames(10);
  assert.deepEqual(autoScrollEnds(reader), [{ type: 'autoScrollEnd', token: 7, run: 1 }]);
  const types = reader.types;
  assert.equal(types.at(-1), 'autoScrollEnd');
  assert.equal(types.at(-2), 'position');
  const final = lastPosition(reader);
  assert.deepEqual([final.progress, final.flowOffset, final.flowMax], [1, 600, 600]);
});

test('auto-scroll reads logical X, so a start bounce or end overscroll never fakes progress', () => {
  const reader = autoScroller();
  reader.window.__tvSetAutoScroll(true, 7, { id: 1, speed: 100 });
  reader.frames(5);
  assert.equal(reader.root.scrollLeft, -20);
  reader.root.scrollLeft = 20;
  reader.frame(50);
  assert.equal(reader.root.scrollLeft, -5);
  assert.deepEqual(autoScrollEnds(reader), []);
  reader.root.scrollLeft = -630;
  reader.frame(50);
  assert.equal(reader.root.scrollLeft, -630);
  assert.deepEqual(autoScrollEnds(reader), [{ type: 'autoScrollEnd', token: 7, run: 1 }]);
  assert.deepEqual([lastPosition(reader).progress, lastPosition(reader).flowOffset], [1, 600]);
});

test('fonts, a visible image or a pending relayout hold the end, and a wider chapter resumes the run', () => {
  const reader = autoScroller();
  reader.document.fonts.status = 'loading';
  reader.window.__tvSetAutoScroll(true, 7, { id: 2, speed: 100 });
  reader.frames(130);
  assert.equal(reader.root.scrollLeft, -600);
  assert.deepEqual(autoScrollEnds(reader), []);
  reader.root.scrollWidth = 1400;
  reader.frames(2);
  assert.equal(reader.root.scrollLeft, -610);
  reader.document.fonts.status = 'loaded';
  const image = { localName: 'img', complete: false, getClientRects: () => [{ left: 10, right: 50, top: 10, bottom: 50 }] };
  reader.document.images = [image];
  reader.frames(100);
  assert.equal(reader.root.scrollLeft, -1000);
  assert.deepEqual(autoScrollEnds(reader), []);
  image.complete = true;
  reader.resourceLoaded(image);
  reader.frames(5);
  assert.deepEqual(autoScrollEnds(reader), []);
  reader.advance(120);
  reader.frame(50);
  assert.deepEqual(autoScrollEnds(reader), []);
  reader.frame(50);
  assert.deepEqual(autoScrollEnds(reader), [{ type: 'autoScrollEnd', token: 7, run: 2 }]);
  assert.equal(reader.root.scrollLeft, -1000);
});

test('a chapter without overflow ends its run at once without moving', () => {
  const reader = autoScroller({ scroll: { scrollWidth: 400 } });
  reader.window.__tvSetAutoScroll(true, 7, { id: 3, speed: 100 });
  reader.frame(50);
  assert.deepEqual([reader.root.scrollLeft, reader.root.scrollTop], [0, 37]);
  assert.deepEqual(autoScrollEnds(reader), [{ type: 'autoScrollEnd', token: 7, run: 3 }]);
});

test('a halted run keeps its place and resumes without the halted time; speed changes keep the run', () => {
  const reader = autoScroller();
  const run = { id: 4, speed: 100 };
  reader.window.__tvSetAutoScroll(true, 7, run);
  reader.frames(11);
  assert.equal(reader.root.scrollLeft, -50);
  reader.window.__tvSetAutoScroll(true, 7, null);
  reader.frames(20);
  assert.equal(reader.root.scrollLeft, -50);
  reader.window.__tvSetAutoScroll(true, 7, run);
  reader.frame(50);
  assert.equal(reader.root.scrollLeft, -50);
  reader.frame(50);
  assert.equal(reader.root.scrollLeft, -55);
  reader.window.__tvSetAutoScroll(true, 7, { id: 4, speed: 200 });
  reader.frame(50);
  assert.equal(reader.root.scrollLeft, -65);
  reader.frame(500);
  assert.equal(reader.root.scrollLeft, -75);
  assert.deepEqual(autoScrollEnds(reader), []);
});

test('NaN and negative auto-scroll speeds hold the current position', () => {
  for (const speed of [NaN, -100]) {
    const reader = autoScroller();
    reader.root.scrollLeft = -50;
    reader.window.__tvSetAutoScroll(true, 7, { id: 1, speed });
    reader.frames(3);
    assert.equal(reader.root.scrollLeft, -50, `speed ${speed}`);
    assert.deepEqual(autoScrollEnds(reader), []);
  }
});

test('a stale token is ignored, and a newer run, another request or paged layout cancels the run', () => {
  const reader = autoScroller();
  reader.window.__tvSetAutoScroll(true, 7, { id: 5, speed: 100 });
  reader.frames(3);
  assert.equal(reader.root.scrollLeft, -10);
  reader.window.__tvSetAutoScroll(true, 6, { id: 6, speed: 100 });
  reader.frame(50);
  assert.equal(reader.root.scrollLeft, -15);
  reader.window.__tvSetAutoScroll(true, 7, { id: 6, speed: 100 });
  reader.frame(50);
  assert.equal(reader.root.scrollLeft, -15);
  reader.frame(50);
  assert.equal(reader.root.scrollLeft, -20);
  reader.window.__tvGo({ progress: 0 }, 8, { previous: true, next: true });
  assert.equal(reader.root.scrollLeft, 0);
  reader.window.__tvSetAutoScroll(true, 8, { id: 6, speed: 100 });
  reader.frames(3);
  assert.equal(reader.root.scrollLeft, -10);
  reader.window.__tvSetAutoScroll(true, 7, { id: 9, speed: 100 });
  reader.frame(50);
  assert.equal(reader.root.scrollLeft, -15);
  reader.window.__tvApply('', null, { imageZoom: 'off', paged: true, verticalWriting: true, pageRTL: true }, null);
  const paged = reader.root.scrollLeft;
  reader.frames(20);
  assert.equal(reader.root.scrollLeft, paged);
  assert.deepEqual(autoScrollEnds(reader), []);
});

test('a stale request can neither stop nor unflag the shown request\'s run', () => {
  const reader = autoScroller();
  reader.window.__tvGo({ progress: 0 }, 8, { previous: true, next: true });
  reader.window.__tvSetAutoScroll(true, 8, { id: 1, speed: 100 });
  reader.frames(3);
  assert.equal(reader.root.scrollLeft, -10);
  reader.window.__tvSetAutoScroll(false, 7, null);
  assert.equal(reader.window.__tvAutoScroll, true);
  reader.frame(50);
  assert.equal(reader.root.scrollLeft, -15);
});

test('reports say whether the shown document flows along X, so standalone SVG keeps the Y driver', () => {
  const vertical = autoScroller();
  assert.equal(lastPosition(vertical).flowHorizontal, true);
  const svg = bridge(el('svg', {}, el('rect', {})), {
    svgRoot: true, layout: { verticalWriting: true, pageRTL: true }, viewport: { width: 400, height: 300 },
    scroll: { scrollWidth: 400, scrollHeight: 900 }
  });
  svg.load();
  assert.deepEqual([lastPosition(svg).flowHorizontal, lastPosition(svg).flowMax], [false, 600]);
});

test('flow settle waits for this request\'s fonts, images and relayouts and reports the settled extent', async () => {
  const reader = autoScroller({ scroll: { scrollWidth: 400 } });
  reader.document.fonts.status = 'loading';
  let settled;
  reader.window.__tvFlowSettled(7).then(value => { settled = value; });
  reader.frames(5);
  await Promise.resolve();
  assert.equal(settled, undefined);
  reader.root.scrollWidth = 900;
  reader.document.fonts.status = 'loaded';
  reader.frame(50);
  await Promise.resolve();
  assert.deepEqual([settled.flowOffset, settled.flowMax, settled.flowHorizontal], [0, 500, true]);
  let replaced;
  reader.document.fonts.status = 'loading';
  reader.window.__tvFlowSettled(7).then(value => { replaced = value; });
  reader.window.__tvGo({ progress: 0 }, 8, { previous: true, next: true });
  reader.frame(50);
  await Promise.resolve();
  assert.equal(replaced, null);
});

test('stopping auto-scroll cancels the flow-settle frame and resolves the wait to null', async () => {
  const reader = autoScroller();
  reader.document.fonts.status = 'loading';
  let settled;
  reader.window.__tvFlowSettled(7).then(value => { settled = value; });
  assert.equal(reader.pendingFrameCount, 1);
  reader.window.__tvSetAutoScroll(false, 7, null);
  assert.equal(reader.pendingFrameCount, 0);
  await Promise.resolve();
  assert.equal(settled, null);
});

test('a second flow settle cancels the previous frame and reports the extent when ready', async () => {
  const reader = autoScroller();
  reader.document.fonts.status = 'loading';
  let first;
  let second;
  reader.window.__tvFlowSettled(7).then(value => { first = value; });
  assert.equal(reader.pendingFrameCount, 1);
  reader.window.__tvFlowSettled(7).then(value => { second = value; });
  assert.equal(reader.pendingFrameCount, 1);
  await Promise.resolve();
  assert.equal(first, null);
  assert.equal(second, undefined);
  reader.document.fonts.status = 'loaded';
  reader.frame(50);
  await Promise.resolve();
  assert.equal(second?.flowMax, 600);
  assert.equal(reader.pendingFrameCount, 0);
});

const turnStep = (reader) => reader.messages.find(m => ['pageTurn', 'chapterTurn'].includes(m.payload.type))?.payload.step;

test('OPF page progression sets tap, swipe and arrow directions, and tap reversal flips taps only', () => {
  for (const [name, flow] of [
    ['horizontal rtl', { verticalWriting: false, pageRTL: true }],
    ['vertical ltr', { verticalWriting: true, pageRTL: false }],
    ['horizontal default', { verticalWriting: false, pageRTL: false }],
    ['vertical default', { verticalWriting: true, pageRTL: true }]
  ]) {
    for (const reverseTapZones of [false, true]) {
      // As EPUBPageLayout serializes them.
      const layout = { paged: true, ...flow, reversed: reverseTapZones !== flow.pageRTL };
      const left = flow.pageRTL ? 1 : -1;
      const label = `${name}, reverseTapZones=${reverseTapZones}`;
      const tap = bridge(el('main', {}), { layout });
      tap.tap(10, 50);
      assert.equal(turnStep(tap), reverseTapZones ? -left : left, `left tap: ${label}`);
      const content = el('main', {});
      const swipe = bridge(content, { layout });
      swipe.press(content, 20, 50);
      swipe.release(content, 80, 50);
      assert.equal(turnStep(swipe), left, `rightward swipe: ${label}`);
      for (const [key, step] of [['ArrowLeft', left], ['ArrowRight', -left]]) {
        const keyboard = bridge(el('main', {}), { layout });
        keyboard.key(key);
        assert.equal(turnStep(keyboard), step, `${key}: ${label}`);
      }
    }
  }
});

test('OPF direction changes navigation only: horizontal pages stay at positive X, vertical at negative X', () => {
  const horizontal = bridge(el('main', {}), {
    layout: { paged: true, verticalWriting: false, pageRTL: true, reversed: true }, scroll: { scrollWidth: 400 }
  });
  horizontal.load();
  horizontal.tap(10, 50);
  assert.equal(turnStep(horizontal), 1);
  assert.equal(horizontal.root.scrollLeft, 100);
  const vertical = bridge(el('main', {}), {
    layout: { paged: true, verticalWriting: true, pageRTL: false, reversed: false }, scroll: { scrollWidth: 400 }
  });
  vertical.load();
  vertical.tap(90, 50);
  assert.equal(turnStep(vertical), 1);
  assert.equal(vertical.root.scrollLeft, -80);
});

test('a span target is promoted to its note like an anchor, unless sibling definitions compete', () => {
  for (const [notes, expected] of [
    [el('p', {}, el('span', { id: 'fn1' }, '1'), ' Full note'), '1 Full note'],
    [el('div', {}, el('span', { id: 'fn1' }, '1'), ' Only note.'), '1 Only note.'],
    [el('div', {}, el('span', { id: 'fn1' }, '1'), ' First. ', el('span', { id: 'fn2' }, '2'), ' Second.'), '1'],
    [el('p', {}, el('span', { id: 'fn1' }, '1'), ' First.', el('br', {}), el('span', { id: 'fn2' }, '2'), ' Second.'), '1']
  ]) {
    const ref = link('#fn1', { 'epub:type': 'noteref' }, '1');
    const reader = bridge(el('main', {}, ref, notes));
    assert.equal(reader.click(ref).defaultPrevented, true);
    assert.deepEqual(reader.messages, [preview('#fn1', expected, { label: '1' })]);
  }
});

test('an unmarked n1 reference needs note evidence at its destination, even when superscripted', () => {
  const superscript = () => el('sup', {}, link('#n1', {}, '1'));
  for (const [ref, target] of [
    [superscript(), el('section', {}, el('p', { id: 'n1' }, 'Section text.'))],
    [link('#N_1', {}, '1'), el('p', { id: 'N_1' }, 'Part one.')],
    [superscript(), el('div', { class: 'footnote-area' }, el('p', { id: 'n1' }, 'Not a class token.'))],
    [superscript(), el('section', {}, el('p', { id: 'n1' }, 'Text.'), link('#r1', { class: 'backlink' }, '↩'))],
    [superscript(), el('div', { class: 'notes\u00a0footnotes' }, el('p', { id: 'n1' }, 'Not a token either.'))]
  ]) {
    const reader = bridge(el('main', {}, ref, target));
    const origin = ref.localName === 'a' ? ref : ref.querySelector('a');
    assert.equal(reader.click(origin).defaultPrevented, false, target.textContent);
    assert.deepEqual(reader.messages, []);
  }
  for (const [ref, target, expected] of [
    [link('#n1', { role: 'doc-noteref' }, '1'), el('p', { id: 'n1' }, 'Marked.'), 'Marked.'],
    [superscript(), el('section', { 'epub:type': 'endnotes' }, el('p', { id: 'n1' }, 'Endnote.')), 'Endnote.'],
    [superscript(), el('div', { class: 'notes footnotes' }, el('p', { id: 'n1' }, 'Classed.')), 'Classed.'],
    [superscript(), el('aside', { role: 'doc-footnote', id: 'n1' }, 'Role.'), 'Role.'],
    [superscript(), el('p', {}, el('a', { id: 'n1' }), 'Backed note. ', link('#r1', { class: 'backlink' }, '↩')),
      'Backed note.'],
    [superscript(), el('p', {}, link('#r1', { role: 'doc-backlink' }, el('span', { id: 'n1' }, '1')), 'Inside backlink.'),
      'Inside backlink.']
  ]) {
    const reader = bridge(el('main', {}, ref, target));
    const origin = ref.localName === 'a' ? ref : ref.querySelector('a');
    assert.equal(reader.click(origin).defaultPrevented, true, expected);
    assert.deepEqual(reader.messages, [preview('#n1', expected, { label: '1' })]);
  }
});

test('cross-file references tell the extractor whether the note must prove itself', () => {
  for (const [ref, requiresFootnoteContext] of [
    [el('sup', {}, link('notes.xhtml#n1', {}, '1')), true],
    [link('notes.xhtml#n_1', {}, '1'), true],
    [link('notes.xhtml#n1', { 'epub:type': 'noteref' }, '1'), false],
    [link('notes.xhtml#fn1', {}, '1'), false]
  ]) {
    const reader = bridge(el('main', {}, ref));
    const origin = ref.localName === 'a' ? ref : ref.querySelector('a');
    assert.equal(reader.click(origin).defaultPrevented, true);
    assert.deepEqual(reader.messages, [preview(origin.getAttribute('href'), '', {
      label: '1', needsCrossChapterLookup: true, requiresFootnoteContext
    })]);
  }
  const ordinary = link('#chapter-two', {}, 'Chapter two');
  const reader = bridge(el('main', {}, ordinary, el('section', { id: 'chapter-two' }, 'Two.')));
  assert.equal(reader.click(ordinary).defaultPrevented, false);
  assert.deepEqual(reader.messages, []);
});

test('publisher dark CSS limits background-image overrides to prose and containers with prose children', () => {
  const style = readFileSync(new URL('../App/EPUB/EPUBReaderStyle.swift', import.meta.url), 'utf8');
  const dark = style.match(/private static func publisherCSS[^\n]*\{\s*let theme = isDark \? """([\s\S]*?)""" : """/);
  assert.ok(dark, 'Swift publisher dark theme not found');
  const css = dark[1].replace(/\\\r?\n/g, '');
  const imageRules = [...css.matchAll(/([^{}]+)\{([^{}]*)\}/g)]
    .filter(([, , declarations]) => /(?:^|;)\s*background(?:-image)?\s*:/.test(declarations));
  const proseChild = ':has(> :is(p, li, blockquote, h1, h2, h3, h4, h5, h6))';
  assert.deepEqual(imageRules.map(([, selectors]) => selectors.trim().replace(/\s+/g, ' ')), [[
    'body :is(p, li, dd, dt, blockquote, pre, h1, h2, h3, h4, h5, h6, td, th, caption, figcaption)',
    `body${proseChild}`,
    `body :is(div, section, article, main)${proseChild}`
  ].join(', ')]);
  assert.match(imageRules[0][2], /(?:^|;)\s*background-image:\s*none\s*!important\b/);
});

const declaration = (node, name) => [node.style.getPropertyValue(name), node.style.getPropertyPriority(name)];

test('rich sepia overrides only the root page colors and restores the publisher declarations on exit', () => {
  const reader = bridge(el('main', {}, el('p', {}, 'Text')), { layout: { rootBackground: true } });
  reader.body.style.setProperty('background-color', 'white', 'important');
  reader.html.style.setProperty('background-image', 'url(paper.png)');
  reader.load();
  for (const node of [reader.html, reader.body]) {
    assert.deepEqual(declaration(node, 'background-color'), ['var(--tv-bg)', 'important']);
  }
  assert.deepEqual(declaration(reader.html, 'background-image'), ['url(paper.png)', '']);
  reader.window.__tvApply('', null, { imageZoom: 'off', rootBackground: false }, null);
  assert.deepEqual(declaration(reader.body, 'background-color'), ['white', 'important']);
  assert.deepEqual(declaration(reader.html, 'background-color'), ['', '']);
  assert.deepEqual(declaration(reader.html, 'background-image'), ['url(paper.png)', '']);
  reader.window.__tvApply('', null, { imageZoom: 'off', rootBackground: true }, null);
  assert.deepEqual(declaration(reader.body, 'background-color'), ['var(--tv-bg)', 'important']);
  const light = bridge(el('main', {}, el('p', {}, 'Text')));
  light.body.style.setProperty('background-color', 'white');
  light.load();
  assert.deepEqual(declaration(light.body, 'background-color'), ['white', '']);
});

test('leaving sepia restores an inline background shorthand written with var()', () => {
  const reader = bridge(el('main', {}, el('p', {}, 'Text')), { layout: { rootBackground: true } });
  reader.body.style.setProperty('background', 'var(--paper)', 'important');
  reader.load();
  assert.deepEqual(declaration(reader.body, 'background-color'), ['var(--tv-bg)', 'important']);
  reader.window.__tvApply('', null, { imageZoom: 'off', rootBackground: false }, null);
  assert.deepEqual(declaration(reader.body, 'background'), ['var(--paper)', 'important']);
  assert.deepEqual(declaration(reader.body, 'background-color'), ['', '']);
});

const imageMessage = (src) => ({ type: 'image', token: 7, src, catalogSrc: src, occurrence: 0, longPress: false });

test('tap zoom opens an unlinked raster, inline SVG or standalone SVG from any zone, once', () => {
  for (const [x, y] of [[50, 50], [10, 50], [90, 50], [50, 90]]) {
    const image = el('img', { src: 'plate.png' });
    const raster = bridge(el('main', {}, image), { layout: { imageZoom: 'tap' }, hit: () => image });
    assert.equal(raster.tap(x, y, image).defaultPrevented, true);
    assert.equal(raster.click(image, { clientX: x, clientY: y }).defaultPrevented, true);
    assert.deepEqual(raster.messages.map(m => m.payload), [imageMessage('tv-epub://book/OEBPS/plate.png')]);
    const label = el('text', {}, 'Fig. 1');
    const inline = bridge(el('main', {}, el('svg', {}, el('path', {}), label)), { layout: { imageZoom: 'tap' } });
    assert.equal(inline.tap(x, y, label.firstChild).defaultPrevented, true);
    assert.deepEqual(inline.messages.map(m => m.payload), [{ type: 'svg', token: 7, markup: '<svg/>', longPress: false }]);
    const shape = el('rect', {});
    const standalone = bridge(el('svg', {}, shape), { svgRoot: true, layout: { imageZoom: 'tap' }, hit: () => shape });
    assert.equal(standalone.tap(x, y, shape).defaultPrevented, true);
    assert.deepEqual(standalone.messages.map(m => m.payload), [imageMessage(url)]);
  }
});

test('a primary click opens the picture under its point; modified clicks do not', () => {
  const image = el('img', { src: 'plate.png' });
  const caption = el('p', {}, 'Caption');
  const reader = bridge(el('main', {}, caption, image), { layout: { imageZoom: 'tap' }, hit: x => x < 50 ? image : null });
  assert.equal(reader.click(image, { clientX: 20, clientY: 50, metaKey: true }).defaultPrevented, false);
  assert.equal(reader.click(image, { clientX: 20, clientY: 50, button: 1 }).defaultPrevented, false);
  assert.deepEqual(reader.types, []);
  assert.equal(reader.click(caption.firstChild, { clientX: 20, clientY: 50 }).defaultPrevented, true);
  assert.equal(reader.click(image, { clientX: 70, clientY: 50 }).defaultPrevented, true);
  assert.equal(reader.click(caption.firstChild, { clientX: 70, clientY: 50 }).defaultPrevented, false);
  assert.deepEqual(reader.types, ['image', 'image']);
});

test('the compatibility click of a handled tap is swallowed once, even on another SVG child', () => {
  const first = el('path', {});
  const second = el('circle', {});
  const reader = bridge(el('main', {}, el('svg', {}, first, second)), { layout: { imageZoom: 'tap' }, hit: () => first });
  assert.equal(reader.tap(80, 20, first).defaultPrevented, true);
  assert.deepEqual(reader.types, ['svg']);
  assert.equal(reader.click(second, { clientX: 82, clientY: 21 }).defaultPrevented, true);
  assert.deepEqual(reader.types, ['svg']);
  assert.equal(reader.click(second, { clientX: 82, clientY: 21 }).defaultPrevented, true);
  assert.deepEqual(reader.types, ['svg', 'svg']);
});

test('linked pictures, linked SVG and a link under the release point keep ordinary activation', () => {
  for (const [anchor, inner] of [
    (() => { const image = el('img', { src: 'linked.png' }); return [link('other.xhtml', {}, image), image]; })(),
    (() => { const path = el('path', {}); return [link('other.xhtml', {}, el('svg', {}, path)), path]; })()
  ]) {
    const reader = bridge(el('main', {}, anchor), { layout: { imageZoom: 'tap' }, hit: () => inner });
    assert.equal(reader.tap(50, 50, inner).defaultPrevented, false);
    assert.equal(reader.click(inner, { clientX: 50, clientY: 50 }).defaultPrevented, false);
    assert.deepEqual(reader.messages, []);
  }
  const image = el('img', { src: 'plate.png' });
  const next = link('other.xhtml', {}, 'Next');
  const reader = bridge(el('main', {}, image, next), { layout: { imageZoom: 'tap' }, hit: () => next });
  assert.equal(reader.tap(50, 50, image).defaultPrevented, false);
  assert.deepEqual(reader.messages, []);
});

test('an active selection, then an annotation, take a tap before the picture', () => {
  const image = el('img', { src: 'plate.png' });
  const text = el('p', {}, 'Hello world');
  const reader = bridge(el('main', {}, text, image), { layout: { imageZoom: 'tap' }, hit: () => image });
  reader.select(true);
  assert.equal(reader.tap(50, 50, image).defaultPrevented, false);
  assert.equal(reader.click(image, { clientX: 50, clientY: 50 }).defaultPrevented, false);
  assert.deepEqual(reader.messages, []);
  reader.select(false);
  reader.rects.set(text.firstChild, [{ left: 0, right: 100, top: 0, bottom: 100, width: 100, height: 100 }]);
  reader.window.__tvAnnotations([{ id: 'a1', color: 'yellow', start: 0, end: 5, quote: 'Hello' }], 7);
  assert.equal(reader.tap(50, 50, image).defaultPrevented, true);
  assert.equal(reader.click(image, { clientX: 50, clientY: 50 }).defaultPrevented, true);
  assert.deepEqual(reader.messages.map(m => m.payload), [{ type: 'annotationTap', token: 7, id: 'a1' }]);
});

test('a tap that stops a fling only stops it and swallows its click', () => {
  const image = el('img', { src: 'plate.png' });
  const content = el('main', {}, el('p', {}, 'Text'), image);
  const reader = bridge(content, { layout: { imageZoom: 'tap' }, hit: () => image });
  reader.press(content, 50, 80);
  reader.move(content, 50, 40);
  reader.scrolled();
  reader.release(content, 50, 40);
  const seen = reader.messages.length;
  reader.clock.now += 50;
  assert.equal(reader.tap(50, 50, image).defaultPrevented, true);
  assert.equal(reader.click(image, { clientX: 50, clientY: 50 }).defaultPrevented, true);
  assert.deepEqual(reader.messages.slice(seen), []);
  reader.clock.now += 1000;
  assert.equal(reader.tap(50, 50, image).defaultPrevented, true);
  assert.deepEqual(reader.types.slice(seen), ['image']);
});

test('off and long-press zoom leave a picture tap to the page zones; a hold opens the picture', () => {
  for (const imageZoom of ['off', 'longPress']) {
    for (const [x, y, payload] of [
      [50, 50, { type: 'toggleChrome', token: 7 }], [10, 50, { type: 'chapterTurn', token: 7, step: -1, keyboard: false }]
    ]) {
      const image = el('img', { src: 'plate.png' });
      const reader = bridge(el('main', {}, image), { layout: { imageZoom }, hit: () => image });
      assert.equal(reader.tap(x, y, image).defaultPrevented, true);
      assert.equal(reader.click(image, { clientX: x, clientY: y }).defaultPrevented, true);
      assert.deepEqual(reader.messages.map(m => m.payload), [payload], `${imageZoom} at ${x}, ${y}`);
    }
  }
  const image = el('img', { src: 'plate.png' });
  const reader = bridge(el('main', {}, image), { layout: { imageZoom: 'longPress' }, hit: () => image });
  reader.press(image, 10, 50);
  reader.advance(450);
  assert.equal(reader.release(image, 10, 50).defaultPrevented, true);
  assert.equal(reader.click(image, { clientX: 10, clientY: 50 }).defaultPrevented, true);
  assert.deepEqual(reader.messages.map(m => m.payload), [{ ...imageMessage('tv-epub://book/OEBPS/plate.png'), longPress: true }]);
});

test('a swipe across a picture still turns the page', () => {
  const image = el('img', { src: 'plate.png' });
  const reader = bridge(el('main', {}, image), { layout: { imageZoom: 'tap', paged: true }, hit: () => image });
  reader.press(image, 80, 50);
  assert.equal(reader.release(image, 20, 50).defaultPrevented, true);
  assert.deepEqual(reader.messages.map(m => m.payload), [{ type: 'chapterTurn', token: 7, step: 1, keyboard: false }]);
});

// A DOM range in the requested column. The real index and selection handlers run unchanged.
function searchReader(content, { paged = true, spread = false, left = 12, top = 4 } = {}) {
  const reader = bridge(content, {
    layout: { paged, spreadMinimumWidth: spread ? 80 : 0, spreadSide: 5 },
    viewport: { width: 100, height: 80 },
    scroll: paged ? { scrollWidth: 500 } : { scrollHeight: 1800 }
  });
  let selected;
  reader.document.createRange = () => ({
    setStart(node, offset) { this.startContainer = node; this.startOffset = offset; },
    setEnd(node, offset) { this.endContainer = node; this.endOffset = offset; },
    cloneRange() { return { ...this }; },
    getClientRects() {
      const x = typeof left === 'function' ? left() : left;
      const y = typeof top === 'function' ? top(reader.root) : top;
      return [{ left: x, right: x + 12, top: y, bottom: y + 16, width: 12, height: 16 }];
    },
    compareBoundaryPoints(which, other) {
      const point = which === 0 ? 'start' : 'end';
      return this[point + 'Container'] === other[point + 'Container'] &&
        this[point + 'Offset'] === other[point + 'Offset'] ? 0 : 1;
    }
  });
  reader.window.getSelection = () => ({
    isCollapsed: !selected, rangeCount: selected ? 1 : 0,
    removeAllRanges() { selected = undefined; },
    addRange(range) { selected = range; },
    getRangeAt() { return selected; },
    toString() { return selected ? 'selected' : ''; }
  });
  reader.load();
  // The mock clock starts at zero, the sentinel for "no recent user scroll".
  reader.advance(1);
  let token = 7;
  const go = (query, occurrence, expected) => {
    reader.window.__tvGo({ query, occurrence, expected }, ++token, { previous: true, next: true });
    return selected;
  };
  return { reader, go, selection: () => selected };
}

test('the initial count is provisional, and a same-chapter hit reports its own column without changing the total', () => {
  const { reader, go } = searchReader(el('p', {}, '등대 하나 등대 둘'), { spread: true, left: 62 });
  const openings = reader.messages.filter(m => m.payload.type === 'position').map(m => m.payload);
  assert.deepEqual(openings.map(m => m.pagesSettled), [false, true]);
  assert.equal(openings[1].screenColumns, 2);
  go('등대', 1, 2);
  const result = lastPosition(reader);
  assert.equal(result.pageCount, openings[1].pageCount);
  assert.equal(result.matchPageIndex, result.pageIndex + 1);
  assert.equal(result.matchY, 12 / 80);
  assert.equal(result.pagesSettled, true);
  reader.tap(90, 50);
  reader.advance(300);
  assert.equal(lastPosition(reader).pageIndex, 2);
  assert.equal(lastPosition(reader).matchPageIndex, undefined);
  assert.equal(lastPosition(reader).matchY, undefined);
});

test('only the generated range lets page taps through; a reselected range is protected', () => {
  const { reader, go } = searchReader(el('p', {}, '등대 소리'));
  const selected = go('등대', 0, 1);
  reader.tap(50, 50);
  assert.equal(reader.types.filter(type => type === 'toggleChrome').length, 1);
  selected.endOffset += 1;
  reader.tap(90, 50);
  assert.equal(reader.types.includes('pageTurn'), false);
});

test('NFC search across inline nodes reuses endpoints, rejects stale counts and handles the next result window', () => {
  const second = el('em', {}, '대');
  const first = el('p', {}, '등', second, ' 등대 ', '달'.repeat(550));
  let reads = 0;
  const value = first.firstChild.nodeValue;
  Object.defineProperty(first.firstChild, 'nodeValue', { get: () => { reads++; return value; } });
  const { reader, go } = searchReader(first);
  const decomposed = go('등대', 0, 2);
  assert.equal(decomposed.startContainer, first.firstChild);
  assert.equal(decomposed.endContainer, second.firstChild);
  assert.equal(decomposed.endOffset, 2);
  const baseline = reads;
  const composed = go('등대', 1, 2);
  assert.equal(composed.startOffset, 1);
  assert.equal(composed.endOffset, 3);
  assert.equal(reads, baseline);
  assert.equal(go('등대', 1, 3), undefined);
  assert.equal(lastPosition(reader).missed, true);
  assert.equal(go('달', 499).startOffset, 499);
  assert.equal(go('달', 512, 550).startOffset, 512);
  assert.equal(go('달', 550, 550), undefined);
});

test('closing a search survives font reflow and ignores a clear from an older display', () => {
  const { reader, go, selection } = searchReader(el('p', {}, '등대 문장'));
  go('등대', 0, 1);
  reader.window.__tvClearAnnotationSelection(7);
  assert.ok(selection());
  reader.window.__tvClearAnnotationSelection(8);
  assert.equal(selection(), undefined);
  reader.root.scrollWidth = 700;
  reader.window.__tvApply('body { font-size: 32px; }', null, { paged: true });
  assert.equal(lastPosition(reader).pageCount, 7);
  assert.equal(selection(), undefined);
});

test('search maps collapsed spaces, paragraph boundaries and preformatted lines back to source nodes', () => {
  const inner = el('span', {}, '  수평선  \n');
  const end = el('b', {}, '멀리 남쪽');
  const content = el('div', {},
    el('p', {}, '\t바다 앞  ', inner, end),
    el('pre', {}, '  고요한 \n\n밤\t\u00a0 별빛'),
    el('p', {}, '  한 문장 안에 두 낱말이 있어요.'));
  const { go } = searchReader(content);
  const cross = go('수평선 멀리', 0, 1);
  assert.equal(cross.startContainer, inner.firstChild);
  assert.equal(cross.startOffset, 2);
  assert.equal(cross.endContainer, end.firstChild);
  assert.equal(cross.endOffset, 2);
  const line = go('고요한\n밤 별빛', 0, 1);
  assert.equal(line.startOffset, 2);
  assert.equal(line.endOffset, '  고요한 \n\n밤\t\u00a0 별빛'.length);
  const mid = go('문장 안에', 0, 1);
  assert.equal(mid.startOffset, 4);
  assert.equal(mid.endOffset, 9);
});

test('late artwork can move a closed result one column without changing the book total', () => {
  let x = 15;
  const content = el('p', {}, '등대 불빛이 반짝였다');
  content.firstChild.isConnected = true;
  const { reader, go, selection } = searchReader(content, { left: () => x });
  go('등대', 0, 1);
  const first = lastPosition(reader);
  reader.window.__tvClearAnnotationSelection(first.token);
  x += 100;
  reader.resourceLoaded({ localName: 'img' });
  reader.advance(120);
  reader.frame();
  assert.equal(lastPosition(reader).pageCount, first.pageCount);
  assert.equal(lastPosition(reader).pageIndex, first.pageIndex + 1);
  assert.equal(lastPosition(reader).pagesSettled, true);
  assert.equal(lastPosition(reader).contentReflowed, true);
  assert.equal(selection(), undefined);
});

test('unanchored scrolling retains the hit at the same height after late images, even after closing search', () => {
  for (const close of [false, true]) {
    let offset = 375;
    const content = el('p', {}, '등대 불빛이 반짝였다');
    content.firstChild.isConnected = true;
    const { reader, go, selection } = searchReader(content, {
      paged: false, top: root => offset - root.scrollTop
    });
    go('등대', 0, 1);
    const initial = offset - reader.root.scrollTop;
    assert.ok(initial > 0 && initial < 80);
    if (close) { reader.window.__tvClearAnnotationSelection(lastPosition(reader).token); }
    for (let i = 0; i < 3; i++) {
      offset += 170;
      reader.resourceLoaded({ localName: 'img' });
      reader.advance(55);
    }
    reader.advance(120);
    reader.frame();
    assert.ok(Math.abs(initial - (offset - reader.root.scrollTop)) < 0.1,
      JSON.stringify({ close, initial, final: offset - reader.root.scrollTop, events: reader.types }));
    assert.equal(lastPosition(reader).pageCount, 0);
    assert.equal(!!selection(), !close);
  }
});

test('late images do not rewind an active scroll or reinstate a closed selection', () => {
  for (const mode of ['finger', 'automatic']) {
    let offset = 375;
    const content = el('p', {}, '등대 불빛이 반짝였다');
    content.firstChild.isConnected = true;
    const { reader, go, selection } = searchReader(content, {
      paged: false, top: root => offset - root.scrollTop
    });
    go('등대', 0, 1);
    const token = lastPosition(reader).token;
    reader.window.__tvClearAnnotationSelection(token);
    const before = reader.root.scrollTop;
    if (mode === 'finger') { reader.press(content, 40, 20); }
    else { reader.window.__tvSetAutoScroll(true, token); }
    offset += 520;
    reader.resourceLoaded({ localName: 'img' });
    reader.advance(120);
    reader.frame();
    assert.equal(reader.root.scrollTop, before);
    assert.equal(selection(), undefined);
  }
});

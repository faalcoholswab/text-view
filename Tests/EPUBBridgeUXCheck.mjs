import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

const source = readFileSync(new URL('../App/EPUB/EPUBBridgeScript.swift', import.meta.url), 'utf8');
const template = source.match(/private static let template = #"""\n([\s\S]*?)\n +"""#/);
assert.ok(template, 'Swift bridge template not found');

const OPS = 'http://www.idpf.org/2007/ops';
const url = 'tv-epub://book/OEBPS/chapter.xhtml?c=1&g=7';

class Node {
  constructor(localName, attributes, children = []) {
    this.localName = localName;
    this.nodeType = localName ? 1 : 3;
    this.attributes = localName ? attributes : {};
    this.nodeValue = localName ? null : attributes;
    this.childNodes = children.map(child => typeof child === 'string' ? new Node(null, child) : child);
    for (const child of this.childNodes) { child.parentNode = this; }
  }
  get parentElement() { return this.parentNode ?? null; }
  get firstChild() { return this.childNodes[0] ?? null; }
  get nextSibling() {
    const siblings = this.parentNode?.childNodes;
    return siblings?.[siblings.indexOf(this) + 1] ?? null;
  }
  get textContent() { return this.nodeValue ?? this.childNodes.map(child => child.textContent).join(''); }
  getAttribute(name) { return this.attributes[name] ?? null; }
  getAttributeNS(namespace, name) { return this.getAttribute(`{${namespace}}${name}`); }
  cloneNode(deep) {
    return new Node(this.localName, this.nodeValue ?? this.attributes, deep ? this.childNodes.map(n => n.cloneNode(true)) : []);
  }
  matches(selectors) {
    return selectors.split(',').some(selector => {
      const [, tag, attribute] = selector.trim().match(/^([a-z]*)(?:\[([a-z-]+)\])?$/);
      return (!tag || this.localName === tag) && (!attribute || this.getAttribute(attribute) !== null);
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

function bridge(content, { handlers = ['footnoteActivated'], layout = {}, brokenHandler } = {}) {
  const messages = [];
  const listeners = new Map();
  const document = {
    URL: url,
    scrollingElement: { scrollHeight: 100, scrollTop: 0 },
    addEventListener(type, handle) {
      if (!listeners.has(type)) { listeners.set(type, []); }
      listeners.get(type).push(handle);
    },
    getElementById: id => [...content.descendants()].find(node => node.getAttribute('id') === id),
    getElementsByName: name => [...content.descendants()].filter(node => node.getAttribute('name') === name)
  };
  const window = {
    innerWidth: 100, innerHeight: 100, addEventListener() {}, getSelection: () => null,
    webkit: {
      messageHandlers: Object.fromEntries(['tvReader', ...handlers].map(name => [
        name, { postMessage: payload => {
          if (name === brokenHandler) { throw new Error('Handler unavailable'); }
          messages.push({ name, payload });
        } }
      ]))
    }
  };
  const config = { token: 7, css: '', layout: { imageZoom: 'off', ...layout }, pageKeys: { previous: true, next: true } };
  new Function('window', 'document', 'Date', template[1].replace('__TV_CONFIG__', JSON.stringify(config)))(
    window, document, { now: () => 0 }
  );
  const dispatch = (type, fields) => {
    const event = {
      cancelable: true, isTrusted: true, defaultPrevented: false, button: 0,
      preventDefault() { this.defaultPrevented = true; }, stopPropagation() {}, ...fields
    };
    for (const handler of listeners.get(type)) { handler(event); }
    return event;
  };
  return {
    messages,
    click: (target, fields) => dispatch('click', { target, ...fields }),
    tap: (clientX, clientY) => {
      const touches = [{ clientX, clientY }];
      dispatch('touchstart', { target: content, touches });
      return dispatch('touchend', { target: content, touches: [], changedTouches: touches });
    }
  };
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
  assert.deepEqual(reader.messages, [preview('endnotes.xhtml#fn3', '', { needsCrossChapterLookup: true })]);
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

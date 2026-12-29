import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { runInNewContext } from 'node:vm';

const swift = readFileSync(new URL('../Packages/TransferKit/Sources/TransferKit/TransferUploadHTML.swift', import.meta.url), 'utf8');
const script = swift.match(/<script>([\s\S]*?)<\/script>/)?.[1];
assert.ok(script, 'Transfer page script not found');
const flush = () => new Promise(resolve => setImmediate(resolve));

function element() {
  return {
    children: [], classList: new Set(), events: {}, value: '', textContent: '',
    focus() {}, setAttribute() {}, submit() {},
    replaceChildren(...items) { this.children = items; },
    appendChild(child) { this.children.push(child); },
    addEventListener(name, handler) { this.events[name] = handler; },
    click() { return this.events.click(); }
  };
}

// Only the page script runs. The queue is driven through picker events, without a server or files.
function page() {
  const controls = new Map(), sent = [];
  const control = id => {
    if (!controls.has(id)) {
      const item = element();
      item.classList.remove = item.classList.delete;
      controls.set(id, item);
    }
    return controls.get(id);
  };
  let libraryStatus = 200;
  class Upload {
    upload = {};
    open() {}
    setRequestHeader() {}
    send() { sent.push(this); }
    abort() { this.aborted = true; this.onabort(); }
    async finish(status) { this.status = status; this.onload(); await flush(); }
  }
  runInNewContext(script, {
    document: { getElementById: control, createElement: element },
    XMLHttpRequest: Upload, AbortController,
    async fetch(url) {
      if (url === '/api/auth') return { ok: true, json: async () => ({ token: 'session' }) };
      assert.equal(url, '/api/books');
      return { status: libraryStatus, ok: libraryStatus === 200, json: async () => [] };
    }
  });
  return {
    control, sent,
    async connect() {
      libraryStatus = 200;
      control('pin-input').value = '123456';
      await control('auth-btn').click();
      await flush();
      assert.equal(control('pin-input').value, '');
    },
    select(n) {
      const fileInput = control('file-input');
      fileInput.files = Array.from({ length: n }, (_, i) => ({ name: 'sample-' + i + '.txt', size: 12 }));
      fileInput.events.change();
    },
    async expireOnRefresh() {
      libraryStatus = 401;
      await control('refresh-btn').click();
      await flush();
    },
    status() { return control('upload-status').textContent; }
  };
}

test('reconnection counts earlier failures, the interrupted upload and queued files exactly once', async () => {
  const view = page();
  await view.connect();
  view.select(4);
  await view.sent[0].finish(200);
  await view.sent[1].finish(422);
  await view.sent[2].finish(401);
  assert.equal(view.control('file-list').children.length, 0);
  await view.connect();
  assert.match(view.status(), /완료 1개 · 확인 필요 3개/);
  assert.doesNotMatch(view.status(), /sample-/);
  assert.equal(view.sent.length, 3);
  view.control('reset-btn').click();
  await view.connect();
  assert.doesNotMatch(view.status(), /지난 전송/);
  assert.equal(view.sent.length, 3);
});

test('library expiry aborts the active file, and an old callback cannot reset a new batch', async () => {
  const view = page();
  await view.connect();
  view.select(2);
  await view.sent[0].finish(201);
  view.select(2);
  await view.expireOnRefresh();
  assert.ok(view.sent[1].aborted);
  await view.connect();
  assert.match(view.status(), /완료 1개 · 확인 필요 3개/);
  assert.equal(view.sent.length, 2);
  view.select(1);
  await view.sent[1].finish(401);
  await view.sent[2].finish(201);
  assert.equal(view.status(), '이번 전송 완료 1개 · 실패 0개');
});

test('a download expiry interrupts the same queue and manual lock clears the next one', async () => {
  const view = page();
  await view.connect();
  view.select(3);
  view.control('backup-btn').click();
  const frame = view.control('download-frame');
  frame.contentDocument = { querySelector: () => ({ getAttribute: () => '401', textContent: '다시 연결' }) };
  frame.events.load();
  await view.connect();
  assert.match(view.status(), /완료 0개 · 확인 필요 3개/);
  view.select(2);
  view.control('reset-btn').click();
  await view.connect();
  assert.ok(view.sent[1].aborted);
  assert.equal(view.sent.length, 2);
  assert.doesNotMatch(view.status(), /지난 전송|확인 필요|sample-/);
  assert.equal(view.control('file-list').children.length, 0);
});

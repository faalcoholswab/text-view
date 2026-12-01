// From the repository root: node Tests/EPUBSpreadPagingCheck.mjs
// Runs the `spreadPaging` block of the EPUB app script (App/EPUB/EPUBBridgeScript.swift) as shipped.
import { readFileSync } from 'node:fs';

const source = readFileSync(new URL('../App/EPUB/EPUBBridgeScript.swift', import.meta.url), 'utf8');
const block = source.match(/\/\/ BEGIN spreadPaging[^\n]*\n([\s\S]*?)\n\s*\/\/ END spreadPaging/);
if (!block) { console.error('FAIL: no spreadPaging block in EPUBBridgeScript.swift'); process.exit(1); }
const paging = new Function(`${block[1]}\nreturn spreadPaging;`)();

let failures = 0;
const check = (name, condition, detail = '') => {
  if (!condition) { failures += 1; console.log(`FAIL ${name}${detail ? `: ${detail}` : ''}`); }
};

// A chapter of `columns` columns, shown one or two per screen.
const layout = (columns, perScreen) => ({ columns, perScreen, screens: Math.ceil(columns / perScreen) });
const firstColumn = (screen, l) => screen * l.perScreen;
const saved = (screen, l) => paging.progress(screen, l.screens, l.columns, l.perScreen);
const reopened = (progress, l) => paging.screen(progress, l.screens, l.columns, l.perScreen);
const showsColumn = (screen, column, l) => column >= firstColumn(screen, l) && column < firstColumn(screen, l) + l.perScreen;

// The review case: the second screen of a five-screen spread chapter (columns 2–3 of 9).
{
  const spread = layout(9, 2);
  const single = layout(9, 1);
  const progress = saved(1, spread);
  check('spread reopens on its own screen', reopened(progress, spread) === 1, `got ${reopened(progress, spread)}`);
  check('single pages reopen on the spread\'s first page', reopened(progress, single) === 2,
    `got ${reopened(progress, single)}`);
}

// Same column layout: every screen reopens exactly, in the same and in the other mode.
for (let columns = 1; columns <= 80; columns += 1) {
  const spread = layout(columns, 2);
  const single = layout(columns, 1);
  for (let screen = 0; screen < spread.screens; screen += 1) {
    const progress = saved(screen, spread);
    check(`spread ${screen}/${spread.screens} of ${columns} reopens`, reopened(progress, spread) === screen);
    const page = reopened(progress, single);
    check(`spread ${screen} of ${columns} reopens single on a page it showed`, showsColumn(screen, page, spread),
      `page ${page}`);
  }
  for (let page = 0; page < single.screens; page += 1) {
    const progress = saved(page, single);
    check(`single ${page}/${columns} reopens`, reopened(progress, single) === page);
    const screen = reopened(progress, spread);
    check(`single ${page} of ${columns} reopens in the spread showing it`, showsColumn(screen, page, spread),
      `screen ${screen}`);
  }
  // Ends stay ends: the last screen saves the chapter's end and reopens last in either mode.
  if (spread.screens > 1) {
    check(`last spread of ${columns} is the end`, saved(spread.screens - 1, spread) === 1);
    check(`end reopens on the last spread of ${columns}`, reopened(1, spread) === spread.screens - 1);
  }
  check(`start of ${columns} reopens first`, reopened(0, spread) === 0 && saved(0, spread) === 0);
}

// Rotation changes the column count: the reopened screen holds the column nearest the saved
// share of the chapter (at most half a column off), and order is kept.
for (const [from, to] of [[40, 25], [25, 40], [9, 14], [301, 180]]) {
  for (const [perFrom, perTo] of [[2, 1], [1, 2], [2, 2]]) {
    const before = layout(from, perFrom);
    const after = layout(to, perTo);
    let previous = -1;
    for (let screen = 0; screen < before.screens; screen += 1) {
      const progress = saved(screen, before);
      const target = reopened(progress, after);
      check(`rotation ${from}->${to} keeps order`, target >= previous);
      previous = target;
      if (screen < before.screens - 1) {
        const wanted = progress * (to - 1);
        const nearest = Math.round(wanted);
        check(`rotation ${from}->${to} screen ${screen} holds the nearest column`, showsColumn(target, nearest, after),
          `screen ${target}, column ${nearest}`);
      }
    }
  }
}

// Laid-out widths: a spread's last screen may hold one column.
check('odd columns', JSON.stringify(paging.layout(4500, 1000, 2)) === JSON.stringify({ columns: 9, screens: 5 }));
check('even columns', JSON.stringify(paging.layout(5000, 1000, 2)) === JSON.stringify({ columns: 10, screens: 5 }));
check('single columns', JSON.stringify(paging.layout(5000, 1000, 1)) === JSON.stringify({ columns: 5, screens: 5 }));
check('empty chapter', JSON.stringify(paging.layout(0, 1000, 2)) === JSON.stringify({ columns: 1, screens: 1 }));

// A chapter with a single screen (one or two columns) is at its start, as the viewer shows it
// (EPUBViewerViewModel.chapterProgress: a chapter of at most one screen of columns is at 0).
for (const columns of [1, 2]) {
  for (const perScreen of [1, 2]) {
    const l = layout(columns, perScreen);
    if (l.screens !== 1) { continue; }
    check(`one screen of ${columns} columns saves its start`, saved(0, l) === 0, `got ${saved(0, l)}`);
  }
}
// Displayed progress is the shown column over the last column, the last screen 1.
for (const columns of [3, 4, 9, 10]) {
  for (const perScreen of [1, 2]) {
    const l = layout(columns, perScreen);
    for (let screen = 0; screen < l.screens; screen += 1) {
      const shown = screen === l.screens - 1 ? 1 : firstColumn(screen, l) / (columns - 1);
      check(`saved matches shown ${screen}/${columns}x${perScreen}`, Math.abs(saved(screen, l) - shown) < 1e-12);
    }
  }
}

// The end shows only from a settled layout on the last screen.
const settledEnd = { loaded: true, relayoutDue: false, fontsLoading: false, imagesPending: false, paged: true, screen: 4, screens: 5 };
check('settled last screen is the end', paging.showsEnd(settledEnd));
check('earlier screen is not the end', !paging.showsEnd({ ...settledEnd, screen: 3 }));
for (const pending of ['relayoutDue', 'fontsLoading', 'imagesPending']) {
  check(`${pending} defers the end`, !paging.showsEnd({ ...settledEnd, [pending]: true }));
}
check('DOM ready alone is not the end', !paging.showsEnd({ ...settledEnd, loaded: false }));
check('late images add pages: the old last screen is no longer the end',
  !paging.showsEnd({ ...settledEnd, screens: 7 }));
check('an unpaged SVG chapter ends once settled', paging.showsEnd({ ...settledEnd, paged: false, screen: 0, screens: 1 }));

// Run the bridge's notification state machine, including the DOM work it requests.
{
  const body = source.match(/let lastPageToken = null;[\s\S]*?\n      }/)[0];
  let screen = 1, imageReads = 0, rectReads = 0, reports = 0;
  const outside = { left: 100, right: 110, top: 0, bottom: 5 };
  const inside = { left: 99, right: 110, top: 0, bottom: 5 };
  const images = Array.from({ length: 128 }, () => ({
    complete: false, getClientRects() { rectReads++; return [outside]; }
  }));
  const document = { fonts: { status: 'loaded' }, get images() { imageReads++; return images; } };
  const run = new Function('spreadPaging', 'document', 'screen', 'post', `
    const layout = { paged: true }, documentLoaded = true, relayoutFrame = 0, imageRelayoutTimer = 0;
    const window = { innerWidth: 100, innerHeight: 100 }, token = 1, isPaged = () => true, pageCount = 3;
    let currentPage;
    ${body}
    return () => { currentPage = screen(); checkLastPage(); };
  `)(paging, document, () => screen, message => { if (message.type === 'lastPage') reports++; });
  run();
  check('middle screen does not query image layout', !imageReads && !rectReads && !reports,
    `images=${imageReads}, rects=${rectReads}, reports=${reports}`);
  screen = 2;
  run(); run();
  check('offscreen images permit one last-page report', reports === 1);
  images[0].getClientRects = () => [outside, inside];
  run();
  check('pending visible image defers last-page report', reports === 1);
  images[0].complete = true;
  run();
  check('settling a visible image re-arms the same token', reports === 2);
  screen = 1; run();
  screen = 2; run();
  check('return to last screen re-arms the same token', reports === 3);
}

{
  const geometry = source.slice(source.indexOf('const scroller ='), source.indexOf('const scrollToProgress ='));
  const layout = { paged: false, verticalWriting: false };
  let extent = 500, reads = 0;
  const root = {
    scrollTop: 0, scrollLeft: 0,
    get scrollHeight() { reads++; return extent; },
    get scrollWidth() { reads++; return extent; }
  };
  const measure = new Function('document', 'window', 'layout', 'SVG', `${geometry}; return measured;`)(
    { documentElement: root }, { innerHeight: 100, innerWidth: 200 }, layout, 'svg'
  );
  for (const [vertical, position, span, expected] of [
    [false, 100, 500, 0.25], [true, -225, 500, 0.75], [false, -20, 500, 0],
    [true, -400, 500, 1], [false, 0, 100, 0]
  ]) {
    layout.verticalWriting = vertical;
    root.scrollLeft = root.scrollTop = position;
    extent = span;
    reads = 0;
    check(`scroll progress uses one extent sample (${vertical}, ${position}, ${span})`,
      measure() === expected && reads === 1, `extent reads=${reads}`);
  }
}

{
  const body = source.match(/function visibleText\(anchor\) \{[\s\S]*?\n      }/)[0];
  let reads = 0;
  const text = data => ({
    nodeType: 3, length: data.length, get data() { reads += data.length; return data; },
    substringData(start, count) {
      const part = data.slice(start, start + count); reads += part.length; return part;
    }
  });
  let nodes = [];
  class Element {
    nodeType = 1;
    get textContent() { return nodes.map(n => n.data).join(''); }
  }
  const element = new Element();
  const document = {
    caretRangeFromPoint: () => ({ startContainer: element }),
    createTreeWalker: () => { const it = nodes.values(); return { nextNode: () => it.next().value }; }
  };
  const preview = new Function('document', 'window', 'Element', 'NodeFilter', 'verticalWriting', `${body}; return visibleText;`)(
    document, { innerWidth: 390 }, Element, { SHOW_TEXT: 4, SHOW_CDATA_SECTION: 8 }, () => vertical
  );
  let vertical = false;
  nodes = [text(' \n가'), text('나다'), text('\t\u00a0라  '), text('마'.repeat(65536))];
  check('long paragraph preview stops reading after enough text across nodes',
    preview(null) === '가나다 라 ' + '마'.repeat(154) && reads < 65536, `read ${reads} units`);
  vertical = true;
  const anchor = data => ({ startContainer: text('서문' + data), startOffset: 2 });
  const prefix = '나'.repeat(159);
  check('vertical preview preserves the cutoff space only when followed by text',
    preview(anchor(prefix + ' '.repeat(500) + '끝')) === prefix + ' ' &&
    preview(anchor(prefix + ' '.repeat(500))) === prefix);
  nodes = [text(' 대체\n 문구 ')];
  check('empty vertical selection falls back to visible text', preview(anchor('\t')) === '대체 문구');
  vertical = false;
  element.nodeType = { name: 'nodeType' };
  element.length = 1;
  check('form text is readable with a control named nodeType', preview(null) === '대체 문구');
}

// Fixed layout: the package says so, or a viewport meta declares a pixel page size. The server's
// injected tag comes first and never counts.
const server = 'width=device-width, initial-scale=1';
check('fixed layout', paging.isPrePaginated(false, ['width=1200, height=1600']));
check('fixed layout after the server tag', paging.isPrePaginated(false, [server, 'width=1200, height=1600']));
check('fixed layout spacing', paging.isPrePaginated(false, [server, ' width = 600 ;height=800']));
check('package pre-paginated', paging.isPrePaginated(true, [server]));
check('device width', !paging.isPrePaginated(false, [server]));
check('width only', !paging.isPrePaginated(false, [server, 'width=600']));
check('no meta', !paging.isPrePaginated(false, []));

if (failures) { console.log(`${failures} failure(s)`); process.exit(1); }
console.log('PASS EPUBSpreadPagingCheck');

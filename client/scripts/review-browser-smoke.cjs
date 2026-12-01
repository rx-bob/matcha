const { chromium } = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const path = require('node:path');
const http = require('node:http');
const { tmpdir } = require('node:os');
const { pathToFileURL } = require('node:url');

const root = path.resolve(__dirname, '../..');
const client = path.join(root, 'client');
const review = JSON.parse(require('node:fs').readFileSync(path.join(root, 'examples/sample_review.json'), 'utf8'));
const smokeReview = structuredClone(review);
smokeReview.diff.rawPatch = smokeReview.diff.rawPatch.replace('@@ -39,2 +39,5 @@', '@@ -39,1 +39,4 @@');
smokeReview.reviews[0].findings[0].anchor.startLine = 39;
smokeReview.reviews[0].findings[0].anchor.endLine = 41;
const largeReview = structuredClone(smokeReview);
largeReview.id += '-large';
for (let index = 0; index < 100; index += 1) {
  const filename = `src/generated/Module${index}.java`;
  largeReview.diff.files.push({ oldPath: filename, newPath: filename, status: 'modified', additions: 1, deletions: 1 });
  largeReview.diff.rawPatch += `\ndiff --git a/${filename} b/${filename}\n--- a/${filename}\n+++ b/${filename}\n@@ -1 +1 @@\n-old\n+new\n`;
}
for (let index = 0; index < 6; index += 1) {
  largeReview.reviews.push({
    ...smokeReview.reviews[0],
    personaId: `extra-${index}`,
    personaName: `Reviewer ${index + 1}`,
    status: index % 2 ? 'timed_out' : 'failed',
    findings: [],
    summary: Array(5).fill(smokeReview.reviews[0].summary).join(' '),
  });
}
const backends = ['codex', 'agy', 'cursor', 'droid', 'opencode'];
const discussionRequests = [];

const noisePath = 'src/generated/schema.generated.ts';
const v2Review = structuredClone(smokeReview);
v2Review.id = 'review-v2-smoke';
v2Review.schemaVersion = 2;
v2Review.reviews = [];
v2Review.diff.files.reverse();
v2Review.diff.files.push({ oldPath: '', newPath: noisePath, status: 'added', additions: 2, deletions: 0 });
v2Review.diff.rawPatch += `\ndiff --git a/${noisePath} b/${noisePath}\n--- /dev/null\n+++ b/${noisePath}\n@@ -0,0 +1,2 @@\n+export const schema = {}\n+export const version = 3\n`;
for (const extraPath of ['src/DiscountPolicy.java', 'src/OrderController.java', 'src/DiscountRule.java', 'src/LegacyDiscount.java']) {
  const entry = v2Review.diff.files.find((file) => file.newPath === extraPath || file.oldPath === extraPath);
  entry.oldPath = extraPath;
  entry.newPath = extraPath;
  entry.status = 'modified';
  v2Review.diff.rawPatch += `\ndiff --git a/${extraPath} b/${extraPath}\n--- a/${extraPath}\n+++ b/${extraPath}\n@@ -1,2 +1,2 @@\n-old\n+new\n context\n`;
}
v2Review.signals = {
  summary: {
    highRiskFiles: 1,
    mediumRiskFiles: 1,
    lowRiskFiles: 3,
    noiseFiles: 1,
    complexitySpikes: 1,
    missingCoChanges: [],
    untestedFiles: 1,
    weakenedTests: 0,
    escapeHatches: 1,
    highRiskPaths: 0,
    historyAvailable: true,
    historyDays: 365,
    historyCommitCap: 2000,
  },
  files: [
    {
      path: 'src/OrderService.java',
      riskTier: 'high',
      riskScore: 92,
      riskReasons: ['CC +7', 'Public API changed', 'Hotspot (18 touches)', 'No test change', 'Escape hatch (1)', '14 callers'],
      noiseKind: null,
      churnTouches: 18,
      isHotspot: true,
      highRiskPathCategory: null,
      hasMatchingTestChange: false,
      escapeHatchCount: 1,
      maxFanIn: 14,
      functions: [
        {
          name: 'capture',
          startLine: 3,
          endLine: 60,
          cyclomaticBefore: 4,
          cyclomaticAfter: 11,
          cyclomaticDelta: 7,
          maxNestingBefore: 2,
          maxNestingAfter: 5,
          maxNestingDelta: 3,
          lineCountBefore: 42,
          lineCountAfter: 66,
          lineCountDelta: 24,
          paramCountBefore: 2,
          paramCountAfter: 3,
          signatureChanged: true,
          isPublic: true,
          emptyCatchAdded: 1,
        },
        {
          name: 'captureTwin',
          startLine: 3,
          endLine: 60,
          cyclomaticBefore: 4,
          cyclomaticAfter: 6,
          cyclomaticDelta: 2,
          maxNestingBefore: 2,
          maxNestingAfter: 2,
          maxNestingDelta: 0,
          lineCountBefore: 42,
          lineCountAfter: 44,
          lineCountDelta: 2,
          paramCountBefore: 2,
          paramCountAfter: 2,
          signatureChanged: false,
          isPublic: false,
          emptyCatchAdded: 0,
        },
        {
          name: 'settle',
          startLine: 40,
          endLine: 44,
          cyclomaticBefore: 2,
          cyclomaticAfter: 2,
          cyclomaticDelta: 0,
          maxNestingBefore: 1,
          maxNestingAfter: 1,
          maxNestingDelta: 0,
          lineCountBefore: 4,
          lineCountAfter: 4,
          lineCountDelta: 0,
          paramCountBefore: 1,
          paramCountAfter: 1,
          signatureChanged: false,
          isPublic: false,
          emptyCatchAdded: 0,
        },
      ],
      changedSymbols: [
        { symbolName: 'Order#capture', file: 'src/OrderService.java', line: 12, callerFiles: 14, totalRefs: 31, signatureOrDefChanged: true },
      ],
    },
    {
      path: 'src/DiscountPolicy.java',
      riskTier: 'medium',
      riskScore: 44,
      riskReasons: ['Nesting 5'],
      noiseKind: null,
      churnTouches: 4,
      isHotspot: false,
      highRiskPathCategory: null,
      hasMatchingTestChange: true,
      escapeHatchCount: 0,
      maxFanIn: 2,
      functions: [],
      changedSymbols: [],
    },
    { path: 'src/OrderController.java', riskTier: 'low', riskScore: 8, riskReasons: [], noiseKind: null, churnTouches: 1, isHotspot: false, highRiskPathCategory: null, hasMatchingTestChange: true, escapeHatchCount: 0, maxFanIn: 0, functions: [], changedSymbols: [] },
    { path: 'src/DiscountRule.java', riskTier: 'low', riskScore: 4, riskReasons: [], noiseKind: null, churnTouches: 0, isHotspot: false, highRiskPathCategory: null, hasMatchingTestChange: null, escapeHatchCount: 0, maxFanIn: null, functions: [], changedSymbols: [] },
    { path: 'src/LegacyDiscount.java', riskTier: 'low', riskScore: 2, riskReasons: [], noiseKind: null, churnTouches: 0, isHotspot: false, highRiskPathCategory: null, hasMatchingTestChange: null, escapeHatchCount: 0, maxFanIn: null, functions: [], changedSymbols: [] },
    { path: noisePath, riskTier: 'noise', riskScore: 0, riskReasons: [], noiseKind: 'generated', churnTouches: 0, isHotspot: false, highRiskPathCategory: null, hasMatchingTestChange: null, escapeHatchCount: 0, maxFanIn: null, functions: [], changedSymbols: [] },
  ],
  items: [
    {
      id: 'sig:complexity:src/OrderService.java:3',
      category: 'complexity',
      severity: 'warning',
      title: 'Cyclomatic complexity +7 in capture',
      reason: 'Complexity grew from 4 to 11.',
      anchor: { file: 'src/OrderService.java', side: 'new', startLine: 39, endLine: 41 },
      relatedPaths: [],
    },
    {
      id: 'sig:hotspot:src/OrderService.java',
      category: 'hotspot',
      severity: 'suggestion',
      title: 'Hotspot: src/OrderService.java',
      reason: 'Touched 18 times within 365 days.',
      anchor: null,
      relatedPaths: [],
    },
    {
      id: 'sig:test_gap:src/OrderService.java',
      category: 'test_gap',
      severity: 'suggestion',
      title: 'No test change for src/OrderService.java',
      reason: 'Source changed without a matching test update.',
      anchor: null,
      relatedPaths: [],
    },
  ],
};

function json(response, value) {
  response.writeHead(200, { 'content-type': 'application/json', 'cache-control': 'no-store' });
  response.end(JSON.stringify(value));
}

function reviewHtml(data, assets = '/') {
  const payload = JSON.stringify(data).replace(/</g, '\\u003c');
  return `<!doctype html><html><head><meta charset="utf-8"><link rel="stylesheet" href="${assets}review.css"></head><body><div id="review-root"></div><script id="review-data" type="application/json">${payload}</script><script src="${assets}review.js"></script></body></html>`;
}

const sourceLines = Array.from({ length: 122 }, (_, index) => `  void placeholder${index + 1}() {}`);
sourceLines[117] = '  boolean isAllowed(Order order) {';
sourceLines[118] = '    return true;';
sourceLines[121] = '  }';
const sources = {
  'src/OrderService.java': 'package billing;\nclass OrderService {\n  void capture(Order order) {\n    validate(order);\n  }\n}\n',
  'src/OrderController.java': `package billing;\nclass OrderController {\n${sourceLines.join('\n')}\n}\n`,
  'src/DiscountPolicy.java': `package billing;\nclass DiscountPolicy {\n${sourceLines.join('\n')}\n}\n`,
};
const apiRequests = [];

function makeServer(firstDiscussion) {
  return http.createServer(async (request, response) => {
    const url = new URL(request.url, 'http://localhost');
    if (url.pathname.startsWith('/api/review/')) apiRequests.push(url);
    if (url.pathname.startsWith('/artifacts/')) {
      response.writeHead(200, { 'content-type': 'text/html; charset=utf-8' });
      const artifact = url.pathname === '/artifacts/large' ? largeReview : url.pathname === '/artifacts/v2' ? v2Review : smokeReview;
      response.end(reviewHtml(artifact));
      return;
    }
    if (url.pathname === '/review.js' || url.pathname === '/review.css') {
      const file = path.join(client, 'dist', url.pathname.slice(1));
      response.writeHead(200, { 'content-type': url.pathname.endsWith('.js') ? 'text/javascript' : 'text/css' });
      response.end(await fs.readFile(file));
      return;
    }
    if (url.pathname === '/api/review/status') {
      json(response, { available: true, checkoutExists: true, lsp: { state: 'ready', language: 'java' } });
      return;
    }
    if (url.pathname === '/api/review/file') {
      const filePath = url.searchParams.get('path') || 'src/DiscountPolicy.java';
      json(response, { path: filePath, language: 'java', content: sources[filePath] || sources['src/DiscountPolicy.java'], lineCount: 124, truncated: false });
      return;
    }
    if (url.pathname === '/api/review/definition') {
      const filePath = url.searchParams.get('path');
      const locations = filePath === 'src/OrderController.java'
        ? [
          { path: 'src/OrderService.java', startLine: 3, startCol: 8, endLine: 3, endCol: 20, preview: 'void capture(Order order)' },
          { path: 'src/DiscountPolicy.java', startLine: 3, startCol: 12, endLine: 3, endCol: 21, preview: 'boolean isAllowed(Order order)' },
        ]
        : filePath === 'src/OrderService.java'
          ? [{ path: 'src/DiscountPolicy.java', startLine: 3, startCol: 12, endLine: 3, endCol: 21, preview: 'boolean isAllowed(Order order)' }]
          : [];
      json(response, { state: 'ready', locations });
      return;
    }
    if (url.pathname === '/api/review/references') {
      json(response, { state: 'ready', locations: [{ path: 'src/OrderController.java', startLine: 3, startCol: 8, endLine: 3, endCol: 20, preview: 'service.capture(order)' }] });
      return;
    }
    if (url.pathname === '/api/review/hover') {
      json(response, { state: 'ready', markdown: '```java\nvoid capture(Order order)\n```' });
      return;
    }
    if (url.pathname === '/api/review/backends' && request.method === 'GET') {
      json(response, { backends: backends.map((id) => ({ id, available: id !== 'agy', models: [{ id: `${id}-smoke`, name: `${id} test model` }] })) });
      return;
    }
    if (url.pathname === '/api/review/discuss' && request.method === 'POST') {
      const chunks = [];
      for await (const chunk of request) chunks.push(chunk);
      const discussion = JSON.parse(Buffer.concat(chunks).toString());
      discussionRequests.push(discussion);
      if (discussionRequests.length === 1) await firstDiscussion();
      if (!response.destroyed) json(response, { reply: '**Validate ownership** before capturing the order.', backend: discussion.backend, model: discussion.model, sessionId: 'browser-smoke' });
      return;
    }
    response.writeHead(404);
    response.end();
  });
}

async function checkLayout(page, artifacts) {
  await page.goto(`${artifacts}/large`);
  assert.equal(await page.locator('.review-error').count(), 0, `large artifact loads: ${await page.locator('body').textContent()}`);
  const tree = page.locator('.tree-scroll');
  const diff = page.locator('.diff-column');
  const sidebar = page.locator('.review-sidebar');
  const personas = sidebar.locator('.persona-menu');
  assert.equal(await page.locator('.review-inspector').count(), 0, 'diff section has no permanent right rail');
  for (const width of [1440, 1024, 390]) {
    await page.setViewportSize({ width, height: 850 });
    if (width <= 1024) {
      await page.getByRole('button', { name: 'Changed files', exact: true }).click();
    }
    await sidebar.waitFor({ state: 'visible' });
    assert.equal(await sidebar.evaluate((element) => element.offsetWidth), 256);
    assert.equal((await page.locator('.review-header').boundingBox()).height, 56);
    assert.equal(await sidebar.evaluate((element) => getComputedStyle(element).backgroundColor), 'rgb(237, 241, 226)');
    assert.equal(await personas.locator('button').count(), 12);
    assert(await personas.evaluate((element) => element.scrollHeight > element.clientHeight && element.scrollWidth <= element.clientWidth));
    assert.equal(await tree.locator('.file-row').count(), largeReview.diff.files.length);
    assert(await tree.evaluate((element) => element.scrollHeight > element.clientHeight), 'large file tree scrolls inside rail');
    assert(await diff.evaluate((element) => element.scrollHeight > element.clientHeight), 'diff canvas scrolls independently');
    const diffTop = await diff.evaluate((element) => element.scrollTop);
    await tree.evaluate((element) => { element.scrollTop = 300; });
    assert.equal(await diff.evaluate((element) => element.scrollTop), diffTop);
    const diffWidth = (await diff.boundingBox()).width;
    const workspace = width <= 1024 ? width : width - 256;
    assert(diffWidth >= workspace - 2, `diff spans the workspace at ${width}px (${diffWidth} of ${workspace})`);
    assert(await page.locator('.diff-placeholder').count() > 0, 'off-screen diffs remain unmounted');
    assert(await page.evaluate(() => [...document.querySelectorAll('.review-app, .tree-scroll, .diff-column')].every((element) => element.scrollWidth <= element.clientWidth + 1)), `workspace fits viewport at ${width}px`);
    if (width <= 1024) {
      await page.getByRole('button', { name: 'Close changed files' }).click({ position: { x: width - 12, y: 10 } });
      await sidebar.waitFor({ state: 'hidden' });
    }
  }
  await page.getByRole('button', { name: 'Open full file', exact: true }).first().click();
  const drawer = page.locator('.source-drawer');
  const bounds = await drawer.boundingBox();
  assert(bounds.x >= 0 && bounds.x + bounds.width <= 390, 'source drawer fits mobile viewport');
  await page.keyboard.press('Escape');
  await drawer.waitFor({ state: 'hidden' });
}

async function checkV2(page, artifacts) {
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.goto(`${artifacts}/v2`);
  await page.getByRole('heading', { name: v2Review.title, exact: true }).waitFor();
  assert.equal(await page.evaluate(() => location.hash), '#overview', 'v2 review lands on overview');
  assert.equal(await page.locator('.persona-menu').count(), 0, 'no persona menu without AI reviews');
  assert.equal(await page.getByRole('button', { name: 'Findings inspector', exact: true }).count(), 0);
  assert.equal(await page.locator('.review-inspector').count(), 0, 'no permanent right rail');

  await page.getByRole('button', { name: /Open .* in Diff/ }).click();
  await page.waitForFunction(() => location.hash.startsWith('#diff/'));
  assert.equal(decodeDiffsPath(await page.evaluate(() => location.hash)), 'src/OrderService.java', 'recommended start jumps into diff');
  await page.goBack();
  await page.waitForFunction(() => location.hash === '#overview');
  await page.getByRole('heading', { name: v2Review.title, exact: true }).waitFor();
  await page.getByRole('button', { name: /capture\(\)/ }).click();
  await page.waitForFunction(() => location.hash.startsWith('#diff/') && location.hash.endsWith(':3'));
  assert.equal(decodeDiffsPath(await page.evaluate(() => location.hash)), 'src/OrderService.java', 'structural spike jumps into diff');
  await page.goBack();
  await page.waitForFunction(() => location.hash === '#overview');

  await page.getByRole('button', { name: /Open .* in Diff/ }).click();
  await page.waitForFunction(() => location.hash.startsWith('#diff/'));
  const sidebar = page.locator('.review-sidebar');
  assert.equal(await sidebar.evaluate((element) => element.offsetWidth), 256);
  assert.equal((await page.locator('.review-header').boundingBox()).height, 56);
  const diffWidth = (await page.locator('.diff-column').boundingBox()).width;
  assert(diffWidth >= 1440 - 256 - 2, `wide diff beside 256px rail (${diffWidth})`);
  await page.getByRole('button', { name: 'Split', exact: true }).click();
  assert.equal(await page.getByRole('button', { name: 'Split', exact: true }).getAttribute('aria-pressed'), 'true');

  const rows = page.locator('.risk-row');
  await rows.first().waitFor();
  assert.equal(await rows.count(), 5, 'noise files leave the risk list');
  const firstRow = rows.first();
  assert.equal(await firstRow.locator('.risk-pill').textContent(), 'H');
  assert.equal(await firstRow.locator('.risk-line').count(), 2, 'risk rows are compact two-line rows');
  assert.match(await firstRow.textContent(), /OrderService\.java/);
  assert.match(await firstRow.textContent(), /\+\s*3\s*−\s*0/);
  assert.deepEqual((await firstRow.locator('.reason-tag').allTextContents()).slice(0, 2), ['CC +7', 'API change']);
  assert.match(await firstRow.getAttribute('title'), /Hotspot \(18 touches\)/, 'full risk reasons ride the hover tooltip');
  assert.equal(await rows.nth(1).locator('.risk-pill').textContent(), 'M');
  assert.equal(await page.locator('.risk-entry label.viewed input').count(), 5);

  const railOrder = (await page.locator('.risk-row .file-name').allTextContents()).map((name) => name.trim());
  assert.deepEqual(railOrder, ['OrderService.java', 'DiscountPolicy.java', 'OrderController.java', 'DiscountRule.java', 'LegacyDiscount.java'], 'rail risk switcher is risk-ordered');
  const columnOrder = await page.locator('.diff-column .diff-card').evaluateAll((cards) => cards.map((card) => card.dataset.file));
  assert.deepEqual(columnOrder.slice(0, railOrder.length).map((path) => path.split('/').at(-1)), railOrder, 'rail order matches diff column order');
  assert.deepEqual(columnOrder.slice(0, railOrder.length), [
    'src/OrderService.java',
    'src/DiscountPolicy.java',
    'src/OrderController.java',
    'src/DiscountRule.java',
    'src/LegacyDiscount.java',
  ]);
  assert.equal(columnOrder.at(-1), noisePath);

  const previousHash = await page.evaluate(() => location.hash);
  await page.locator('.risk-row[title^="src/DiscountPolicy.java"]').click();
  await page.waitForFunction(() => decodeURIComponent(location.hash) === '#diff/src/DiscountPolicy.java');
  assert.notEqual(await page.evaluate(() => location.hash), previousHash, 'switcher click updates the route hash');
  await page.goBack();
  await page.waitForFunction(() => location.hash.startsWith('#diff/src%2FOrderService.java'));
  assert.equal(decodeDiffsPath(await page.evaluate(() => location.hash)), 'src/OrderService.java', 'Back returns to the previous selected file');

  await page.getByRole('button', { name: 'Tree', exact: true }).click();
  assert.equal(await page.locator('.risk-row').count(), 0);
  assert.equal(await page.locator('.tree-scroll .file-row').count(), 5);
  await page.getByRole('button', { name: 'Risk', exact: true }).click();
  await rows.first().waitFor();

  const fold = page.locator('.noise-fold');
  assert.equal((await fold.locator('summary').textContent()).trim(), 'Noise (1)');
  assert.equal(await fold.getAttribute('open'), null, 'noise fold collapsed by default');
  const noiseCard = page.locator(`.diff-card[data-file="${noisePath}"]`);
  assert.equal(await noiseCard.locator('.pierre-host').evaluate((element) => element.hidden), true, 'noise diff collapsed by default');
  await fold.locator('summary').click();
  assert.match(await page.locator('.noise-row').textContent(), /schema\.generated\.ts/);
  assert.match(await page.locator('.noise-row .noise-kind').textContent(), /generated/);
  await page.locator('.noise-row').click();
  await page.waitForFunction((cardPath) => {
    const card = document.querySelector(`.diff-card[data-file="${cardPath}"]`);
    return card?.querySelector('button.collapse')?.getAttribute('aria-expanded') === 'true'
      && !card.querySelector('.pierre-host')?.hidden;
  }, noisePath);
  assert.equal(await noiseCard.locator('.pierre-host').evaluate((element) => element.hidden), false, 'noise diff expands from the switcher');

  const orderCard = page.locator('.diff-card[data-file="src/OrderService.java"]');
  await orderCard.locator('.metric-annotation .metric-bar').first().waitFor({ timeout: 10000 });
  const bars = orderCard.locator('.metric-annotation .metric-bar');
  assert.equal(await bars.count(), 3, 'every modified function renders its own quiet metric bar');
  const barTexts = await bars.allTextContents();
  assert.match(barTexts[0], /capture ·/);
  assert.match(barTexts[0], /CC 4→11 \(\+7\)/);
  assert.match(barTexts[0], /Nesting 2→5/);
  assert.match(barTexts[0], /\+24 lines/);
  assert.match(barTexts[0], /API changed/);
  assert.match(barTexts[0], /14 callers/);
  assert.match(barTexts[0], /empty catch/);
  assert.match(barTexts[1], /captureTwin ·/);
  assert.match(barTexts[1], /CC 4→6 \(\+2\)/);
  assert.match(barTexts[2], /settle/);
  assert.equal(await orderCard.locator('.metric-annotation button').count(), 0, 'metric bars carry no triage actions');
  const barStyle = await orderCard.locator('.metric-annotation .metric-bar').first().evaluate((element) => {
    const style = getComputedStyle(element);
    return { background: style.backgroundColor, border: style.borderTopWidth, borderColor: style.borderTopColor };
  });
  assert.equal(barStyle.background, 'rgb(240, 243, 230)');
  assert.equal(barStyle.border, '1px');
  assert.equal(barStyle.borderColor, 'rgb(201, 211, 189)');
  const geometry = await orderCard.evaluate((card) => {
    const host = card.querySelector('.pierre-host');
    const rows = [...host.shadowRoot.querySelectorAll('[data-line]')];
    const additionTop = (line) => rows.find((row) => row.dataset.line === String(line) && row.dataset.lineType === 'change-addition')?.getBoundingClientRect() ?? null;
    const annotationTop = (selector) => card.querySelector(selector)?.getBoundingClientRect() ?? null;
    return {
      line39: additionTop(39)?.bottom ?? null,
      line40: additionTop(40)?.bottom ?? null,
      line41: additionTop(41)?.bottom ?? null,
      signal: annotationTop('.signal-annotation .signal-card')?.top ?? null,
      bars: [...card.querySelectorAll('.metric-annotation .metric-bar')].map((bar) => bar.getBoundingClientRect().top),
    };
  });
  assert(Math.abs(geometry.bars[0] - geometry.line39) <= 2, `deep edit metric bar clamps to the first hunk addition line (${JSON.stringify(geometry)})`);
  assert(geometry.bars[1] > geometry.bars[0] && geometry.bars[1] < geometry.line40, `second function sharing the clamp line keeps its own stacked bar (${JSON.stringify(geometry)})`);
  assert(Math.abs(geometry.bars[2] - geometry.line40) <= 2, `in-hunk edit metric bar sits on the function start line (${JSON.stringify(geometry)})`);
  assert(Math.abs(geometry.signal - geometry.line41) <= 2, `signal card anchors to its breach line (${JSON.stringify(geometry)})`);

  const signalCards = orderCard.locator('.signal-annotation .signal-card');
  assert.equal(await signalCards.count(), 1, 'signal cards render only on anchored breach lines');
  assert.match(await signalCards.first().textContent(), /Cyclomatic complexity \+7 in capture/);
  assert.match(await signalCards.first().locator('.leaf-badge').textContent(), /Signal/);
  assert.equal(await orderCard.locator('.file-signal .signal-card').count(), 0, 'file-scoped breaches stay on header badges, not in the line stream');
  const signalStyle = await signalCards.first().evaluate((element) => ({
    background: getComputedStyle(element).backgroundColor,
    border: getComputedStyle(element).borderTopWidth,
  }));
  assert.notEqual(signalStyle.background, barStyle.background);
  assert.equal(signalStyle.border, '1px');

  const header = orderCard.locator('.file-header');
  assert.equal(await header.locator('.risk-pill').textContent(), 'H');
  const headerText = await header.textContent();
  assert.match(headerText, /Hotspot: 18 touches/);
  assert.match(headerText, /Max fan-in: 14 callers/);
  assert.match(headerText, /No test change/);

  await signalCards.first().getByRole('button', { name: 'Flag', exact: true }).click();
  assert.equal(await signalCards.first().getByRole('button', { name: 'Flag', exact: true }).getAttribute('aria-pressed'), 'true');
  const v2Triage = JSON.parse(await page.evaluate((key) => localStorage.getItem(key), `matcha-review-triage:v1:${v2Review.id}`));
  assert.equal(v2Triage.findingStatus['sig:complexity:src/OrderService.java:3'], 'flagged');
  await signalCards.first().getByRole('button', { name: 'Flag', exact: true }).click();

  const clicked = await orderCard.evaluate((card) => {
    const host = card.querySelector('.pierre-host');
    const token = [...host.shadowRoot.querySelectorAll('[data-line="39"] span')].find((span) => span.textContent.includes('discountPolicy'));
    token?.dispatchEvent(new MouseEvent('click', { bubbles: true, ctrlKey: true }));
    return Boolean(token);
  });
  assert(clicked, 'symbol token renders in the v2 diff');
  await page.locator('.source-drawer').waitFor();
  await page.keyboard.press('Escape');
  await page.locator('.source-drawer').waitFor({ state: 'hidden' });
  assert.equal(await page.locator('.finding-card').count(), 0, 'zero AI chrome when reviews are empty');
  assert.equal(await page.locator('.persona-menu').count(), 0);
}

function decodeDiffsPath(hash) {
  return decodeURIComponent(hash.slice('#diff/'.length).split(':')[0]);
}

async function checkOffline(page) {
  const directory = await fs.mkdtemp(path.join(tmpdir(), 'matcha-review-browser-'));
  const file = path.join(directory, 'review.html');
  try {
    await Promise.all([
      fs.copyFile(path.join(client, 'dist/review.js'), path.join(directory, 'review.js')),
      fs.copyFile(path.join(client, 'dist/review.css'), path.join(directory, 'review.css')),
      fs.writeFile(file, reviewHtml({ ...smokeReview, id: 'offline-browser-smoke' }, './')),
    ]);
    await page.setViewportSize({ width: 1440, height: 850 });
    await page.goto(pathToFileURL(file).href);
    await page.locator('.offline-banner').waitFor();
    await page.getByRole('button', { name: /All/ }).click();
    const finding = page.locator('.finding-annotation .finding-card').first();
    await finding.getByRole('button', { name: 'Discuss', exact: true }).click();
    const thread = finding.locator('.finding-thread');
    await thread.getByLabel('Discussion question').fill('Can you explain this offline?');
    await thread.getByRole('button', { name: 'Send', exact: true }).click();
    await thread.getByText('Can you explain this offline?', { exact: true }).waitFor();
    await thread.getByRole('button', { name: /Copy prompt for/ }).click();
    await page.locator('#toast', { hasText: 'Discussion prompt copied' }).waitFor();
  } finally {
    await fs.rm(directory, { recursive: true, force: true });
  }
}

(async () => {
  let finishDiscussion;
  let receiveDiscussion;
  const discussionReply = new Promise((resolve) => { finishDiscussion = resolve; });
  const discussionReceived = new Promise((resolve) => { receiveDiscussion = resolve; });
  const server = makeServer(() => {
    receiveDiscussion();
    return discussionReply;
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const address = server.address();
  const browser = await chromium.launch({ headless: true });
  const context = await browser.newContext({ viewport: { width: 1440, height: 1000 }, permissions: ['clipboard-read', 'clipboard-write'] });
  const page = await context.newPage();
  const errors = [];
  const consoleErrors = [];
  page.on('pageerror', (error) => errors.push(error.message));
  page.on('console', (message) => { if (message.type() === 'error') consoleErrors.push(message.text()); });
  try {
    const artifacts = `http://127.0.0.1:${address.port}/artifacts`;
    await page.goto(`${artifacts}/smoke`);
    await page.getByRole('heading', { name: review.title }).waitFor();
    assert.equal(await page.locator('.review-error').count(), 0);
    assert.equal(await page.locator('.finding-card').count(), 0);
    assert.equal(await page.locator('.thread-composer').count(), 0);
    assert(await page.locator('.persona-name').evaluateAll((names) =>
      names.every((name) => name.scrollHeight <= Math.ceil(parseFloat(getComputedStyle(name).lineHeight))),
    ), 'common reviewer names fit on one line');
    assert.equal(apiRequests.filter((request) => request.pathname === '/api/review/backends').length, 0);
    const fileRow = page.locator('.file-row[title^="src/DiscountPolicy.java"]');
    assert.match(await fileRow.textContent(), /\+8\s*−2/);
    const fileSearch = page.getByRole('searchbox', { name: 'Search changed files' });
    await fileSearch.fill('DiscountPolicy');
    assert.equal(await page.locator('.file-row').count(), 1);
    assert.equal(await page.getByRole('progressbar', { name: 'Files viewed' }).getAttribute('max'), String(smokeReview.diff.files.length));
    await fileSearch.clear();
    await fileSearch.evaluate((element) => element.blur());
    await page.keyboard.press('1');
    await page.getByRole('button', { name: /Security/, pressed: true }).waitFor();
    await page.keyboard.press('0');
    await page.getByRole('button', { name: 'Clean diff', pressed: true }).waitFor();
    await page.getByRole('button', { name: /All/ }).click();
    const findingsOnly = page.getByLabel('Only files with findings');
    await findingsOnly.check();
    assert.equal(await page.locator('.file-row').count(), 1);
    await findingsOnly.uncheck();
    await page.locator('.finding-card').first().waitFor();
    assert((await page.locator('.finding-card').count()) > 0);
    const inlineDiff = page.locator('.diff-card .pierre-host').first();
    await inlineDiff.waitFor();
    assert(await inlineDiff.evaluate((element) =>
      element.localName === 'diffs-container' && element.shadowRoot.adoptedStyleSheets.length > 0
    ), 'diff host loads Pierre layout styles');
    await inlineDiff.locator(".finding-annotation .finding-card").first().waitFor({ timeout: 5000 });
    await page.waitForFunction(() => {
      const host = document.querySelector('.diff-card .pierre-host');
      return Boolean(host?.shadowRoot?.querySelector('[data-line="39"]'));
    });
    const inlineLine = await inlineDiff.evaluate((element) => {
      const line = element.shadowRoot.querySelector('[data-line="39"]');
      return { text: line?.textContent, highlight: line && getComputedStyle(line).boxShadow };
    });
    assert.match(inlineLine.text, /discountPolicy/);
    assert.match(inlineLine.highlight, /3px 0px 0px 0px inset/);
    const clickedSymbol = await inlineDiff.evaluate((host) => {
      const token = [...host.shadowRoot.querySelectorAll('[data-line="39"] span')].find((span) => span.textContent.includes('discountPolicy'));
      if (!token) return false;
      token.dispatchEvent(new MouseEvent('click', { bubbles: true, ctrlKey: true }));
      return true;
    });
    assert(clickedSymbol, `changed symbol token is rendered: ${await inlineDiff.evaluate((host) => [...host.shadowRoot.querySelectorAll('[data-line="39"] span')].map((span) => span.textContent))}`);
    await page.locator('.source-drawer').waitFor();
    await page.waitForFunction(() => document.querySelector('.source-code'));
    const symbolRequest = apiRequests.find((request) => request.pathname === '/api/review/definition' && request.searchParams.get('path') === 'src/OrderService.java');
    assert(symbolRequest, 'symbol click requests a definition in the changed file');
    assert.equal(symbolRequest.searchParams.get('col'), '10', 'symbol click sends the 1-based UTF-16 start column');
    await page.keyboard.press('Escape');
    await page.locator('body').press('j');
    await page.getByRole('button', { name: /Security/ }).click();
    await page.locator('.related-locations .location-chip').first().click();
    const drawer = page.locator('.source-drawer');
    await drawer.waitFor();
    await page.waitForFunction(() => document.querySelector('.source-code, .source-drawer .error'), null, { timeout: 5000 }).catch(async (error) => {
      console.log('SOURCE_FAILURE', JSON.stringify({ url: page.url(), drawer: await drawer.textContent(), requests: await page.evaluate(() => performance.getEntriesByType('resource').map((entry) => entry.name).filter((name) => name.includes('/api/review/'))) }));
      throw error;
    });
    if (await page.locator('.source-drawer .error').count()) throw new Error(await page.locator('.source-drawer .error').textContent());
    assert(await page.locator('.source-code').evaluate((element) =>
      element.localName === 'diffs-container' && element.shadowRoot.adoptedStyleSheets.length > 0
    ), 'source drawer loads Pierre layout styles');
    assert.equal(await page.locator('.source-code').getAttribute('data-target-start'), '118');
    assert.equal(await page.locator('.source-code').getAttribute('data-target-end'), '122');
    await page.waitForFunction(() => document.querySelector('.source-code')?.dataset.targetRendered === 'true', null, { timeout: 5000 }).catch(async (error) => {
      console.log('TARGET_FAILURE', JSON.stringify({ requests: await page.evaluate(() => performance.getEntriesByType('resource').map((entry) => entry.name).filter((name) => name.includes('/api/review/'))), host: await page.locator('.source-code').evaluate((element) => ({ attrs: [...element.attributes].map((attr) => [attr.name, attr.value]), lines: [...(element.shadowRoot?.querySelectorAll('[data-line]') ?? [])].map((line) => line.getAttribute('data-line')).slice(-10), scroll: [...(element.shadowRoot?.querySelectorAll('*') ?? [])].filter((node) => node.scrollHeight > node.clientHeight + 5).map((node) => ({tag:node.tagName,cls:node.className?.toString?.(),scrollTop:node.scrollTop,scrollHeight:node.scrollHeight,clientHeight:node.clientHeight})).slice(0,10) })), errors }));
      throw error;
    });
    const hoverColumn = await page.locator('.source-code').evaluate((host) => {
      const token = [...host.shadowRoot.querySelectorAll('[data-line="118"] span[data-char]')].find((span) => span.textContent.includes('placeholder116'));
      if (!token) return 0;
      const range = document.createRange();
      range.selectNodeContents(token.closest('[data-line]'));
      range.setEndBefore(token);
      const column = range.toString().length + 1;
      token?.dispatchEvent(new PointerEvent('pointermove', { bubbles: true, composed: true, ctrlKey: true, pointerType: 'mouse' }));
      return column;
    });
    assert(hoverColumn > 0, 'source hover token is rendered');
    await page.locator('.source-drawer .hover-card').waitFor();
    const hoverRequest = apiRequests.find((request) => request.pathname === '/api/review/hover' && request.searchParams.get('path') === 'src/OrderController.java');
    assert(hoverRequest, 'modified token hover requests language-server hover');
    assert.equal(hoverRequest.searchParams.get('col'), String(hoverColumn));
    await page.keyboard.press('Escape');
    assert.equal(await drawer.count(), 0);
    const viewed = page.locator('label.viewed input').first();
    await viewed.check();
    assert.equal(await viewed.isChecked(), true);
    assert.equal(await page.getByRole('progressbar', { name: 'Files viewed' }).getAttribute('value'), '1');
    const firstInlineCard = page.locator('.finding-annotation .finding-card').first();
    const flag = firstInlineCard.getByRole('button', { name: 'Flag', exact: true });
    await flag.click();
    await firstInlineCard.locator('button[aria-pressed="true"]').first().waitFor();
    const stored = await page.evaluate((key) => localStorage.getItem(key), `matcha-review-triage:v1:${review.id}`);
    assert(stored, 'triage persisted to localStorage');
    const triage = JSON.parse(stored);
    assert.equal(Object.values(triage.viewedFiles).some(Boolean), true);
    assert.equal(Object.values(triage.findingStatus).includes('flagged'), true);
    await page.reload();
    await page.getByRole('heading', { name: review.title }).waitFor();
    await page.getByRole('button', { name: /Security/ }).click();
    assert.equal(await page.locator('label.viewed input:checked').count(), 1);
    await page.locator('.related-locations .location-chip').first().click();
    await drawer.waitFor();
    await page.locator('.source-code').waitFor();

    const initialWidth = (await drawer.boundingBox()).width;
    const handle = await page.locator('.resize-handle').boundingBox();
    await page.locator('.resize-handle').dispatchEvent('pointerdown', { clientX: handle.x + 4, clientY: handle.y + 80 });
    await page.evaluate(({ x, y }) => window.dispatchEvent(new PointerEvent('pointermove', { clientX: x, clientY: y, bubbles: true })), { x: handle.x - 76, y: handle.y + 80 });
    await page.evaluate(({ x, y }) => window.dispatchEvent(new PointerEvent('pointerup', { clientX: x, clientY: y, bubbles: true })), { x: handle.x - 76, y: handle.y + 80 });
    const resizedWidth = (await drawer.boundingBox()).width;
    assert(resizedWidth > initialWidth + 50, `drawer resizes wider (${initialWidth} → ${resizedWidth})`);
    await page.getByRole('button', { name: 'Expand drawer' }).click();
    assert.equal(await drawer.evaluate((element) => element.classList.contains('expanded')), true);
    await page.getByRole('button', { name: 'Restore drawer width' }).click();
    assert.equal(await drawer.evaluate((element) => element.classList.contains('expanded')), false);
    await page.getByRole('button', { name: 'Go to definition' }).click();
    const definitionCandidates = page.locator('.candidate-list button');
    await definitionCandidates.first().waitFor();
    assert.equal(await definitionCandidates.count(), 2);
    await definitionCandidates.filter({ hasText: 'src/OrderService.java' }).click();
    await page.getByRole('button', { name: 'Go to definition' }).click();
    await page.locator('.breadcrumbs button').filter({ hasText: 'Definition' }).first().click();
    assert((await page.locator('.breadcrumbs button').count()) >= 2);
    await page.locator('.breadcrumbs button').first().click();
    assert.match(await page.locator('.drawer-title strong').textContent(), /OrderController\.java/);
    await page.keyboard.press('Escape');
    assert.equal(await drawer.count(), 0);

    await page.getByRole('button', { name: /All/ }).click();
    const threadFinding = inlineDiff.locator('.finding-annotation .finding-card').first();
    await threadFinding.getByRole('button', { name: 'Discuss', exact: true }).click();
    const thread = threadFinding.locator('.finding-thread');
    await thread.waitFor();
    assert.deepEqual(await thread.getByLabel('Backend', { exact: true }).locator('option').evaluateAll((options) => options.map((option) => option.value)), backends);
    await thread.getByLabel('Model', { exact: true }).locator('option[value="codex-smoke"]').waitFor({ state: 'attached' });
    await thread.getByLabel('Model', { exact: true }).selectOption('codex-smoke');
    assert.equal(apiRequests.filter((request) => request.pathname === '/api/review/backends').length, 1);
    await thread.getByLabel('Discussion question').fill('How should I address this finding?');
    await thread.getByRole('button', { name: 'Send', exact: true }).click();
    await thread.getByText(/Thinking with codex/).waitFor();
    await Promise.race([
      discussionReceived,
      new Promise((_, reject) => setTimeout(() => reject(new Error('Discussion request did not reach mock server')), 5000).unref()),
    ]);
    await thread.getByRole('button', { name: 'Stop', exact: true }).click();
    await thread.getByText('Discussion stopped.').waitFor();
    assert.match(await thread.locator('.thread-message.user').textContent(), /How should I address/);
    await thread.getByRole('button', { name: 'Retry', exact: true }).click();
    await thread.locator('.thread-markdown strong', { hasText: 'Validate ownership' }).waitFor();
    finishDiscussion();
    const discussion = discussionRequests.at(-1);
    assert.equal(discussion.backend, 'codex');
    assert.equal(discussion.model, 'codex-smoke');
    assert.deepEqual(discussion.messages, [{ role: 'user', text: 'How should I address this finding?' }]);
    assert.equal(discussion.anchor.file, 'src/OrderService.java');
    assert.match(await threadFinding.textContent(), /Order ownership is not checked/);
    const companion = page.locator('.diff-card .finding-card').filter({ hasText: 'Include order identifier in validation error' });
    await companion.getByRole('button', { name: 'Discuss', exact: true }).click();
    await companion.locator('.thread-composer').waitFor();
    assert.equal(apiRequests.filter((request) => request.pathname === '/api/review/backends').length, 1);
    await page.getByRole('button', { name: 'Collapse all threads', exact: true }).click();
    const summary = threadFinding.locator('.collapsed-thread');
    await summary.waitFor();
    await companion.locator('.collapsed-thread').waitFor();
    assert.equal((await threadFinding.boundingBox()).height, 34);
    assert.equal(await threadFinding.locator('textarea').count(), 0);
    await summary.getByRole('button', { name: 'Expand', exact: true }).click();
    await threadFinding.getByRole('button', { name: 'Resolve', exact: true }).click();
    await summary.waitFor();
    assert.match(await summary.textContent(), /Resolved.*2 msgs/);
    await companion.getByRole('button', { name: 'Expand', exact: true }).click();
    await companion.getByRole('button', { name: 'Dismiss', exact: true }).click();
    await companion.waitFor({ state: 'hidden' });
    await page.getByRole('heading', { name: review.title }).click();
    await page.keyboard.press('0');
    assert.equal(await page.locator('.finding-card').count(), 0);

    await checkLayout(page, artifacts);
    await checkV2(page, artifacts);
    const apiRequestCount = apiRequests.length;
    await checkOffline(page);
    assert.equal(apiRequests.length, apiRequestCount, 'file artifact makes no live review calls');
    assert.deepEqual(errors, []);
    assert.deepEqual(consoleErrors, []);
    console.log('PASS review browser smoke: wide 2-column diff, 2-line risk switcher, noise fold, inline metric bars with hunk clamping, signal cards, responsive Uji layout, lazy diffs, triage lifecycle, agent discussion, LSP navigation and source drawer');
  } finally {
    finishDiscussion();
    await browser.close();
    if (server.listening) await new Promise((resolve) => server.close(resolve));
  }
})().catch((error) => { console.error(error); process.exit(1); });

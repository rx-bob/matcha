const { chromium } = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const path = require('node:path');
const http = require('node:http');

const root = path.resolve(__dirname, '../..');
const client = path.join(root, 'client');
const review = JSON.parse(require('node:fs').readFileSync(path.join(root, 'examples/sample_review.json'), 'utf8'));
const smokeReview = structuredClone(review);
smokeReview.diff.rawPatch = smokeReview.diff.rawPatch.replace('@@ -39,2 +39,5 @@', '@@ -39,1 +39,4 @@');
smokeReview.reviews[0].findings[0].anchor.startLine = 39;
smokeReview.reviews[0].findings[0].anchor.endLine = 41;
const payload = JSON.stringify(smokeReview).replace(/</g, '\\u003c');

function json(response, value) {
  response.writeHead(200, { 'content-type': 'application/json', 'cache-control': 'no-store' });
  response.end(JSON.stringify(value));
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

function makeServer() {
  const html = `<!doctype html><html><head><meta charset="utf-8"><link rel="stylesheet" href="/review.css"></head><body><div id="review-root"></div><script id="review-data" type="application/json">${payload}</script><script src="/review.js"></script></body></html>`;
  return http.createServer(async (request, response) => {
    const url = new URL(request.url, 'http://localhost');
    if (url.pathname.startsWith('/api/review/')) apiRequests.push(url);
    if (url.pathname.startsWith('/artifacts/')) {
      response.writeHead(200, { 'content-type': 'text/html; charset=utf-8' });
      response.end(html);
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
    response.writeHead(404);
    response.end();
  });
}

(async () => {
  server = makeServer();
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
    await page.goto(`http://127.0.0.1:${address.port}/artifacts/smoke`);
    await page.getByRole('heading', { name: review.title }).waitFor();
    assert.equal(await page.locator('.review-error').count(), 0);
    assert.equal(await page.locator('.finding-card').count(), 0);
    await page.getByRole('button', { name: /All/ }).click();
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
      return { text: line?.textContent, highlight: line?.style.boxShadow };
    });
    assert.match(inlineLine.text, /discountPolicy/);
    assert.match(inlineLine.highlight, /3px 0px inset/);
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
    const flag = page.locator('.findings-rail .finding-actions button', { hasText: 'Flag' }).first();
    await flag.click();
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
    assert.deepEqual(errors, []);
    assert.deepEqual(consoleErrors, []);
    console.log('PASS review browser smoke: diff annotations, clean/All, j navigation, triage persistence, related locations, drawer resize/expand/Escape/breadcrumbs/multiple targets');
  } finally {
    if (server?.listening) await new Promise((resolve) => server.close(resolve));
    await browser.close();
  }
})().catch((error) => { console.error(error); process.exit(1); });

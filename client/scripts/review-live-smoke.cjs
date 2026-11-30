const assert = require('node:assert/strict');
const { spawn, spawnSync } = require('node:child_process');
const { once } = require('node:events');
const fs = require('node:fs/promises');
const net = require('node:net');
const os = require('node:os');
const path = require('node:path');
const { chromium } = require('playwright');

const repo = path.resolve(__dirname, '../..');
const binary = path.resolve(process.env.MATCHA_BINARY || path.join(repo, 'zig-out/bin/matcha'));
const revision = 'a'.repeat(40);
const folder = 'src/main/java/demo';
const servicePath = folder + '/OrderService.java';
const policyPath = folder + '/DiscountPolicy.java';
const serviceLine = '        return DiscountPolicy.discount(amount);';
const service = ['package demo;', 'public class OrderService {', '    public int order(int amount) {', serviceLine, '    }', '}'].join('\n') + '\n';
const policy = 'package demo;\npublic class DiscountPolicy {\n    public static int discount(int amount) { return amount / 10; }\n}\n';
const delay = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function fixture(root, mode, js, css) {
  const checkout = path.join(root, mode);
  await fs.mkdir(path.join(checkout, folder), { recursive: true });
  await fs.mkdir(path.join(checkout, '.git'));
  await fs.writeFile(path.join(checkout, servicePath), service);
  await fs.writeFile(path.join(checkout, policyPath), policy);
  const marker = mode === 'maven' ? 'pom.xml' : 'build.gradle';
  const build = mode === 'maven'
    ? '<project xmlns="http://maven.apache.org/POM/4.0.0"><modelVersion>4.0.0</modelVersion><groupId>demo</groupId><artifactId>orders</artifactId><version>1</version><properties><maven.compiler.source>17</maven.compiler.source><maven.compiler.target>17</maven.compiler.target></properties></project>'
    : "plugins { id 'java' }\n";
  await fs.writeFile(path.join(checkout, marker), build);
  const rawPatch = [
    'diff --git a/' + servicePath + ' b/' + servicePath,
    '--- a/' + servicePath,
    '+++ b/' + servicePath,
    '@@ -1,6 +1,6 @@',
    ...service.trimEnd().split('\n').flatMap((line) => line === serviceLine
      ? ['-        return amount;', '+' + line]
      : [' ' + line]),
    '',
  ].join('\n');
  const review = {
    schemaVersion: 1,
    id: 'live-' + mode,
    title: 'Orders ' + mode,
    project: 'orders',
    generatedAt: '2026-01-01T00:00:00Z',
    source: { kind: 'commit_range', repoRoot: checkout, checkoutRoot: checkout, baseRef: 'base', baseSha: 'b'.repeat(40), headRef: 'HEAD', headSha: revision, commits: [] },
    diff: { rawPatch, files: [{ oldPath: servicePath, newPath: servicePath, status: 'modified', additions: 1, deletions: 1 }] },
    reviews: [],
  };
  const payload = JSON.stringify(review).replace(/</g, '\\u003c');
  await fs.writeFile(path.join(root, mode + '.html'), '<!doctype html><html lang="en"><head><meta charset="utf-8"><style>' + css + '</style></head><body><div id="review-root"></div><script type="application/json" id="review-data">' + payload + '</script><script>' + js + '</script></body></html>');
}

async function pickPort() {
  const listener = net.createServer();
  listener.listen(0, '127.0.0.1');
  await once(listener, 'listening');
  const { port } = listener.address();
  await new Promise((resolve) => listener.close(resolve));
  return port;
}

async function until(request, accept, timeout = 90_000) {
  const deadline = Date.now() + timeout;
  let last;
  while (Date.now() < deadline) {
    last = await request();
    if (accept(last)) return last;
    await delay(250);
  }
  assert.fail('Timed out waiting for language server: ' + JSON.stringify(last));
}

async function main() {
  const probe = spawnSync('sh', ['-c', 'command -v jdtls']);
  assert.equal(probe.status, 0, 'Set PATH to include jdtls before running this test');
  await fs.access(binary);
  const root = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'matcha-live-')));
  let child;
  let browser;
  try {
    const [js, css] = await Promise.all(['review.js', 'review.css'].map((name) => fs.readFile(path.join(repo, 'assets/client', name), 'utf8')));
    for (const mode of ['maven', 'gradle']) await fixture(root, mode, js, css);
    const bin = path.join(root, 'bin');
    await fs.mkdir(bin);
    await fs.writeFile(path.join(bin, 'git'), '#!/bin/sh\ncase "$*" in *"status --porcelain=v2"*) printf "%s\\n" "# branch.oid ' + revision + '" "# branch.head (detached)" ;; *) exit 2 ;; esac\n', { mode: 0o700 });
    const port = await pickPort();
    const base = 'http://127.0.0.1:' + port;
    child = spawn(binary, ['serve', root, '--host', '127.0.0.1', '--port', String(port)], {
      env: { ...process.env, PATH: bin + path.delimiter + process.env.PATH, XDG_CACHE_HOME: path.join(root, 'cache') },
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let serverOutput = '';
    child.stdout.on('data', (chunk) => { serverOutput += chunk.toString(); });
    child.stderr.on('data', (chunk) => { serverOutput += chunk.toString(); });
    await until(async () => serverOutput, (value) => value.includes('listening on'), 5000);
    const chrome = process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE || (process.platform === 'darwin'
      ? '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
      : undefined);
    browser = await chromium.launch(chrome ? { executablePath: chrome } : {});
    for (const mode of ['maven', 'gradle']) {
      const endpoint = async (kind, params) => {
        const result = await fetch(base + '/api/review/' + kind + '?' + new URLSearchParams({ artifact: mode + '.html', ...params }));
        assert(result.ok, await result.clone().text());
        return result.json();
      };
      const started = await until(() => endpoint('status', { warm: '1' }), (value) => ['ready', 'unavailable'].includes(value.lsp.state));
      assert.equal(started.lsp.state, 'ready', JSON.stringify(started));
      await until(() => endpoint('definition', { path: servicePath, line: '4', col: String(serviceLine.indexOf('DiscountPolicy') + 1) }),
        (value) => value.locations?.some((target) => target.path === policyPath));
      const page = await browser.newPage();
      const pageErrors = [];
      page.on('pageerror', (error) => pageErrors.push(error.message));
      await page.goto(base + '/artifacts/' + mode + '.html');
      const tree = page.getByRole('region', { name: 'Changed files' });
      const directories = tree.locator('summary');
      assert.deepEqual(await directories.allTextContents(), ['src', 'main', 'java', 'demo']);
      const changedFile = tree.locator('.file-name');
      assert.equal(await changedFile.textContent(), 'OrderService.java');
      await directories.first().click();
      await changedFile.waitFor({ state: 'hidden' });
      await directories.first().click();
      await changedFile.waitFor({ state: 'visible' });
      await page.getByRole('button', { name: 'Inspect symbols' }).click();
      await page.locator('.pierre-host [data-line="4"] [data-char]').filter({ hasText: /^DiscountPolicy\.?$/ }).last().click({ timeout: 15_000 });
      await page.locator('.drawer-title strong').filter({ hasText: policyPath }).waitFor({ timeout: 15_000 });
      await page.locator('.source-code').waitFor();
      assert.deepEqual(pageErrors, []);
      await page.close();
      console.log('PASS ' + mode + ' review browser to JDT LS definition');
    }
  } finally {
    await browser?.close();
    if (child && child.exitCode === null) {
      const exited = once(child, 'exit');
      child.kill('SIGTERM');
      await exited;
    }
    await fs.rm(root, { recursive: true, force: true });
  }
}

main().catch((error) => { console.error(error); process.exitCode = 1; });

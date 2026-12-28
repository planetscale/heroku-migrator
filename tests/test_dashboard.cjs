// Requires Node 20+, playwright-core and Chrome. No server or databases needed.
// npm install --prefix /tmp/migrator-tests playwright-core
// NODE_PATH=/tmp/migrator-tests/node_modules node --test tests/test_dashboard.cjs
const { test, before, after } = require('node:test');
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { chromium } = require('playwright-core');

const dashboard = readFileSync(require.resolve('../status-server/dashboard.html'), 'utf8');
const ready = { phase: 'replicating', state: 'running', cutover_readiness: { level: 'ready' } };
const switched = { phase: 'switched', state: 'writes_revoked' };
let browser;
before(async () => { browser = await chromium.launch({ channel: 'chrome' }); });
after(async () => { await browser?.close(); });

async function open(t, initial) {
  const page = await browser.newPage();
  const errors = [];
  page.on('pageerror', err => errors.push(err.message));
  t.after(async () => {
    await page.close();
    assert.deepEqual(errors, []);
  });
  page.setDefaultTimeout(5000);
  const api = { status: initial, posts: [] };
  await page.route('**/*', async route => {
    const request = route.request();
    const url = new URL(request.url());
    if (url.pathname === '/') return route.fulfill({ contentType: 'text/html', body: dashboard });
    if (request.method() === 'POST') api.posts.push(url);
    if (api[url.pathname]) return api[url.pathname](route);
    return route.fulfill({ json: url.pathname === '/status' ? api.status : { success: true } });
  });
  await page.clock.install();
  await page.goto('http://migrator.test/');
  await page.waitForSelector('#steps li');
  const update = async status => {
    api.status = status;
    await page.evaluate(() => refreshStatus());
  };
  const action = name => page.click('[data-action="' + name + '"]');
  return { page, api, update, action };
}

test('normal and override cutover warn that other roles can still write', async t => {
  const { page, api, action, update } = await open(t, ready);
  async function checkWarning(name) {
    assert.match(await page.innerText('#content'), /Stop writes from other roles/);
    await action(name);
    const text = await page.innerText('#consequences');
    assert.match(text, /HEROKU_URL/);
    assert.match(text, /Stop writes from other roles/);
    await page.click('#cancel');
  }
  await checkWarning('switch-traffic');
  await update({ ...ready, cutover_readiness: {
    level: 'warning', can_force: true, soft_blockers: ['replication_not_healthy']
  } });
  await checkWarning('switch-traffic?force=1');
  await update(switched);
  assert.match(await page.innerText('#intro'), /Keep other Heroku writers paused/);
  await action('revert-switch');
  assert.match(await page.innerText('#consequences'), /role in HEROKU_URL/);
  assert.deepEqual(api.posts, []);
});

test('lost switch response is reconciled without replaying the POST', async t => {
  const { page, api, action } = await open(t, ready);
  api['/switch-traffic'] = route => {
    api.status = switched;
    return route.abort();
  };
  await action('switch-traffic');
  await page.click('#accept');
  await page.waitForSelector('#verifyButton');
  assert.equal(await page.isVisible('#result'), false);
  assert.equal(api.posts.length, 1);
});

test('stale status closes confirmation and disables actions until the next poll', async t => {
  const { page, api, action } = await open(t, switched);
  await action('cleanup');
  let release;
  const held = new Promise(resolve => { release = resolve; });
  api['/status'] = async route => { await held; await route.abort(); };
  const pending = page.waitForRequest('**/status');
  await page.clock.fastForward(5100);
  await pending;
  await page.clock.fastForward(16000);
  await page.waitForSelector('#offline');
  assert.equal(await page.isVisible('#confirm'), false);
  assert(await page.locator('#content').evaluate(el => el.inert));
  delete api['/status'];
  release();
  await page.clock.fastForward(6000);
  await page.waitForSelector('#offline', { state: 'hidden' });
  assert.deepEqual(api.posts, []);
});

test('a warning change invalidates consent even when severity stays the same', async t => {
  const warning = reason => ({ ...ready, cutover_readiness: {
    level: 'warning', can_force: true, soft_blockers: [reason]
  } });
  const { page, api, update, action } = await open(t, warning('deferred_indexes_not_rebuilt (1)'));
  await action('switch-traffic?force=1');
  await update(warning('replication_not_healthy'));
  assert.equal(await page.isVisible('#confirm'), false);
  assert.deepEqual(api.posts, []);
  await action('switch-traffic?force=1');
  await page.click('#accept');
  await page.waitForFunction(() => !document.getElementById('content').inert);
  assert.deepEqual(JSON.parse(api.posts[0].searchParams.get('reviewed')), ['replication_not_healthy']);
});

test('verification retries reads only', async t => {
  const { page, api } = await open(t, switched);
  let reads = 0;
  api['/verify-output'] = route => ++reads === 1 ? route.abort() : route.fulfill({
    json: { running: false, result: 'passed', output: 'OK' }
  });
  await page.click('#verifyButton');
  await page.getByText('All checks passed').waitFor();
  assert.equal(reads, 2);
  assert.deepEqual(api.posts.map(url => url.pathname), ['/verify']);
});

test('copy estimates never report completion based on enrollment', async t => {
  const { page, update } = await open(t, ready);
  for (const estimate_mode of ['table_ratio_estimate', 'target_size_estimate']) {
    await update({
      phase: 'copying', state: 'initial_copy', bucardo: { initial_copy_phase: 'in-progress' },
      progress_signals: {
        byte_weighted: { estimate_mode, copied_bytes: 100, total_bytes: 100, percent: 100 },
        table_phase: { tables_completed: 2, total_tables: 2 }
      }
    });
    assert.doesNotMatch(await page.innerText('#progress'), /100%|2 of 2/);
    assert.doesNotMatch(await page.textContent('#metrics'), /100%/);
  }
});

test('logs and details show failures and link to recovery', async t => {
  const { page, update } = await open(t, ready);
  await page.click('a[href="#logs"]');
  await update({ phase: 'error', state: 'setup_failed' });
  for (const view of ['logs', 'details']) {
    await page.click('nav a[href="#' + view + '"]');
    assert(await page.isVisible('#phaseLink'));
    assert.match(await page.innerText('#phaseLink'), /setup failed/);
  }
  await page.click('#phaseLink');
  await page.waitForSelector('[data-action="abort"]');
});

test('skipped indexes stay visible after cutover, cleanup and reload', async t => {
  const { page, api, update } = await open(t, { ...ready, index_rebuild: { failed: 1 } });
  await update(switched);
  assert.match(await page.innerText('#steps'), /Indexes incomplete/);
  await update({ phase: 'completed', unbuilt_indexes: 1 });
  await page.reload();
  await page.getByText('Indexes incomplete').waitFor();
  api.status = switched;
  await page.reload();
  await page.getByText('Index status unknown').waitFor();
});

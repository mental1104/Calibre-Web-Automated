/* 在 category_full_app 合成书库验证访问记录、账号隔离、排序与浏览器退出事件。 */
const {chromium, request} = require('playwright');
const assert = require('node:assert/strict');
const base = process.env.RECENT_READING_TEST_URL || 'http://127.0.0.1:18091';

/** 通过真实登录表单认证 username，返回拥有独立 Cookie 的 HTTP 客户端。 */
async function login(username) {
  const client = await request.newContext();
  const html = await (await client.get(base + '/login')).text();
  const token = html.match(/name="csrf_token"\s+value="([^"]+)"/)[1];
  const response = await client.post(base + '/login', {
    form: {username, password: 'fixture-password', csrf_token: token}, maxRedirects: 0
  });
  assert.equal(response.status(), 302);
  return client;
}

/** 查询 client 当前账号的分类书库；query 指明排序、搜索和分页，返回服务端书籍列表。 */
async function books(client, query = '') {
  const params = new URLSearchParams(query);
  if (!params.has('limit')) params.set('limit', '100');
  const response = await client.get(base + '/api/mobile/v1/libraries/books/books?' + params);
  assert.equal(response.status(), 200, await response.text());
  return (await response.json()).rows;
}

/** 从 html 中读取访问标记的 name 属性；返回已由模板转义的简单标量值。 */
function attribute(html, name) {
  const value = html.match(new RegExp('data-' + name + '="([^"]+)"'));
  assert.ok(value, name);
  return value[1];
}

/** 等待 page 通过公开查询观察到 id 排在首位，不依赖卸载中的 Beacon 响应事件。 */
async function firstBook(page, id) {
  await page.waitForFunction(async expected => {
    const response = await fetch('/api/mobile/v1/libraries/books/books?limit=1');
    return response.ok && (await response.json()).rows[0]?.id === expected;
  }, id);
}

/** 执行公开 HTTP 与真实浏览器场景；失败抛出断言，始终释放浏览器和客户端。 */
async function main() {
  const admin = await login('category-smoke-admin');
  const viewer = await login('management-viewer');
  const device = await login('category-smoke-admin');
  const browser = await chromium.launch({args: ['--no-sandbox']});
  try {
    const baseline = await books(admin);
    const viewerBaseline = (await books(viewer)).map(book => book.id);
    const [a, b] = baseline.slice(-2);
    const html = await (await admin.get(base + '/book/' + a.id)).text();
    assert.equal((await books(admin))[0].id, a.id);
    await admin.get(base + '/book/' + b.id);
    assert.equal((await books(admin))[0].id, b.id);
    const form = {owner: attribute(html, 'owner'), uuid: a.uuid, csrf_token: attribute(html, 'csrf')};
    assert.equal((await admin.post(base + '/book/' + a.id + '/access', {form})).status(), 204);
    assert.equal((await books(admin))[0].id, a.id, 'Leaving the older tab must update recency');
    assert.deepEqual((await books(viewer)).map(book => book.id), viewerBaseline);
    // 另一台设备使用原生 JSON 协议，网页与原生端读取同一份服务器账号记录。
    const accessURL=base+'/api/mobile/v1/books/'+b.id+'/access';
    const state=await device.get(accessURL);
    assert.equal(state.status(),200);
    const snapshot=await state.json();
    const saved=await device.put(accessURL,{headers:{'X-CSRFToken':snapshot.csrf_token},data:{book_uuid:b.uuid}});
    assert.equal(saved.status(),200);
    assert.equal((await books(admin))[0].id,b.id);
    assert.equal((await (await admin.get(accessURL)).json()).accessed_at,(await saved.json()).accessed_at);
    assert.equal((await (await viewer.get(accessURL)).json()).accessed_at,null);
    assert.equal((await device.put(accessURL,{headers:{'X-CSRFToken':snapshot.csrf_token},data:{book_uuid:a.uuid}})).status(),409);
    // 恢复 a 为最近一本，后续验证传统网页排序和退出行为。
    assert.equal((await admin.post(base+'/book/'+a.id+'/access',{form})).status(),204);
    assert.equal((await admin.post(base + '/book/' + a.id + '/access', {form: {...form, owner: '999'}})).status(), 403);
    assert.equal((await admin.post(base + '/book/' + a.id + '/access', {form: {...form, uuid: 'replaced'}})).status(), 404);
    assert.equal((await admin.post(base + '/book/' + a.id + '/access', {form: {owner: form.owner, uuid: a.uuid}})).status(), 400);
    const sorted = await books(admin, 'sort=title');
    assert.deepEqual(sorted.map(book => book.title), [...sorted.map(book => book.title)].sort());
    assert.deepEqual((await books(admin, 'offset=1&limit=2')).map(book => book.id), (await books(admin)).slice(1,3).map(book => book.id));
    const oldList = await (await admin.get(base + '/newest/recentread')).text();
    assert.ok(oldList.indexOf('id="books" data-managed-book-id="' + a.id + '"') < oldList.indexOf('id="books" data-managed-book-id="' + b.id + '"'));

    const context = await browser.newContext();
    const page = await context.newPage();
    const errors = [];
    page.on('pageerror', error => errors.push(error.message));
    await page.goto(base + '/login');
    await page.locator('[name="username"]').fill('category-smoke-admin');
    await page.locator('[name="password"]').fill('fixture-password');
    await Promise.all([page.waitForURL('**/libraries/books'), page.locator('[type="submit"]').first().click()]);
    await page.waitForLoadState('load');
    await page.waitForFunction(() => document.querySelector('#category-library').getAttribute('aria-busy') === 'false');
    assert.equal(await page.locator('#category-sort').inputValue(), 'recentread');
    await page.locator('#category-sort').selectOption('title');
    await page.waitForFunction(() => document.querySelector('#category-library').getAttribute('aria-busy') === 'false');
    assert.equal(await page.locator('.category-card-title').first().textContent(), sorted[0].title);
    await page.goto(base + '/book/' + a.id);
    await admin.get(base + '/book/' + b.id);
    await page.goto(base + '/libraries/books');
    await firstBook(page, a.id);
    assert.equal((await books(admin))[0].id, a.id);

    // TXT 走独立阅读模板，证明退出记录不依赖 PDF/EPUB 进度初始化。
    const reader = baseline.find(book => book.title.startsWith('Batch-'));
    await page.goto(base + '/read/' + reader.id + '/txt');
    assert.equal((await books(admin))[0].id, reader.id);
    await admin.get(base + '/book/' + b.id);
    await page.goto(base + '/libraries/books');
    await firstBook(page, reader.id);
    assert.equal((await books(admin))[0].id, reader.id);
    // 一个页面阅读后，另一页面恢复前台应重新加载共享排序，而不是仅保留旧 DOM。
    await page.locator('#category-books .category-card').first().waitFor();
    const otherPage=await context.newPage();
    await otherPage.goto(base+'/book/'+b.id);
    await page.bringToFront();
    await page.waitForFunction(id=>document.querySelector('#category-books .category-card')?.dataset.managedBookId===String(id),b.id);
    await otherPage.close();

    assert.deepEqual(errors, []);
    await context.close();
    console.log('PASS: entry/exit recency, independent TXT reader, private accounts, CSRF, stale identity, stable pagination, manual sorting and real browser beacons');
  } finally {
    await browser.close();
    await admin.dispose();
    await viewer.dispose();
    await device.dispose();
  }
}
main().catch(error => {console.error(error); process.exitCode = 1;});

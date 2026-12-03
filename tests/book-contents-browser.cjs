/* Use only the isolated Flask fixture; never point this write test at production. */
const {chromium} = require('playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const base = process.env.CONTENTS_TEST_URL || 'http://127.0.0.1:18092';
async function main() {
  const browser = await chromium.launch({headless:true,...(process.env.BROWSER_EXECUTABLE ? {executablePath:process.env.BROWSER_EXECUTABLE} : {})});
  try {
    const page = await browser.newPage({viewport:{width:1280,height:900}});
    const errors = [];page.on('pageerror', error => errors.push(error.message));
    page.on('dialog', dialog => dialog.accept());
    await page.goto(base+'/books/1/contents');
    const fixture = await (await page.request.get(base+'/api/mobile/v1/books/1/contents')).json();
    assert.equal(fixture.book_uuid,'fixture-real-book','Refusing writes outside the isolated contents fixture');
    await page.waitForFunction(() => document.querySelectorAll('#contents-rows tr').length === 55);
    assert.equal(await page.locator('#contents-save').isEnabled(), true);
    assert.equal(await page.locator('#contents-rows select').evaluateAll(nodes => nodes.filter(node => !node.value).length), 0);
    await page.screenshot({path:'/tmp/calibre-three-contents-desktop.png'});
    await page.setViewportSize({width:390,height:844});
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= 390), true);
    assert.equal(await page.locator('#contents-rows tr').first().evaluate(node => getComputedStyle(node).display), 'grid');
    await page.screenshot({path:'/tmp/calibre-three-contents-phone.png'});
    await page.setViewportSize({width:1280,height:900});
    await page.locator('#contents-rows tr').first().locator('input').first().fill('目录编辑与恢复验收');
    let loseAck = true;const operations = [];
    await page.route('**/api/mobile/v1/books/1/contents', async route => {
      if (route.request().method() !== 'PUT') return route.continue();
      operations.push(route.request().postDataJSON().operation_id);
      if (loseAck) {loseAck = false;await route.fetch();return route.abort('connectionfailed');}
      return route.continue();
    });
    await page.locator('#contents-save').click();
    await page.waitForFunction(() => document.getElementById('contents-save').textContent.includes('核对并重试'));
    await page.reload();
    await page.waitForFunction(() => document.getElementById('contents-status').textContent.includes('尚未确认'));
    assert.equal(await page.locator('#contents-rows input').first().inputValue(), '目录编辑与恢复验收');
    assert.equal(await page.locator('#contents-rows input').first().isDisabled(), true);
    await page.locator('#contents-save').click();
    await page.waitForFunction(() => document.getElementById('contents-status').textContent.includes('已同步 55'));
    assert.equal(operations.length, 2);assert.equal(operations[0],operations[1]);
    await page.goto(base+'/reader');
    const navigation = await page.evaluate(async () => {
      const data = await (await fetch('/sample.epub')).arrayBuffer();
      window.contentsBook = ePub(data);await contentsBook.ready;
      const navigation = await contentsBook.loaded.navigation;
      const flat = [];
      function visit(items) {for (const item of items) {flat.push(item);visit(item.subitems || []);}}
      visit(navigation.toc);
      for (const item of flat) {
        const [path,anchor] = item.href.split('#');
        const doc = await contentsBook.load(path);
        if (anchor && !doc.getElementById(decodeURIComponent(anchor))) throw new Error('Missing EPUB target: '+item.label);
      }
      window.contentsRendition = contentsBook.renderTo('viewer',{width:600,height:800,flow:'scrolled-doc'});
      await contentsRendition.display(flat[4].href);
      return {count:flat.length,first:flat[0].label,rendered:contentsRendition.getContents().length > 0};
    });
    assert.equal(navigation.count,55);assert.equal(navigation.first,'目录编辑与恢复验收');assert.equal(navigation.rendered,true);
    assert.deepEqual(errors,[]);
    const result = {entries:55,allTargetsResolved:true,epubjsRendered:true,phoneNoOverflow:true,uncertainWriteRecovered:true,originalOperationReused:true};
    fs.writeFileSync('/tmp/calibre-three-contents-browser.json',JSON.stringify(result,null,2));console.log(result);
  } finally {await browser.close();}
}
main().catch(error => {console.error(error);process.exitCode = 1;});

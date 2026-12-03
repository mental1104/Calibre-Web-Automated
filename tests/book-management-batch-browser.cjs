/* 真实 31 本资料验证跨加载页、分批执行、重复卡片以及未知网络结果的保守处理。 */
const {chromium}=require('playwright');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const base='http://127.0.0.1:18090';
/** 等待 page 工具栏显示 count 个唯一书目，不用 DOM 重复卡片数量冒充选择数。 */
async function selected(page,count){await page.waitForFunction(value=>document.querySelector('[data-selection-count]')?.textContent==='已选择 '+value+' 本',count);}
/** 对当前已选集合从公共菜单执行 name 指定的动作。 */
async function action(page,name){await page.locator('[data-selection-actions]').click();await page.getByRole('menuitem',{name,exact:true}).click();}
/** 在完整应用的隔离资料上验证超过单批上限的操作和搜索/菜单边界。 */
async function main(){
 const browser=await chromium.launch({args:['--no-sandbox']});let page;
 try{
  const context=await browser.newContext({viewport:{width:1280,height:900}});page=await context.newPage();const errors=[],failed=[];
  page.on('pageerror',error=>errors.push(error.message));page.on('response',response=>{if(response.status()>=500)failed.push(response.url());});
  await page.goto(base+'/login');await page.locator('#username').fill('category-smoke-admin');await page.locator('#password').fill('fixture-password');await page.locator('button[name="submit"]').click();await page.waitForURL('**/libraries/books');
  await page.goto(base+'/libraries/books?q=Batch');await page.waitForFunction(()=>document.querySelectorAll('.book-manageable').length===30);
  const query=page.locator('#category-query');await query.focus();await page.keyboard.press('Control+a');assert.equal(await page.locator('.book-is-selected').count(),0);
  await page.locator('#category-heading').click();await page.keyboard.press('Control+a');await selected(page,30);
  await page.locator('#category-more').click();await page.waitForFunction(()=>document.querySelectorAll('.book-manageable').length===31);await selected(page,30);
  await page.locator('#category-heading').click();await page.keyboard.press('Control+a');await selected(page,31);
  await action(page,'加入收藏');await page.locator('[data-feedback-title]').filter({hasText:'已确认 31 / 31 本'}).waitFor();await page.waitForFunction(()=>document.querySelector('#category-library').getAttribute('aria-busy')==='false');
  const favorites=await (await page.request.get(base+'/api/mobile/v1/favorites?search=Batch&limit=100')).json();assert.equal(favorites.total,31);
  // 模拟推荐区重复出现同一本资料，Shift 终点仍按书籍身份而不是 DOM 对象定位。
  await page.locator('#category-more').click();await page.waitForFunction(()=>document.querySelectorAll('.book-manageable').length===31);
  const originals=await page.locator('.book-manageable').evaluateAll(nodes=>nodes.map(node=>({id:node.dataset.managedBookId,uuid:node.dataset.managedBookUuid})));
  await page.locator('.book-manageable').nth(1).locator('a').click({modifiers:['Control']});
  await page.evaluate(()=>{const card=document.querySelector('.book-manageable').cloneNode(true);card.id='management-duplicate-fixture';document.querySelector('#category-books').append(card);});
  await page.locator('#management-duplicate-fixture a').click({modifiers:['Shift']});await selected(page,2);
  await page.locator('#category-heading').click();await page.keyboard.press('Control+a');await selected(page,31);
  await page.setViewportSize({width:1280,height:420});await page.locator('[data-selection-actions]').click();await page.getByRole('menuitem',{name:'永久删除…',exact:true}).waitFor();
  const menu=page.locator('.book-actions-menu');assert.ok(await menu.evaluate(node=>node.scrollHeight>node.clientHeight));await menu.evaluate(node=>{node.scrollTop=node.scrollHeight;});assert.equal(await menu.isVisible(),true);await page.keyboard.press('Escape');
  // 传输失败不伪报成功，也不自动重放；恢复后仍需用户明确再次选择目标状态。
  await context.route('**/api/mobile/v1/book-management/execute',route=>route.abort());await action(page,'取消收藏');
  await page.locator('[data-feedback-title]').filter({hasText:'已确认 0 / 31 本'}).waitFor();await selected(page,31);assert.ok((await page.locator('.book-management-feedback').innerText()).includes('结果未确认'));
  await context.unroute('**/api/mobile/v1/book-management/execute');await action(page,'取消收藏');await page.locator('[data-feedback-title]').filter({hasText:'已确认 31 / 31 本'}).waitFor();
  assert.equal((await (await page.request.get(base+'/api/mobile/v1/favorites?search=Batch&limit=100')).json()).total,0);
  await page.setViewportSize({width:1280,height:900});await page.locator('.book-manageable').first().locator('a').click({modifiers:['Control']});await selected(page,1);
  await query.fill('no-batch-result-exists');await page.locator('#category-empty-title').filter({hasText:'没有匹配的资料'}).waitFor();await page.locator('.book-selection-bar').waitFor({state:'hidden'});
  assert.deepEqual(errors,[]);assert.deepEqual(failed,[]);
  const result={passed:true,checks:['Ctrl+A is scoped to loaded books and ignores input','appended page preserves existing selection','31-book command crosses 25-item execution chunks','duplicate cards share one identity and Shift range','scrollable menu stays open on short screens','unknown transport result keeps all unconfirmed targets','explicit retry restores requested state','search replacement clears removed targets'],bookCount:originals.length,pageErrors:errors,serverErrors:failed};
  fs.writeFileSync('/proof/batch-result.json',JSON.stringify(result,null,2));console.log(JSON.stringify(result));
 }catch(error){if(page)await page.screenshot({path:'/proof/batch-failure.png',animations:'disabled'});throw error;}finally{await browser.close();}
}
main().catch(error=>{console.error(error);process.exitCode=1;});

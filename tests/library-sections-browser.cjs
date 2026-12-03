/* 完整应用上的栏目交互验收：实际登录、响应布局、搜索取消、离线重试和键盘导航。 */
const {chromium}=require('playwright');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const base='http://127.0.0.1:18089';

/** 断言 page 的顶部栏目未被工具栏或正文覆盖，并在 width 窄屏中全部可见。 */
async function layout(page,width){
 await page.waitForFunction(()=>document.querySelector('#category-library')?.getAttribute('aria-busy')==='false');
 const boxes=await page.evaluate(()=>({
  header:document.querySelector('body > .navbar').getBoundingClientRect().toJSON(),
  bar:document.querySelector('.library-sections-shell').getBoundingClientRect().toJSON(),
  content:document.querySelector('#category-library').getBoundingClientRect().toJSON(),
  links:[...document.querySelectorAll('[data-category-link]')].map(link=>link.getBoundingClientRect().toJSON())
 }));
 assert.ok(boxes.bar.top>=boxes.header.bottom-1,'Section navigation overlaps toolbar');
 assert.ok(boxes.content.top>=boxes.bar.bottom-1,'Content overlaps section navigation');
 assert.ok(boxes.content.top<=boxes.bar.bottom+2,'Content has a duplicated toolbar offset');
 assert.ok(boxes.content.right<=width+1,'Content overflows viewport');
 for(const link of boxes.links){assert.ok(link.left>=-1 && link.right<=width+1,'Section is clipped');assert.ok(link.height>=44,'Section touch target is too small');}
 assert.equal(boxes.links.length,4);
}

/** 从真实服务端获取新令牌，重置合成资料与四类开关，保持测试可重复。 */
async function reset(page){
 const capability=await (await page.request.get(base+'/api/mobile/v1/libraries')).json(),headers={'X-CSRFToken':capability.csrf_token};
 assert.equal((await page.request.put(base+'/api/mobile/v1/libraries',{headers,data:{enabled:['scores','comics','documents']}})).status(),200);
 assert.equal((await page.request.put(base+'/api/mobile/v1/books/1/category',{headers,data:{category:'books'}})).status(),200);
}

/** 验收同一份生产模板在桌面与手机上的栏目、查询和失败恢复，截图只保存隔离资料。 */
async function main(){
 const browser=await chromium.launch({args:['--no-sandbox']});
 let page;
 try{
  const context=await browser.newContext({viewport:{width:1280,height:900}});page=await context.newPage();const failures=[],errors=[];
  page.on('response',response=>{if(response.status()>=500)failures.push(response.url());});page.on('pageerror',error=>errors.push(error.message));
  await page.goto(base+'/login');await page.locator('#username').fill('category-smoke-admin');await page.locator('#password').fill('fixture-password');await page.locator('button[name="submit"]').click();await page.waitForURL('**/libraries/books');
  await reset(page);await page.reload();await page.locator('#category-status').filter({hasText:'共 1 项资料'}).waitFor();
  // 首次部署的去重提示不属于栏目；按原控件关闭，避免遮挡截图。
  for(const button of await page.locator('#flash_info button.close').all()){if(await button.isVisible())await button.click();}
  await layout(page,1280);
  const navigation=page.getByRole('navigation',{name:'资料分类'});
  await navigation.getByRole('link',{name:'书库',exact:true}).getAttribute('aria-current').then(value=>assert.equal(value,'page'));
  assert.equal(await page.locator('[data-category-count="books"]').textContent(),'1');
  await page.screenshot({path:'/proof/sections-desktop.png',animations:'disabled'});
  const query=page.locator('#category-query');
  await query.fill('no-such-document');await page.locator('#category-empty-title').filter({hasText:'没有匹配的资料'}).waitFor();
  assert.ok(new URL(page.url()).searchParams.get('q'));
  await page.locator('#category-empty-clear').click();await page.locator('#category-status').filter({hasText:'共 1 项资料'}).waitFor();assert.equal(new URL(page.url()).searchParams.has('q'),false);
  await page.locator('#category-heading').click();await page.keyboard.press('/');assert.equal(await query.evaluate(node=>node===document.activeElement),true);
  await page.keyboard.press('Escape');await page.locator('#category-status').filter({hasText:'共 1 项资料'}).waitFor();
  await context.route('**/api/mobile/v1/libraries/books/books*',route=>route.abort());
  await query.fill('offline');await page.locator('#category-error').waitFor({state:'visible'});assert.equal(await page.locator('.category-card').count(),1);
  await context.unroute('**/api/mobile/v1/libraries/books/books*');await page.locator('#category-retry').click();await page.locator('#category-empty-title').filter({hasText:'没有匹配的资料'}).waitFor();
  await page.locator('#category-clear').click();await page.locator('#category-status').filter({hasText:'共 1 项资料'}).waitFor();
  // 延迟旧查询的真实 HTTP 响应，验证新的输入最终保留，旧响应不倒灌。
  let finish;const delayed=new Promise(resolve=>{finish=resolve;});
  await context.route('**/api/mobile/v1/libraries/books/books*',async route=>{
   if(new URL(route.request().url()).searchParams.get('search')!=='delayed'){await route.continue();return;}
   try{const response=await route.fetch();await new Promise(resolve=>setTimeout(resolve,650));await route.fulfill({response});}catch(_){}finally{finish();}
  });
  const requested=page.waitForRequest(request=>new URL(request.url()).searchParams.get('search')==='delayed');await query.fill('delayed');await requested;await query.fill('category');
  await page.locator('#category-status').filter({hasText:'找到 1 项'}).waitFor();await delayed;assert.equal(await page.locator('.category-card').count(),1);await context.unroute('**/api/mobile/v1/libraries/books/books*');
  await navigation.getByRole('link',{name:'曲谱',exact:true}).click();await page.waitForURL('**/libraries/scores');await page.locator('#category-empty-title').filter({hasText:'还没有曲谱'}).waitFor();
  await navigation.getByRole('link',{name:'曲谱',exact:true}).focus();await page.keyboard.press('ArrowRight');assert.equal(await page.evaluate(()=>document.activeElement.dataset.categoryLink),'comics');await page.keyboard.press('Enter');await page.waitForURL('**/libraries/comics');
  await page.goBack();await page.waitForURL('**/libraries/scores');
  await page.getByRole('button',{name:'栏目设置',exact:true}).click();assert.equal(await page.locator('#category-settings-panel').getAttribute('open')!==null,true);
  await page.getByRole('checkbox',{name:'漫画',exact:true}).uncheck();
  await Promise.all([page.waitForNavigation({waitUntil:'domcontentloaded'}),page.getByRole('button',{name:'保存开关',exact:true}).click()]);
  await navigation.getByRole('link',{name:'漫画',exact:true}).waitFor({state:'detached'});assert.ok(page.url().includes('/libraries/scores'));
  await page.getByRole('button',{name:'栏目设置',exact:true}).click();await page.getByRole('checkbox',{name:'漫画',exact:true}).check();
  await Promise.all([page.waitForNavigation({waitUntil:'domcontentloaded'}),page.getByRole('button',{name:'保存开关',exact:true}).click()]);await navigation.getByRole('link',{name:'漫画',exact:true}).waitFor();
  for(const width of [768,390,320]){
   await page.setViewportSize({width,height:900});await page.goto(base+'/libraries/books');await layout(page,width);
   if(width===390){await page.locator('.navbar-toggle').click();await page.locator('.navbar-collapse.in').waitFor({state:'visible'});await page.locator('#nav_favorites a').click();await page.waitForURL('**/favorites');await page.goto(base+'/libraries/books');await layout(page,width);}
   await page.screenshot({path:'/proof/sections-'+width+'.png',animations:'disabled'});
  }
  await navigation.getByRole('link',{name:'文档',exact:true}).click();await page.locator('#category-empty-title').filter({hasText:'还没有文档'}).waitFor();await layout(page,320);
  await page.screenshot({path:'/proof/sections-empty-phone.png',animations:'disabled'});
  assert.deepEqual(failures,[]);assert.deepEqual(errors,[]);
  const result={passed:true,checks:['desktop top-level sections and counts','768/390/320 layout and touch targets','mobile navigation drawer','instant search and URL state','clear and keyboard shortcuts','offline retry preserves displayed books','stale search cancellation','section keyboard navigation and back','settings preserve selected section','empty state guidance'],serverErrors:failures,pageErrors:errors};
  fs.writeFileSync('/proof/sections-result.json',JSON.stringify(result,null,2));console.log(JSON.stringify(result));
 }catch(error){if(page)await page.screenshot({path:'/proof/sections-failure.png',animations:'disabled'});throw error;}finally{await browser.close();}
}
main().catch(error=>{console.error(error);process.exitCode=1;});

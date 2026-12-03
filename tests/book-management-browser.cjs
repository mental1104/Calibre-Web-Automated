/* 独立浏览器通过完整应用公开 HTTP 验证权限、管理状态与 Ctrl/Shift/右键交互。 */
const {chromium,request}=require('playwright');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const base='http://127.0.0.1:18090',apiRoot='/api/mobile/v1/book-management';

/** 为 client 的一次写入读取新令牌；method、path、body 指明实际公开接口。 */
async function write(client,path,body,method='post'){
 const capability=await (await client.get(base+apiRoot)).json();
 return client[method](base+path,{headers:{'X-CSRFToken':capability.csrf_token,'X-Requested-With':'XMLHttpRequest'},data:body});
}
/** 用真实表单为合成 username 登录，返回隔离 Cookie 客户端。 */
async function login(username){
 const client=await request.newContext();const html=await (await client.get(base+'/login')).text();const token=html.match(/name="csrf_token"\s+value="([^"]+)"/)[1];
 const result=await client.post(base+'/login',{form:{username,password:'fixture-password',csrf_token:token},maxRedirects:0});assert.equal(result.status(),302);assert.equal((await client.get(base+apiRoot)).status(),200);return client;
}
/** 以当前所见 books 建立 UUID 快照，action 和 extra 组成明确目标操作。 */
async function execute(client,action,books,extra={}){
 const response=await write(client,apiRoot+'/execute',{action,books:books.map(book=>({id:book.id,uuid:book.uuid})),...extra});
 assert.equal(response.status(),200,await response.text());const value=await response.json();assert.equal(value.results.length,books.length);assert.ok(value.results.every(result=>result.success),JSON.stringify(value));return value;
}
/** 从公开预览接口读取 ids 的当前真实状态，不以客户端执行计划代替回执。 */
async function preview(client,ids){const response=await write(client,apiRoot+'/preview',{ids});assert.equal(response.status(),200);return response.json();}
/** 等待 page 中真实选择集合达到 count，避免使用固定延时假定事件已完成。 */
async function selected(page,count){await page.waitForFunction(value=>document.querySelector('[data-selection-count]')?.textContent==='已选择 '+value+' 本',count);}
/** 等待一轮 UI 操作得到 total 本服务端确认且其后的卡片刷新已经结束。 */
async function acknowledged(page,total){await page.locator('[data-feedback-title]').filter({hasText:'已确认 '+total+' / '+total+' 本'}).waitFor();await page.waitForFunction(()=>document.querySelector('#category-library')?.getAttribute('aria-busy')==='false');}

/** 完成真实状态和权限验证，再验证选择、菜单、部分失败与删除；只访问隔离书库。 */
async function main(){
 const browser=await chromium.launch({args:['--no-sandbox']});let page;
 const clients=[];
 try{
  const admin=await login('category-smoke-admin');clients.push(admin);
  const all=await (await admin.get(base+'/ajax/listbooks?limit=100')).json();const books=all.rows.filter(book=>book.title.startsWith('Managed ')).sort((a,b)=>a.title.localeCompare(b.title));assert.equal(books.length,5,'A fresh five-book fixture is required');
  const first=books[0],second=books[1],third=books[2],fourth=books[3],hidden=books[4],two=books.slice(0,2),ids=books.map(book=>book.id);
  assert.equal((await write(admin,'/api/mobile/v1/libraries',{enabled:['scores','comics','documents']},'put')).status(),200);
  for(const action of ['unarchive','unread','unfavorite'])await execute(admin,action,books);await execute(admin,'category',books,{category:'books'});
  const original=await preview(admin,ids);assert.equal(original.books.length,5);assert.ok(original.books[0].formats.some(value=>value.read_url&&value.download_url));
  await execute(admin,'favorite',two);assert.ok((await preview(admin,two.map(book=>book.id))).books.every(book=>book.favorite));
  await execute(admin,'unfavorite',two);await execute(admin,'unfavorite',two);assert.ok((await preview(admin,two.map(book=>book.id))).books.every(book=>!book.favorite));
  const invalid=await write(admin,apiRoot+'/execute',{action:'favorite',books:[{id:first.id,uuid:first.uuid},{id:second.id,uuid:'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'}]});assert.equal(invalid.status(),409);assert.equal((await preview(admin,[first.id])).books[0].favorite,false);
  assert.equal((await write(admin,apiRoot+'/execute',{action:'delete',books:[{id:first.id,uuid:first.uuid}]})).status(),400);
  assert.equal((await admin.post(base+apiRoot+'/execute',{data:{action:'favorite',books:[{id:first.id,uuid:first.uuid}]}})).status(),400);
  for(const action of ['unread','unread','read','unread']){await execute(admin,action,[first]);assert.equal((await preview(admin,[first.id])).books[0].read,action==='read');}
  for(const action of ['archive','archive','unarchive','unarchive']){await execute(admin,action,[first]);assert.equal((await preview(admin,[first.id])).books[0].archived,action==='archive');}
  const capability=await (await admin.get(base+apiRoot)).json(),shelf=capability.shelves.find(value=>value.title==='Fixture shelf');assert.ok(shelf);
  for(let turn=0;turn<2;turn++)await execute(admin,'shelf_add',two,{shelf_id:shelf.id});
  const shelfHTML=await (await admin.get(base+'/shelf/'+shelf.id)).text();for(const book of two)assert.ok(shelfHTML.includes('data-managed-book-id="'+book.id+'"'));
  for(let turn=0;turn<2;turn++)await execute(admin,'shelf_remove',two,{shelf_id:shelf.id});
  const emptyShelf=await (await admin.get(base+'/shelf/'+shelf.id)).text();for(const book of two)assert.equal(emptyShelf.includes('data-managed-book-id="'+book.id+'"'),false);
  await execute(admin,'category',two,{category:'scores'});assert.equal((await (await admin.get(base+'/api/mobile/v1/libraries/scores/books')).json()).total,2);await execute(admin,'category',two,{category:'books'});
  const viewer=await login('management-viewer');clients.push(viewer);const viewerCap=await (await viewer.get(base+apiRoot)).json();assert.equal(viewerCap.can_edit,false);assert.equal(viewerCap.can_delete,false);assert.deepEqual(viewerCap.shelves.map(value=>value.title),['Viewer shelf']);
  const visible=await preview(viewer,ids);assert.deepEqual(visible.missing,[hidden.id]);assert.equal(visible.books.length,4);
  for(const [action,extra] of [['category',{category:'scores'}],['delete',{confirm_delete:true}],['shelf_add',{shelf_id:shelf.id}]])assert.equal((await write(viewer,apiRoot+'/execute',{action,...extra,books:[{id:first.id,uuid:first.uuid}]})).status(),403);
  assert.equal((await write(viewer,apiRoot+'/execute',{action:'favorite',books:[{id:hidden.id,uuid:hidden.uuid}]})).status(),409);
  await execute(viewer,'favorite',[first]);assert.equal((await preview(viewer,[first.id])).books[0].favorite,true);assert.equal((await preview(admin,[first.id])).books[0].favorite,false);
  const anonymous=await request.newContext();clients.push(anonymous);assert.equal((await anonymous.get(base+apiRoot)).status(),401);
  const editor=await login('management-editor');clients.push(editor);const editorCap=await (await editor.get(base+apiRoot)).json();assert.equal(editorCap.can_edit,true);assert.equal(editorCap.can_delete,false);await execute(editor,'category',[fourth],{category:'documents'});await execute(editor,'category',[fourth],{category:'books'});
  const context=await browser.newContext({viewport:{width:1280,height:900}});page=await context.newPage();const errors=[],serverErrors=[];page.on('pageerror',error=>errors.push(error.message));page.on('response',response=>{if(response.status()>=500)serverErrors.push(response.url());});
  await page.goto(base+'/login');await page.locator('#username').fill('category-smoke-admin');await page.locator('#password').fill('fixture-password');await page.locator('button[name="submit"]').click();await page.waitForURL('**/libraries/books');await page.locator('.book-manageable').nth(4).waitFor();
  const card=book=>page.locator('[data-managed-book-id="'+book.id+'"]');
  await card(first).locator('a').click();await page.waitForURL('**/book/'+first.id);await page.goBack();await page.locator('.book-manageable').nth(4).waitFor();
  await card(first).locator('a').click({modifiers:['Control']});await selected(page,1);
  await card(third).locator('a').click({modifiers:['Meta']});await selected(page,2);
  await card(hidden).locator('a').click({modifiers:['Shift']});await selected(page,3);
  await card(first).locator('a').click({modifiers:['Control','Shift']});await selected(page,5);await page.keyboard.press('Escape');
  await card(first).locator('a').click({modifiers:['Control']});await card(second).locator('a').click({modifiers:['Control']});
  await card(first).click({button:'right'});await page.getByRole('menuitem',{name:'移到栏目  ›',exact:true}).waitFor();await selected(page,2);
  await page.screenshot({path:'/proof/management-context-desktop.png',animations:'disabled'});
  await page.getByRole('menuitem',{name:'移到栏目  ›',exact:true}).click();await page.getByRole('menuitem',{name:'曲谱',exact:true}).click();await acknowledged(page,2);await page.waitForFunction(()=>document.querySelectorAll('.category-card').length===3);
  await page.getByRole('navigation',{name:'资料分类'}).getByRole('link',{name:'曲谱',exact:true}).click();await page.locator('.book-manageable').nth(1).waitFor();
  await card(first).locator('a').click({modifiers:['Control']});await card(second).locator('a').click({modifiers:['Control']});
  // 真实 SQLite 触发器让第二本收藏写入失败，验证第一本确认和第二本保留选择。
  assert.equal((await write(admin,'/fixture/favorite-fault',{book:second.uuid})).status(),200);
  await card(first).click({button:'right'});await page.getByRole('menuitem',{name:'加入收藏',exact:true}).click();await page.locator('[data-feedback-title]').filter({hasText:'已确认 1 / 2 本'}).waitFor();await selected(page,1);
  assert.equal(await card(first).evaluate(node=>node.classList.contains('book-is-selected')),false);assert.equal(await card(second).evaluate(node=>node.classList.contains('book-is-selected')),true);
  const partial=await preview(admin,two.map(book=>book.id));assert.equal(partial.books.find(book=>book.id===first.id).favorite,true);assert.equal(partial.books.find(book=>book.id===second.id).favorite,false);
  assert.equal((await write(admin,'/fixture/favorite-fault',{})).status(),200);
  await card(second).click({button:'right'});await page.getByRole('menuitem',{name:'加入收藏',exact:true}).click();await acknowledged(page,1);
  await page.goto(base+'/favorites');await page.locator('.book-manageable').nth(1).waitFor();await card(first).locator('a').click({modifiers:['Control']});await card(second).locator('a').click({modifiers:['Control']});await selected(page,2);await page.keyboard.press('Escape');
  await page.goto(base+'/search?query=Managed');await page.locator('.book-manageable').nth(4).waitFor();await card(first).locator('a.book-cover-link').click({modifiers:['Control']});await card(second).locator('a.book-cover-link').click({modifiers:['Control']});await selected(page,2);assert.equal(await page.locator('#bookDetailsModal').evaluate(node=>node.classList.contains('in')),false);
  await page.goto(base+'/libraries/books');await page.locator('.book-manageable').nth(2).waitFor();
  await card(third).locator('a').click({modifiers:['Control']});await card(fourth).click({button:'right'});await selected(page,1);assert.equal(await card(third).evaluate(node=>node.classList.contains('book-is-selected')),false);await page.keyboard.press('Escape');await page.keyboard.press('Escape');
  await page.setViewportSize({width:390,height:844});await page.locator('.book-management-launch').click();await card(third).locator('.book-card-select').click();await selected(page,1);await page.locator('[data-selection-actions]').click();await page.getByRole('menuitem',{name:'永久删除…',exact:true}).waitFor();
  await page.screenshot({path:'/proof/management-phone.png',animations:'disabled'});await page.getByRole('menuitem',{name:'永久删除…',exact:true}).click();await page.locator('.book-delete-dialog').waitFor({state:'visible'});assert.ok((await page.locator('[data-delete-titles]').innerText()).includes(third.title));await page.locator('[data-delete-cancel]').click();assert.equal((await preview(admin,[third.id])).books.length,1);
  await page.locator('[data-selection-actions]').click();await page.getByRole('menuitem',{name:'永久删除…',exact:true}).click();await page.locator('[data-delete-confirm]').click();await acknowledged(page,1);assert.deepEqual((await preview(admin,[third.id])).missing,[third.id]);
  assert.equal((await admin.get(base+'/download/'+fourth.id+'/txt')).status(),200);
  const deleter=await login('management-deleter');clients.push(deleter);assert.equal((await (await deleter.get(base+apiRoot)).json()).can_edit,false);await execute(deleter,'delete',[hidden],{confirm_delete:true});assert.deepEqual((await preview(admin,[hidden.id])).missing,[hidden.id]);
  assert.deepEqual(errors,[]);assert.deepEqual(serverErrors,[]);
  const result={passed:true,checks:['real preview and formats','CSRF and UUID preflight','idempotent favorites/read/archive/shelves','category batches','viewer/editor/delete-only permissions','hidden-book and account isolation','Ctrl/Command/Shift/Ctrl+Shift selection','right-click preserves selection and selects new target','batch category operation','real partial failure preserves only failed selection','favorites and legacy search cards','mobile batch controls','delete cancel and confirm','unselected file remains downloadable'],pageErrors:errors,serverErrors};
  fs.writeFileSync('/proof/browser-result.json',JSON.stringify(result,null,2));console.log(JSON.stringify(result));
 }catch(error){if(page)await page.screenshot({path:'/proof/management-failure.png',animations:'disabled'});throw error;}
 finally{for(const client of clients)await client.dispose();await browser.close();}
}
main().catch(error=>{console.error(error);process.exitCode=1;});

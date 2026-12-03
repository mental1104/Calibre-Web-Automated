/* 通过隔离完整应用的公开 HTTP 验证四域书架、规则、收藏和同步右键入口。 */
const {chromium}=require('playwright');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const base='http://127.0.0.1:18090',domains=['books','scores','comics','documents'];

/** 在 page 的同一登录会话内，以 domain 请求最新能力并返回带令牌的写入 headers。 */
async function headers(page,domain){
 const response=await page.request.get(base+'/api/mobile/v1/book-management',{headers:{'X-Library-Domain':domain}});
 assert.equal(response.status(),200,await response.text());const value=await response.json();
 return {'X-Library-Domain':domain,'X-CSRFToken':value.csrf_token,'X-Requested-With':'XMLHttpRequest'};
}
/** 对 domain 内 books 执行 action；extra 指明书架或分类，返回真实 HTTP 响应供拒绝场景核对。 */
async function execute(page,domain,action,books,extra={}){
 return page.request.post(base+'/api/mobile/v1/book-management/execute',{headers:await headers(page,domain),data:{action,books:books.map(book=>({id:book.id,uuid:book.uuid})),...extra}});
}
/** 只对合成书籍完成四域验收，输出实测结果和截图；没有正式账号或书籍操作。 */
async function main(){
 const browser=await chromium.launch({args:['--no-sandbox']});const checks=[],errors=[],serverErrors=[];let page;
 try{
  const context=await browser.newContext({viewport:{width:1440,height:1000}});page=await context.newPage();page.on('pageerror',error=>errors.push({message:error.message,stack:error.stack,url:page.url()}));page.on('response',response=>{if(response.status()>=500)serverErrors.push(response.url());});
  await page.goto(base+'/login');await page.locator('[name="username"]').fill('category-smoke-admin');await page.locator('[name="password"]').fill('fixture-password');await page.locator('button[name="submit"]').click();await page.waitForURL('**/libraries/books');
  const books=(await (await page.request.get(base+'/ajax/listbooks?limit=100')).json()).rows.filter(book=>book.title.startsWith('Batch-')).sort((a,b)=>a.id-b.id).slice(0,4);assert.equal(books.length,4);
  const h=await headers(page,'books');assert.equal((await page.request.put(base+'/api/mobile/v1/libraries',{headers:h,data:{enabled:domains.slice(1)}})).status(),200);
  for(let index=0;index<domains.length;index++)assert.equal((await page.request.put(base+'/api/mobile/v1/books/'+books[index].id+'/category',{headers:h,data:{category:domains[index]}})).status(),200);
  const name='Domain shelf '+Date.now(),shelves=[],magic=[],rules={condition:'AND',rules:[{id:'title',field:'title',type:'string',operator:'contains',value:'Batch-'}]};
  for(let index=0;index<domains.length;index++){
   const domain=domains[index],book=books[index],head=await headers(page,domain);
   const created=await page.request.post(base+'/shelf/create?library='+domain,{headers:head,form:{title:name,csrf_token:head['X-CSRFToken']},maxRedirects:0});assert.equal(created.status(),302,await created.text());
   const identifier=Number(new URL(created.headers().location,base).pathname.split('/')[2]);assert.ok(identifier);shelves.push(identifier);
   const response=await page.request.post(base+'/magicshelf?library='+domain,{headers:head,data:{name,rules,icon:'test',is_public:true}});assert.equal(response.status(),200,await response.text());const made=await response.json();assert.equal(made.success,true,JSON.stringify(made));magic.push(made.shelf_id);
   assert.ok((await (await execute(page,domain,'shelf_add',[book],{shelf_id:identifier})).json()).results.every(value=>value.success));
   assert.ok((await (await execute(page,domain,'favorite',[book])).json()).results.every(value=>value.success));
  }
  checks.push('same ordinary and magic shelf names coexist in all four domains');
  for(let index=0;index<domains.length;index++){
   const domain=domains[index];await page.goto(base+'/libraries/'+domain);await page.locator('.book-manageable').first().waitFor();
   const sidebar=await page.locator('#scnd-nav a').evaluateAll(nodes=>nodes.map(node=>node.href));
   assert.ok(sidebar.some(url=>new URL(url).pathname==='/shelf/'+shelves[index]));assert.ok(sidebar.some(url=>new URL(url).pathname==='/magicshelf/'+magic[index]));
   for(let other=0;other<domains.length;other++)if(other!==index){assert.ok(!sidebar.some(url=>new URL(url).pathname==='/shelf/'+shelves[other]));assert.ok(!sidebar.some(url=>new URL(url).pathname==='/magicshelf/'+magic[other]));}
   const initial=await page.locator('#book-management-initial').textContent();const capabilities=JSON.parse(initial);assert.ok(capabilities.shelves.some(shelf=>shelf.id===shelves[index]));for(let other=0;other<domains.length;other++)if(other!==index)assert.ok(!capabilities.shelves.some(shelf=>shelf.id===shelves[other]));
   const favorites=await (await page.request.get(base+'/api/mobile/v1/favorites',{headers:{'X-Library-Domain':domain}})).json();assert.ok(favorites.rows.some(value=>value.id===books[index].id));for(let other=0;other<domains.length;other++)if(other!==index)assert.ok(!favorites.rows.some(value=>value.id===books[other].id));
   await page.goto(base+'/magicshelf/'+magic[index]);const actual=await page.locator('[data-managed-book-id]').evaluateAll(nodes=>nodes.map(node=>Number(node.dataset.managedBookId)));assert.ok(actual.includes(books[index].id));for(let other=0;other<domains.length;other++)if(other!==index)assert.ok(!actual.includes(books[other].id));
   await page.goto(base+'/shelf/'+shelves[index]);assert.equal(await page.locator('[data-managed-book-id]').count(),1);assert.equal(await page.locator('[data-managed-book-id]').first().getAttribute('data-managed-book-id'),String(books[index].id));
   await page.locator('#query').fill('Batch-');await page.locator('#query_submit').click();await page.waitForURL(url=>url.searchParams.get('query')==='Batch-');assert.equal(new URL(page.url()).searchParams.get('library'),domain);
   const matches=await page.locator('[data-managed-book-id]').evaluateAll(nodes=>nodes.map(node=>Number(node.dataset.managedBookId)));assert.ok(matches.includes(books[index].id));for(let other=0;other<domains.length;other++)if(other!==index)assert.ok(!matches.includes(books[other].id));
  }
  checks.push('sidebar and right-click shelf lists stay in the active domain','magic rules and ordinary shelf contents cannot mix domains','favorites and global search remain domain scoped');
  // 原生客户端通过 OPDS 获取目录，同一账号在四域的索引也必须独立。
  const authorization='Basic '+Buffer.from('category-smoke-admin:fixture-password').toString('base64');
  for(let index=0;index<domains.length;index++)for(const kind of ['shelf','magicshelf']){
   const response=await page.request.get(base+'/opds/'+kind+'index?library='+domains[index],{headers:{Authorization:authorization}});assert.equal(response.status(),200,await response.text());
   const links=await page.evaluate(xml=>[...new DOMParser().parseFromString(xml,'application/xml').querySelectorAll('entry link[rel="subsection"]')].map(link=>new URL(link.getAttribute('href'),location.origin).pathname),await response.text());
   const identifiers=kind==='shelf'?shelves:magic;assert.ok(links.includes('/opds/'+kind+'/'+identifiers[index]));for(let other=0;other<domains.length;other++)if(other!==index)assert.ok(!links.includes('/opds/'+kind+'/'+identifiers[other]));
  }
  checks.push('authenticated OPDS shelf indexes are scoped for native clients');
  assert.equal((await execute(page,'books','shelf_add',[books[0]],{shelf_id:shelves[1]})).status(),403);
  assert.equal((await execute(page,'scores','favorite',[books[0]])).status(),409);
  assert.equal((await page.request.post(base+'/shelf/add/'+shelves[1]+'/'+books[0].id,{headers:await headers(page,'scores')})).status(),409);
  assert.equal((await page.request.get(base+'/shelf/'+shelves[1]+'?library=books')).status(),404);
  assert.equal((await page.request.get(base+'/magicshelf/'+magic[1]+'?library=books')).status(),404);
  checks.push('cross-domain direct URLs and both shelf write paths are rejected');
  // 即使权限与格式接口完全不可用，右键事件返回前就应绘制完整常用管理菜单。
  await page.route('**/api/mobile/v1/book-management',route=>route.abort());await page.route('**/api/mobile/v1/book-management/preview',route=>route.abort());
  await page.goto(base+'/libraries/scores');await page.locator('.book-manageable').first().waitFor();
  const immediate=await page.locator('.book-manageable').first().evaluate(node=>{node.dispatchEvent(new MouseEvent('contextmenu',{bubbles:true,clientX:700,clientY:250}));const menu=document.querySelector('.book-actions-menu');return {visible:!menu.hidden,text:menu.textContent};});
  assert.equal(immediate.visible,true);assert.ok(immediate.text.includes('永久删除'));assert.ok(immediate.text.includes('移到栏目'));assert.ok(!immediate.text.includes('正在读取'));await page.screenshot({path:'/proof/instant-menu-scores.png'});await page.keyboard.press('Escape');
  checks.push('cold right-click menu renders synchronously with all network dependencies blocked');
  await page.unroute('**/api/mobile/v1/book-management');await page.unroute('**/api/mobile/v1/book-management/preview');
  const moved=await execute(page,'books','category',[books[0]],{category:'scores'});assert.equal(moved.status(),200);assert.ok((await moved.json()).results[0].success);
  await page.goto(base+'/shelf/'+shelves[0]);assert.equal(await page.locator('[data-managed-book-id="'+books[0].id+'"]').count(),0);
  await page.goto(base+'/magicshelf/'+magic[1]);assert.equal(await page.locator('[data-managed-book-id="'+books[0].id+'"]').count(),1);
  checks.push('moving a book removes foreign shelf membership and invalidates magic caches');
  const second=await page.context().newPage();await second.goto(base+'/libraries/documents');await page.goto(base+'/libraries/scores');assert.equal(await second.locator('meta[name="library-domain"]').getAttribute('content'),'documents');assert.equal(await page.locator('meta[name="library-domain"]').getAttribute('content'),'scores');await second.close();
  checks.push('two browser tabs retain independent explicit domains');
  assert.equal((await page.request.put(base+'/api/mobile/v1/libraries',{headers:await headers(page,'books'),data:{enabled:['scores','documents']}})).status(),200);assert.equal((await page.request.get(base+'/favorites?library=comics')).status(),404);assert.equal((await page.request.get(base+'/api/mobile/v1/favorites',{headers:{'X-Library-Domain':'comics'}})).status(),404);
  assert.equal((await page.request.put(base+'/api/mobile/v1/libraries',{headers:await headers(page,'books'),data:{enabled:domains.slice(1)}})).status(),200);
  checks.push('disabled domains reject alternate listing routes');assert.deepEqual(errors,[]);assert.deepEqual(serverErrors,[]);
  const result={passed:true,checks,pageErrors:errors,serverErrors};fs.writeFileSync('/proof/domains-result.json',JSON.stringify(result,null,2));console.log(JSON.stringify(result));
 }catch(error){if(page)await page.screenshot({path:'/proof/domain-failure.png'});throw error;}finally{await browser.close();}
}
main().catch(error=>{console.error(error);process.exitCode=1;});

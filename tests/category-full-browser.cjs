/* 使用完整应用正常登录，覆盖真实 ub 配置路径和生产布局模板，禁止复用正式账号。 */
const {chromium}=require('playwright');
const assert=require('node:assert/strict');
const fs=require('node:fs');

/** 在隔离完整应用中完成登录、四类页面、详情归类，并记录所有服务端 500 响应。 */
async function main(){
 const browser=await chromium.launch({args:['--no-sandbox']}),base='http://127.0.0.1:18089';
 try{
  const page=await browser.newPage({viewport:{width:1280,height:900}}),failures=[];
  page.on('response',response=>{if(response.status()>=500)failures.push({url:response.url(),status:response.status()});});
  await page.goto(base+'/login');await page.locator('#username').fill('category-smoke-admin');await page.locator('#password').fill('fixture-password');
  await page.locator('button[name="submit"]').click();await page.waitForURL('**/libraries/books');
  // 每轮只重置隔离账号的合成资料，使同一完整应用夹具可以重复验收。
  const initial=await (await page.request.get(base+'/api/mobile/v1/libraries')).json(),headers={'X-CSRFToken':initial.csrf_token};
  assert.equal((await page.request.put(base+'/api/mobile/v1/books/1/category',{headers,data:{category:'books'}})).status(),200);
  assert.equal((await page.request.put(base+'/api/mobile/v1/libraries',{headers,data:{enabled:[]}})).status(),200);
  await page.reload();
  await page.locator('#category-status').filter({hasText:'共 1 项资料'}).waitFor();
  await page.getByText('管理全平台分类开关',{exact:true}).click();
  for(const name of ['曲谱','漫画','文档'])await page.getByRole('checkbox',{name,exact:true}).check();
  await page.getByRole('button',{name:'保存开关',exact:true}).click();
  await page.getByRole('navigation',{name:'资料分类'}).getByRole('link',{name:'曲谱',exact:true}).waitFor();
  for(const category of ['books','scores','comics','documents']){
   const response=await page.goto(base+'/libraries/'+category);assert.equal(response.status(),200);
   await page.locator('#category-status').filter({hasText:category==='books'?'共 1 项资料':'此分类暂无资料'}).waitFor();
  }
  const detail=await page.goto(base+'/book/1');assert.equal(detail.status(),200);
  await page.locator('#book-category').selectOption('scores');
  await page.locator('[data-category-book] [role="status"]').filter({hasText:'分类已保存'}).waitFor();
  await page.goto(base+'/libraries/scores');await page.locator('#category-status').filter({hasText:'共 1 项资料'}).waitFor();
  await page.screenshot({path:'/proof/full-app-categories.png'});
  const response=await page.request.get(base+'/api/mobile/v1/libraries');assert.equal(response.status(),200);
  const capabilities=await response.json();assert.deepEqual(capabilities.categories.map(value=>value.id),['books','scores','comics','documents']);
  assert.deepEqual(failures,[]);
  const result={passed:true,checks:['real account sign-in','real ub configuration path','production layout renders','four category pages return 200','real detail classification','category API counts'],serverErrors:failures};
  fs.writeFileSync('/proof/full-app-result.json',JSON.stringify(result,null,2));console.log(JSON.stringify(result));
 }catch(error){console.error(error);throw error;}finally{await browser.close();}
}
main().catch(()=>{process.exitCode=1;});

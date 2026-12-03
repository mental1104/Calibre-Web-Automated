/* 通过真实浏览器控件验证全局开关、共享归类、分页页面与关闭后的直链。 */
const {chromium}=require('playwright');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const base=process.env.CATEGORY_FIXTURE_URL||'http://127.0.0.1:18087';

/** 在隔离 HTTP 环境操作真实模板与脚本，结果和窄屏截图写入 /proof。 */
async function main(){
 const browser=await chromium.launch({args:['--no-sandbox']});
 try{
  const page=await browser.newPage({viewport:{width:390,height:844}}),errors=[];
  page.on('pageerror',error=>errors.push(error.message));
  await page.goto(base+'/');await page.waitForURL('**/libraries/books');
  await page.getByRole('status').first().filter({hasText:'共 4 项资料'}).waitFor();
  assert.equal(await page.getByRole('navigation',{name:'资料分类'}).getByRole('link').count(),1);
  await page.getByText('管理全平台分类开关',{exact:true}).click();
  for(const name of ['曲谱','漫画','文档'])await page.getByRole('checkbox',{name,exact:true}).check();
  await page.getByRole('button',{name:'保存开关',exact:true}).click();
  await page.getByRole('navigation',{name:'资料分类'}).getByRole('link',{name:'曲谱',exact:true}).waitFor();
  assert.equal(await page.getByRole('navigation',{name:'资料分类'}).getByRole('link').count(),4);
  await page.goto(base+'/book/2');const select=page.getByRole('combobox',{name:'资料类别'});
  await select.selectOption('scores');await page.getByRole('status').filter({hasText:'分类已保存'}).waitFor();
  await page.goto(base+'/libraries/scores');await page.getByRole('heading',{name:'Piano score',exact:true}).waitFor();
  await page.getByRole('status').first().filter({hasText:'共 1 项资料'}).waitFor();
  const other=await browser.newPage();await other.goto(base+'/book/2');
  await other.waitForFunction(()=>document.querySelector('select').value==='scores');
  await page.getByText('管理全平台分类开关',{exact:true}).click();await page.getByRole('checkbox',{name:'曲谱',exact:true}).uncheck();
  await page.getByRole('button',{name:'保存开关',exact:true}).click();await page.waitForURL('**/libraries/books');
  assert.equal(await page.getByRole('navigation',{name:'资料分类'}).getByRole('link',{name:'曲谱',exact:true}).count(),0);
  assert.equal((await page.request.get(base+'/libraries/scores')).status(),404);
  await page.getByText('管理全平台分类开关',{exact:true}).click();await page.getByRole('checkbox',{name:'曲谱',exact:true}).check();
  await page.getByRole('button',{name:'保存开关',exact:true}).click();
  await page.getByRole('navigation',{name:'资料分类'}).getByRole('link',{name:'曲谱',exact:true}).click();
  await page.getByRole('heading',{name:'Piano score',exact:true}).waitFor();
  await page.screenshot({path:'/proof/categories-phone.png'});
  assert.deepEqual(errors,[]);
  const result={passed:true,checks:['default books only','administrator enables three categories','detail assignment','category listing and counts','another browser sees shared assignment','disabled category URL rejected','re-enabling preserves classification'],pageErrors:errors};
  fs.writeFileSync('/proof/browser-result.json',JSON.stringify(result,null,2));console.log(JSON.stringify(result));
 }finally{await browser.close();}
}
main().catch(error=>{console.error(error);process.exitCode=1;});

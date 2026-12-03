/* 在真实 Chromium、PDF.js、EPUB.js 和隔离 Flask API 间验收批注自动同步。 */
const {chromium}=require('playwright');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const base=process.env.ANNOTATION_FIXTURE_URL||'http://127.0.0.1:18086';

/** 在 page 的 PDF 页面通过右键菜单新增 text 批注，使用真正的阅读器控件。 */
async function note(page,text){
 page.once('dialog',dialog=>dialog.accept(text));
 await page.locator('.page[data-page-number="1"]').click({button:'right',position:{x:140,y:150}});
 await page.getByRole('menuitem',{name:'添加文字批注',exact:true}).click();
}

/** 等待 page 当前可见状态包含 text，不通过固定延时假定请求已成功。 */
async function status(page,text){await page.waitForFunction(value=>[...document.querySelectorAll('[role="status"]')].some(node=>node.textContent.includes(value)),text,{timeout:20000});}

/** 选中 EPUB 中 index 段的真实文本，再点击高亮颜色控件。 */
async function highlight(page,index){
 await page.evaluate(number=>{
  const contents=reader.rendition.getContents()[0],range=contents.document.createRange();range.selectNodeContents(contents.document.querySelectorAll('p')[number]);
  const selection=contents.window.getSelection();selection.removeAllRanges();selection.addRange(range);
  reader.rendition.emit('selected',contents.cfiFromRange(range),contents);
 },index);
 await page.getByRole('button',{name:'黄色',exact:true}).click();
}

/** 运行退出补传、离线重开和另一个浏览器端的读取验收，截图和结果只写 /proof。 */
async function main(){
 const browser=await chromium.launch({headless:true,args:['--no-sandbox']});
 let page;
 try{
  const context=await browser.newContext({locale:'zh-CN',viewport:{width:1280,height:900}});page=await context.newPage();
  assert.equal((await context.request.post(base+'/fixture/reset')).status(),200);
  const errors=[];page.on('pageerror',error=>errors.push(error.message));
  await page.goto(base+'/reader/pdf');
  await page.waitForFunction(()=>globalThis.PDFViewerApplication?.pdfDocument && document.querySelector('.page canvas'));
  await status(page,'批注已加载');
  await note(page,'online PDF note');await status(page,'批注已同步');
  await context.route('**/api/**',route=>route.abort());
  await note(page,'offline PDF note');await status(page,'批注同步失败');
  await page.goto(base+'/');await status(page,'批注同步失败');
  await page.reload();await status(page,'批注同步失败');
  await context.unroute('**/api/**');await page.evaluate(()=>window.dispatchEvent(new Event('online')));await status(page,'批注已同步');
  await page.screenshot({path:'/proof/pdf-library-synced.png'});
  const other=await browser.newContext({locale:'zh-CN',viewport:{width:390,height:844}}),second=await other.newPage();
  second.on('pageerror',error=>errors.push(error.message));
  await second.goto(base+'/reader/pdf');await second.waitForFunction(()=>globalThis.PDFViewerApplication?.pdfDocument && document.querySelector('.page canvas'));
  await status(second,'批注已加载');
  await second.getByRole('button',{name:'本页批注',exact:true}).click();
  await second.getByText('online PDF note',{exact:true}).waitFor();await second.getByText('offline PDF note',{exact:true}).waitFor();
  await second.screenshot({path:'/proof/pdf-phone-notes.png'});
  await page.goto(base+'/reader/epub');
  await page.waitForFunction(()=>window.epubHighlights && reader.rendition?.getContents()?.[0]?.document.querySelector('p'));
  await highlight(page,0);await status(page,'批注已同步');
  await context.route('**/api/**',route=>route.abort());await highlight(page,1);await status(page,'批注同步失败');
  await page.goto(base+'/');await status(page,'批注同步失败');
  await context.unroute('**/api/**');await page.evaluate(()=>window.dispatchEvent(new Event('online')));await status(page,'批注已同步');
  await second.goto(base+'/reader/epub');
  await second.waitForFunction(()=>window.epubHighlights?.getState().items.length===2);
  await second.frameLocator('iframe').first().locator('p').first().waitFor({state:'visible'});
  await second.screenshot({path:'/proof/epub-phone-synced.png'});
  const result={passed:true,checks:['PDF online save','PDF offline draft','exit and reload retain draft','library resumes upload','second device sees both PDF notes','EPUB online highlight','EPUB offline exit and upload','second device sees both EPUB highlights'],pageErrors:errors};
  fs.writeFileSync('/proof/browser-result.json',JSON.stringify(result,null,2));console.log(JSON.stringify(result));
  assert.equal(errors.length,0,'Reader page errors must be investigated');
 }catch(error){if(page){await page.screenshot({path:'/proof/browser-failure.png'});console.error(await page.locator('body').innerText());}throw error;}
 finally{await browser.close();}
}
main().catch(error=>{console.error(error);process.exitCode=1;});

(async function () {
  'use strict';
  const script=document.querySelector('[data-reading-reader]');
  if(!script)return;
  const ui=LibraryReadingStatus();let session, ready=false, capture, restoring=false;
  const options={root:script.dataset.root,owner:script.dataset.owner,csrf:script.dataset.csrf,onStatus:ui.show};
  function changed(opened=false){if(ready&&!restoring){const value=capture();if(value)session.record(value.locator,value.progress,opened);}}
  async function restore(locator){
    if(!locator)return;
    restoring=true;
    try { await options.navigate(locator);await new Promise(resolve=>setTimeout(resolve,350)); }
    finally {restoring=false;}
  }
  try {
    if(script.dataset.format==='PDF') {
      for(let n=0;!globalThis.PDFViewerApplication&&n<200;n++)await new Promise(resolve=>setTimeout(resolve,50));
      const app=globalThis.PDFViewerApplication;await app.initializedPromise;
      if(!app.pdfDocument)await new Promise(resolve=>app.eventBus.on('documentloaded',resolve));
      const pdf=app.pdfDocument, hash=await crypto.subtle.digest('SHA-256',await pdf.getData());
      options.version=Array.from(new Uint8Array(hash),b=>b.toString(16).padStart(2,'0')).join('');
      await app.pdfViewer.firstPagePromise;
      options.navigate=async locator=>{
        if(locator.page_count!==pdf.numPages || locator.page<0 || locator.page>=pdf.numPages)return;
        const page=app.pdfViewer.getPageView(locator.page);
        if(!page.pdfPage)page.setPdfPage(await pdf.getPage(locator.page+1));
        const view=page.pdfPage.view;
        if(view)app.pdfViewer.scrollPageIntoView({pageNumber:locator.page+1,destArray:[null,{name:'XYZ'},view[0]+locator.x*(view[2]-view[0]),view[1]+locator.y*(view[3]-view[1]),null]});
        else app.pdfViewer.currentPageNumber=locator.page+1;
      };
      capture=()=>{
        const n=app.pdfViewer.currentPageNumber,page=app.pdfViewer.getPageView(n-1);
        if(!page?.pdfPage)return null;
        const rect=page.div.getBoundingClientRect(),container=app.pdfViewer.container.getBoundingClientRect();
        const x=Math.max(0,Math.min(rect.width,(container.left+container.right)/2-rect.left));
        const y=Math.max(0,Math.min(rect.height,(container.top+container.bottom)/2-rect.top));
        const point=page.viewport.convertToPdfPoint(x,y),view=page.pdfPage.view;
        return {locator:{page:n-1,page_count:pdf.numPages,x:Math.max(0,Math.min(1,(point[0]-view[0])/(view[2]-view[0]))),y:Math.max(0,Math.min(1,(point[1]-view[1])/(view[3]-view[1])))},progress:n/pdf.numPages};
      };
      app.eventBus.on('updateviewarea',()=>changed());
    } else {
      await reader.book.ready;await reader.book.opened;
      for(let n=0;!reader.rendition&&n<200;n++)await new Promise(resolve=>setTimeout(resolve,50));
      await reader.displayed;
      options.version=await calibre.epubSourceHash;
      if(!options.version)throw new Error('无法识别 EPUB 文件版本，请重新打开。');
      options.navigate=locator=>locator.cfi?reader.rendition.display(locator.cfi):undefined;
      let locationsReady=false;
      capture=()=>{
        const cfi=reader.rendition.currentLocation()?.start?.cfi;
        return cfi?{locator:{cfi},progress:locationsReady?reader.book.locations.percentageFromCfi(cfi):null}:null;
      };
      reader.rendition.on('relocated',()=>changed());
      reader.book.locations.generate(1600).then(()=>{locationsReady=true;changed();}).catch(()=>{});
    }
    options.restore=restore;
    session=await LibraryReadingSession.open(options);ui.attach(session);
    await restore(session.locator);
    ready=true;changed(true);
    const flush=()=>{changed();session.flush();};
    document.addEventListener('visibilitychange',()=>{if(document.hidden)flush();});
    window.addEventListener('pagehide',flush);window.addEventListener('online',()=>session.flush());
  } catch(error) { ui.show(error.message,false); }
}());

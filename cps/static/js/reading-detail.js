(function () {
  'use strict';
  document.querySelectorAll('[data-continue-reading]').forEach(async function (box) {
    if(box.dataset.initialized)return;box.dataset.initialized='true';
    const button=box.querySelector('a'),label=box.querySelector('[data-reading-label]'),info=box.querySelector('[data-reading-info]'),bar=box.querySelector('progress');
    try {
      const response=await fetch(box.dataset.root,{cache:'no-store',headers:{Accept:'application/json'}});
      if(!response.ok || response.redirected)throw new Error();
      const summary=await response.json(),last=summary.latest;
      if(!last)return;
      label.textContent='继续阅读 '+last.format;
      button.href=box.dataset.readBase.replace('/0/','/'+box.dataset.bookId+'/').replace(/pdf$/i,last.format.toLowerCase());
      const location=last.format==='PDF'?'第 '+(last.locator.page+1)+' / '+last.locator.page_count+' 页':'';
      info.textContent=[location,last.progress===null?'':Math.round(last.progress*100)+'%',new Date(last.updated_at*1000).toLocaleString()].filter(Boolean).join(' · ');
      bar.hidden=last.progress===null;if(last.progress!==null)bar.value=last.progress;
    } catch (_) { info.textContent='暂时无法读取云端进度，可继续在本机阅读。'; }
  });
}());

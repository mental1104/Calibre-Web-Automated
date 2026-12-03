/* 书库和详情页显示当前账号的批注回执，并恢复此前退出时尚未上传的队列。 */
(function () {
  'use strict';
  const script=document.querySelector('script[data-annotation-status]');if(!script) return;
  const owner=script.dataset.owner, api=LibraryAnnotationSync, zh=(navigator.language||'').startsWith('zh');
  const severity={conflict:5,error:4,pending:3,syncing:2,loading:1,synced:0};
  /** 从当前账号回执渲染全部书目；没有记录的书不显示虚构的已同步状态。 */
  function render() {
    for(const node of document.querySelectorAll('[data-annotation-book]')) {
      const prefix=['annotation-status-v1',owner,node.dataset.annotationBook,''].join('|'),values=[];
      for(let index=0;index<localStorage.length;index++) {
        const key=localStorage.key(index);if(!key?.startsWith(prefix))continue;
        try{values.push(JSON.parse(localStorage.getItem(key)));}catch(_){/* 损坏回执不覆盖实际队列。 */}
      }
      const value=values.sort((a,b)=>severity[b.phase]-severity[a.phase])[0];node.hidden=!value;
      if(value) {
        const text=api.message(value,zh);if(node.textContent!==text)node.textContent=text;
        node.style.color=value.phase==='conflict'||value.phase==='error'?'#c55b48':(value.phase==='pending'?'#b17b24':'');
        node.onclick=event=>{if(value.phase==='error'||value.phase==='pending'){event.preventDefault();event.stopPropagation();api.resume(owner);}};
      }
    }
  }
  for(const event of ['storage','annotationstatuschange','pageshow'])window.addEventListener(event,render);
  new MutationObserver(render).observe(document.body,{childList:true,subtree:true});
  for(const event of ['online','focus'])window.addEventListener(event,()=>api.resume(owner));
  api.resume(owner);render();
})();

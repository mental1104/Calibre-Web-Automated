/* Authenticated EPUB snapshots; local edits survive offline sessions and uncertain writes. */
(async function(){
  'use strict';
  if(!calibre.highlightRoot||!window.reader?.book)return;
  await reader.book.ready;
  for(let attempt=0;!reader.rendition&&attempt<100;attempt++)await new Promise(resolve=>setTimeout(resolve,50));
  if(!reader.rendition)return;
  const root=calibre.highlightRoot,zh=(navigator.language||'').startsWith('zh'),t=(en,cn)=>zh?cn:en;
  const json=async(url,options={})=>{
    const response=await fetch(url,{credentials:'same-origin',cache:'no-store',...options,headers:{Accept:'application/json',...(options.headers||{})}});
    if(!response.ok){const error=new Error(response.status===409?t('Changed elsewhere. Refresh and retry.','其他设备已更新，请同步后重试。'):t('Cloud sync unavailable. Local highlights are kept.','暂时无法同步，本机高亮会保留。'));error.status=response.status;throw error;}
    return response.json();
  };
  try{
    await reader.book.opened;
    const metadata=await json(root),hash=await calibre.epubSourceHash;
    if(hash!==metadata.file_version)throw new Error(t('EPUB changed. Reload the reader.','EPUB 已改变，请重新打开阅读器。'));
    const url=`${root}/${hash}/highlights`,key=`epub-highlights-v1|${calibre.highlightUser}|${metadata.book_uuid}|${hash}`;
    let local=JSON.parse(localStorage.getItem(key)||'null')||{revision:0,items:[],base:[],dirty:false,mutation_id:crypto.randomUUID()};
    const persist=()=>localStorage.setItem(key,JSON.stringify(local));
    const same=(a,b)=>a===undefined||b===undefined?a===b:['id','cfi','text','color'].every(key=>a[key]===b[key]);
    const sameItems=(a,b)=>a.length===b.length&&a.every((item,index)=>same(item,b[index]));
    function merge(remote){
      const base=new Map(local.base.map(x=>[x.id,x])),mine=new Map(local.items.map(x=>[x.id,x])),result=new Map(remote.map(x=>[x.id,x]));
      for(const id of new Set([...base.keys(),...mine.keys()]))if(!same(base.get(id),mine.get(id))){
        if(!same(result.get(id),base.get(id))&&!same(result.get(id),mine.get(id)))throw new Error(t('Conflicting highlight edits. Your local copy is kept.','高亮修改冲突，本机副本已保留。'));
        mine.has(id)?result.set(id,mine.get(id)):result.delete(id);
      }
      return [...result.values()];
    }
    async function sync(){
      try{
        let remote=await json(url);
        if(local.dirty){
          if(remote.revision!==local.revision){local.items=merge(remote.items);local.base=remote.items;local.revision=remote.revision;local.mutation_id=crypto.randomUUID();persist();}
          if(!sameItems(local.items,remote.items))remote=await json(url,{method:'PUT',headers:{'Content-Type':'application/json','X-CSRFToken':document.querySelector("input[name='csrf_token']")?.value||''},body:JSON.stringify({schema_version:1,base_revision:local.revision,mutation_id:local.mutation_id,items:local.items})});
        }
        local={revision:remote.revision,items:remote.items,base:remote.items,dirty:false,mutation_id:crypto.randomUUID()};persist();return local;
      }catch(error){return {...local,pending:true,syncError:error.message};}
    }
    window.epubHighlights=LibraryEPUBHighlights.attach({rendition:reader.rendition,zh,load:sync,refresh:sync,save:async items=>{local={...local,items,dirty:true,mutation_id:crypto.randomUUID()};persist();return sync();}});
  }catch(error){const warning=document.createElement('div');warning.textContent=error.message;Object.assign(warning.style,{position:'fixed',bottom:'10px',left:'10px',background:'#222',color:'white',padding:'10px',zIndex:'10000'});document.body.append(warning);}
})();

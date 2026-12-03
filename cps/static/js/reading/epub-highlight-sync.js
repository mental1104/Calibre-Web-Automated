/* Web EPUB 使用与 PDF 相同的持久队列，离开阅读器后仍可在书库页补传。 */
(async function () {
  'use strict';
  if (!calibre.highlightRoot || !window.reader?.book) return;
  await reader.book.ready;
  for (let attempt=0; !reader.rendition && attempt<100; attempt++) await new Promise(resolve=>setTimeout(resolve,50));
  if (!reader.rendition) return;
  const root=calibre.highlightRoot, zh=(navigator.language||'').startsWith('zh'), api=LibraryAnnotationSync;
  try {
    await reader.book.opened;
    const response=await fetch(root,{credentials:'same-origin',cache:'no-store'});
    if(!response.ok || response.redirected) throw new Error('Annotations unavailable. Sign in again.');
    const metadata=await response.json(), hash=await calibre.epubSourceHash;
    if(hash!==metadata.file_version) throw new Error('EPUB version changed. Reopen the reader.');
    const route={owner:calibre.highlightUser,bookID:calibre.highlightBook,bookUUID:metadata.book_uuid,
      version:hash,format:'EPUB',page:'all',metadataRoot:root,url:`${root}/${hash}/highlights`};
    let latestStatus={phase:'loading'}, session;
    /** 返回含当前同步状态的高亮快照，供工具栏统一渲染。 */
    const value=()=>({...session.snapshot(),syncStatus:api.message(latestStatus,zh)});
    session=api.open(route,{onStatus:state=>{latestStatus=state;window.epubHighlights?.update(value());},
      onChange:()=>window.epubHighlights?.update(value())});
    // 只迁移尚未进入新队列的旧离线记录，保留原 mutation 应对丢失确认。
    const oldKey=`epub-highlights-v1|${calibre.highlightUser}|${metadata.book_uuid}|${hash}`;
    const legacy=JSON.parse(localStorage.getItem(oldKey)||'null');
    if(legacy?.dirty && !session.state.migrated && !session.state.dirty && session.state.revision===0) {
      session.state={...session.state,revision:legacy.revision,base:legacy.base,items:legacy.items,dirty:true,migrated:true,
        pending:{schema_version:1,base_revision:legacy.revision,mutation_id:legacy.mutation_id,items:legacy.items}};
      session.persist();
    }
    /** 显式同步并返回 UI 快照；网络失败时仍保留本机高亮。 */
    const refresh=async()=>{await session.flush();return value();};
    window.epubHighlights=LibraryEPUBHighlights.attach({rendition:reader.rendition,zh,load:refresh,refresh,
      save:async items=>{session.change(items);return refresh();}});
    const row=document.createElement('div');row.style.cssText='display:flex;gap:8px;flex-wrap:wrap';
    for(const [label,useCloud] of [[zh?'使用云端批注':'Use cloud annotations',true],[zh?'保留本机批注':'Keep local annotations',false]]) {
      const button=document.createElement('button');button.textContent=label;button.hidden=true;
      button.onclick=async()=>{await session.resolve(useCloud);window.epubHighlights.update(value());};
      row.append(button);
      window.addEventListener('annotationstatuschange',()=>{button.hidden=!session.state.conflict;});
    }
    document.querySelector('#library-epub-highlights').append(row);
  } catch(error) {
    const warning=document.createElement('div');warning.textContent=error.message;
    warning.setAttribute('role','status');warning.style.cssText='position:fixed;bottom:10px;left:10px;background:#222;color:white;padding:10px;z-index:10000';
    document.body.append(warning);
  }
})();

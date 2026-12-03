/* Both annotation streams are inert SVG images; PDF.js retains selectable text. */
export function overlayMatrix(viewport, base) {
  const [a,b,c,d,e,f] = base, det = a*d-b*c;
  if (!Number.isFinite(det) || Math.abs(det)<1e-12) throw new Error('Invalid page transform');
  const [g,h,i,j,k,l] = [d/det,-b/det,-c/det,a/det,(c*f-d*e)/det,(b*e-a*f)/det];
  const [A,B,C,D,E,F] = viewport;
  return [A*g+C*h,B*g+D*h,A*i+C*j,B*i+D*j,A*k+C*l+E,B*k+D*l+F];
}
export function pageRect(rect, page, viewport, base) {
  const points = [[rect.left,rect.top],[rect.right,rect.top],[rect.left,rect.bottom],[rect.right,rect.bottom]].map(([x,y]) => {
    const pdf = viewport.convertToPdfPoint((x-page.left)*viewport.width/page.width,(y-page.top)*viewport.height/page.height);
    return base.convertToViewportPoint(...pdf);
  });
  const xs=points.map(p=>p[0]), ys=points.map(p=>p[1]);
  const x=Math.max(0,Math.min(...xs)), y=Math.max(0,Math.min(...ys));
  return [x,y,Math.min(base.width,Math.max(...xs))-x,Math.min(base.height,Math.max(...ys))-y];
}

/** 挂载 script 指定书籍的批注 UI、持久队列及退出补传；无 PDF 应用时直接返回。 */
async function start(script) {
  const app=globalThis.PDFViewerApplication;
  if (!app) return;
  await app.initializedPromise;
  const zh=(navigator.language||'').toLowerCase().startsWith('zh');
  const t=(en,cn)=>zh?cn:en;
  const root=script.dataset.apiRoot, csrf=script.dataset.csrf;
  const control=document.createElement('div');
  Object.assign(control.style,{position:'fixed',bottom:'12px',right:'16px',zIndex:'10000',display:'flex',flexWrap:'wrap',gap:'8px',maxWidth:'min(90vw,700px)',background:'#222',padding:'8px',borderRadius:'8px',color:'white',font:'13px sans-serif'});
  const toggle=document.createElement('button'),refresh=document.createElement('button'),notes=document.createElement('button'),status=document.createElement('span');
  toggle.textContent=t('Hide annotations','隐藏批注'); refresh.textContent=t('Refresh annotations','刷新批注'); notes.textContent=t('Page notes','本页批注');
  status.setAttribute('role','status');control.append(toggle,refresh,notes,status);document.body.append(control);
  const panel=document.createElement('div'); panel.hidden=true;
  Object.assign(panel.style,{position:'fixed',bottom:'65px',right:'16px',zIndex:'10001',maxWidth:'min(80vw,400px)',maxHeight:'55vh',overflow:'auto',background:'#222',color:'white',padding:'12px',borderRadius:'8px',font:'14px sans-serif'});document.body.append(panel);
  const menu=document.createElement('div');menu.hidden=true;menu.setAttribute('role','menu');
  Object.assign(menu.style,{position:'fixed',zIndex:'10002',background:'#222',color:'white',padding:'8px',borderRadius:'6px',boxShadow:'0 2px 12px #0008'});document.body.append(menu);
  let visible=true,metadata=null,revisions=new Map(),webRevisions=new Map(),generation=0,busy=false;
  const hashes=new WeakMap(), pageSessions=new Map(), pageStatuses=new Map();
  const syncAPI=globalThis.LibraryAnnotationSync;
  /** 汇总全部页的同步状态，避免某一页成功掩盖另一页未上传；value 可省略。 */
  function report(page, value) {
    pageStatuses.set(page,value);
    const severity={conflict:5,error:4,pending:3,syncing:2,loading:1,synced:0};
    const aggregate=[...pageStatuses.values()].sort((a,b)=>severity[b.phase]-severity[a.phase])[0];
    status.textContent=syncAPI.message(aggregate,zh);status.dataset.phase=aggregate.phase;
  }
  /** 返回 page 的账号及文件隔离会话；首次恢复本地队列并校验远端。 */
  async function pageSession(page) {
    if(!pageSessions.has(page)) {
      const route={owner:script.dataset.owner,bookID:script.dataset.bookId,bookUUID:metadata.book_uuid,
        version:metadata.file_version,format:'PDF',page,metadataRoot:root,url:`${prefix()}/web-pages/${page}`};
      const session=syncAPI.open(route,{onStatus:value=>report(page,value),onChange:value=>{webRevisions.set(page,value.revision);render(page+1);}});
      pageSessions.set(page,session);
      await session.flush();
    }
    return pageSessions.get(page);
  }
  const prefix=()=>`${root}/${metadata.file_version}`;
  const json=async(url,options={})=>{
    const response=await fetch(url,{credentials:'same-origin',cache:'no-store',...options,headers:{Accept:'application/json',...(options.headers||{})}});
    if (!response.ok || !(response.headers.get('content-type')||'').includes('application/json')) {
      const error=new Error(response.status===409?t('Changed elsewhere. Refresh before editing.','其他设备已更新，请先刷新再编辑。'):t('Annotations unavailable. Retry refresh.','暂时无法加载批注，请重试刷新。'));error.status=response.status;throw error;
    }
    return response.json();
  };
  toggle.onclick=()=>{visible=!visible;toggle.textContent=visible?t('Hide annotations','隐藏批注'):t('Show annotations','显示批注');document.querySelectorAll('.library-handwriting').forEach(layer=>layer.hidden=!visible);};
  /** 重绘 number 页的远端 SVG 和待传本地草稿，number 从一开始；不写入 PDF。 */
  function render(number) {
    if (!metadata) return;
    const page=app.pdfViewer.getPageView(number-1);
    if (!page?.pdfPage || !page.viewport) return;
    page.div.querySelectorAll('.library-handwriting').forEach(layer=>layer.remove());
    const geometry=metadata.pages[number-1],base=page.pdfPage.getViewport({scale:1,rotation:0});
    if (Math.abs(base.width-geometry.width)>.1 || Math.abs(base.height-geometry.height)>.1) {status.textContent=t('Page geometry mismatch','页面尺寸不匹配');return;}
    const matrix=overlayMatrix(page.viewport.transform,base.transform);
    for (const [stream,map] of [['pages',revisions],['web-pages',webRevisions]]) {
      if(stream==='web-pages' && pageSessions.get(number-1)?.state.dirty) continue;
      const revision=map.get(number-1);if (!revision) continue;
      const image=document.createElement('img');image.className='library-handwriting';image.alt='';image.setAttribute('aria-hidden','true');image.draggable=false;image.hidden=!visible;
      image.dataset.revision=revision;image.dataset.stream=stream;image.src=`${prefix()}/${stream}/${number-1}/svg?revision=${revision}`;
      Object.assign(image.style,{position:'absolute',top:'0',left:'0',width:`${geometry.width}px`,height:`${geometry.height}px`,transformOrigin:'0 0',transform:`matrix(${matrix.join(',')})`,pointerEvents:'none',zIndex:stream==='pages'?'3':'4'});page.div.append(image);
    }
    const local=pageSessions.get(number-1);
    if(local?.state.dirty) {
      const svg=document.createElementNS('http://www.w3.org/2000/svg','svg');svg.classList.add('library-handwriting');
      svg.setAttribute('viewBox',`0 0 ${geometry.width} ${geometry.height}`);
      Object.assign(svg.style,{position:'absolute',top:'0',left:'0',width:`${geometry.width}px`,height:`${geometry.height}px`,transformOrigin:'0 0',transform:`matrix(${matrix.join(',')})`,pointerEvents:'none',zIndex:'4'});
      for(const item of local.state.items) for(const [x,y,w,h] of item.rects) {
        const rectangle=document.createElementNS(svg.namespaceURI,'rect');
        for(const [name,value] of Object.entries({x,y:item.kind==='underline'?y+h-2:y,width:item.kind==='note'?12:w,height:item.kind==='underline'?2:(item.kind==='note'?12:h),fill:item.kind==='note'?'#ff9800':'#ffdf00','fill-opacity':'.4'})) rectangle.setAttribute(name,String(value));
        svg.append(rectangle);
      }
      svg.hidden=!visible;page.div.append(svg);
    }
  }
  /** 校验当前文件并刷新远端图层，同时恢复属于该文件的全部待传页面。 */
  async function reload() {
    const current=++generation;refresh.disabled=true;status.textContent=t('Loading…','加载中…');
    try {
      const next=await json(root),pdf=app.pdfDocument;
      if (!pdf) return;
      if (!hashes.has(pdf)) hashes.set(pdf,pdf.getData().then(data=>crypto.subtle.digest('SHA-256',data)).then(hash=>Array.from(new Uint8Array(hash),byte=>byte.toString(16).padStart(2,'0')).join('')));
      if (await hashes.get(pdf)!==next.file_version) {metadata=null;document.querySelectorAll('.library-handwriting').forEach(layer=>layer.remove());throw new Error(t('PDF changed. Reload reader.','PDF 已改变，请重新打开。'));}
      const [ink,web]=await Promise.all([json(`${root}/${next.file_version}/pages`),json(`${root}/${next.file_version}/web-pages`)]);
      if (current!==generation) return;
      metadata=next;revisions=new Map(ink.pages.map(item=>[item.page,item.revision]));webRevisions=new Map(web.pages.map(item=>[item.page,item.revision]));
      const keyPrefix=['annotation-queue-v1',script.dataset.owner,metadata.book_uuid,metadata.file_version,'PDF',''].join('|');
      for(let i=0;i<localStorage.length;i++) {
        const key=localStorage.key(i);if(key?.startsWith(keyPrefix)) await pageSession(Number(key.slice(keyPrefix.length)));
      }
      document.querySelectorAll('.library-handwriting').forEach(layer=>layer.remove());for(let n=1;n<=app.pdfViewer.pagesCount;n++) render(n);
      if(!pageStatuses.size) status.textContent=t('Annotations loaded · right-click to annotate','批注已加载，可右键新增批注');
    } catch(error) {status.textContent=error.message;} finally {if(current===generation) refresh.disabled=false;}
  }
  /** 将 change 应用于 page 的当前草稿；先本机落盘，再上传，失败时保留可见草稿。 */
  async function edit(page,change) {
    if(busy) return;busy=true;menu.hidden=true;
    try {
      const session=await pageSession(page);session.change(change(session.state.items));render(page+1);
      await session.flush();webRevisions.set(page,session.state.revision);render(page+1);
    } catch(error) {
      status.textContent=error.message;
    } finally {busy=false;}
  }
  async function showNotes() {
    panel.replaceChildren();panel.hidden=false;
    if(!metadata) return;
    const page=app.pdfViewer.currentPageNumber-1;
    try {
      const current=(await pageSession(page)).snapshot();
      const close=document.createElement('button');close.textContent=t('Close','关闭');close.onclick=()=>panel.hidden=true;panel.append(close);
      if(!current.items.length) {const empty=document.createElement('p');empty.textContent=t('No desktop annotations on this page','本页暂无电脑端批注');panel.append(empty);}
      for(const item of current.items) {
        const row=document.createElement('div');Object.assign(row.style,{padding:'10px 0',borderBottom:'1px solid #555',whiteSpace:'pre-wrap',overflowWrap:'anywhere'});
        const text=document.createElement('p');text.textContent=item.text || (item.kind==='highlight'?t('Highlight','高亮'):t('Underline','下划线'));row.append(text);
        const remove=document.createElement('button');remove.textContent=t('Delete','删除');remove.onclick=async()=>{await edit(page,items=>items.filter(x=>x.id!==item.id));await showNotes();};row.append(remove);panel.append(row);
      }
    } catch(error) {status.textContent=error.message;}
  }
  document.addEventListener('contextmenu',event=>{
    if(!metadata || !csrf || busy) return;
    const div=event.target.closest?.('.page[data-page-number]');if(!div) return;
    const number=Number(div.dataset.pageNumber),page=app.pdfViewer.getPageView(number-1);if(!page?.pdfPage) return;
    const bounds=div.getBoundingClientRect(),base=page.pdfPage.getViewport({scale:1,rotation:0});
    const selection=window.getSelection();let rects=[];
    if(selection?.rangeCount && !selection.isCollapsed) {
      const range=selection.getRangeAt(0);
      if(!div.contains(range.startContainer) || !div.contains(range.endContainer)) return;
      rects=Array.from(range.getClientRects()).filter(r=>r.width>0&&r.height>0&&r.left>=bounds.left-1&&r.right<=bounds.right+1&&r.top>=bounds.top-1&&r.bottom<=bounds.bottom+1).slice(0,100).map(r=>pageRect(r,bounds,page.viewport,base)).filter(r=>r[2]>0&&r[3]>0);
    }
    const text=(selection?.toString()||'').slice(0,1000);
    const point=pageRect({left:event.clientX,top:event.clientY,right:event.clientX+1,bottom:event.clientY+1},bounds,page.viewport,base);
    event.preventDefault();menu.replaceChildren();menu.hidden=false;
    const add=(label,kind)=>{const button=document.createElement('button');button.textContent=label;button.setAttribute('role','menuitem');Object.assign(button.style,{display:'block',padding:'8px',width:'100%'});button.onclick=()=>{
      let note=text;if(kind==='note') {note=window.prompt(t('Note','批注内容'),text);if(note===null) {menu.hidden=true;return;}note=note.trim().slice(0,1000);if(!note) return;}
      const item={id:crypto.randomUUID(),kind,rects:kind==='note'?[point]:rects,text:note};edit(number-1,items=>[...items,item]);
    };menu.append(button);};
    if(rects.length) {add(t('Highlight selection','高亮所选文字'),'highlight');add(t('Underline selection','给所选文字加下划线'),'underline');}
    add(t('Add note','添加文字批注'),'note');
    Object.assign(menu.style,{left:`${Math.min(event.clientX,window.innerWidth-220)}px`,top:`${Math.min(event.clientY,window.innerHeight-150)}px`});
  });
  document.addEventListener('pointerdown',event=>{if(!menu.contains(event.target)) menu.hidden=true;});
  document.addEventListener('keydown',event=>{if(event.key==='Escape') {menu.hidden=true;panel.hidden=true;}});
  notes.onclick=showNotes;refresh.onclick=reload;
  status.onclick=()=>{for(const session of pageSessions.values())void session.flush();};
  for(const [label,useCloud] of [[t('Use cloud annotations','使用云端批注'),true],[t('Keep local annotations','保留本机批注'),false]]) {
    const button=document.createElement('button');button.textContent=label;button.hidden=true;
    button.onclick=async()=>{for(const session of pageSessions.values())if(session.state.conflict)await session.resolve(useCloud);};
    control.append(button);
    const show=()=>{button.hidden=![...pageSessions.values()].some(session=>session.state.conflict);};
    window.addEventListener('annotationstatuschange',show);
  }
  app.eventBus.on('pagerendered',({pageNumber})=>render(pageNumber));app.eventBus.on('pagesinit',reload);
  app.eventBus.on('rotationchanging',()=>{for(let n=1;n<=app.pdfViewer.pagesCount;n++) render(n);});window.addEventListener('focus',reload);
  if(app.pdfDocument) await reload();
}
if(typeof document!=='undefined') {
  const script=document.querySelector('script[data-annotation-reader]');
  const ready=()=>start(script).catch(()=>{});
  if(globalThis.PDFViewerApplication) ready();else window.addEventListener('webviewerloaded',ready,{once:true});
}

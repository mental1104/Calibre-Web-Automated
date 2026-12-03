/* One immutable pending mutation; stale devices must resolve conflicts explicitly. */
(function (global) {
  'use strict';
  class ReadingSession {
    constructor(options, remote) {
      this.options=options; this.remote=remote; this.busy=false; this.conflict=null;
      this.storage=options.storage || global.localStorage;
      this.key=['reading-v1', options.owner, options.root, remote.book_uuid, options.version].join('|');
      try { this.state=JSON.parse(this.storage.getItem(this.key) || 'null') || {snapshot:remote}; }
      catch (_) { this.state={snapshot:remote}; }
    }
    static async open(options) {
      const remote=await ReadingSession.request(options);
      if(remote.file_version!==options.version) throw new Error('文件版本已改变，请重新下载或打开。');
      const session=new ReadingSession(options,remote);
      if(session.state.pending || session.state.draft) {
        await session.flush();
        if(!session.conflict && !session.state.pending && !session.state.draft && remote.revision>(session.state.snapshot?.revision||0)) session.state.snapshot=remote;
      } else session.state.snapshot=remote;
      session.persist();return session;
    }
    static async request(options, body, refreshed=false) {
      const response=await (options.fetch || global.fetch)(options.root, {
        method:body?'PUT':'GET',credentials:'same-origin',cache:'no-store',keepalive:!!body,
        headers:{Accept:'application/json',...(body?{'Content-Type':'application/json','X-CSRFToken':options.csrf}: {})},
        ...(body?{body:JSON.stringify(body)}:{})
      });
      if(response.status===400 && body && !refreshed) {
        await ReadingSession.request(options);
        return ReadingSession.request(options,body,true);
      }
      if(response.redirected || !(response.headers.get('content-type')||'').includes('application/json')) throw new Error('登录已失效，请重新登录。');
      const value=await response.json();
      if(value.csrf_token){options.csrf=value.csrf_token;delete value.csrf_token;}
      if(!response.ok) { const error=new Error(response.status===409?'另一设备更新了阅读位置。':'同步暂时不可用，本机位置已保留。');error.status=response.status;error.value=value;throw error; }
      return value;
    }
    get locator() { return this.state.draft?.locator || this.state.pending?.locator || this.state.snapshot?.locator; }
    persist() { try { this.storage.setItem(this.key,JSON.stringify(this.state)); } catch (_) { this.status('本机空间不足，无法保留未同步位置。'); } }
    status(message) { this.options.onStatus?.(message,this.conflict); }
    record(locator, progress, opened=false) {
      const draft={locator,progress:progress??null};
      const previous=this.state.draft || (this.state.snapshot?{locator:this.state.snapshot.locator,progress:this.state.snapshot.progress}:null);
      if(!opened && JSON.stringify(draft)===JSON.stringify(previous)) return;
      this.state.draft=draft;this.persist();clearTimeout(this.timer);
      this.timer=setTimeout(()=>this.flush(),3000);
    }
    async flush() {
      if(this.busy || this.conflict) return;
      this.busy=true;
      try {
        while(this.state.pending || this.state.draft) {
          if(!this.state.pending) {
            this.state.pending={...this.state.draft,file_version:this.options.version,base_revision:this.state.snapshot?.revision||0,mutation_id:global.crypto.randomUUID()};
            this.persist();
          }
          const pending=this.state.pending;
          const saved=await ReadingSession.request(this.options,pending);
          if(saved.file_version!==this.options.version || saved.book_uuid!==this.remote.book_uuid) throw new Error('文件版本已改变，请重新打开。');
          this.state.snapshot=saved;this.state.pending=null;
          if(JSON.stringify(this.state.draft)===JSON.stringify({locator:pending.locator,progress:pending.progress})) this.state.draft=null;
          this.persist();
        }
        this.status(null);
      } catch(error) {
        if(error.status===409 && error.value?.error==='progress_conflict') {
          this.conflict=error.value.current;
          this.status('另一设备更新了阅读位置，请选择保留哪一处。');
        } else this.status(error.message);
      } finally {this.busy=false;}
    }
    useCloud() {
      if(!this.conflict)return;
      this.state={snapshot:this.conflict};this.conflict=null;this.persist();this.status(null);
      this.options.restore?.(this.state.snapshot.locator);
    }
    async keepHere() {
      if(!this.conflict)return;
      this.state.snapshot=this.conflict;this.state.draft=this.state.draft || {locator:this.state.pending.locator,progress:this.state.pending.progress};this.state.pending=null;
      this.conflict=null;this.persist();await this.flush();
    }
    async refresh() {
      if(this.state.pending || this.state.draft) return this.flush();
      try {
        const remote=await ReadingSession.request(this.options);
        if(remote.file_version!==this.options.version)throw new Error('文件已改变，请重新打开。');
        this.state.snapshot=remote;this.persist();this.options.restore?.(remote.locator);this.status(null);
      } catch(error) {this.status(error.message);}
    }
  }
  global.LibraryReadingSession=ReadingSession;
  global.LibraryReadingStatus=function () {
    const box=document.createElement('div'),text=document.createElement('span'),retry=document.createElement('button'),cloud=document.createElement('button'),here=document.createElement('button');
    box.hidden=true;box.setAttribute('role','status');
    Object.assign(box.style,{position:'fixed',top:'56px',right:'16px',zIndex:'12000',maxWidth:'min(90vw,460px)',padding:'12px',borderRadius:'12px',background:'#282b30',color:'white',font:'14px system-ui',boxShadow:'0 4px 20px #0005'});
    text.style.display='block';text.style.marginBottom='8px';
    retry.textContent='重试同步';cloud.textContent='使用云端位置';here.textContent='保留此处位置';
    for(const button of [retry,cloud,here]) { button.type='button';button.style.marginRight='8px'; }
    box.append(text,retry,cloud,here);document.body.append(box);
    let session;
    retry.onclick=()=>session?.refresh();cloud.onclick=()=>session?.useCloud();here.onclick=()=>session?.keepHere();
    return {attach:value=>{session=value;},show:(message,conflict)=>{box.hidden=!message;text.textContent=message||'';retry.hidden=!!conflict;cloud.hidden=here.hidden=!conflict;}};
  };
}(globalThis));

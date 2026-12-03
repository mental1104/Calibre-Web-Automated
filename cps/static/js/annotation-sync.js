/* 批注持久队列：每次上传保留原 mutation，服务端确认前不清除本机改动。 */
(function (global) {
  'use strict';
  const sessions = new Set();
  /** 比较批注的业务字段；参数可为不存在的节点，返回是否相同。 */
  function equal(a, b) {
    if (!a || !b) return a === b;
    return ['id','cfi','text','color','kind','rects'].every(key => JSON.stringify(a[key]) === JSON.stringify(b[key]));
  }
  /** 三方合并 base 到 mine 的修改与 remote；同一节点冲突时抛错，绝不覆盖云端。 */
  function merge(base, mine, remote) {
    const before = new Map(base.map(item => [item.id, item]));
    const local = new Map(mine.map(item => [item.id, item]));
    const result = new Map(remote.map(item => [item.id, item]));
    for (const id of new Set([...before.keys(), ...local.keys()])) {
      if (equal(before.get(id), local.get(id))) continue;
      if (!equal(result.get(id), before.get(id)) && !equal(result.get(id), local.get(id))) {
        const error = new Error('Conflicting annotation edits'); error.conflict = true; throw error;
      }
      if (local.has(id)) result.set(id, local.get(id)); else result.delete(id);
    }
    return [...result.values()];
  }
  /** 单个 PDF 页或一本 EPUB 的同步会话；options 指定隔离键、网络回调与状态通知。 */
  class AnnotationSession {
    /** 恢复 options.key 下的本地记录；损坏或无法持久化时抛错，不伪报已保存。 */
    constructor(options) {
      this.options = options; this.storage = options.storage || global.localStorage;
      this.state = JSON.parse(this.storage.getItem(options.key) || 'null') ||
        {revision:0, base:[], items:[], dirty:false, pending:null, conflict:false, lastSync:null};
      this.running = null; this.timer = null; this.delay = 2000; this.phase = this.state.dirty ? 'pending' : 'loading';
      sessions.add(this);
      if (options.transport) { this.state.transport = options.transport; this.persist(); }
    }
    /** 将队列完整写入本地存储；写入失败必须让调用方显示错误。 */
    persist() { this.storage.setItem(this.options.key, JSON.stringify(this.state)); }
    /** 发布 phase 状态和可选 error；携带最后确认时间，便于阅读器和书籍卡片持续显示。 */
    publish(phase, error = null) {
      this.phase = phase;
      this.options.onStatus?.({phase, lastSync:this.state.lastSync, error:error?.message || null});
    }
    /** 延迟 milliseconds 后重试；同一会话只保留一个定时器，冲突等待显式处理。 */
    schedule(milliseconds = 700) {
      clearTimeout(this.timer);
      if (!this.state.conflict) this.timer = setTimeout(() => { void this.flush(); }, milliseconds);
    }
    /** 保存完整 items 草稿并计划上传；先落盘成功才替换内存状态。 */
    change(items) {
      const next = {...this.state, items, dirty:true};
      this.storage.setItem(this.options.key, JSON.stringify(next)); this.state = next;
      this.publish(this.state.conflict ? 'conflict' : 'pending'); this.schedule();
    }
    /** 返回给高亮 UI 的当前快照；pending 只由未确认内容或真实失败决定。 */
    snapshot() { return {...this.state, pending:this.state.dirty || this.phase === 'error' || this.phase === 'conflict'}; }
    /** 单次上传全部待处理草稿；keepalive 用于退出补传，重复调用复用当前任务。 */
    flush(keepalive = false) {
      clearTimeout(this.timer);
      if (this.running) return this.running;
      if (this.state.conflict) { this.publish('conflict'); return Promise.resolve(this.snapshot()); }
      this.running = this.run(keepalive).finally(() => { this.running = null; });
      return this.running;
    }
    /** 执行串行网络交换；上传中产生的新草稿继续排队，未知结果保留原请求编号。 */
    async run(keepalive) {
      this.publish(this.state.dirty || this.state.pending ? 'syncing' : (this.state.lastSync ? 'synced' : 'loading'));
      try {
        while (true) {
          if (!this.state.pending) {
            const remote = await this.options.read();
            if (this.state.dirty) this.state.items = merge(this.state.base, this.state.items, remote.items);
            else this.state.items = remote.items;
            this.state.base = remote.items; this.state.revision = remote.revision;
            if (!this.state.dirty) break;
            this.state.pending = {schema_version:1, base_revision:remote.revision,
              mutation_id:global.crypto.randomUUID(), items:this.state.items};
            this.persist();
          }
          const pending = this.state.pending;
          let saved;
          try { saved = await this.options.write(pending, keepalive); }
          catch (error) {
            if (error.status === 409 && !error.fileChanged) {
              // 409 明确拒绝了本次写入，可安全重新读取并三方合并；网络异常则保持原请求。
              this.state.pending = null; this.persist(); continue;
            }
            throw error;
          }
          const unchanged = JSON.stringify(this.state.items) === JSON.stringify(pending.items);
          this.state.pending = null; this.state.revision = saved.revision; this.state.base = saved.items;
          if (unchanged) { this.state.items = saved.items; this.state.dirty = false; }
          this.persist();
          if (!this.state.dirty) {
            // 幂等重放可能返回旧确认；再读取当前云端，避免把旧 revision 当成最新目录。
            const current = await this.options.read();
            if (this.state.dirty) continue;
            this.state.revision = current.revision; this.state.base = current.items; this.state.items = current.items;
            break;
          }
        }
        this.state.lastSync = Date.now(); this.persist(); this.delay = 2000; this.publish('synced');
      } catch (error) {
        if (error.conflict || error.fileChanged) { this.state.conflict = true; this.persist(); this.publish('conflict', error); }
        else { this.publish('error', error); this.schedule(this.delay); this.delay = Math.min(60000, this.delay * 2); }
      }
      this.options.onChange?.(this.snapshot());
      return this.snapshot();
    }
    /** 显式选择云端或本机内容；useCloud 为真时采用云端，否则以当前云端 revision 重提本机草稿。 */
    async resolve(useCloud) {
      if (this.running) await this.running;
      const remote = await this.options.read();
      this.state.pending = null; this.state.conflict = false; this.state.revision = remote.revision; this.state.base = remote.items;
      if (useCloud) { this.state.items = remote.items; this.state.dirty = false; }
      else this.state.dirty = true;
      this.persist(); return this.flush();
    }
  }
  /** 将服务器实际确认状态转成可读文案；value 为状态，zh 控制中英文。 */
  function message(value, zh = false) {
    const text = {
      loading:['Loading annotations…','正在加载批注…'], syncing:['Syncing annotations…','批注同步中…'],
      pending:['Saved locally · pending upload','批注已存本机，待上传'],
      error:['Annotation sync failed · tap to retry','批注同步失败，点击重试'],
      conflict:['Annotation conflict · local copy kept','批注存在冲突，本机副本已保留'],
      synced:['Annotations synced','批注已同步']
    };
    return (text[value.phase] || text.error)[zh ? 1 : 0] +
      (value.phase === 'synced' && value.lastSync ? ' · ' + new Date(value.lastSync).toLocaleTimeString() : '');
  }
  /** 保存指定 owner、book、format 的状态回执；只写当前终端的同步状态，不冒充其他设备确认。 */
  function receipt(owner, book, format, value) {
    global.localStorage.setItem(['annotation-status-v1', owner, book, format].join('|'), JSON.stringify(value));
    global.dispatchEvent?.(new Event('annotationstatuschange'));
  }
  /** 构造同源 API 传输；route 包含账号、书籍、文件版本与端点，重放前重新验证身份。 */
  function transport(route) {
    let csrf = '';
    /** 校验网络返回的 response 并读取 JSON；错误保留状态码和版本变化标记。 */
    async function decode(response) {
      if (response.redirected || !(response.headers.get('content-type') || '').includes('application/json'))
        throw new Error('Session expired. Sign in again.');
      const value = await response.json();
      if (!response.ok) {
        const error = new Error(value.error || 'Annotation sync unavailable'); error.status = response.status;
        error.fileChanged = /version_changed|file_changed/.test(value.error || ''); throw error;
      }
      return value;
    }
    /** 获取当前账号与文件身份，拒绝账号切换或文件替换后重放旧队列。 */
    async function identity() {
      const meta = await decode(await global.fetch(route.metadataRoot, {credentials:'same-origin', cache:'no-store'}));
      if (String(meta.owner) !== String(route.owner) || meta.book_uuid !== route.bookUUID || meta.file_version !== route.version) {
        const error = new Error('Account or book version changed. Local annotations are kept.'); error.fileChanged = true; throw error;
      }
      csrf = meta.csrf_token || csrf;
    }
    return {
      /** 读取当前批注快照，返回服务端 revision 与 items。 */
      read: async () => {
        await identity(); return decode(await global.fetch(route.url, {credentials:'same-origin', cache:'no-store'}));
      },
      /** 上传不可变 body；keepalive 表示退出补传，令牌过期时仅重试同一 mutation。 */
      write: async (body, keepalive) => {
        await identity();
        for (let attempt = 0; attempt < 2; attempt++) {
          const response = await global.fetch(route.url, {method:'PUT', credentials:'same-origin', cache:'no-store', keepalive,
            headers:{Accept:'application/json', 'Content-Type':'application/json', 'X-CSRFToken':csrf}, body:JSON.stringify(body)});
          if (response.status === 400 && attempt === 0) { await identity(); continue; }
          return decode(response);
        }
      }
    };
  }
  /** 绑定 route 的持久会话；options 可提供 UI 回调，状态同时写入书籍回执。 */
  function open(route, options = {}) {
    const network = transport(route);
    return new AnnotationSession({...network, ...options, transport:route,
      key:['annotation-queue-v1', route.owner, route.bookUUID, route.version, route.format, route.page].join('|'),
      onStatus:value => { receipt(route.owner, route.bookID, [route.format,route.version,route.page].join('|'), value); options.onStatus?.(value); }
    });
  }
  /** 在书库页恢复 owner 的待传队列；逐条检查端点同源，绝不重放其他账号内容。 */
  function resume(owner) {
    for (let index = 0; index < global.localStorage.length; index++) {
      const key = global.localStorage.key(index);
      if (!key?.startsWith('annotation-queue-v1|' + owner + '|')) continue;
      try {
        const state = JSON.parse(global.localStorage.getItem(key)), route = state.transport;
        if (!route || state.conflict || String(route.owner) !== String(owner)) continue;
        const statusKey=['annotation-status-v1',owner,route.bookID,route.format,route.version,route.page].join('|');
        const status=JSON.parse(global.localStorage.getItem(statusKey)||'null');
        if (!state.dirty && !state.pending && !['syncing','loading','error'].includes(status?.phase)) continue;
        if (![route.url, route.metadataRoot].every(url => new URL(url, global.location.href).origin === global.location.origin)) continue;
        const existing=[...sessions].find(session => session.options.key === key);
        if (existing) { void existing.flush(); continue; }
        void open(route).flush();
      } catch (_) { /* 损坏记录原样保留；不覆盖或删除其他终端的恢复资料。 */ }
    }
  }
  global.LibraryAnnotationSync = {AnnotationSession, merge, message, receipt, open, resume};
  if (global.addEventListener) {
    for (const event of ['online', 'focus', 'pageshow']) global.addEventListener(event, () => {
      for (const session of sessions) void session.flush();
    });
    global.addEventListener('pagehide', () => { for (const session of sessions) if(session.state.dirty || session.state.pending) void session.flush(true); });
    global.document?.addEventListener('visibilitychange', () => {
      for (const session of sessions) if(global.document.visibilityState === 'visible' || session.state.dirty || session.state.pending) void session.flush(global.document.visibilityState !== 'visible');
    });
  }
})(typeof globalThis === 'undefined' ? window : globalThis);

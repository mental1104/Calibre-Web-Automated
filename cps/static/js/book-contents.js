/* Shared embedded contents: explicit targets, optimistic file versions and stable write IDs. */
(function () {
  'use strict';
  const root = document.getElementById('contents-editor');
  if (!root) return;
  const rows = document.getElementById('contents-rows'), status = document.getElementById('contents-status');
  const save = document.getElementById('contents-save'), add = document.getElementById('contents-add');
  const reload = document.getElementById('contents-reload');
  let snapshot, pending = null, busy = false;
  const storageKey = 'cwa-contents-v1:' + root.dataset.owner + ':' + root.dataset.url;
  function persist() {
    if (pending) localStorage.setItem(storageKey, JSON.stringify({book:snapshot.book_uuid,payload:pending}));
    else {try {localStorage.removeItem(storageKey);} catch (_) { /* A retained ID can safely replay its confirmed result. */ }}
  }
  function uuid() {
    if (crypto.randomUUID) return crypto.randomUUID();
    const data = crypto.getRandomValues(new Uint8Array(16));data[6] = (data[6] & 15) | 64;data[8] = (data[8] & 63) | 128;
    return Array.from(data, (byte, index) => ([4,6,8,10].includes(index) ? '-' : '') + byte.toString(16).padStart(2,'0')).join('');
  }
  const errors = {
    files_changed: '文件已变化。请重新读取最新目录后再保存。',
    operation_needs_recovery: '上次操作未完整结束，原文件备份已保留。请先核对服务端操作记录。',
    edit_permission_required: '需要编辑书籍权限。', authentication_required: '登录已失效，请重新登录。',
    epub_target_required: '请为每条目录选择有效的 EPUB 位置。', invalid_pdf_page: 'PDF 页码超出本书范围。',
    invalid_contents_depth: '首条目录必须为一级，后续层级不能跳级。',
    invalid_contents_title: '请填写 1–200 字的章节标题。',
    unsupported_contents_formats: '当前目录编辑支持 PDF 和 EPUB；这本书含有其他格式，已停止保存以避免只同步部分格式。'
  };
  async function response(request) {
    const value = await request, body = await value.json().catch(() => ({}));
    if (!value.ok) {
      const error = new Error(errors[body.error] || (value.status === 400 ? '请求未被接受，请重新读取或重新登录后重试。' : '操作未完成，请核对后重试。'));
      error.definitive = !!body.error && [400,409].includes(value.status) && body.error !== 'operation_needs_recovery';throw error;
    }
    return body;
  }
  function input(type, label, value) {
    const node = document.createElement('input');node.type = type;node.className = 'form-control';
    node.setAttribute('aria-label', label);node.value = value;return node;
  }
  function cell(row, node, label) { const td = row.insertCell();td.dataset.label = label;td.append(node);return td; }
  function append(entry) {
    const row = rows.insertRow();
    const title = input('text', '章节标题', entry.title || '');title.maxLength = 200;title.required = true;
    cell(row, title, '章节标题');
    const depth = input('number', '层级', (entry.depth || 0)+1);depth.min = 1;depth.max = 9;depth.required = true;depth.style.width = '80px';cell(row, depth, '层级');
    const page = input('number', 'PDF 页码', entry.page || 1);page.min = 1;page.max = snapshot.page_count;
    page.required = snapshot.formats.includes('PDF');page.style.width = '100px';cell(row, page, 'PDF 页码').hidden = !snapshot.formats.includes('PDF');
    const epub = document.createElement('select');epub.className = 'form-control';epub.setAttribute('aria-label', 'EPUB 跳转位置');
    epub.add(new Option('请选择跳转位置', ''));
    snapshot.epub_targets.forEach(target => epub.add(new Option(target.label, target.key)));
    epub.value = entry.epub || '';cell(row, epub, 'EPUB 跳转位置').hidden = !snapshot.formats.includes('EPUB');
    const actions = document.createElement('div');actions.style.display = 'flex';actions.style.gap = '4px';
    [['↑', '上移章节', () => { if (row.previousElementSibling) rows.insertBefore(row, row.previousElementSibling); }],
      ['↓', '下移章节', () => { if (row.nextElementSibling) rows.insertBefore(row.nextElementSibling, row); }],
      ['删除', '删除章节', () => row.remove()]].forEach(([text, label, action]) => {
      const button = document.createElement('button');button.textContent = text;button.className = 'btn btn-default';
      button.setAttribute('aria-label', label);button.onclick = action;actions.append(button);
    });cell(row, actions, '操作');
    row.entry = () => ({title:title.value, depth:Number(depth.value)-1,
      ...(snapshot.formats.includes('PDF') ? {page:Number(page.value)} : {}),
      ...(snapshot.formats.includes('EPUB') ? {epub:epub.value} : {})});
  }
  function locked(value) {
    busy = value;save.disabled = value || !snapshot;add.disabled = value || !snapshot;reload.disabled = value;
    rows.querySelectorAll('input,select,button').forEach(node => {node.disabled = value || !!pending;});
    add.disabled = value || !snapshot || !!pending;reload.disabled = value || !!pending;
  }
  async function load() {
    if (busy || pending) return;
    locked(true);status.textContent = '正在读取目录和核对页面…';
    try {
      snapshot = await response(fetch(root.dataset.url, {cache:'no-store'}));rows.replaceChildren();
      const stored = JSON.parse(localStorage.getItem(storageKey) || 'null');
      if (stored && stored.book === snapshot.book_uuid) pending = stored.payload;
      (pending ? pending.entries : snapshot.entries).forEach(append);document.getElementById('contents-table').hidden = false;
      root.querySelectorAll('[data-pdf]').forEach(node => {node.hidden = !snapshot.formats.includes('PDF');});
      root.querySelectorAll('[data-epub]').forEach(node => {node.hidden = !snapshot.formats.includes('EPUB');});
      const missing = snapshot.formats.includes('EPUB') ? snapshot.entries.filter(entry => !entry.epub).length : 0;
      status.textContent = `已读取 ${snapshot.entries.length} 条目录；同步格式：${snapshot.formats.join('、')}。` + (missing ? ` ${missing} 条 EPUB 位置需手动选择。` : ' 请核对标题与跳转位置。');
      if (pending) {status.textContent = '发现尚未确认的目录操作。请核对并重试原操作，使用原编号恢复结果。';save.textContent = '核对并重试原操作';}
    } catch (error) {snapshot = null;status.textContent = error.message;}
    finally {locked(false);}
  }
  add.onclick = () => append({title:'',depth:0,page:1});reload.onclick = load;
  save.onclick = async () => {
    if (busy || !snapshot) return;
    if (!pending) {
      if (Array.from(rows.querySelectorAll('input')).some(node => !node.reportValidity())) return;
      const entries = Array.from(rows.rows).map(row => row.entry());
      if (!entries.length) {status.textContent = '请至少添加一个章节。';return;}
      if (snapshot.formats.includes('EPUB') && entries.some(entry => !entry.epub)) {status.textContent = errors.epub_target_required;return;}
      if (!window.confirm('确认备份原文件，并将这份目录保存到所有现有格式？')) return;
      pending = {operation_id:uuid(), versions:snapshot.versions, entries};
      try {persist();} catch (_) {pending = null;status.textContent = '浏览器无法保存恢复记录，请允许此网站存储后再同步。';return;}
    }
    locked(true);status.textContent = '正在备份、核验并同步目录，请保持页面打开…';
    try {
      const result = await response(fetch(root.dataset.url, {method:'PUT', headers:{'Content-Type':'application/json', 'X-CSRFToken':snapshot.csrf_token},body:JSON.stringify(pending)}));
      pending = null;persist();snapshot.versions = result.versions;
      status.textContent = `已同步 ${result.entries} 条目录，格式：${result.formats.join('、')}。`;
      document.getElementById('contents-result').textContent = `原文件备份编号：${result.backup_id}。重新打开 Web 阅读器；移动端请重新下载该书的离线副本。`;
      save.textContent = '备份并同步目录';
    } catch (error) {
      if (error.definitive) {pending = null;persist();}
      status.textContent = error.message + (pending ? ' 可刷新页面后重试原操作，编号保持不变。' : ' 请核对或重新读取后再保存。');save.textContent = pending ? '核对并重试原操作' : '备份并同步目录';
    } finally {locked(false);}
  };
  load();
}());

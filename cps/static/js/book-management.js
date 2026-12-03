/* 卡片右键与选择管理：快照只涵盖当前已加载书目，所有修改由服务端再次核对身份和权限。 */
(function(){
 'use strict';
 const script=document.querySelector('script[data-book-management]');
 if(!script||document.querySelector('.book-management-root')||document.body.matches('.duplicates,.book_table'))return;
 const endpoint=script.dataset.api,selection=new Map();let cards=[],anchor=null,explicit=false,running=false,capability,menuVersion=0,menuState;
 const initial=document.querySelector('#book-management-initial');
 let capabilityValue=initial?JSON.parse(initial.textContent):{can_edit:false,can_delete:false,can_download:false,can_read_state:false,categories:[],shelves:[]};
 const previews=new Map();
 const portal=document.createElement('div');portal.className='book-management-root';
 portal.innerHTML='<button class="book-management-launch" type="button" title="Ctrl / ⌘ 点选，Shift 连选">批量管理</button><div class="book-selection-bar" hidden><strong data-selection-count></strong><button type="button" data-selection-all>全选已加载</button><button type="button" data-selection-actions>管理所选</button><button type="button" data-selection-clear>取消选择</button></div><div class="book-actions-menu" role="menu" aria-label="书籍管理" hidden></div><div class="book-management-feedback" role="status" hidden><button type="button" data-feedback-close aria-label="关闭结果">×</button><strong data-feedback-title></strong><details hidden><summary>查看未完成项</summary><ul></ul></details></div><dialog class="book-delete-dialog" aria-labelledby="book-delete-title"><h2 id="book-delete-title">确认删除</h2><p data-delete-description></p><ul data-delete-titles></ul><div><button type="button" data-delete-cancel>取消</button><button type="button" class="book-action-danger" data-delete-confirm></button></div></dialog>';
 document.body.append(portal);
 const launch=portal.querySelector('.book-management-launch'),bar=portal.querySelector('.book-selection-bar'),count=bar.querySelector('[data-selection-count]'),menu=portal.querySelector('[role="menu"]'),feedback=portal.querySelector('.book-management-feedback'),dialog=portal.querySelector('dialog');
 const actionNames={favorite:'加入收藏',unfavorite:'取消收藏',category:'调整栏目',read:'标记已读',unread:'标记未读',archive:'归档',unarchive:'取消归档',shelf_add:'加入书架',shelf_remove:'移出书架',delete:'永久删除'};
 const errorNames={selection_changed:'资料已变化，请刷新后重新选择',authentication_required:'登录已失效，请重新登录',edit_permission_required:'当前账号没有编辑权限',delete_permission_required:'当前账号没有删除权限',shelf_permission_required:'书架不存在或没有编辑权限',category_disabled:'该栏目已被关闭',invalid_operation:'操作参数无效，请重新选择',operation_unconfirmed:'结果未确认，请刷新核对',delete_not_confirmed:'删除未确认，请核对文件和书目',shelf_update_failed:'书架更新失败',read_state_failed:'阅读状态更新失败',not_attempted:'尚未执行'};
 /** 创建 tag 节点，className 与 text 仅作为属性和纯文本使用。 */
 function element(tag,className,text){const node=document.createElement(tag);if(className)node.className=className;if(text!==undefined)node.textContent=text;return node;}
 /** 发送当前账号的同源请求；400 时刷新 CSRF 后仅重放相同正文，不自动重试未知网络结果。 */
 async function api(path='',body,refreshed=false){
  const options={credentials:'same-origin',cache:'no-store',headers:{Accept:'application/json','X-Requested-With':'XMLHttpRequest','X-Library-Domain':script.dataset.library||'books'}};
  if(body!==undefined){options.method='POST';options.headers['Content-Type']='application/json';options.headers['X-CSRFToken']=document.querySelector('[name="csrf_token"]')?.value||'';options.body=JSON.stringify(body);}
  const response=await fetch(endpoint+path,options);
  if(response.status===400&&body!==undefined&&!refreshed){await capabilities(true);return api(path,body,true);}
  let value;try{value=await response.json();}catch(_){throw new Error('会话或响应异常，请刷新核对。');}
  if(response.redirected||!response.ok){const error=new Error(errorNames[value.error]||'暂时无法完成，请重试。');error.code=value.error;throw error;}
  return value;
 }
 /** 读取真实权限与新令牌；force 为真时不复用上一次能力快照。 */
 async function capabilities(force=false){
  if(!capability||force)capability=api().then(value=>{capabilityValue=value;if(value.csrf_token)for(const input of document.querySelectorAll('[name="csrf_token"]'))input.value=value.csrf_token;return value;}).catch(error=>{capability=null;throw error;});
  return capability;
 }
 /** 取得当前可见且唯一的卡片，按屏幕阅读顺序排列；随机推荐里的重复书只计一次。 */
 function visible(){const seen=new Set();return cards.filter(card=>{const id=Number(card.dataset.managedBookId),rect=card.getBoundingClientRect();if(!rect.width||!rect.height||seen.has(id))return false;seen.add(id);return true;}).sort((a,b)=>{const x=a.getBoundingClientRect(),y=b.getBoundingClientRect();return Math.abs(x.top-y.top)>8?x.top-y.top:x.left-y.left;});}
 /** 从 card 复制书籍身份和标题；后续预览与执行都必须匹配这个 UUID。 */
 function snapshot(card){return Object.freeze({id:Number(card.dataset.managedBookId),uuid:card.dataset.managedBookUuid,title:card.dataset.managedBookTitle||'未命名资料'});}
 /** 更新选中描边和工具栏；服务端执行期间禁止改变目标集合。 */
 function render(){
  for(const card of cards){const selected=selection.has(Number(card.dataset.managedBookId));card.classList.toggle('book-is-selected',selected);const check=card.querySelector('.book-card-select');if(check)check.setAttribute('aria-checked',String(selected));}
  document.body.classList.toggle('book-selection-mode',explicit||selection.size>0);bar.hidden=!explicit&&!selection.size&&!running;launch.hidden=bar.hidden?visible().length===0:true;
  if(!running)count.textContent='已选择 '+selection.size+' 本';for(const button of bar.querySelectorAll('button'))button.disabled=running;
  bar.querySelector('[data-selection-actions]').disabled=running||!selection.size;
 }
 /** 将 card 加入或移出选择；range 按上一次锚点连续选择，additive 决定是否保留其他项。 */
 function choose(card,{toggle=false,range=false,additive=false}={}){
  if(running)return;const target=snapshot(card),ordered=visible();
  if(range&&anchor!==null){const start=ordered.findIndex(node=>Number(node.dataset.managedBookId)===anchor),end=ordered.findIndex(node=>Number(node.dataset.managedBookId)===target.id);if(start>=0&&end>=0){if(!additive)selection.clear();for(const node of ordered.slice(Math.min(start,end),Math.max(start,end)+1))selection.set(Number(node.dataset.managedBookId),snapshot(node));render();return;}}
  if(!toggle&&!additive)selection.clear();if(toggle&&selection.has(target.id))selection.delete(target.id);else selection.set(target.id,target);anchor=target.id;render();
 }
 /** 清除当前选择并退出批量模式，保留书籍的普通点击打开行为。 */
 function clear(){if(running)return;selection.clear();anchor=null;explicit=false;closeMenu();render();}
 /** 关闭右键菜单，并让尚未结束的只读菜单请求失效。 */
 function closeMenu(){menu.hidden=true;menuVersion++;}
 /** 在 point 附近定位菜单；下方或右侧不足时自动向内收拢。 */
 function position(point){menu.style.left='0px';menu.style.top='0px';const rect=menu.getBoundingClientRect();menu.style.left=Math.max(8,Math.min(point.x,innerWidth-rect.width-8))+'px';menu.style.top=Math.max(8,Math.min(point.y,innerHeight-rect.height-8))+'px';}
 /** 向当前菜单添加 name 操作；handler 由用户点击触发，不执行自动批处理。 */
 function item(name,handler,{danger=false,disabled=false}={}){const button=element('button',danger?'book-action-danger':'',name);button.type='button';button.setAttribute('role','menuitem');button.disabled=disabled;button.onclick=handler;menu.append(button);return button;}
 /** 向菜单添加安全的原生链接，保留下载及新标签页的浏览器语义。 */
 function link(name,url,newTab=false){const node=element('a','',name);node.href=url;node.setAttribute('role','menuitem');if(newTab){node.target='_blank';node.rel='noopener';}node.onclick=closeMenu;menu.append(node);}
 /** 分组边界不参与键盘焦点，便于区分打开、整理与删除。 */
 function separator(){const node=element('div','book-menu-separator');node.setAttribute('role','separator');menu.append(node);}
 /** 根据已加载菜单状态绘制 root 或子菜单；所有行都明确作用于冻结的选择。 */
 function draw(view='root'){
  const state=menuState;if(!state)return;menu.replaceChildren();menu.append(element('div','book-menu-heading',state.targets.length===1?state.targets[0].title:'管理已选的 '+state.targets.length+' 本资料'));
  if(view!=='root')item('‹ 返回管理菜单',()=>draw());
  if(view==='category')for(const category of state.capabilities.categories)item(category.title,()=>execute('category',{category:category.id},state.targets));
  else if(view==='shelf_add'||view==='shelf_remove'){
   if(!state.capabilities.shelves.length)item('暂无可编辑的普通书架',()=>{},{disabled:true});
   for(const shelf of state.capabilities.shelves)item(shelf.title,()=>execute(view,{shelf_id:shelf.id},state.targets));
  }else if(view==='read'||view==='download'){
   const formats=state.primary.formats.filter(format=>format[view==='read'?'read_url':'download_url']);
   for(const format of formats)link(format.name,format[view==='read'?'read_url':'download_url']);
   if(!formats.length)item(view==='read'?'暂无可在线阅读的格式':'暂无可下载的格式',()=>{},{disabled:true});
  }else{
   if(state.primary){link('查看详情',state.primary.detail_url);link('在新标签页打开',state.primary.detail_url,true);
    item('阅读 / 收听  ›',()=>openFormats('read'));
    if(state.capabilities.can_download)item('下载格式  ›',()=>openFormats('download'));
    if(state.primary.edit_url)link('编辑书籍信息',state.primary.edit_url);separator();}
   if(state.capabilities.can_edit)item('移到栏目  ›',()=>draw('category'));
   item('加入收藏',()=>execute('favorite',{},state.targets));item('取消收藏',()=>execute('unfavorite',{},state.targets));
   item('加入书架  ›',()=>draw('shelf_add'));item('移出书架  ›',()=>draw('shelf_remove'));separator();
   if(state.capabilities.can_read_state){item('标记已读',()=>execute('read',{},state.targets));item('标记未读',()=>execute('unread',{},state.targets));}
   item('归档（仅当前账号）',()=>execute('archive',{},state.targets));item('取消归档',()=>execute('unarchive',{},state.targets));
   if(state.capabilities.can_delete){separator();item('永久删除…',()=>execute('delete',{},state.targets),{danger:true});}
  }
  position(state.point);
 }
 /** 分批核对 targets 与服务端实际 UUID；任何目标不可见或已替换时整组停止。 */
 async function preview(targets){const books=[];for(let index=0;index<targets.length;index+=100){const chunk=targets.slice(index,index+100),value=await api('/preview',{ids:chunk.map(book=>book.id)});if(value.missing.length||value.books.length!==chunk.length)throw new Error('部分资料已移除或不可访问，请刷新后重新选择。');for(const book of value.books){const original=chunk.find(target=>target.id===book.id);if(!original?.uuid||original.uuid.toLowerCase()!==book.uuid.toLowerCase())throw new Error('书籍身份已变化，请刷新后重新选择。');books.push(book);}}return books;}
 /** 预取 target 的格式快照；一分钟内按 ID 和 UUID 复用，只读失败不影响菜单打开。
  * 返回 Promise，成功得到当前书目，失败仍由具体操作展示；缓存最多保留 100 本。
  */
 function primaryBook(target){
  const key=target.id+':'+target.uuid,entry=previews.get(key);
  if(entry&&Date.now()-entry.time<60000)return entry.promise;
  const next={time:Date.now()};next.promise=preview([target]).then(books=>{next.book=books[0];return next.book;}).catch(error=>{if(previews.get(key)===next)previews.delete(key);throw error;});
  previews.set(key,next);if(previews.size>100)previews.delete(previews.keys().next().value);return next.promise;
 }
 /** 仅在用户进入 read/download 格式子菜单时等待详情；失败保留原菜单并显示可重试结果。 */
 async function openFormats(view){
  const state=menuState,version=menuVersion;if(!state)return;
  try{const book=await primaryBook(state.targets[0]);if(menu.hidden||version!==menuVersion)return;state.primary=book;draw(view);}
  catch(error){if(!menu.hidden&&version===menuVersion)report(error.message);}
 }
 /** 同步打开 point 处的冻结 targets 菜单；权限来自页面快照，无网络等待或加载占位。
  * targets 默认当前选择，右键已选卡片保持整组；执行时仍重新校验服务端权限和 UUID。
  */
 function openMenu(point,targets=[...selection.values()]){
  if(running||!targets.length)return;menuVersion++;menu.hidden=false;
  const target=targets[0],cached=previews.get(target.id+':'+target.uuid),base=script.dataset.bookBase||'/book/0';
  const primary=targets.length===1?(cached?.book&&Date.now()-cached.time<60000?cached.book:{...target,detail_url:base.replace(/0$/,target.id),edit_url:capabilityValue.can_edit?script.dataset.editBase?.replace(/0$/,target.id):null,formats:[]}):null;
  menuState={point,targets,capabilities:capabilityValue,primary};draw();
 }
 /** 让用户核对删除标题和总数；取消、Esc 或确认都移除本轮监听，不留下旧选择。 */
 function confirmDelete(books){
  dialog.querySelector('[data-delete-description]').textContent='将永久删除这 '+books.length+' 本资料及其所有格式文件，无法撤销。';
  const list=dialog.querySelector('[data-delete-titles]');list.replaceChildren(...books.map(book=>element('li','',book.title)));
  const cancel=dialog.querySelector('[data-delete-cancel]'),confirm=dialog.querySelector('[data-delete-confirm]');confirm.textContent='永久删除 '+books.length+' 本';
  return new Promise(resolve=>{
   /** 结束本轮 value 确认并释放监听，返回用户是否明确选择删除。 */
   function finish(value){cancel.onclick=null;confirm.onclick=null;dialog.removeEventListener('cancel',onCancel);dialog.close();resolve(value);}
   /** 处理原生 Esc；不允许 Esc 被外层批量选择快捷键抢走。 */
   function onCancel(event){event.preventDefault();finish(false);}
   cancel.onclick=()=>finish(false);confirm.onclick=()=>finish(true);dialog.addEventListener('cancel',onCancel);dialog.showModal();cancel.focus();
  });
 }
 /** 显示 title 和逐本 failures；未确认的操作不计入成功，也不自动重复删除。 */
 function report(title,failures=[]){feedback.hidden=false;feedback.querySelector('[data-feedback-title]').textContent=title;const details=feedback.querySelector('details');details.hidden=!failures.length;details.open=Boolean(failures.length);details.querySelector('ul').replaceChildren(...failures.map(value=>element('li','',value.title+'：'+value.error)));}
 /** 执行用户明确选择的 action；目标在执行期间冻结，逐批保留成功、失败和未执行结果。 */
 async function execute(action,extra,targets){
  if(running)return;closeMenu();running=true;render();count.textContent='正在核对 '+targets.length+' 本资料…';
  const confirmed=[],failures=[];let began=false;
  try{
   await capabilities(true);const books=await preview(targets);
   if(action==='delete'&&!await confirmDelete(books))return;
   began=true;
   for(let index=0;index<books.length;index+=25){
    const chunk=books.slice(index,index+25);count.textContent='正在'+actionNames[action]+' · '+index+' / '+books.length;
    let value;
    try{value=await api('/execute',{action,...extra,...(action==='delete'?{confirm_delete:true}:{}),books:chunk.map(book=>({id:book.id,uuid:book.uuid}))});}
    catch(error){for(const book of chunk)failures.push({id:book.id,title:book.title,error:error.code?error.message:'结果未确认，请刷新核对后再操作'});for(const book of books.slice(index+chunk.length))failures.push({id:book.id,title:book.title,error:'尚未执行'});break;}
    if(!Array.isArray(value.results)||value.results.length!==chunk.length||value.results.some(result=>!chunk.some(book=>book.id===result.id&&book.uuid===result.uuid)||typeof result.success!=='boolean'))throw new Error('执行回执异常，请刷新核对结果。');
    for(const result of value.results){const book=chunk.find(book=>book.id===result.id);if(result.success)confirmed.push(book);else failures.push({id:book.id,title:book.title,error:errorNames[result.error]||'操作未完成'});}
   }
   for(const book of confirmed)selection.delete(book.id);
   if(!failures.length)explicit=false;
   report(actionNames[action]+'：已确认 '+confirmed.length+' / '+books.length+' 本'+(failures.length?'，其余保留选中':''),failures);
  }catch(error){report((began?'执行结果需要核对：':'未开始操作：')+error.message);}
  finally{
   running=false;render();
   if(confirmed.length){
    if(!document.querySelector('#category-library,#favorite-list')&&!failures.length){location.reload();return;}
    window.dispatchEvent(new CustomEvent('bookmanagementchange',{detail:{action,ids:confirmed.map(book=>book.id)}}));
   }
  }
 }
 /** 给所有实际书籍卡片增加选择控件；目录卡、表格与专用去重界面不进入此流程。 */
 function prepare(){
  const content=document.querySelector('body > .container-fluid > .row-fluid > .col-sm-10');if(!content)return;
  cards=[...content.querySelectorAll('[data-managed-book-id][data-managed-book-uuid]')].filter(card=>card.matches('.book,.category-card'));
  const loaded=new Set(cards.map(card=>Number(card.dataset.managedBookId)));for(const id of selection.keys())if(!loaded.has(id))selection.delete(id);
  for(const card of cards){
   if(card.classList.contains('book-manageable'))continue;card.classList.add('book-manageable');
   const button=element('button','book-card-select','✓');button.type='button';button.setAttribute('role','checkbox');button.setAttribute('aria-checked','false');button.setAttribute('aria-label','选择《'+snapshot(card).title+'》');card.append(button);
  }
  render();
 }
 /** 从 event 找到真正的书籍卡片，忽略目录和页面上的其他上下文菜单。 */
 function targetCard(event){return event.target.closest?.('.book-manageable')||null;}
 document.addEventListener('click',event=>{
  const card=targetCard(event);if(!card||event.button!==0||event.target.closest('[data-favorite-url]'))return;
  const check=event.target.closest('.book-card-select'),modified=event.ctrlKey||event.metaKey||event.shiftKey;
  if(check||modified||explicit||selection.size||!event.target.closest('a,button,input')){event.preventDefault();event.stopImmediatePropagation();closeMenu();choose(card,{toggle:Boolean(check||event.ctrlKey||event.metaKey||explicit),range:event.shiftKey,additive:event.ctrlKey||event.metaKey});}
 },true);
 document.addEventListener('dblclick',event=>{const card=targetCard(event);if(!card||event.ctrlKey||event.metaKey||event.shiftKey)return;const link=card.querySelector('.category-card-link,.book-cover-link,a[href*="/book/"]');if(link){event.preventDefault();location.assign(link.href);}},true);
 document.addEventListener('contextmenu',event=>{const card=targetCard(event);if(!card)return;event.preventDefault();event.stopImmediatePropagation();if(running)return;if(!selection.has(Number(card.dataset.managedBookId)))choose(card);void openMenu({x:event.clientX,y:event.clientY});},true);
 document.addEventListener('pointerdown',event=>{if(!menu.hidden&&!menu.contains(event.target))closeMenu();});
 document.addEventListener('keydown',event=>{
  if(dialog.open||event.target.closest('input,textarea,select,[contenteditable="true"]'))return;
  if(!menu.hidden){const items=[...menu.querySelectorAll('[role="menuitem"]:not(:disabled)')],index=items.indexOf(document.activeElement);if(event.key==='Escape'){event.preventDefault();closeMenu();return;}if(['ArrowDown','ArrowUp','Home','End'].includes(event.key)){event.preventDefault();const next=event.key==='Home'?0:event.key==='End'?items.length-1:(index+(event.key==='ArrowDown'?1:-1)+items.length)%items.length;items[next]?.focus();return;}}
  if((event.ctrlKey||event.metaKey)&&event.key.toLowerCase()==='a'&&visible().length){event.preventDefault();if(!running){for(const card of visible())selection.set(Number(card.dataset.managedBookId),snapshot(card));render();}}
  else if(event.key==='Escape'&&selection.size){event.preventDefault();clear();}
  else if(event.key==='Delete'&&selection.size){event.preventDefault();void capabilities().then(value=>{if(value.can_delete)return execute('delete',{},[...selection.values()]);}).catch(error=>report(error.message));}
  else if(event.key==='ContextMenu'||event.key==='F10'&&event.shiftKey){const card=targetCard(event);if(card){event.preventDefault();if(!selection.has(Number(card.dataset.managedBookId)))choose(card);const rect=card.getBoundingClientRect();void openMenu({x:rect.left+20,y:rect.top+20});}}
 });
 launch.onclick=()=>{explicit=true;render();};bar.querySelector('[data-selection-clear]').onclick=clear;bar.querySelector('[data-selection-all]').onclick=()=>{if(!running){for(const card of visible())selection.set(Number(card.dataset.managedBookId),snapshot(card));render();}};
 bar.querySelector('[data-selection-actions]').onclick=event=>{const rect=event.currentTarget.getBoundingClientRect();void openMenu({x:rect.left,y:rect.top-10});};feedback.querySelector('[data-feedback-close]').onclick=()=>{feedback.hidden=true;};
 // 指针移入或键盘聚焦时预取格式；右键打开本身始终同步，关闭后也不会被迟到请求重开。
 document.addEventListener('pointerover',event=>{const card=targetCard(event);if(card)void primaryBook(snapshot(card)).catch(()=>{});});
 document.addEventListener('focusin',event=>{const card=targetCard(event);if(card)void primaryBook(snapshot(card)).catch(()=>{});});
 void capabilities().catch(()=>{});
 window.addEventListener('resize',closeMenu);document.addEventListener('scroll',event=>{if(!(event.target instanceof Node&&menu.contains(event.target)))closeMenu();},true);
 const content=document.querySelector('body > .container-fluid > .row-fluid > .col-sm-10');let scheduled=false;
 if(content)new MutationObserver(()=>{if(!scheduled){scheduled=true;requestAnimationFrame(()=>{scheduled=false;prepare();});}}).observe(content,{childList:true,subtree:true});
 prepare();
})();

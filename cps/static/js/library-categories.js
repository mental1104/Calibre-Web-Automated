/* 服务端控制四类主栏目；原生链接支持返回，搜索请求取消后不覆盖较新的结果。 */
(function(){
 'use strict';
 /** 请求同源 url；payload 存在时 PUT，signal 用于取消过期搜索。 */
 async function api(url,payload,signal){
  const options={credentials:'same-origin',cache:'no-store',signal,headers:{Accept:'application/json'}};
  if(payload!==undefined){options.method='PUT';options.headers['Content-Type']='application/json';options.headers['X-CSRFToken']=document.querySelector('[name="csrf_token"]')?.value||'';options.body=JSON.stringify(payload);}
  const response=await fetch(url,options);
  if(response.redirected||response.status===401)throw new Error('登录已失效，请重新登录。');
  if(!response.ok)throw new Error(response.status===403?'当前账号没有管理权限。':'暂时无法连接书库，请重试。');
  return response.json();
 }
 const navigation=document.querySelector('[data-category-navigation]');
 /** 将 capability 中的真实计数更新到顶部；不把加载失败当作零项资料。 */
 function updateNavigation(capability){
  for(const item of capability.categories){const count=navigation?.querySelector('[data-category-count="'+item.id+'"]');if(count)count.textContent=Number(item.count).toLocaleString();}
  if(capability.csrf_token)for(const input of document.querySelectorAll('[name="csrf_token"]'))input.value=capability.csrf_token;
  return capability;
 }
 /** 根据 category 标记当前主栏目；详情页也沿用资料的真实分类。 */
 function selectNavigation(category){
  for(const link of navigation?.querySelectorAll('[data-category-link]')||[]){if(link.dataset.categoryLink===category)link.setAttribute('aria-current','page');else link.removeAttribute('aria-current');}
 }
 let configuration;
 if(navigation){
  const header=document.querySelector('body > .navbar'),shell=navigation.parentElement;
  /** 测量真实工具栏与栏目栏，给两种主题和窄屏留出准确空间。 */
  function measure(){document.body.style.setProperty('--sections-header-bottom',Math.max(0,header?.getBoundingClientRect().bottom||0)+'px');document.body.style.setProperty('--sections-height',shell.getBoundingClientRect().height+'px');}
  const observer=new ResizeObserver(measure);if(header)observer.observe(header);observer.observe(shell);window.addEventListener('resize',measure);window.addEventListener('scroll',measure,{passive:true});measure();
  navigation.addEventListener('keydown',event=>{
   const links=[...navigation.querySelectorAll('a')],index=links.indexOf(document.activeElement);if(index<0)return;
   const targets={ArrowRight:(index+1)%links.length,ArrowLeft:(index+links.length-1)%links.length,Home:0,End:links.length-1};
   if(event.key in targets){event.preventDefault();links[targets[event.key]].focus();}
  });
  configuration=api(navigation.dataset.config).then(updateNavigation);configuration.catch(()=>{});
 }
 const root=document.querySelector('#category-library');
 if(root){
  const cards=document.querySelector('#category-books'),status=document.querySelector('#category-status'),more=document.querySelector('#category-more'),retry=document.querySelector('#category-retry'),query=document.querySelector('#category-query');
  const clear=document.querySelector('#category-clear'),empty=document.querySelector('#category-empty'),errorBox=document.querySelector('#category-error'),errorText=document.querySelector('#category-error-text');
  const category=root.dataset.category||location.pathname.split('/').pop(),title=root.dataset.categoryTitle||document.querySelector('h1')?.textContent||'资料';
  let offset=0,search='',busy=false,controller,timer,generation=0,failedReset=true;
  query.value=new URL(location.href).searchParams.get('q')||'';
  const sorting=document.querySelector('#category-sort');
  if(sorting){const value=new URL(location.href).searchParams.get('sort');if(['recentread','new','title'].includes(value))sorting.value=value;sorting.addEventListener('change',()=>{void load(true);});}
  /** 以文本节点生成 book 卡片；封面失败时使用栏目占位，不插入服务端 HTML。 */
  function card(book){
   const node=document.createElement('article');node.className='category-card';node.dataset.managedBookId=book.id;node.dataset.managedBookUuid=book.uuid;node.dataset.managedBookTitle=book.title;
   const link=document.createElement('a');link.className='category-card-link';link.href=root.dataset.bookBase.replace(/0$/,book.id);
   const cover=document.createElement('div');cover.className='category-card-cover';
   const placeholder=document.createElement('span');placeholder.className='category-card-placeholder';placeholder.textContent=title;placeholder.setAttribute('aria-hidden','true');
   const image=document.createElement('img');image.alt='';image.loading='lazy';image.decoding='async';image.src=root.dataset.coverBase.replace(/0$/,book.id);image.onerror=()=>image.remove();cover.append(placeholder,image);
   const heading=document.createElement('h2');heading.className='category-card-title';heading.textContent=book.title;
   const author=document.createElement('p');author.className='category-card-author';author.textContent=book.authors;
   const receipt=document.createElement('small');receipt.dataset.annotationBook=book.id;receipt.setAttribute('role','status');receipt.hidden=true;
   link.append(cover,heading,author);node.append(link,receipt);return node;
  }
  /** 渲染 page 对应的空状态；搜索无结果与栏目尚无资料分别提供下一步。 */
  function showEmpty(page){
   if(!empty)return;empty.hidden=page.total!==0;if(page.total)return;
   document.querySelector('#category-empty-title').textContent=search?'没有匹配的资料':'还没有'+title;
   document.querySelector('#category-empty-description').textContent=search?'换一个标题或作者试试，也可以清空搜索查看全部资料。':(category==='books'?'上传书籍后，就可以在这里开始阅读和整理。':'在资料详情页将类别改为“'+title+'”，即可在这里独立管理。');
   document.querySelector('#category-empty-clear').hidden=!search;const library=document.querySelector('#category-empty-library');if(library)library.hidden=Boolean(search);
  }
  /** 读取一页资料；reset 取消旧请求，服务器确认成功前保留已有卡片。 */
  async function load(reset){
   clearTimeout(timer);if(!reset&&busy)return;if(reset){controller?.abort();generation++;}
   const current=generation,requestedSearch=reset?query.value.trim():search,requestedOffset=reset?0:offset;
   controller=new AbortController();busy=true;failedReset=reset;more.disabled=true;retry.hidden=true;if(errorBox)errorBox.hidden=true;
   if(clear)clear.hidden=!query.value;root.setAttribute('aria-busy','true');status.textContent=requestedSearch?'正在搜索…':'正在加载…';
   try{
    const url=new URL(root.dataset.url,location.href);url.search=new URLSearchParams({offset:requestedOffset,limit:30,search:requestedSearch,sort:sorting?.value||'recentread'}).toString();
    const page=await api(url,undefined,controller.signal);if(current!==generation)return;
    if(reset){search=requestedSearch;offset=0;cards.replaceChildren();const address=new URL(location.href);if(search)address.searchParams.set('q',search);else address.searchParams.delete('q');address.searchParams.set('sort',sorting?.value||'recentread');history.replaceState(null,'',address);}
    const fragment=document.createDocumentFragment();for(const book of page.rows)fragment.append(card(book));cards.append(fragment);offset+=page.rows.length;
    status.textContent=page.total?(search?'共 '+page.totalNotFiltered+' 项资料 · 找到 '+page.total+' 项':'共 '+page.total+' 项资料'):(search?'没有匹配的资料':'此分类暂无资料');
    more.hidden=offset>=page.total;showEmpty(page);
   }catch(error){if(error.name==='AbortError'||current!==generation)return;status.textContent='加载未完成，已显示的资料已保留。';if(errorText)errorText.textContent=error.message;else status.textContent=error.message;if(errorBox)errorBox.hidden=false;retry.hidden=false;}
   finally{if(current===generation){busy=false;root.setAttribute('aria-busy','false');more.disabled=false;}}
  }
  /** 清空搜索并回到当前栏目的第一页，同时保留输入焦点。 */
  function resetSearch(){query.value='';query.focus();void load(true);}
  document.querySelector('#category-search').onsubmit=event=>{event.preventDefault();void load(true);};more.onclick=()=>load(false);retry.onclick=()=>load(failedReset);
  query.addEventListener('input',event=>{if(clear)clear.hidden=!query.value;clearTimeout(timer);controller?.abort();generation++;if(!event.isComposing)timer=setTimeout(()=>load(true),300);});
  clear?.addEventListener('click',resetSearch);document.querySelector('#category-empty-clear')?.addEventListener('click',resetSearch);
  document.addEventListener('keydown',event=>{const editing=event.target.closest('input,textarea,select,[contenteditable="true"]');if(event.key==='/'&&!editing&&!event.ctrlKey&&!event.metaKey&&!event.altKey){event.preventDefault();query.focus();}else if(event.key==='Escape'&&document.activeElement===query){event.preventDefault();resetSearch();}});
  void load(true).then(checkActivity);
  // 浏览器后退恢复缓存页面时重新查询，让刚退出的资料回到最近阅读首位。
  window.addEventListener('pageshow',event=>{if(event.persisted)void load(true);});
  // 另一台设备的阅读已经写入服务端，重新激活书库时读取共享排序。
  /** 书库重新可见或获得焦点时刷新共享排序；手动排序和进行中的查询保持各自状态。 */
  function refreshRecent(){if(!document.hidden&&!busy&&(!sorting||sorting.value==='recentread'))void load(true);}
  document.addEventListener('visibilitychange',refreshRecent);
  window.addEventListener('focus',refreshRecent);
  let activityRevision,checkingActivity=false;
  /** 前台每 15 秒检查账号版本，仅其他设备确实更新访问记录时重排资料。 */
  async function checkActivity(){
   if(document.hidden||busy||checkingActivity||!root.dataset.activity||sorting?.value!=='recentread')return;
   checkingActivity=true;
   try{const state=await api(root.dataset.activity);const changed=activityRevision!==undefined&&activityRevision!==state.revision;activityRevision=state.revision;if(changed)await load(true);}
   catch{/* 后台检查失败不移除当前资料；恢复网络或前台后继续检查。 */}
   finally{checkingActivity=false;}
  }
  setInterval(checkActivity,15000);
  window.addEventListener('bookmanagementchange',()=>{void api(root.dataset.config).then(updateNavigation).catch(()=>{});void load(true);});
  const settings=document.querySelector('#category-settings');
  if(settings){
   const panel=settings.closest('details'),toggle=document.querySelector('.category-settings-toggle'),notice=document.querySelector('#category-settings-status'),submit=settings.querySelector('button');submit.disabled=true;
   if(toggle){toggle.onclick=()=>{panel.open=!panel.open;if(panel.open)panel.scrollIntoView({block:'nearest',behavior:matchMedia('(prefers-reduced-motion: reduce)').matches?'instant':'smooth'});};panel.addEventListener('toggle',()=>toggle.setAttribute('aria-expanded',String(panel.open)));}
   (configuration||api(root.dataset.config).then(updateNavigation)).then(value=>{for(const input of settings.querySelectorAll('input'))input.checked=value.categories.some(item=>item.id===input.name);submit.disabled=false;}).catch(error=>{notice.textContent=error.message;});
   settings.onsubmit=async event=>{
    event.preventDefault();submit.disabled=true;notice.textContent='正在保存…';
    try{const value=await api(root.dataset.config,{enabled:[...settings.querySelectorAll('input:checked')].map(input=>input.name)});if(value.categories.some(item=>item.id===category))location.reload();else location.href=location.pathname.replace(/\/[^/]+$/,'/books');}
    catch(error){notice.textContent=error.message;submit.disabled=false;}
   };
  }
 }
 /** 为详情页加载归类控件；确认后同步更新顶部栏目选中状态与资料计数。 */
 function initializeDetails(){for(const node of document.querySelectorAll('[data-category-book]')){
  if(node.dataset.initialized)continue;node.dataset.initialized='true';
  const select=node.querySelector('select'),status=node.querySelector('[role="status"]');let current;
  const url=node.dataset.categoryBook,config=node.dataset.categoryConfig;
  Promise.all([configuration||api(config),api(url)]).then(([capability,state])=>{
   current=state.category;selectNavigation(current);
   for(const category of capability.categories){const option=document.createElement('option');option.value=category.id;option.textContent=category.title;select.append(option);}
   if(![...select.options].some(option=>option.value===current)){const option=document.createElement('option');option.value=current;option.textContent=({scores:'曲谱',comics:'漫画',documents:'文档'})[current]+'（已关闭）';select.append(option);}
   select.value=current;select.disabled=!state.can_edit;
  }).catch(error=>{status.textContent=error.message;});
  select.onchange=async()=>{
   const selected=select.value;select.disabled=true;status.textContent='正在保存…';
   try{const saved=await api(url,{category:selected});current=saved.category;selectNavigation(current);status.textContent='分类已保存，各端重新加载后生效。';void api(config).then(updateNavigation).catch(()=>{});}
   catch(error){status.textContent=error.message;}finally{select.value=current;select.disabled=false;}
  };
 }}
 initializeDetails();new MutationObserver(initializeDetails).observe(document.body,{childList:true,subtree:true});
})();

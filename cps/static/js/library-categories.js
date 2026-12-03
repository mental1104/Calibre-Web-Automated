/* 四类资料共用服务端开关与归类；文本只作为数据插入 DOM。 */
(function(){
 'use strict';
 /** 请求同源 url，payload 存在时 PUT；失败显示可重试错误，不假定写入成功。 */
 async function api(url,payload){
  const options={credentials:'same-origin',cache:'no-store',headers:{Accept:'application/json'}};
  if(payload!==undefined){options.method='PUT';options.headers['Content-Type']='application/json';options.headers['X-CSRFToken']=document.querySelector('[name="csrf_token"]')?.value||'';options.body=JSON.stringify(payload);}
  const response=await fetch(url,options);
  if(response.redirected||response.status===401)throw new Error('登录已失效，请重新登录。');
  if(!response.ok)throw new Error(response.status===403?'当前账号没有管理权限。':'分类操作失败，请刷新后重试。');
  return response.json();
 }
 const root=document.querySelector('#category-library');
 if(root){
  const cards=document.querySelector('#category-books'),status=document.querySelector('#category-status'),more=document.querySelector('#category-more'),retry=document.querySelector('#category-retry'),query=document.querySelector('#category-query');
  let offset=0,search='',busy=false;
  /** 读取已分类且已过滤权限的下一页；reset 为真时重新搜索。 */
  async function load(reset){
   if(busy)return;if(reset){offset=0;search=query.value;cards.replaceChildren();}
   busy=true;more.disabled=true;retry.hidden=true;status.textContent='正在加载…';
   try{
    const url=new URL(root.dataset.url,location.href);url.search=new URLSearchParams({offset,limit:30,search}).toString();const page=await api(url);
    for(const book of page.rows){
     const card=document.createElement('div');card.className='col-sm-3 col-lg-2 col-xs-6 book';
     const link=document.createElement('a');link.href=root.dataset.bookBase.replace(/0$/,book.id);
     const image=document.createElement('img');image.src=root.dataset.coverBase.replace(/0$/,book.id);image.alt='';image.style.cssText='max-width:100%;height:180px;object-fit:contain;margin-top:20px';
     const title=document.createElement('h3');title.textContent=book.title;const author=document.createElement('p');author.textContent=book.authors;
     const receipt=document.createElement('small');receipt.dataset.annotationBook=book.id;receipt.setAttribute('role','status');receipt.hidden=true;
     link.append(image,title);card.append(link,author,receipt);cards.append(card);
    }
    offset+=page.rows.length;status.textContent=page.total?'共 '+page.total+' 项资料':(search?'没有匹配的资料':'此分类暂无资料，可在资料详情页调整类别。');more.hidden=offset>=page.total;
   }catch(error){status.textContent=error.message;retry.hidden=false;}finally{busy=false;more.disabled=false;}
  }
  document.querySelector('#category-search').onsubmit=event=>{event.preventDefault();void load(true);};more.onclick=()=>load(false);retry.onclick=()=>load(false);void load(true);
  const settings=document.querySelector('#category-settings');
  if(settings){
   const notice=document.querySelector('#category-settings-status'),submit=settings.querySelector('button');submit.disabled=true;
   api(root.dataset.config).then(value=>{for(const item of value.categories){const input=settings.elements.namedItem(item.id);if(input)input.checked=true;}submit.disabled=false;}).catch(error=>{notice.textContent=error.message;});
   settings.onsubmit=async event=>{
    event.preventDefault();submit.disabled=true;
    try{await api(root.dataset.config,{enabled:[...settings.querySelectorAll('input:checked')].map(input=>input.name)});location.href=location.pathname.replace(/\/[^/]+$/,'/books');}
    catch(error){notice.textContent=error.message;}finally{submit.disabled=false;}
   };
  }
 }
 /** 为详情页的指定 book 加载共享归类选择器；保存后只展示服务器确认值。 */
 function initializeDetails(){for(const node of document.querySelectorAll('[data-category-book]')){
  if(node.dataset.initialized)continue;node.dataset.initialized='true';
  const select=node.querySelector('select'),status=node.querySelector('[role="status"]');let current;
  const url=node.dataset.categoryBook,config=node.dataset.categoryConfig;
  Promise.all([api(config),api(url)]).then(([capability,state])=>{
   current=state.category;
   for(const category of capability.categories){const option=document.createElement('option');option.value=category.id;option.textContent=category.title;select.append(option);}
   if(![...select.options].some(option=>option.value===current)){const option=document.createElement('option');option.value=current;option.textContent=({scores:'曲谱',comics:'漫画',documents:'文档'})[current]+'（已关闭）';select.append(option);}
   select.value=current;select.disabled=!state.can_edit;
  }).catch(error=>{status.textContent=error.message;});
  select.onchange=async()=>{
   const selected=select.value;select.disabled=true;status.textContent='正在保存…';
   try{const saved=await api(url,{category:selected});current=saved.category;status.textContent='分类已保存，各端重新加载后生效。';}
   catch(error){status.textContent=error.message;}finally{select.value=current;select.disabled=false;}
  };
 }}
 initializeDetails();new MutationObserver(initializeDetails).observe(document.body,{childList:true,subtree:true});
})();

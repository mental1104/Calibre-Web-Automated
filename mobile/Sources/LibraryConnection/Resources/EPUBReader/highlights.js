/* Shared EPUB CFI highlight UI for Web and the offline LibraryPad reader. */
(function(global) {
  'use strict';
  const colors={yellow:'#FFD60A',green:'#69DC86',blue:'#69B9FF',pink:'#FF91BD'};
  function attach({rendition,load,save,zh=false,refresh,compact=false,onInteraction=()=>{},onChanged=()=>{}}) {
    const t=(en,cn)=>zh?cn:en;
    let state={revision:0,items:[]},selected=null,busy=false,painted=[];
    const bar=document.createElement('div');bar.id='library-epub-highlights';
    Object.assign(bar.style,{position:'fixed',bottom:'max(8px, env(safe-area-inset-bottom))',left:'50%',transform:'translateX(-50%)',zIndex:'10000',background:'#202124',color:'white',padding:'10px',borderRadius:'12px',font:'15px system-ui',width:'min(92vw,620px)',boxShadow:'0 2px 12px #0004',boxSizing:'border-box'});
    const row=document.createElement('div');Object.assign(row.style,{display:'flex',alignItems:'center',flexWrap:'wrap',gap:'8px'});
    const status=document.createElement('div');status.setAttribute('role','status');status.style.fontSize='12px';status.style.marginTop='8px';
    const panel=document.createElement('div');panel.hidden=true;Object.assign(panel.style,{maxHeight:'35vh',overflow:'auto',whiteSpace:'pre-wrap',overflowWrap:'anywhere'});
    const buttons=[];
    function interaction(){if(compact)bar.hidden=!selected&&panel.hidden&&!busy;onInteraction(!!selected||!panel.hidden||busy);}
    if(compact)bar.hidden=true;
    function button(label,action) {const b=document.createElement('button');b.type='button';b.textContent=label;Object.assign(b.style,{minHeight:'36px',padding:'5px 10px',borderRadius:'7px',border:'1px solid #777',cursor:'pointer'});b.onclick=action;row.append(b);return b;}
    for(const [key,label] of Object.entries({yellow:t('Yellow','黄色'),green:t('Green','绿色'),blue:t('Blue','蓝色'),pink:t('Pink','粉色')})) {
      const b=button(label,()=>add(key));b.dataset.color=key;b.style.background=colors[key];b.style.color='#111';b.disabled=true;
      // Capture the range before iPad dismisses its selection handles on an outside tap.
      b.addEventListener('pointerdown',event=>{if(selected&&!busy){event.preventDefault();add(key);}});
      buttons.push(b);
    }
    const listButton=button(t('Highlights','高亮列表'),()=>{panel.hidden=!panel.hidden;showList();interaction();});
    const syncButton=button(t('Sync','同步'),async()=>{
      if(busy)return;setBusy(true);
      try{state=await (refresh?refresh():load());paint();showList();status.textContent=state.syncStatus||(state.pending?(state.syncError||t('Saved offline. Sync is pending.','已保存在本机，等待同步。')):t('Highlights synced','高亮已同步'));}
      catch(error){status.textContent=error.message;}finally{setBusy(false);}
    });
    bar.append(row,panel,status);document.body.append(bar);
    function setBusy(value){busy=value;for(const b of buttons)b.disabled=busy||!selected;syncButton.disabled=busy;interaction();}
    function paint(){
      for(const cfi of painted){try{rendition.annotations.remove(cfi,'highlight');}catch(error){}}
      painted=[];
      for(const item of state.items){
        try{rendition.annotations.highlight(item.cfi,{id:item.id},()=>{panel.hidden=false;showList();interaction();},'library-epub-highlight',{fill:colors[item.color],'fill-opacity':'0.35','mix-blend-mode':'multiply'});painted.push(item.cfi);}catch(error){status.textContent=t('Some highlights could not be located.','部分高亮暂时无法定位。');}
      }
      listButton.textContent=t('Highlights','高亮列表')+` (${state.items.length})`;onChanged();
    }
    function showList(){
      panel.replaceChildren();
      if(!state.items.length){const p=document.createElement('p');p.textContent=t('No highlights yet. Long-press text, then choose a color.','还没有高亮。长按选中文字，再点选颜色。');panel.append(p);}
      for(const item of state.items){
        const block=document.createElement('div');block.dataset.highlightId=item.id;Object.assign(block.style,{padding:'10px 0',borderTop:'1px solid #555'});
        const jump=document.createElement('button');jump.textContent=item.text;Object.assign(jump.style,{display:'block',background:'transparent',border:'none',borderLeft:`4px solid ${colors[item.color]}`,color:'white',textAlign:'left',whiteSpace:'pre-wrap',padding:'6px',width:'100%'});jump.onclick=()=>{rendition.display(item.cfi);panel.hidden=true;interaction();};
        const remove=document.createElement('button');remove.textContent=t('Delete','删除');remove.disabled=busy;remove.onclick=()=>commit(state.items.filter(x=>x.id!==item.id));
        block.append(jump,remove);panel.append(block);
      }
    }
    async function commit(items){
      if(busy)return;setBusy(true);status.textContent=t('Saving…','保存中…');
      try{state=await save(items,state);paint();showList();status.textContent=state.syncStatus||(state.pending?(state.syncError||t('Saved offline. Sync is pending.','已保存在本机，等待同步。')):t('Highlight saved','高亮已保存'));}
      catch(error){status.textContent=error.message;}finally{setBusy(false);}
    }
    async function add(color){
      if(!selected||busy)return;
      const {cfi,text}=selected,old=state.items.find(x=>x.cfi===cfi);
      const item={id:old?.id||global.crypto.randomUUID(),cfi,text,color};
      await commit([...state.items.filter(x=>x.cfi!==cfi),item]);
      for(const content of rendition.getContents())content.window.getSelection()?.removeAllRanges();
      selected=null;setBusy(false);
    }
    rendition.on('selected',(cfi,contents)=>{
      const text=(contents.window.getSelection()?.toString()||'').trim().slice(0,2000);
      selected=text?{cfi,text}:null;setBusy(busy);if(text)status.textContent=t('Choose a highlight color','点选颜色以高亮所选文字');
    });
    rendition.hooks.content.register(contents=>{
      contents.document.addEventListener('selectionchange',()=>{
        if(contents.window.getSelection()?.isCollapsed){selected=null;setBusy(busy);}
      });
    });
    const ready=load().then(value=>{state=value;paint();showList();status.textContent=state.syncStatus||(state.pending?(state.syncError||t('Saved offline. Sync is pending.','已保存在本机，等待同步。')):t('Long-press text to highlight','长按选中文字即可高亮'));return state;}).catch(error=>{status.textContent=error.message;throw error;});
    /** 采用原生后台同步的 value 刷新高亮和状态，不等待用户再次点击同步。 */
    function update(value){state=value;paint();showList();status.textContent=value.syncStatus||(value.pending?t('Saved offline. Sync is pending.','已保存在本机，等待同步。'):t('Highlights synced','高亮已同步'));}
    return {ready,getState:()=>state,paint,update,toggleList:()=>{panel.hidden=!panel.hidden;showList();interaction();},isInteracting:()=>!!selected||!panel.hidden||busy};
  }
  global.LibraryEPUBHighlights={attach};
})(window);

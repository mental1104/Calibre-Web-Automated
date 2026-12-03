const fs=require('node:fs'),vm=require('node:vm'),assert=require('node:assert/strict'),test=require('node:test');

/** 在无浏览器环境加载真实队列；定时器由测试显式 flush 驱动，避免真实重试等待。 */
function engine(){const context={crypto:require('node:crypto').webcrypto,setTimeout:()=>0,clearTimeout:()=>{}};vm.createContext(context);vm.runInContext(fs.readFileSync('cps/static/js/annotation-sync.js','utf8'),context);return context.LibraryAnnotationSync.AnnotationSession;}
/** 创建可模拟进程重启的持久存储；返回与 localStorage 相同的读写接口。 */
function storage(){const rows=new Map();return {getItem:key=>rows.get(key)||null,setItem:(key,value)=>rows.set(key,value)};}
/** 构造带 CAS、幂等重放和断线注入的服务端替身，只模拟公共 JSON 协议。 */
function server(){let remote={revision:0,items:[]};const seen=new Map(),bodies=[];let lose=false,offline=false,hold=null;
 return {bodies,get value(){return structuredClone(remote);},set offline(value){offline=value;},loseNext(){lose=true;},holdNext(value){hold=value;},
  read:async()=>{if(offline)throw Error('offline');return structuredClone(remote);},
  write:async body=>{bodies.push(structuredClone(body));if(offline)throw Error('offline');if(hold){const wait=hold;hold=null;await wait;}
   if(seen.has(body.mutation_id))return structuredClone(seen.get(body.mutation_id));
   if(body.base_revision!==remote.revision){const error=Error('conflict');error.status=409;throw error;}
   remote={revision:remote.revision+1,items:structuredClone(body.items)};seen.set(body.mutation_id,remote);
   if(lose){lose=false;throw Error('lost acknowledgement');}return structuredClone(remote);
  }};
}
/** 构造 id 的批注，text 可用于模拟两个设备对同一条批注的修改。 */
const item=(id,text=id)=>({id,text,kind:'note',rects:[[1,2,3,4]]});

test('offline edits survive restart and are confirmed only after replay',async()=>{
 const Session=engine(),cloud=server(),disk=storage(),states=[];
 const options={key:'book|page',storage:disk,read:cloud.read,write:cloud.write,onStatus:s=>states.push(s.phase)};
 const first=new Session(options);await first.flush();cloud.offline=true;first.change([item('a')]);await first.flush();
 assert.equal(first.phase,'error');assert(first.state.dirty);
 const reopened=new Session(options);assert.equal(reopened.state.items[0].id,'a');cloud.offline=false;await reopened.flush();
 assert.equal(reopened.phase,'synced');assert.equal(cloud.value.items[0].id,'a');assert.equal(reopened.state.dirty,false);
});

test('unknown write result replays original mutation before a newer draft',async()=>{
 const Session=engine(),cloud=server(),disk=storage();
 const options={key:'book|page',storage:disk,read:cloud.read,write:cloud.write};
 const first=new Session(options);await first.flush();first.change([item('a')]);cloud.loseNext();await first.flush();
 const mutation=first.state.pending.mutation_id;first.change([item('a'),item('b')]);
 const reopened=new Session(options);await reopened.flush();
 assert.equal(cloud.bodies[1].mutation_id,mutation);assert.equal(cloud.value.revision,2);
 assert.deepEqual(cloud.value.items.map(x=>x.id),['a','b']);assert.equal(reopened.phase,'synced');
});

test('edits made during upload are drained before reporting synced',async()=>{
 const Session=engine(),cloud=server(),disk=storage(),states=[];
 const session=new Session({key:'book',storage:disk,read:cloud.read,write:cloud.write,onStatus:s=>states.push(s.phase)});await session.flush();
 let release;cloud.holdNext(new Promise(resolve=>{release=resolve;}));session.change([item('a')]);
 const sending=session.flush();await new Promise(resolve=>setImmediate(resolve));session.change([item('a'),item('b')]);
 release();await sending;assert.equal(cloud.value.items.length,2);assert.equal(cloud.value.revision,2);assert.equal(session.phase,'synced');
});

test('different devices merge unrelated notes but preserve real conflicts for explicit choice',async()=>{
 const Session=engine(),cloud=server();
 const make=key=>new Session({key,storage:storage(),read:cloud.read,write:cloud.write});
 const a=make('a'),b=make('b');await a.flush();await b.flush();a.change([item('a')]);await a.flush();b.change([item('b')]);await b.flush();
 assert.deepEqual(cloud.value.items.map(x=>x.id),['a','b']);await a.flush();
 a.change([item('a','first edit'),item('b')]);b.change([item('a','other edit'),item('b')]);await a.flush();await b.flush();
 assert.equal(b.phase,'conflict');assert.equal(b.state.items[0].text,'other edit');assert.equal(cloud.value.items[0].text,'first edit');
 await b.resolve(true);assert.equal(b.phase,'synced');assert.equal(b.state.items[0].text,'first edit');
});

test('local storage failure never masquerades as saved or synced',async()=>{
 const Session=engine(),cloud=server();const session=new Session({key:'book',storage:{getItem:()=>null,setItem:()=>{throw Error('quota exceeded');}},read:cloud.read,write:cloud.write});
 assert.throws(()=>session.change([item('a')]),/quota/);assert.equal(cloud.value.revision,0);assert.equal(session.state.dirty,false);
});

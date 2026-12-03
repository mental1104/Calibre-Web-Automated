const fs=require('node:fs'),vm=require('node:vm'),assert=require('node:assert/strict');
const context={crypto:require('node:crypto').webcrypto,setTimeout:()=>1,clearTimeout:()=>{}};
vm.createContext(context);vm.runInContext(fs.readFileSync('cps/static/js/reading-progress.js','utf8'),context);
const Session=context.LibraryReadingSession,version='a'.repeat(64),initial={book_uuid:'book',format:'PDF',file_version:version,revision:0,locator:null,progress:null,updated_at:null};
const storage=()=>{const map=new Map();return {getItem:k=>map.get(k),setItem:(k,v)=>map.set(k,v)};};
let remote={...initial},failAfterCommit=false;const replays=new Map(),bodies=[];
const fetch=async(_,options)=>{
 let status=200,value=remote;
 if(options.body){const body=JSON.parse(options.body);bodies.push(body);
  if(replays.has(body.mutation_id))value=replays.get(body.mutation_id);
  else if(body.base_revision!==remote.revision){status=409;value={error:'progress_conflict',current:remote};}
  else {remote={...remote,revision:remote.revision+1,locator:body.locator,progress:body.progress,updated_at:Date.now()/1000};value=remote;replays.set(body.mutation_id,remote);if(failAfterCommit){failAfterCommit=false;throw new Error('connection lost after commit');}}
 }
 return {ok:status===200,status,headers:{get:()=> 'application/json'},json:async()=>value};
};
(async()=>{
 const options={root:'https://library/api/reading/PDF',owner:'1',version,csrf:'csrf',fetch,storage:storage()};
 const a=await Session.open(options),b=await Session.open({...options,storage:storage()});
 const loc=page=>({page,page_count:10,x:.5,y:.8});
 a.record(loc(4),.5);await a.flush();assert.equal(remote.locator.page,4);
 b.record(loc(1),.2);await b.flush();assert.equal(b.conflict.revision,1);assert.equal(remote.locator.page,4);
 b.useCloud();assert.equal(b.locator.page,4);
 a.record(loc(5),.6);failAfterCommit=true;await a.flush();assert(a.state.pending);
 const mutation=a.state.pending.mutation_id;
 const reopened=await Session.open(options);assert.equal(reopened.locator.page,5);assert.equal(remote.revision,2);
 assert.equal(bodies.at(-1).mutation_id,mutation);assert.equal(reopened.state.pending,null);
 b.record(loc(2),.3);await b.flush();assert(b.conflict);await b.keepHere();assert.equal(remote.locator.page,2);
 console.log('PASS: cross-device resume, conflict protection, explicit resolution, immutable replay and restart recovery');
})().catch(error=>{console.error(error);process.exitCode=1;});

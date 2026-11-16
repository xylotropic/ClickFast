import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import {PassThrough} from 'node:stream';
import {Runner,Controller} from '../src/driver.mjs';
import {serve} from '../src/cli.mjs';

const token='b'.repeat(64);
const screen={snapshot:'sync-screen',app:'test.app',width:400,height:800,elements:[]};
const deferred=()=>{let resolve;const promise=new Promise(r=>{resolve=r;});return {promise,resolve};};

test('the control-mode guard refuses a command before audio, keepawake or input',{timeout:1000},async()=>{
 const input=new PassThrough(),output=new PassThrough(),reply=deferred();let calls=0;
 output.on('data',bytes=>reply.resolve(JSON.parse(bytes.toString())));
 const controller={runner:{call(){calls++;},close(){}}};
 await serve(controller,input,output,{assertControlMode:()=>{throw Error('Mirroring is active');}});
 input.write(JSON.stringify({jsonrpc:'2.0',id:1,method:'tools/call',params:{name:'sprint_execute',arguments:{steps:[{op:'home'}]}}})+'\n');
 try{
  const message=await reply.promise;
  assert.equal(message.result.isError,true);assert.equal(calls,0);
  assert.equal(JSON.parse(message.result.content[0].text).outcome,'not_sent');
 }finally{input.end();}
});

test('MCP status and ping respond while a screen synchronization is still pending',{timeout:2000},async()=>{
 const entered=deferred(),release=deferred(),status=deferred(),ping=deferred();
 const server=http.createServer(async(request,response)=>{
  if(request.url==='/sprint/observe'){entered.resolve();await release.promise;}
  const value=request.url==='/sprint/audio'?{media_volume:0}:
   request.url==='/status'?{ready:true}:request.url==='/wda/locked'?false:screen;
  response.end(JSON.stringify({value}));
 });
 await new Promise(r=>server.listen(0,'127.0.0.1',r));
 const runner=new Runner({port:server.address().port,token});
 const input=new PassThrough(),output=new PassThrough();
 const messages=[];
 output.on('data',bytes=>{for(const line of bytes.toString().trim().split('\n')){
  const message=JSON.parse(line);messages.push(message);
  if(message.id===2)status.resolve(message);if(message.id===3)ping.resolve(message);
 }});
 const send=(id,name)=>input.write(JSON.stringify({jsonrpc:'2.0',id,method:'tools/call',params:{name,arguments:{}}})+'\n');
 await serve(new Controller(runner),input,output,{assertControlMode:()=>{}});
 try{
  send(1,'sprint_observe');await entered.promise;
  send(2,'sprint_status');
  input.write(JSON.stringify({jsonrpc:'2.0',id:3,method:'ping'})+'\n');
  const completed=await Promise.race([
   Promise.all([status.promise,ping.promise]).then(()=>true),
   new Promise(resolve=>setTimeout(()=>resolve(false),250)),
  ]);
  assert.equal(completed,true,'status and ping must not wait behind a pending phone screen read');
  assert.ok(!messages.some(m=>m.id===1),'screen read must still be pending');
  assert.equal(JSON.parse(messages.find(m=>m.id===2).result.content[0].text).locked,false);
 }finally{
  release.resolve();input.end();runner.close();server.closeAllConnections();await new Promise(r=>server.close(r));
 }
});

test('transport health reads bypass a pending command but later commands stay serialized',async()=>{
 const entered=deferred(),release=deferred();let secondCommand=false;
 const server=http.createServer(async(request,response)=>{
  if(request.url==='/sprint/observe'){entered.resolve();await release.promise;}
  if(request.url==='/sprint/frame')secondCommand=true;
  response.end(JSON.stringify({value:request.url==='/wda/locked'?false:screen}));
 });
 await new Promise(r=>server.listen(0,'127.0.0.1',r));
 const runner=new Runner({port:server.address().port,token});
 const first=runner.call('/sprint/observe');
 try{
  await entered.promise;
  const second=runner.call('/sprint/frame');second.catch(()=>{});
  const locked=await runner.call('/wda/locked',undefined,{timeout:250});
  assert.equal(locked,false);assert.equal(secondCommand,false);
  release.resolve();await Promise.all([first,second]);assert.equal(secondCommand,true);
 }finally{release.resolve();await first.catch(()=>{});runner.close();server.closeAllConnections();await new Promise(r=>server.close(r));}
});

test('a queued input expires promptly and is never sent when the socket becomes free',async()=>{
 const entered=deferred(),release=deferred();let inputs=0;
 const server=http.createServer(async(request,response)=>{
  if(request.url==='/sprint/observe'){entered.resolve();await release.promise;}
  if(request.method==='POST')inputs++;
  response.end(JSON.stringify({value:screen}));
 });
 await new Promise(r=>server.listen(0,'127.0.0.1',r));
 const runner=new Runner({port:server.address().port,token});
 const first=runner.call('/sprint/observe');
 try{
  await entered.promise;
  const queued=runner.call('/sprint/act',{op:'tap'},{timeout:40});
  const result=await Promise.race([
   queued.then(()=>({sent:true}),error=>({error})),
   new Promise(resolve=>setTimeout(()=>resolve({late:true}),250)),
  ]);
  assert.equal(result.late,undefined,'a socket queue must not hold the promise past its deadline');
  assert.equal(result.error?.outcome,'not_sent');
  release.resolve();await first;
  await runner.call('/status');
  assert.equal(inputs,0,'expired input must not execute after the earlier read finishes');
 }finally{release.resolve();await first.catch(()=>{});runner.close();server.closeAllConnections();await new Promise(r=>server.close(r));}
});

test('a screenshot uses its independent lane without overtaking command serialization',async()=>{
 const entered=deferred(),release=deferred();let secondCommand=false;
 const server=http.createServer(async(request,response)=>{
  if(request.url==='/sprint/observe'){entered.resolve();await release.promise;}
  if(request.url==='/sprint/frame')secondCommand=true;
  response.end(JSON.stringify({value:request.url.startsWith('/screenshot')?'image':screen}));
 });
 await new Promise(r=>server.listen(0,'127.0.0.1',r));
 const runner=new Runner({port:server.address().port,token});
 const first=runner.call('/sprint/observe');
 try{
  await entered.promise;
  const second=runner.call('/sprint/frame');second.catch(()=>{});
  assert.equal(await runner.call('/screenshot?max_side=1200',undefined,{timeout:250}),'image');
  assert.equal(secondCommand,false);
  release.resolve();await Promise.all([first,second]);assert.equal(secondCommand,true);
 }finally{release.resolve();await first.catch(()=>{});runner.close();server.closeAllConnections();await new Promise(r=>server.close(r));}
});

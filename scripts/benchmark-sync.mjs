#!/usr/bin/env node
// Real-phone read-only sync measurements. UI text and images are never journaled.
import {readFile,writeFile,mkdir} from 'node:fs/promises';
import {join} from 'node:path';
import {pathToFileURL} from 'node:url';
import {PassThrough} from 'node:stream';
import {performance} from 'node:perf_hooks';
import {root,ensureMuted,assertDirectMode} from '../src/cli.mjs';

const mode=process.argv[2]||'current',count=Number(process.argv[3]||10);
if(!['baseline','current'].includes(mode)||!Number.isInteger(count)||count<1||count>30)throw Error('Use baseline|current and 1–30 repeats');
const source=mode==='baseline'?join(root,'.state/sync-baseline/src'):join(root,'src');
const {Runner,Controller}=await import(pathToFileURL(join(source,'driver.mjs')));
const {serve,readStatus}=await import(pathToFileURL(join(source,'cli.mjs')));
const {localVision}=await import(pathToFileURL(join(source,'local-vision.mjs')));
const config=JSON.parse(await readFile(join(root,'.state/config.json'),'utf8'));
const token=(await readFile(join(root,'.state/token'),'utf8')).trim();
const runner=new Runner({port:config.port,token});
const controller=new Controller(runner);
const report={mode,time:new Date().toISOString(),scope:'Physical iPhone read-only sync; no app task or input speed claim',runs:[]};
const median=values=>{const a=[...values].sort((a,b)=>a-b);return a.length%2?a[(a.length-1)/2]:(a[a.length/2-1]+a[a.length/2])/2;};
let vision;
try{
 assertDirectMode();const status=await readStatus(runner);
 if(!status.drivable)throw Error('Physical phone is not drivable');
 report.native={version:status.version,capabilities:status.capabilities};
 report.audio=await ensureMuted(runner);await runner.call('/wda/keepawake',{secs:120});
 vision=await localVision(root);
 for(let i=0;i<count;i++){
  const start=performance.now(),from=runner.trace.length;
  const seen=await vision.capture(controller);
  if(!seen.app||!seen.visual_rows.length)throw Error('Capture has no foreground app or readable text');
  const item={kind:'visual_sync',repeat:i+1,ms:performance.now()-start,verified:true,word_rows:seen.visual_rows.length,
   requests:runner.trace.slice(from).map(({path,ms,runner_ms,queue_ms})=>({path,ms,runner_ms,queue_ms}))};
  report.runs.push(item);console.log(JSON.stringify({kind:item.kind,repeat:item.repeat,ms:item.ms,requests:item.requests.length}));
 }
 for(let i=0;i<count;i++){
  const input=new PassThrough(),output=new PassThrough(),messages=new Map();
  let readStarted;const entered=new Promise(r=>{readStarted=r;});
  const original=runner.call.bind(runner);
  runner.call=async(path,...args)=>{if(path==='/sprint/observe')readStarted();return original(path,...args);};
  output.on('data',bytes=>{for(const line of bytes.toString().trim().split('\n')){const message=JSON.parse(line);messages.get(message.id)?.(message);}});
  const receive=id=>new Promise(r=>messages.set(id,r));
  const observation=receive(1),statusResult=receive(2);
  await serve(controller,input,output);
  input.write(JSON.stringify({jsonrpc:'2.0',id:1,method:'tools/call',params:{name:'sprint_observe',arguments:{}}})+'\n');
  await entered;const start=performance.now();
  input.write(JSON.stringify({jsonrpc:'2.0',id:2,method:'tools/call',params:{name:'sprint_status',arguments:{}}})+'\n');
  const health=await statusResult;const ms=performance.now()-start;
  if(health.result?.isError||JSON.parse(health.result.content[0].text).drivable!==true)throw Error('Health check did not verify the unlocked phone');
  const read=await observation;if(read.result?.isError)throw Error('Screen read failed during status check');
  // serve closes its Runner on EOF; the next round gets fresh HTTP connections.
  input.end();await new Promise(r=>setImmediate(r));runner.call=original;
  const item={kind:'status_during_screen_read',repeat:i+1,ms,verified:true};report.runs.push(item);console.log(JSON.stringify(item));
 }
 report.summary=Object.fromEntries(['visual_sync','status_during_screen_read'].map(kind=>[kind,{count:report.runs.filter(r=>r.kind===kind).length,median_ms:median(report.runs.filter(r=>r.kind===kind).map(r=>r.ms))}]));
}catch(error){report.error=error.message;process.exitCode=1;}
finally{
 vision?.close();runner.close();
 const directory=join(root,'benchmarks/runs/2026-11-16-sync');await mkdir(directory,{recursive:true});
 await writeFile(join(directory,mode+'.json'),JSON.stringify(report,null,2)+'\n');
 console.log(JSON.stringify({mode,summary:report.summary,error:report.error}));
}

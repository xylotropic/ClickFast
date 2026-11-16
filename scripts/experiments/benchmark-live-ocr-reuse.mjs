// Read-only physical-phone ablation; native captures and context checks remain live.
import {readFile,writeFile,mkdir} from 'node:fs/promises';
import {join,resolve} from 'node:path';
import {createHash} from 'node:crypto';
import {isDeepStrictEqual} from 'node:util';
import {execFileSync} from 'node:child_process';
import {Runner,Controller} from '../../src/driver.mjs';
import {root,readStatus,ensureMuted,assertDirectMode} from '../../src/cli.mjs';
import {localVision} from '../../src/local-vision.mjs';

const count=Number(process.argv[2]||20),output=resolve(process.argv[3]||join(root,'benchmarks/runs/2026-11-16-ocr-reuse-live'));
if(!Number.isInteger(count)||count<2||count>50)throw Error('Use 2–50 captures per mode');
const sha=b=>createHash('sha256').update(b).digest('hex');
const median=a=>{a=[...a].sort((a,b)=>a-b);return(a[Math.floor((a.length-1)/2)]+a[Math.floor(a.length/2)])/2;};
const config=JSON.parse(await readFile(join(root,'.state/config.json'),'utf8'));
const runner=new Runner({port:config.port,token:(await readFile(join(root,'.state/token'),'utf8')).trim()});
const controller=new Controller(runner),modes={},report={time:new Date().toISOString(),
 scope:'Read-only physical iPhone captures, alternating mode order per pair. Same accurate OCR with exact-image reuse off/on. Every capture still checks native context. Independent accurate OCR checks each returned image outside the measured interval. No app tasks, input speed or Mirroring comparison.',
 source_commit:execFileSync('git',['rev-parse','HEAD'],{cwd:root,encoding:'utf8'}).trim(),source_sha256:{},samples:[]};
for(const file of ['src/local-vision.mjs','src/ocr-worker.mjs','src/driver.mjs','scripts/visual-ocr.swift','scripts/experiments/benchmark-live-ocr-reuse.mjs'])report.source_sha256[file]=sha(await readFile(join(root,file)));
let verifier,lastImage,app,geometry;
const original=runner.call.bind(runner);
runner.call=async(...args)=>{const result=await original(...args);if(args[0]==='/sprint/capture')lastImage=result.image;return result;};
try{
 assertDirectMode();const status=await readStatus(runner);
 if(!status.drivable||status.capabilities?.visualCapture!==1)throw Error('Unlocked physical phone with compound capture required');
 report.native={version:status.version,capabilities:status.capabilities};
 report.audio=await ensureMuted(runner);await runner.call('/wda/keepawake',{secs:120});
 verifier=await localVision(root,{reuseExactOcr:false});
 for(const [name,reuseExactOcr] of [['baseline',false],['reuse',true]]){
  const vision=await localVision(root,{reuseExactOcr});let calls=0;
  const recognize=vision.recognize.bind(vision);vision.recognize=(...args)=>{calls++;return recognize(...args);};
  modes[name]={vision,calls:()=>calls};
 }
 for(let pair=0;pair<count;pair++)for(const name of pair%2?['reuse','baseline']:['baseline','reuse']){
  assertDirectMode();lastImage=null;const mode=modes[name],calls=mode.calls(),from=runner.trace.length,start=performance.now();
  const observation=await mode.vision.capture(controller),ms=performance.now()-start;
  const nowGeometry=JSON.stringify([observation.width,observation.height,observation.orientation]);
  app||=observation.app;geometry||=nowGeometry;
  if(observation.app!==app||nowGeometry!==geometry)throw Error('App or geometry changed during ablation');
  if(typeof lastImage!=='string'||!observation.visual_rows.length)throw Error('Missing current image or readable text');
  const image=Buffer.from(lastImage,'base64'),sample={pair:pair+1,mode:name,ms,
   recognitions:mode.calls()-calls,sha256:sha(image),rows:observation.visual_rows.length,
   requests:runner.trace.slice(from).map(({path,ms,runner_ms,queue_ms})=>({path,ms,runner_ms,queue_ms}))};
  const rows=await verifier.recognize(image,{});
  sample.same_recognition=isDeepStrictEqual(observation.visual_rows,rows);
  report.samples.push(sample);
  if(!sample.same_recognition)throw Error('Independent recognition differed; no UI text is journaled');
  console.log(JSON.stringify({pair:pair+1,mode:name,ms,reused:sample.recognitions===0}));
 }
 report.summary={same_recognition:report.samples.every(s=>s.same_recognition),modes:{}};
 for(const name of Object.keys(modes)){
  const samples=report.samples.filter(s=>s.mode===name),hits=samples.filter(s=>s.recognitions===0);
  report.summary.modes[name]={captures:samples.length,median_ms:median(samples.map(s=>s.ms)),
   total_ms:samples.reduce((n,s)=>n+s.ms,0),recognitions:samples.reduce((n,s)=>n+s.recognitions,0),
   reuse_hits:hits.length,hit_median_ms:hits.length?median(hits.map(s=>s.ms)):null};
 }
 report.final_audio=await runner.call('/sprint/audio');
 if(report.final_audio.media_volume!==0)throw Error('Final media volume is not zero');
 report.final_audio={media_volume:0};
}catch(error){report.error=error.message;process.exitCode=1;}
finally{
 Object.values(modes).forEach(m=>m.vision.close());verifier?.close();runner.close();
 await mkdir(output,{recursive:true});await writeFile(join(output,'results.json'),JSON.stringify(report,null,2)+'\n');
 console.log(JSON.stringify({summary:report.summary,error:report.error}));
}

// Replays real saved images through production PhoneVision and local OCR.
// Native context reads are simulated; this is not a phone task or input test.
import {readFile,writeFile,mkdir} from 'node:fs/promises';
import {resolve,join} from 'node:path';
import {createHash} from 'node:crypto';
import {isDeepStrictEqual} from 'node:util';
import {execFileSync} from 'node:child_process';
import {localVision} from '../../src/local-vision.mjs';
import {Controller} from '../../src/driver.mjs';
import {root} from '../../src/cli.mjs';

const input=resolve(process.argv[2]||''),output=resolve(process.argv[3]||join(root,'benchmarks/runs/2026-11-16-ocr-reuse'));
if(!process.argv[2])throw Error('Supply a private recording directory containing frames.json');
const recording=JSON.parse(await readFile(join(input,'frames.json'),'utf8'));
const frames=recording.frames.filter(f=>typeof f.file==='string');
if(!frames.length||frames.some(f=>!/^[\w-]+\.png$/.test(f.file)))throw Error('Invalid recorded PNG frame list');
await mkdir(output,{recursive:true});
const sha=bytes=>createHash('sha256').update(bytes).digest('hex');
const modes={};let image,frame=0;
for(const [name,reuseExactOcr] of [['baseline',false],['reuse',true]]){
 let n=0;
 const controller=new Controller({async call(path){
  n++;const context={snapshot:name+'-'+n,app:'replayed.recording',width:440,height:956,orientation:1,mode:'pixels',visual_capture:1,elements:[]};
  if(path==='/sprint/capture')return {...context,image};
  if(path==='/sprint/frame')return context;
  throw Error('Unexpected route in offline replay');
 }});
 controller.current={visual_capture:1};
 const vision=await localVision(root,{reuseExactOcr});let recognitions=0;
 const recognize=vision.recognize.bind(vision);vision.recognize=(...args)=>{recognitions++;return recognize(...args);};
 modes[name]={controller,vision,reads:()=>n,recognitions:()=>recognitions};
}
const median=a=>{a=[...a].sort((a,b)=>a-b);return(a[Math.floor((a.length-1)/2)]+a[Math.floor(a.length/2)])/2;};
const report={scope:'Offline replay of every saved PNG through PhoneVision with reuse on/off. Same accurate OCR worker. Native capture/context routes are simulated with fixed app/geometry; no phone actions or task latency claim. Capture order alternates per frame. Real recording includes idle intervals. Cold worker starts are retained.',
 source_commit:execFileSync('git',['rev-parse','HEAD'],{cwd:root,encoding:'utf8'}).trim(),
 source_sha256:{},input_frames:frames.length,samples:[]};
for(const file of ['src/local-vision.mjs','src/ocr-worker.mjs','src/driver.mjs','scripts/visual-ocr.swift','scripts/experiments/benchmark-ocr-reuse.mjs'])report.source_sha256[file]=sha(await readFile(join(root,file)));
let previous;
try{
 for(const entry of frames){
  const bytes=await readFile(join(input,entry.file)),digest=sha(bytes);image=bytes.toString('base64');
  const sample={frame:frame+1,sha256:digest,same_as_previous:digest===previous,timings:{},recognitions:{}};
  const results={};
  for(const name of frame%2?['reuse','baseline']:['baseline','reuse']){
   const m=modes[name],before=m.recognitions(),started=performance.now();
   results[name]=await m.vision.capture(m.controller);
   sample.timings[name]=performance.now()-started;sample.recognitions[name]=m.recognitions()-before;
  }
  sample.same_recognition=isDeepStrictEqual(results.baseline.visual_rows,results.reuse.visual_rows);
  sample.rows=results.baseline.visual_rows.length;report.samples.push(sample);frame++;previous=digest;
  if(!sample.same_recognition)throw Error('Recognition differed at frame '+frame+'; no UI text is journaled');
  if(frame%100===0)console.log(JSON.stringify({frames:frame,reused:frame-modes.reuse.recognitions()}));
 }
 report.summary={frames:frame,same_recognition:report.samples.every(s=>s.same_recognition),modes:{}};
 for(const [name,m] of Object.entries(modes)){
  const values=report.samples.map(s=>s.timings[name]);
  report.summary.modes[name]={recognitions:m.recognitions(),native_reads_simulated:m.reads(),median_ms:median(values),total_ms:values.reduce((a,b)=>a+b,0)};
 }
 const hits=report.samples.filter(s=>s.recognitions.reuse===0),misses=report.samples.filter(s=>s.recognitions.reuse===1);
 report.summary.reuse_hits=hits.length;
 report.summary.hit_median_ms=hits.length?median(hits.map(s=>s.timings.reuse)):null;
 report.summary.miss_paired_delta_median_ms=median(misses.map(s=>s.timings.reuse-s.timings.baseline));
}catch(error){report.error=error.message;process.exitCode=1;}
finally{
 Object.values(modes).forEach(m=>m.vision.close());
 const {samples,...summary}=report;
 await writeFile(join(output,'results.json'),JSON.stringify(summary,null,2)+'\n');
 await writeFile(join(output,'samples.csv'),'frame,sha256,same_as_previous,baseline_ms,reuse_ms,reuse_recognitions,rows,same_recognition\n'+samples.map(s=>[s.frame,s.sha256,s.same_as_previous,s.timings.baseline,s.timings.reuse,s.recognitions.reuse,s.rows,s.same_recognition].join(',')).join('\n')+'\n');
 console.log(JSON.stringify({summary:report.summary,error:report.error}));
}

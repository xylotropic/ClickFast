import {readFile,writeFile} from 'node:fs/promises';import {join} from 'node:path';import {createHash} from 'node:crypto';import {OcrWorker} from '../../src/ocr-worker.mjs';
const session=process.argv[2];if(!/^[\w.-]+$/.test(session||''))throw Error('Supply a recorded phone session ID');
const j=JSON.parse(await readFile(join('benchmarks/runs',session,'results.json'))),samples=j.runs.filter(r=>r.result_frame?.file).slice(0,10),workers={accurate:new OcrWorker(process.cwd()+'/.state/visual-ocr'),fast:new OcrWorker(process.cwd()+'/.state/visual-ocr-fast')},runs=[];
const words=a=>a.flatMap(r=>r.words||[]).filter(w=>w.confidence>=.8&&w.text.length>1);
const overlap=(a,b)=>{const x=Math.max(a.x,b.x),y=Math.max(a.y,b.y),w=Math.max(0,Math.min(a.x+a.width,b.x+b.width)-x),h=Math.max(0,Math.min(a.y+a.height,b.y+b.height)-y),i=w*h;return i/(a.width*a.height+b.width*b.height-i)};
try{for(const [i,s] of samples.entries()){
 const path=join(process.cwd(),'benchmarks/private',session,s.name,s.result_frame.file),image=await readFile(path),result={task:s.task,source_sha256:createHash('sha256').update(image).digest('hex'),timings:{}};
 const rows={};for(const mode of(i%2?['fast','accurate']:['accurate','fast'])){const t=performance.now();rows[mode]=await workers[mode].recognize(path,{});result.timings[mode]=performance.now()-t;}
 const ref=words(rows.accurate),got=words(rows.fast);result.reference_words=ref.length;result.fast_words=got.length;result.agree=ref.filter(a=>got.some(b=>a.text===b.text&&overlap(a,b)>.5)).length;result.fast_unmatched=got.filter(a=>!ref.some(b=>a.text===b.text&&overlap(a,b)>.5)).length;runs.push(result);console.log(JSON.stringify(result));
}}finally{Object.values(workers).forEach(w=>w.close());await writeFile('benchmarks/runs/2026-11-16-sync/ocr-levels.json',JSON.stringify({scope:'Offline ablation on ten saved physical phone frames. Accurate OCR is a reference, not ground truth. Text and box overlap measure agreement, not task success.',runs},null,2)+'\n')}

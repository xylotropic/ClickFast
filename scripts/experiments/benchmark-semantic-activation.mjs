// Development-only capability trial. No product tap backend is changed.
import {readFile,writeFile,mkdir} from 'node:fs/promises';
import {join} from 'node:path';
import {createHash} from 'node:crypto';
import {execFileSync} from 'node:child_process';
import {Runner,Controller,select} from '../../src/driver.mjs';
import {configuredDeviceLauncher} from '../../src/device-launch.mjs';
import {root,assertDirectMode,ensureMuted,readStatus} from '../../src/cli.mjs';
import {localVision} from '../../src/local-vision.mjs';
import {matchingVisualRows} from '../../src/visual-evidence.mjs';
import {phoneRecorder} from '../phone-recorder.mjs';

const compare=process.argv[2]==='compare',pairs=compare?Number(process.argv[3]||30):0;
if(process.argv[2]&&!['capability','compare'].includes(process.argv[2])||compare&&(!Number.isInteger(pairs)||pairs<1||pairs>30))throw Error('Use capability, or compare 1–30');
const config=JSON.parse(await readFile(join(root,'.state/config.json'),'utf8'));
const token=(await readFile(join(root,'.state/token'),'utf8')).trim();
const runner=new Runner({port:config.port,token}),camera=new Runner({port:config.port,token});
const controller=new Controller(runner,{deviceLaunch:configuredDeviceLauncher(config)});
const id=new Date().toISOString().replace(/[:.]/g,'-')+'-semantic-activation';
const output=join(root,'benchmarks/runs',id),raw=join(root,'benchmarks/private',id);
const clock='com.apple.mobiletimer',world={kind:'Button',label:'World Clock'},stopwatch={kind:'Button',label:'Stopwatch'};
const report={id,scope:'Development-only physical activation capability, then optional Clock-tab pairs. Not a general-app result. Both modes include fresh AX/accurate OCR before and after input. Resets and initial launch excluded and logged. Recorder runs throughout; no audio. All failures retained; uncertain completion stops the experiment. Local source hashes alone do not establish installed build identity.',
 source_base_commit:execFileSync('git',['rev-parse','HEAD'],{cwd:root,encoding:'utf8'}).trim(),source_sha256:{},launch_backend:config.launch_backend??'coredevice',runs:[]};
const native='vendor/iphone-use/runner/IPhoneUseRunner/IPhoneUseRunnerUITests/';
for(const file of [native+'IPURSemanticActivation.h',native+'IPURBridge.m',native+'RunnerTests.swift',native+'RunnerElements.swift','src/driver.mjs','src/local-vision.mjs','scripts/experiments/benchmark-semantic-activation.mjs'])report.source_sha256[file]=createHash('sha256').update(await readFile(join(root,file))).digest('hex');
await mkdir(output,{recursive:true});await mkdir(raw,{recursive:true,mode:0o700});
const save=()=>writeFile(join(output,'results.json'),JSON.stringify(report,null,2)+'\n');
const has=(s,selector)=>s.elements.some(r=>Object.entries(selector).every(([k,v])=>r[k]===v));
function axTab(s,tab){
 if(s.app!==clock)return false;
 const rows=s.elements.filter(r=>r.kind==='Button'&&r.label===tab);
 if(rows.length!==1||rows[0].selected!==true)return false;
 return tab==='World Clock'?has(s,{kind:'NavigationBar',label:tab})&&!has(s,{kind:'Button',label:'Lap'}):
  has(s,{kind:'Button',label:'Lap'})&&has(s,{kind:'Button',label:'Start'})&&!has(s,{kind:'NavigationBar',label:'World Clock'});
}
function imageTab(s,tab){
 if(s.app!==clock)return false;
 const body=label=>matchingVisualRows(s.visual_rows,label).some(r=>{const y=1-r.y-r.height/2;return y>.15&&y<.90;});
 return tab==='World Clock'?matchingVisualRows(s.visual_rows,tab).some(r=>1-r.y-r.height/2<.35)&&!body('Lap'):
  body('Lap')&&body('Start');
}
let vision,recorder;
async function verifiedTab(tab){
 const deadline=performance.now()+2500;
 let state;
 do {state=await controller.observe();if(axTab(state,tab))break;}while(performance.now()<deadline);
 if(!axTab(state,tab))throw Error('Fresh AX did not prove selected tab and unique page content');
 const visual=await vision.capture(controller);
 if(!imageTab(visual,tab))throw Error('Fresh accurate OCR did not prove page content');
 const after=await controller.observe();
 if(!axTab(after,tab))throw Error('Tab changed during independent image verification');
 return after;
}
async function reset(){
 const started=performance.now();await ensureMuted(runner);
 const state=await controller.observe();
 if(state.app!==clock)throw Error('Clock left foreground; no reset input sent');
 if(!axTab(state,'World Clock')){
  select(state,world,{actionable:true});
  const result=await controller.execute([{op:'tap',selector:world}]);
  if(!result.ok)throw Error('World Clock reset did not confirm delivery; no retry');
 }
 await verifiedTab('World Clock');return performance.now()-started;
}
async function trial(mode,pair){
 const sample={mode,pair};report.runs.push(sample);await save();
 try{
  sample.reset_ms=await reset();assertDirectMode();
  const start=performance.now(),from=runner.trace.length;
  await verifiedTab('World Clock');
  const state=await controller.observe(),target=select(state,stopwatch,{actionable:true});
  if(!axTab(state,'World Clock'))throw Error('Starting page changed before dispatch');
  let receipt,dispatchError;const sent=performance.now();
  try{
   if(mode==='semantic')receipt=await runner.call('/sprint/act',{snapshot:state.snapshot,path:'/sprint/activation-probe',body:{id:target.native_ref},observe:false});
   else{
    const result=await controller.execute([{op:'tap',ref:target.ref,snapshot:state.snapshot,observe:false}]);
    if(!result.ok)throw Object.assign(Error('Touch delivery did not confirm'),{outcome:result.outcome});
    receipt={state:'acknowledged',attempted:true};
   }
  }catch(error){dispatchError=error;}
  sample.receipt_ms=performance.now()-sent;sample.receipt=receipt;
  // Always inspect after an uncertain response. Never dispatch a fallback or a repeat.
  try{await verifiedTab('Stopwatch');sample.verified=true;}catch(error){sample.verified=false;sample.verification_error=error.message;}
  sample.elapsed_ms=performance.now()-start;
  sample.requests=runner.trace.slice(from).map(({path,ms,runner_ms,input_count})=>({path,ms,runner_ms,input_count}));
  if(dispatchError)throw dispatchError;
  if(receipt.state!=='acknowledged'||receipt.attempted!==true)throw Error('Activation is unsupported or uncertain; experiment stopped');
  if(!sample.verified)throw Error('Independent page verification failed; experiment stopped');
  sample.ok=true;
 }catch(error){sample.ok=false;sample.error=error.message;sample.outcome=error.outcome;throw error;}
 finally{sample.recorded_frame=await recorder.checkpoint().then(f=>f.file).catch(()=>null);await save();console.log(JSON.stringify({mode,pair,ok:sample.ok,verified:sample.verified,ms:sample.elapsed_ms,error:sample.error}));}
}
try{
 assertDirectMode();const status=await readStatus(runner);
 if(!status.drivable)throw Error('Unlocked USB phone required; no input sent');
 const probe=await runner.call('/sprint/activation-probe');
 if(probe.development!==true||probe.os!=='26.5')throw Error('Matching development probe must be enabled before this experiment');
 report.native_probe=probe;report.audio=await ensureMuted(runner);await runner.call('/wda/keepawake',{secs:120});
 vision=await localVision(root,{reuseExactOcr:false});recorder=phoneRecorder(camera,raw);await recorder.start();
 const setup=performance.now(),launched=await controller.execute([{op:'launch',bundle:clock,observe:false}]);
 if(!launched.ok)throw Error('Clock launch failed; no fallback');report.launch_ms=performance.now()-setup;
 await trial('semantic',0); // Capability must pass before any comparative repetition.
 for(let pair=1;pair<=pairs;pair++)for(const mode of pair%2?['touch','semantic']:['semantic','touch'])await trial(mode,pair);
 if(compare){
  const median=a=>(a[Math.floor((a.length-1)/2)]+a[Math.floor(a.length/2)])/2;
  report.summary=Object.fromEntries(['touch','semantic'].map(mode=>{
   const samples=report.runs.filter(s=>s.pair>0&&s.mode===mode),times=samples.map(s=>s.elapsed_ms).sort((a,b)=>a-b);
   return [mode,{attempts:samples.length,verified:samples.filter(s=>s.ok&&s.verified).length,
    median_ms:median(times),sample_p95_ms:times[Math.ceil(times.length*.95)-1]}];
  }));
 }
 report.final_audio=await runner.call('/sprint/audio');if(report.final_audio.media_volume!==0)throw Error('Phone volume changed');
 report.final_audio={media_volume:0};
}catch(error){report.error=error.message;process.exitCode=1;}
finally{
 try{if(recorder)report.recording=await recorder.end();}catch(error){report.recording_error=error.message;process.exitCode=1;}
 vision?.close();runner.close();camera.close();
 report.finished_at=new Date().toISOString();await save();console.log(JSON.stringify({id,runs:report.runs.length,error:report.error}));
}

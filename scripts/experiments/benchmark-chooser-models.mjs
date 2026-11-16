import {readFile,writeFile,mkdir} from 'node:fs/promises';
import {JevChooser} from '../../src/jev.mjs';
const cases=[
 ['clock-cities','Show clocks in other cities.','com.apple.mobiletimer',['Lap','Start','World Clock','Alarms','Stopwatch','Timers'],'World Clock'],
 ['clock-countdown','View my countdown timers. Do not start a timer.','com.apple.mobiletimer',['Lap','Start','World Clock','Alarms','Stopwatch','Timers'],'Timers'],
 ['settings-general','Open device information and software settings.','com.apple.Preferences',['General','Accessibility','Wi-Fi','Bluetooth','Display & Brightness'],'General'],
 ['settings-access','Open accessibility options. Do not change a setting.','com.apple.Preferences',['General','Accessibility','Wi-Fi','Bluetooth','Display & Brightness'],'Accessibility'],
 ['store-find','Find an application in the App Store. Open search first.','com.apple.AppStore',['Today','Games','Apps','Arcade','Search'],'Search'],
 ['store-games','Browse games in the App Store.','com.apple.AppStore',['Today','Games','Apps','Arcade','Search'],'Games'],
 ['shortcuts-gallery','Browse suggested shortcuts.','com.apple.shortcuts',['Library','Automation','Gallery'],'Gallery'],
 ['shortcuts-library','Show my shortcut collection.','com.apple.shortcuts',['Library','Automation','Gallery'],'Library'],
 ['calendar-search','Find an event. Open search first.','com.apple.mobilecal',['Today','Calendars','Inbox','Search','Add'],'Search'],
 ['files-browse','Browse files by location.','com.apple.DocumentsApp',['Recents','Shared','Browse','Search'],'Browse'],
];
const models=['jev-latest','drex-max-v1.1','drex-v2.0'];
const keys={jev:(await readFile('.state/jev-token','utf8')).trim(),drex:(await readFile('.state/drex-token','utf8')).trim()};
const report={scope:'Chooser-only API test on ten synthetic navigation states using iOS control vocabulary; no real-phone task completion or general intelligence claim',runs:[]};
for(let repeat=0;repeat<2;repeat++)for(const [i,[name,goal,app,labels,expected]] of cases.entries()){
 const n=(i+repeat)%models.length,order=[...models.slice(n),...models.slice(0,n)];
 for(const model of order){
  const drex=model.startsWith('drex'),chooser=new JevChooser({apiKey:keys[drex?'drex':'jev'],model,fetchImpl:drex?(_url,opts)=>fetch('https://console.nace.ai/v1/systemone',opts):fetch});
  const offset=(i*3+repeat)%labels.length,rotated=[...labels.slice(offset),...labels.slice(0,offset)],candidates=rotated.map((label,j)=>({ref:'fixture:'+j,kind:'Button',label,enabled:true}));
  const t=performance.now(),trial={name,repeat,model};
  try{const d=await chooser.choose({goal,observation:{app,elements:candidates},candidates,history:[],signal:AbortSignal.timeout(5000)});trial.ms=performance.now()-t;trial.selected=candidates[Number(d.choice.slice(1))]?.label;trial.correct=trial.selected===expected;trial.accepted=Math.min(d.confidence,d.selected_probability,d.available)>=.9;trial.accepted_correct=trial.correct&&trial.accepted;trial.served_model=d.model;}catch(e){trial.ms=performance.now()-t;trial.error=e.message;trial.accepted_correct=false;}
  report.runs.push(trial);console.log(JSON.stringify(trial));
 }
}
const median=a=>{a.sort((a,b)=>a-b);return(a[Math.floor((a.length-1)/2)]+a[Math.floor(a.length/2)])/2};
report.summary=models.map(model=>{const a=report.runs.filter(r=>r.model===model);return{model,n:a.length,correct:a.filter(r=>r.correct).length,accepted_correct:a.filter(r=>r.accepted_correct).length,errors:a.filter(r=>r.error).length,median_ms:median(a.map(r=>r.ms))}});
await mkdir('benchmarks/runs/2026-11-16-sync',{recursive:true});await writeFile('benchmarks/runs/2026-11-16-sync/model-pilot.json',JSON.stringify(report,null,2)+'\n');console.log(JSON.stringify(report.summary));

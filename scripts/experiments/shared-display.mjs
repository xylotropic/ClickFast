// Development probe only. Requires IPU_DISPLAY_PROBE=1 on the native runner.
// Ordinary MCP control continues to refuse Mirroring; this is not a control mode.
import {readFile,writeFile,mkdir} from 'node:fs/promises';
import {execFileSync} from 'node:child_process';
import {join,dirname} from 'node:path';
import {fileURLToPath} from 'node:url';
import {Runner,Controller,select} from '../../src/driver.mjs';
const root=join(dirname(fileURLToPath(import.meta.url)),'../..');
export function checkMacMute(){
 const result=JSON.parse(execFileSync(join(root,'.state/output-mute'),{encoding:'utf8'}));
 if(result.muted!==true)throw Error('Mac output is not verified muted; no input sent');
 return result;
}
export async function sharedRunner(){
 const config=JSON.parse(await readFile(join(root,'.state/config.json'),'utf8'));
 return new Runner({port:config.port,token:(await readFile(join(root,'.state/token'),'utf8')).trim()});
}
export async function selectedDisplay(runner){
 const result=await runner.call('/sprint/display-probe');
 // Deliberately limited to the measured main+one-shared-display arrangement.
 if(result.screens?.length!==2||result.screens[0]!==1||result.screens[1]===1)throw Error('One explicit shared display is required');
 return result.screens[1];
}
export async function sharedTap(runner,selector,{until,timeout=5000}={}){
 const started=performance.now(),controller=new Controller(runner);
 checkMacMute();const display=await selectedDisplay(runner);
 const first=await controller.observe(),target=select(first,selector,{actionable:true});
 const before=await runner.call('/sprint/display-probe?id='+display);
 if(!before.snapshot||before.app!==first.app)throw Error('Shared display does not match the observed app');
 const latest=await controller.observe(),fresh=select(latest,selector,{actionable:true});
 if(latest.app!==first.app||['x','y','width','height'].some(k=>Math.abs(fresh.rect[k]-target.rect[k])>=0.5))throw Error('Target moved; no input sent');
 checkMacMute();const dispatched=performance.now();
 const receipt=await runner.call('/sprint/display-probe',{action:'tap',display_id:String(display),snapshot:before.snapshot,
  x:fresh.rect.x+fresh.rect.width/2,y:fresh.rect.y+fresh.rect.height/2});
 const input_ms=performance.now()-dispatched;
 let after;
 do{
  after=await controller.observe();
  if(!until||until(after))break;
 }while(performance.now()-started<timeout);
 const verified=Boolean(until&&until(after));
 const image=await runner.call('/sprint/display-probe?id='+display+'&capture_only=1');
 checkMacMute();
 return {receipt,input_ms,elapsed_ms:performance.now()-started,verified,after,image};
}
if(process.argv[1]===fileURLToPath(import.meta.url)){
 const runner=await sharedRunner();
 try{
  const op=process.argv[2]||'observe';
  if(op==='observe'){
   const display=await selectedDisplay(runner),state=await new Controller(runner).observe();
   console.log(JSON.stringify({display,app:state.app,elements:state.elements.filter(r=>r.ref)}));
  }else if(op==='tap'){
   const selector=JSON.parse(process.argv[3]),expect=JSON.parse(process.argv[4]||'{}');
   if(!expect.app&&!expect.selector)throw Error('An app or selector postcondition is required');
   const result=await sharedTap(runner,selector,{until:s=>(!expect.app||s.app===expect.app)&&(!expect.selector||s.elements.some(r=>Object.entries(expect.selector).every(([k,v])=>r[k]===v)))});
   const id=Date.now(),directory=join(root,'.state/shared-display-evidence',String(id));
   await mkdir(directory,{recursive:true,mode:0o700});
   await writeFile(join(directory,'after.png'),Buffer.from(result.image.image,'base64'),{mode:0o600});
   const {image,after,...report}=result;
   await writeFile(join(directory,'result.json'),JSON.stringify({...report,app:after.app,selector,expect},null,2)+'\n',{mode:0o600});
   console.log(JSON.stringify({...report,app:after.app,evidence:directory}));if(!result.verified)process.exitCode=1;
  }else throw Error('Use observe or tap');
 }finally{runner.close();}
}

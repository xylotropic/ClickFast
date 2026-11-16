// Development capture only; requires the explicitly enabled display probe.
// Frames stay private. Ctrl+C ends the recording; no phone input is sent.
import {mkdir,writeFile} from 'node:fs/promises';
import {join,resolve} from 'node:path';
import {sharedRunner,selectedDisplay,checkMacMute} from './shared-display.mjs';

const runner=await sharedRunner();
const directory=resolve(process.argv[2]||join('.state','shared-recording-'+Date.now()));
const frames=[],session_created_at=new Date().toISOString();let stopping=false;
process.on('SIGINT',()=>{stopping=true;});process.on('SIGTERM',()=>{stopping=true;});
let display,epoch;
try{
 checkMacMute();display=await selectedDisplay(runner);
 await mkdir(directory,{recursive:true,mode:0o700});epoch=performance.now();
 console.log(JSON.stringify({directory,display}));
 while(!stopping&&performance.now()-epoch<600000){
  const requested_ms=performance.now()-epoch;checkMacMute();
  const result=await runner.call('/sprint/display-probe?id='+display+'&capture_only=1');
  if(result.display_id!==display||!result.image)throw Error('Selected recording display unavailable');
  const file=String(frames.length).padStart(5,'0')+'.png';
  await writeFile(join(directory,file),Buffer.from(result.image,'base64'),{mode:0o600});
  frames.push({file,requested_ms,completed_ms:performance.now()-epoch});
  if(!stopping)await new Promise(r=>setTimeout(r,180));
 }
}catch(error){
 frames.push({error:error.message,completed_ms:epoch===undefined?0:performance.now()-epoch});
 console.error(error.message);process.exitCode=1;
}finally{
 runner.close();
 if(epoch!==undefined)await writeFile(join(directory,'frames.json'),JSON.stringify({display,session_created_at,
  ended_at:new Date().toISOString(),scope:'Selected-display PNG samples without audio; timestamps preserve capture delays',frames},null,2)+'\n',{mode:0o600});
}

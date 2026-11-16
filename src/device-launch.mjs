import {execFile} from 'node:child_process';

// Choose once before dispatch. A failed launch must never trigger another
// backend: the first launch may already have happened.
export function configuredDeviceLauncher(config,options={}){
 const backend=config.launch_backend??'coredevice';
 if(backend==='xctest')return undefined;
 if(backend==='coredevice')return deviceLauncher(config.udid,options);
 throw Error('launch_backend must be coredevice or xctest');
}

// CoreDevice launches without XCTest's application-idle wait. No shell, retry,
// terminate-existing flag, or parsed diagnostic text. Controller verifies the UI.
export function deviceLauncher(udid,{exec=execFile}={}){
 if(typeof udid!=='string'||!/^[a-z0-9-]{8,64}$/i.test(udid))throw Error('An explicit device UDID is required');
 return async(bundle,{signal}={})=>{
  if(typeof bundle!=='string'||!/^[\w.-]+$/.test(bundle))throw Error('Invalid app bundle');
  signal?.throwIfAborted();
  await new Promise((resolve,reject)=>{
   exec('xcrun',['devicectl','device','process','launch','--device',udid,bundle,'--timeout','5','--quiet'],{signal,timeout:6000,maxBuffer:65536},error=>{
    if(error)reject(Object.assign(Error('CoreDevice launch did not confirm completion; inspect the current screen'),{outcome:'unknown'}));else resolve();
   });
  });
 };
}

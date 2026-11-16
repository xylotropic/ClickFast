import test from 'node:test';
import assert from 'node:assert/strict';
import {deviceLauncher,configuredDeviceLauncher} from '../src/device-launch.mjs';
import {Controller} from '../src/driver.mjs';

test('an explicit native launch backend does not attempt CoreDevice and verifies the app',async()=>{
 const calls=[];
 const c=new Controller({call:async(path,body)=>{
  calls.push({path,body});
  return {snapshot:'now',app:'test.target',width:440,height:956,elements:[]};
 }},{deviceLaunch:configuredDeviceLauncher({launch_backend:'xctest'},{exec:()=>{throw Error('CoreDevice must not run');}})});
 const result=await c.execute([{op:'launch',bundle:'test.target',observe:false}]);
 assert.equal(result.ok,true);
 assert.equal(calls[0].path,'/sprint/act');assert.equal(calls[0].body.path,'/launch');
 assert.equal(calls.filter(x=>x.path==='/sprint/act').length,1);
});
test('launch backend selection preserves CoreDevice by default and rejects unknown names',()=>{
 const config={udid:'00008140-001259EA217B001C'};
 assert.equal(typeof configuredDeviceLauncher(config),'function');
 assert.throws(()=>configuredDeviceLauncher({...config,launch_backend:'auto'}),/launch_backend/);
});

test('CoreDevice launch uses an explicit device and bundle without shell or termination',async()=>{
 let sent;
 const launch=deviceLauncher('00008140-001259EA217B001C',{exec:(file,args,options,done)=>{sent={file,args,options};done(null);}});
 await launch('com.example.app');
 assert.equal(sent.file,'xcrun');assert.deepEqual(sent.args,['devicectl','device','process','launch','--device','00008140-001259EA217B001C','com.example.app','--timeout','5','--quiet']);assert.ok(!sent.options.shell);
});
test('a cancelled launch sends no command and a lost completion is unknown, never retried',async()=>{
 let calls=0;const launch=deviceLauncher('00008140-001259EA217B001C',{exec:(_f,_a,_o,done)=>{calls++;done(Error('connection lost'));}});
 await assert.rejects(launch('com.example.app',{signal:AbortSignal.abort()}));assert.equal(calls,0);
 await assert.rejects(launch('com.example.app'),e=>e.outcome==='unknown');assert.equal(calls,1);
});

import test from 'node:test';
import assert from 'node:assert/strict';
import {PhoneVision} from '../src/local-vision.mjs';
import {Controller} from '../src/driver.mjs';

const line=()=>({text:'Next',confidence:.99,x:.2,y:.5,width:.2,height:.04,
 words:[{text:'Next',confidence:.99,x:.2,y:.5,width:.2,height:.04}]});
function harness(){
 const h={image:Buffer.from('image one'),app:'test.app',width:440,height:956,orientation:1,reads:[],images:0,checks:0,failCapture:false,onCheck:null};
 const frame=snapshot=>({snapshot,app:h.app,width:h.width,height:h.height,orientation:h.orientation,mode:'pixels',visual_capture:1,elements:[]});
 h.controller=new Controller({async call(path,_body,{signal}={}){
  signal?.throwIfAborted();h.reads.push(path);
  if(path==='/sprint/capture'){
   if(h.failCapture)throw Error('capture interrupted');
   return {...frame('image-'+ ++h.images),image:h.image.toString('base64')};
  }
  assert.equal(path,'/sprint/frame');h.onCheck?.();return frame('checked-'+ ++h.checks);
 }});
 h.controller.current=frame('start');return h;
}

test('identical fresh images reuse only OCR and still obtain two new native contexts',async()=>{
 const h=harness();let recognitions=0;
 const vision=new PhoneVision(async()=>{recognitions++;return [line()];});
 const first=await vision.capture(h.controller),second=await vision.capture(h.controller);
 assert.equal(recognitions,1,'identical pixels must not require a second OCR call');
 assert.deepEqual(h.reads,['/sprint/capture','/sprint/frame','/sprint/capture','/sprint/frame']);
 assert.notEqual(first.snapshot,second.snapshot);assert.equal(second.snapshot,'checked-2');
 assert.deepEqual(second.visual_rows,first.visual_rows);assert.ok(!('image' in second));
});

test('a caller cannot change the OCR stored for a later fresh image',async()=>{
 const h=harness();let recognitions=0;
 const vision=new PhoneVision(async()=>{recognitions++;return [line()];});
 const first=await vision.capture(h.controller);first.visual_rows[0].text='changed';first.visual_rows[0].words[0].text='changed too';
 const second=await vision.capture(h.controller);
 assert.equal(recognitions,1);assert.equal(second.visual_rows[0].text,'Next');assert.equal(second.visual_rows[0].words[0].text,'Next');
});

test('changed pixels, app, dimensions and orientation each require fresh OCR',async()=>{
 const h=harness();let recognitions=0;
 const vision=new PhoneVision(async()=>{recognitions++;return [line()];});
 await vision.capture(h.controller);
 for(const change of [{image:Buffer.from('image two')},{app:'other.app'},{width:420},{height:900},{orientation:3}]){
  Object.assign(h,change);await vision.capture(h.controller);
 }
 assert.equal(recognitions,6);
});

test('capture failure clears recognition and current handles before a recovery read',async()=>{
 const h=harness();let recognitions=0;
 const vision=new PhoneVision(async()=>{recognitions++;return [line()];});
 await vision.capture(h.controller);h.failCapture=true;
 await assert.rejects(vision.capture(h.controller),/interrupted/);assert.equal(h.controller.current,null);
 h.failCapture=false;await vision.capture(h.controller);assert.equal(recognitions,2);
});

test('a cache hit cannot publish an observation after cancellation during its context check',async()=>{
 const h=harness();let recognitions=0;
 const vision=new PhoneVision(async()=>{recognitions++;return [line()];});
 await vision.capture(h.controller);
 const stop=new AbortController();h.onCheck=()=>stop.abort();
 await assert.rejects(vision.capture(h.controller,{signal:stop.signal}),{name:'AbortError'});
 assert.equal(h.controller.current,null);h.onCheck=null;
 await vision.capture(h.controller);assert.equal(recognitions,2,'cancelled reads must not retain cached recognition');
});

test('the OCR reuse ablation keeps all captures and checks while recognizing every image',async()=>{
 const h=harness();let recognitions=0;
 const vision=new PhoneVision(async()=>{recognitions++;return [line()];},{reuseExactOcr:false});
 await vision.capture(h.controller);await vision.capture(h.controller);
 assert.equal(recognitions,2);assert.equal(h.images,2);assert.equal(h.checks,2);
});

test('closing visual capture discards recognition and rejects further reads',async()=>{
 const h=harness(),vision=new PhoneVision(async()=>[line()]);
 await vision.capture(h.controller);vision.close();const reads=h.reads.length;
 await assert.rejects(vision.capture(h.controller),/closed/);assert.equal(h.reads.length,reads);assert.equal(h.controller.current,null);
});

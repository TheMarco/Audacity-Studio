import test from 'node:test';
import assert from 'node:assert/strict';
import {slot,coefficients,validRack} from '../ui/rack.js';
import {pack,unpackSession,makeTrack} from '../ui/session.js';
test('rack validates, round-trips both targets and ignores bypassed stages',()=>{
  const t=makeTrack('test',[Float32Array.of(1,-1)]);
  t.rack=[slot('notch'),{...slot('peak'),bypass:true}];
  const master=[{...slot('gain'),db:-6}];
  const session=unpackSession(pack([t],[],undefined,master));
  assert.deepEqual(session.master,master);
  assert.deepEqual(session.tracks[0].rack,t.rack);
  assert.equal(coefficients(t.rack).length,1);
  assert.ok(Math.abs(coefficients(master)[0][0]-.501187)<1e-6);
  assert.equal(validRack(Array(17).fill(slot('gain'))),false);
  assert.throws(()=>pack([t],[],undefined,[{...slot('peak'),q:0}]));
});
test('high-pass rejects DC and low-pass rejects Nyquist across supported range',()=>{
  for(const hz of [10,80,20000,22000])for(const q of [.1,.7,30]){
    for(const type of ['highpass','lowpass','peak','notch']){
      const [[b,c,d,x,y]]=coefficients([{...slot(type),q,hz}]);
      assert.ok(Math.abs(y)<1&&Math.abs(x)<1+y);
      if(type==='highpass')assert.ok(Math.abs(b+c+d)<1e-6);
      if(type==='lowpass')assert.ok(Math.abs(b-c+d)<1e-6);
    }
  }
});

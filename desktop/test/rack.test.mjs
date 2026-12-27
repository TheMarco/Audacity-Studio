import test from 'node:test';
import assert from 'node:assert/strict';
import {slot,coefficients,connectRack,validRack,FACTORY_PRESETS,factoryPreset,readChains,saveChain,removeChain,chainsDamaged,CHAIN_STORE_KEY} from '../ui/rack.js';
import {pack,unpackSession,makeTrack} from '../ui/session.js';
test('compatibility playback places the hum notch at 60 Hz on each device',()=>{
  const rack=[slot('notch')];
  assert.deepEqual(coefficients(rack),coefficients(rack,48000));
  for(const sampleRate of [32000,44100,48000,88200,96000]){
    const node={connect(){}};
    let frequency;
    connectRack({sampleRate,createIIRFilter([a,b]){
      frequency=Math.acos(-b/(2*a))*sampleRate/(2*Math.PI);
      return node;
    }},node,rack,node);
    assert.ok(Math.abs(frequency-60)<1e-6);
    const [high]=coefficients([{...slot('lowpass'),hz:22000}],sampleRate);
    assert.ok(Math.abs(high[4])<1 && Math.abs(high[3])<1+high[4]);
  }
});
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
test('factory presets are valid, isolated copies of known filters',()=>{
  assert.ok(FACTORY_PRESETS.length>=5);
  const names=new Set();
  for(const p of FACTORY_PRESETS){
    assert.ok(p.name&&!names.has(p.name));names.add(p.name);
    assert.ok(p.slots.length&&p.slots.length<=16);
    assert.ok(validRack(p.slots),p.name);
    assert.ok(coefficients(p.slots).length===p.slots.length);
  }
  for(const want of ['Voice clarity','Rumble remover','Gentle presence'])
    assert.ok(names.has(want),want);
  const copy=factoryPreset('Voice clarity');
  assert.deepEqual(copy.slots,FACTORY_PRESETS.find(p=>p.name==='Voice clarity').slots);
  copy.slots[0].hz=999;
  assert.notEqual(factoryPreset('Voice clarity').slots[0].hz,999);
  assert.equal(factoryPreset('No such preset'),undefined);
});
const memStore=(initial)=>{
  let data=initial;
  return{
    getItem:()=>data,
    setItem:(k,v)=>{assert.equal(k,CHAIN_STORE_KEY);data=String(v)},
  };
};
test('user chains round-trip, reject bad input and survive malformed data',()=>{
  const rack=[slot('peak'),{...slot('highpass'),hz:90}];
  const store=memStore(null);
  assert.deepEqual(readChains(store),{});
  assert.deepEqual(saveChain(store,'  ','x'),{ok:false,error:'Type a name for this chain.'});
  assert.deepEqual(saveChain(store,'x',[]).ok,false);
  assert.deepEqual(saveChain(store,'x',[{...slot('peak'),q:0}]).ok,false);
  assert.deepEqual(saveChain(store,'Vocals',rack),{ok:true,overwrite:false});
  assert.ok(validRack(readChains(store).Vocals));
  assert.deepEqual(saveChain(store,'Vocals',rack),{ok:true,overwrite:true});
  assert.equal(removeChain(store,'Missing'),false);
  assert.equal(removeChain(store,'Vocals'),true);
  assert.deepEqual(readChains(store),{});
  assert.deepEqual(readChains(memStore('not json')),{});
  assert.deepEqual(readChains(memStore('[1,2]')),{});
  assert.deepEqual(readChains(memStore('{"ok":[],"bad":{},"huge":['.repeat(1)+']}')),{});
  assert.equal(chainsDamaged(memStore('not json')),true);
  assert.equal(chainsDamaged(memStore(null)),false);
  assert.equal(chainsDamaged(store),false);
  const broken={getItem:()=>{throw Error('x')},setItem:()=>{throw Error('x')}};
  assert.deepEqual(readChains(broken),{});
  assert.equal(saveChain(broken,'Vocals',rack).ok,false);
  assert.equal(removeChain(broken,'Vocals'),false);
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

import {RATE} from './session.js';
import {editRanges,emptyGap,linkedTracks,endOf,markerImpact} from './linked.js';
const $=s=>document.querySelector(s);

export async function planRipple({tracks,track,focus,position,range,selection,markers,dialog}){
  const from=$('#ripple-from'),to=$('#ripple-to'),scope=$('#ripple-scope'),mode=$('#ripple-mode');
  const hint=$('#ripple-info'),apply=$('#ripple-apply'),list=$('#ripple-list'),follow=$('#ripple-markers');
  mode.value=range?'ripple':'gap';scope.value=selection.size>1?'linked':'track';
  from.value=(range?focus.at+range.start:position)/RATE;
  to.value=(range?focus.at+range.end:position)/RATE;
  let plan;
  const update=()=>{
    list.replaceChildren();plan=null;apply.disabled=true;
    const affected=linkedTracks(tracks,track,selection,scope.value);
    const gap=mode.value==='gap';
    from.disabled=to.disabled=gap;
    follow.disabled=!['ripple','gap'].includes(mode.value);
    try{
      const [a,b]=gap?emptyGap(track,position):[from,to].map(e=>Math.round(e.valueAsNumber*RATE));
      if(!(a>=0&&b>a))throw Error('Enter a start and end in seconds.');
      if(gap){from.value=a/RATE;to.value=b/RATE}
      let changes=0;
      for(const t of affected){
        const cut=t.clips.filter(c=>c.at<b&&endOf(c)>a).length;
        const shift=follow.disabled?0:t.clips.filter(c=>c.at>=b).length;
        changes+=mode.value==='split'?t.clips.some(c=>c.at<a&&a<endOf(c)||c.at<b&&b<endOf(c)):cut+shift;
        const row=document.createElement('div');
        row.textContent=t.name+' · '+cut+' intersecting · '+shift+' shifted';
        list.append(row);
      }
      if(!changes)throw Error('Choose a range that changes audio on the listed tracks.');
      const {move,drop}=markerImpact(markers,a,b);
      plan={...editRanges(tracks,markers,affected,[[a,b]],mode.value,follow.checked),at:a};
      const details=[affected.length+(affected.length===1?' track':' tracks'),((b-a)/RATE).toFixed(4)+' s'];
      if(!follow.disabled&&follow.checked){
        if(move)details.push(move+(move===1?' timeline marker shifts':' timeline markers shift'));
        if(drop)details.push(drop+(drop===1?' caption removed':' captions removed'));
      }
      hint.textContent=details.join(' · ')+'. Pinned markers stay fixed. Clip notes follow their audio.';
      apply.disabled=false;
    }catch(e){hint.textContent=e.message}
  };
  for(const e of [from,to,scope,mode,follow])e.oninput=update;
  update();
  if(await dialog('#ripple-dialog')==='apply')return plan;
}

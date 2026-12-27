// A platform decoder may happily return the prefix of a partial download.
// Check declared audio payloads before decodeAudioData detaches the buffer.
// Keep these checks in sync with incompleteAudio in engine_core.cpp.
export function incomplete(){
  throw Error('Incomplete audio. Download the file again or export a WAV or AIFF from the original.');
}

function checkMp3(bytes,view,tag){
  let start=0;
  if(tag(0,3)==='ID3'){
    for(let i=6;i<10;i++){
      if(bytes[i]&128)return;
      start=start*128+bytes[i];
    }
    start+=bytes[3]===4&&(bytes[5]&16)?20:10;
  }
  if(start+52>bytes.length||bytes[start]!==255||(bytes[start+1]&0xe6)!==0xe2)return;
  const v1=(bytes[start+1]&24)===24,mono=(bytes[start+3]&192)===192;
  const pos=start+4+(v1?(mono?17:32):(mono?9:17));
  if(!['Xing','Info'].includes(tag(pos)))return;
  const flags=view.getUint32(pos+4);
  if(!(flags&2))return;
  const size=view.getUint32(pos+((flags&1)?12:8));
  if(size!==0xffffffff&&size>bytes.length-start&&size!==bytes.length&&tag(bytes.length-128,3)!=='TAG')
    incomplete();
}

// Zero means there is no reliable frame count. Only FLAC STREAMINFO
// provides an exact sample count independent of the byte count here.
export function declaredDuration(buffer){
  const bytes=new Uint8Array(buffer),n=bytes.length;
  if(n<12)return 0;
  const view=new DataView(buffer);
  const tag=(pos,len=4)=>String.fromCharCode(...bytes.subarray(pos,pos+len));
  if(tag(0)==='fLaC'&&n>=42&&(view.getUint32(4)&0x7fffffff)===34){
    const rate=view.getUint32(18)>>>12;
    const frames=(bytes[21]&15)*0x100000000+view.getUint32(22);
    return rate?frames/rate:0;
  }
  if(tag(0)==='OggS'){
    // The last page can be at most 65,307 bytes, including its lacing table.
    for(let p=n-27;p>=Math.max(0,n-65307);p--){
      if(bytes[p]!==79||tag(p)!=='OggS'||bytes[p+4]||view.getUint32(p+14)!==view.getUint32(14))continue;
      const count=bytes[p+26];
      let end=p+27+count;
      if(end>n)incomplete();
      for(let i=0;i<count;i++)end+=bytes[p+27+i];
      if(end>n)incomplete();
      break;
    }
    return 0;
  }
  if(tag(0,3)==='ID3'||bytes[0]===255){
    checkMp3(bytes,view,tag);
    return 0;
  }
  const rf64=['RF64','BW64'].includes(tag(0))&&n>=36&&tag(12)==='ds64'&&view.getUint32(16,true)>=28;
  const wav=(rf64||tag(0)==='RIFF')&&tag(8)==='WAVE';
  const aiff=tag(0)==='FORM'&&['AIFF','AIFC'].includes(tag(8));
  const mp4=['ftyp','mdat','moov','wide'].includes(tag(4));
  if(!wav&&!aiff&&!mp4)return 0;
  const payload=wav?'data':aiff?'SSND':'mdat';
  for(let pos=mp4?0:12,i=0;i<4096&&pos+8<=n;i++){
    const type=tag(pos+(mp4?4:0));
    let size=view.getUint32(pos+(mp4?0:4),wav);
    if(mp4){
      if(size===1&&pos+16<=n)size=Number(view.getBigUint64(pos+8));
      if(size<8)break;
    }else{
      if(rf64&&type==='data'&&size===0xffffffff){
        const data=view.getBigUint64(28,true);
        if(data!==0xffffffffffffffffn&&data>BigInt(n-pos-8))incomplete();
        break;
      }
      if(size===0xffffffff||size===0x7fffffff)break;
      size+=8;
    }
    if(size>n-pos&&type===payload)incomplete();
    pos+=size+(mp4?0:size%2);
  }
  return 0;
}

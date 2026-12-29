// Decode all timeline addresses from absolute frame numbers. Adding rounded
// sample offsets would accumulate error over the length of a reel.
const rates={
  '23.976':[24,1001,0], '24':[24,1,0], '25':[25,1,0],
  '29.97':[30,1001,0], '29.97 DF':[30,1001,2], '30':[30,1,0],
  '50':[50,1,0], '59.94':[60,1001,0], '59.94 DF':[60,1001,4], '60':[60,1,0]
};
export const videoRates=Object.keys(rates).sort((a,b)=>parseFloat(a)-parseFloat(b));
export function fps(rate){
  const [nominal,d]=rates[rate];
  return nominal*(d===1?1:1000)/d;
}
export function videoFrame(sample,rate){return Math.round(sample*fps(rate)/48000)}
export function audioFrame(index,rate){return Math.round(index*48000/fps(rate))}
export function timecode(n,rate){
  const [base,,drop]=rates[rate],minute=base*60-drop,ten=minute*10+drop;
  const extra=drop*(9*Math.floor(n/ten)+Math.floor(Math.max(0,n%ten-drop)/minute));
  const total=n+extra,sec=Math.floor(total/base),digits=n=>String(n).padStart(2,'0');
  return [Math.floor(sec/3600),Math.floor(sec/60)%60,sec%60].map(digits).join(':')+
    (drop?';':':')+digits(total%base);
}
export function parseCode(value,rate){
  if(!/^\d{1,2}:\d{1,2}:\d{1,2}[:;]\d{1,2}$/.test(value))throw Error('Enter timecode as HH:MM:SS:FF.');
  const [h,m,s,f]=value.split(/[:;]/).map(Number),[base,,drop]=rates[rate];
  if(m>59||s>59||f>=base||m%10!==0&&s===0&&f<drop)
    throw Error('That timecode does not exist at '+rate+' fps.');
  const minutes=h*60+m;
  return (minutes*60+s)*base+f-drop*(minutes-Math.floor(minutes/10));
}
export function validPicture(v){
  return v===undefined||!!v&&typeof v.name==='string'&&v.name.length>0&&v.name.length<2048&&
    typeof v.id==='string'&&/^[a-f0-9-]{36}$/i.test(v.id)&&videoRates.includes(v.rate)&&
    Number.isSafeInteger(v.offset)&&v.offset>=0&&v.offset<=22000000&&
    Number.isSafeInteger(v.movieAt)&&Math.abs(v.movieAt)<=5184000&&typeof v.snap==='boolean';
}
